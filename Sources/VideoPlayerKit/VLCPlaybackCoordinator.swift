//
//  VLCPlaybackCoordinator.swift
//

import Foundation
#if os(macOS)
@preconcurrency import VLCKit
#elseif os(iOS)
@preconcurrency import MobileVLCKit
#elseif os(tvOS)
@preconcurrency import TVVLCKit
#endif

@MainActor
class VLCPlaybackCoordinator: NSObject, VLCMediaPlayerDelegate {
    var url: URL?
    var referer: URL?
    var profile: VideoPlayerProfile?
    /// Kept for a reload, which builds a new player and must start it as far back as the first.
    var liveDelay: Int?
    /// Kept for a reload too, so a reloaded stream starts as quickly as the first.
    var caching: Int?
    var isMuted = false
    var seekInterval = 30

    /// Ad breaks and the like, in seconds from the start; see `SkipRange`.
    var skipRanges: [SkipRange] = [] {
        didSet {
            guard skipRanges != oldValue else { return }
            updateSkippable(atMS: lastPositionMS)
        }
    }
    /// The range playback was last reported inside, so `playerSkippableChanged` fires on a change
    /// rather than on every time tick.
    private var activeSkip: SkipRange?

    /// Only live streams are auto-recovered. Reloading a VOD stream would restart it from zero,
    /// which is far worse than showing the error and letting the viewer decide.
    var isLive = false

    private(set) var totalMinutes = 0
    private var lastPublishedMinute = -1
    /// Where playback had reached, in milliseconds. A reload builds a fresh player at the URL and so
    /// begins at zero; for anything that is not live that would turn a recovery into a restart, so
    /// the position is carried across and re-applied once the new player reports playing.
    /// Whether the viewer has paused. A paused stream makes no progress by definition, which is
    /// indistinguishable from a stall to anything watching the clock -- so without this the watchdog
    /// would fire on a deliberate pause and "recover" it by reloading and playing again, overriding
    /// the pause and spending the retry budget on a stream that was never in trouble.
    private var isPaused = false
    private var lastPositionMS = 0
    private var resumeAfterReloadMS = 0
    private var didSendPlaybackEvent = false

    /// Identity of the player we currently care about. Retired players keep emitting state changes
    /// from libVLC worker threads while their (possibly hung) `stop()` unwinds; without this guard
    /// a dying player's `.error`/`.stopped` would be attributed to the freshly created one.
    private var activePlayerID: ObjectIdentifier?

    /// Guards against a stream that never resolves or that silently stops delivering data
    /// (dead host, black-holed connection, upstream that stalls mid-programme, etc).
    private var stallWatchdog: Task<Void, Never>?
    private let stallTimeoutSeconds: UInt64 = 20

    /// Backoff state for automatic recovery of a wedged live stream. The budget is spent per outage
    /// and refilled the moment the stream delivers real data again, so a channel that flaps keeps
    /// getting retried while one that is genuinely down stops after `maxRecoveryAttempts`.
    private var recoveryTask: Task<Void, Never>?
    private var recoveryAttempts = 0
    private let maxRecoveryAttempts = 3

    var reloadObserver: NSObjectProtocol?
    var toggleObserver: NSObjectProtocol?
    var seekObserver: NSObjectProtocol?

    /// Overridden by platform subclasses to expose the player they own.
    var mediaPlayer: VLCMediaPlayer? { nil }

    /// Overridden by platform subclasses to retire the current player and start a fresh one on the
    /// same URL. Also invoked by automatic stall/error recovery, not just the user's reload button.
    func performReload() {}

    /// Overridden by platform subclasses to drop their strong reference to a player that has just
    /// been retired, so nothing can hand a dead player back to us.
    func clearPlayerReference() {}

    /// Entry point for the user's reload control. An explicit reload refills the automatic retry
    /// budget, so a viewer who comes back to a channel that gave up earlier gets the full set of
    /// attempts again rather than a single try.
    func performManualReload() {
        recoveryAttempts = 0
        performReload()
    }

    // MARK: - Player lifecycle

    /// Wires a freshly created player up to this coordinator and starts playback.
    func adopt(_ player: VLCMediaPlayer) {
        activePlayerID = ObjectIdentifier(player)
        player.delegate = self
        player.play()
    }

    /// Tears a player down without ever touching UIKit/AppKit off the main thread.
    ///
    /// Order matters, and all three steps exist because of hung network streams specifically:
    ///  1. Drop the delegate so the dying player can't report `.error`/`.stopped` into live UI.
    ///  2. Release the drawable *here on the main actor*. `drawable` is a `strong` property, so if
    ///     the player were instead deallocated on a background queue it would release the backing
    ///     `UIView`/`NSView` there too — a UIKit/AppKit dealloc off the main thread, which crashes.
    ///  3. Run the blocking `stop()` on a serial background queue, then hand the last strong
    ///     reference back to the main queue so `-[VLCMediaPlayer dealloc]` also runs on main.
    func retire(_ player: VLCMediaPlayer) {
        // Left while paused: nothing will resume, so the silence would otherwise run on.
        #if os(iOS) || os(tvOS)
        AudioSessionHold.shared.release()
        #endif
        if activePlayerID == ObjectIdentifier(player) {
            activePlayerID = nil
            cancelStallWatchdog()
        }
        recoveryTask?.cancel()
        recoveryTask = nil
        player.delegate = nil
        player.drawable = nil
        player.retireAsync()
        clearPlayerReference()
    }

    func togglePlayPause() {
        guard let mediaPlayer else { return }
        if mediaPlayer.isPlaying {
            // Before the pause, not after: VLC deactivates the audio session inside it, and the
            // hold is what makes that fail. See AudioSessionHold.
            #if os(iOS) || os(tvOS)
            AudioSessionHold.shared.hold()
            #endif
            mediaPlayer.pause()
        } else {
            mediaPlayer.play()
        }
    }

    func performSeek(interval: Int) {
        guard let mediaPlayer else { return }
        if interval > 0 {
            mediaPlayer.jumpForward(Int32(interval))
        } else if interval < 0 {
            mediaPlayer.jumpBackward(Int32(-interval))
        }
    }

    /// Jumps to the end of the range playback is in. False when it is in none, so the caller can
    /// fall back to an ordinary jump. Reads the player's own clock rather than the last tick, which
    /// can be most of a second old.
    func skipCurrentRange() -> Bool {
        guard let mediaPlayer, mediaPlayer.isSeekable,
              let range = skipRanges.containing(Double(mediaPlayer.time.intValue) / 1000) else { return false }
        performSeek(toSeconds: Int(range.end.rounded(.up)))
        return true
    }

    private func updateSkippable(atMS ms: Int) {
        let now = skipRanges.containing(Double(ms) / 1000)
        guard now != activeSkip else { return }
        activeSkip = now
        var info: [String: Any] = ["active": now != nil]
        if let now { info["end"] = Int(now.end.rounded(.up)) }
        NotificationCenter.default.post(name: .playerSkippableChanged, object: nil, userInfo: info)
    }

    /// Moves to a fixed number of seconds from the start.
    ///
    /// Relative jumps cannot express "resume where I left off": doing it by jumping forward
    /// assumes playback is at zero when the jump lands, which holds only until something buffers
    /// or the stream opens mid-file. An absolute position says what is meant.
    ///
    /// Only meaningful on seekable media; a live stream has no fixed start to count from.
    ///
    /// A seek to where playback already is does nothing. A player opened at its resume point still
    /// receives the resume seek apps send once playback starts, and carrying it out would throw away
    /// the buffer it has just filled for a jump of a few frames.
    func performSeek(toSeconds seconds: Int) {
        guard let mediaPlayer, mediaPlayer.isSeekable else { return }
        let clamped = max(0, seconds)
        guard abs(Int(mediaPlayer.time.intValue) - clamped * 1000) > 2000 else { return }
        mediaPlayer.time = VLCTime(int: Int32(clamped * 1000))
    }

    /// Clears per-session tracking so a reloaded player re-announces playback start
    /// and resumes emitting playerPlaybackTimeChanged from the current position.
    func resetPlaybackTracking() {
        lastPublishedMinute = -1
        lastPositionMS = 0
        resumeAfterReloadMS = 0
        didSendPlaybackEvent = false
        cancelStallWatchdog()
    }

    // MARK: - Stall watchdog

    /// Armed whenever the stream is not delivering pictures (`.opening`, `.buffering`) and cancelled
    /// as soon as it is (`.playing`, `.esAdded`, or a time update). A brief rebuffer therefore never
    /// trips it, but an internet stream that wedges mid-playback does.
    private func startStallWatchdog() {
        // Paused is not stalled. libVLC reports buffering while paused, which would otherwise arm
        // this and have a deliberate pause look like a dead stream twenty seconds later.
        guard !isPaused else { return }
        guard stallWatchdog == nil else { return }
        stallWatchdog = Task { [weak self, stallTimeoutSeconds] in
            try? await Task.sleep(nanoseconds: stallTimeoutSeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.handleStallTimeout()
        }
    }

    private func cancelStallWatchdog() {
        stallWatchdog?.cancel()
        stallWatchdog = nil
    }

    private func handleStallTimeout() {
        stallWatchdog = nil
        guard let mediaPlayer, activePlayerID == ObjectIdentifier(mediaPlayer) else { return }
        let state = mediaPlayer.state
        // A stream that reached `.playing` but whose clock has never moved is stalled too: libVLC says
        // playing as soon as the first picture decodes, so that state alone does not mean pictures flow.
        guard state == .opening || state == .buffering || !didSendPlaybackEvent else { return }
        print("⏱️ VLC Player: stalled for \(stallTimeoutSeconds)s, aborting")
        recoverOrReportFailure(reason: "stalled")
    }

    // MARK: - Automatic recovery

    /// Refilled by evidence that the stream is actually alive, so a channel that drops once an hour
    /// gets a fresh budget each time rather than exhausting one over the whole viewing session.
    private func noteStreamIsHealthy() {
        recoveryAttempts = 0
    }

    /// Reloads a wedged live stream after a short backoff, or gives up and surfaces the error.
    private func recoverOrReportFailure(reason: String) {
        // Retire before anything else: it stops the wedged stream eating sockets and threads during
        // the backoff, and clearing `activePlayerID` means a dying player can't re-enter here and
        // burn the whole retry budget in one go.
        if let mediaPlayer, activePlayerID == ObjectIdentifier(mediaPlayer) {
            retire(mediaPlayer)
        }

        // Recoverable whether or not it is live. Only live streams used to retry, which left the
        // case most likely to come back -- a static file on the LAN -- with no attempt at all: a
        // twenty second buffering stall after a pause went straight to the error glyph. A file does
        // not move on while we reconnect, so it is recovered to where it was rather than restarted.
        if !isLive { resumeAfterReloadMS = lastPositionMS }
        guard recoveryAttempts < maxRecoveryAttempts else {
            print("🛑 VLC Player: \(reason), giving up after \(recoveryAttempts) reload attempts")
            NotificationCenter.default.post(
                name: .playerPlaybackError,
                object: nil,
                userInfo: ["url": url as Any]
            )
            return
        }

        recoveryAttempts += 1
        // 1s, 2s, 4s — long enough to let a blipping upstream settle, short enough that a viewer
        // watching live TV sees it come back on its own.
        let delaySeconds = UInt64(1) << (recoveryAttempts - 1)
        print("🔁 VLC Player: \(reason), reloading in \(delaySeconds)s (attempt \(recoveryAttempts)/\(maxRecoveryAttempts))")

        // Show the spinner immediately rather than leaving the last frame frozen for the backoff.
        NotificationCenter.default.post(
            name: .playerInitializing,
            object: nil,
            userInfo: ["url": url as Any]
        )

        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.recoveryTask = nil
            // Paused during the backoff: the viewer is in charge, and reloading now would start
            // playback they did not ask for.
            guard self?.isPaused != true else { return }
            self?.performReload()
        }
    }

    // MARK: - VLCMediaPlayerDelegate

    /// VLCKit does not guarantee delegate callbacks arrive on the main thread (notably for `.error`,
    /// which is usually reported directly from libVLC's worker thread). Stay `nonisolated` here, pull
    /// out the plain values we need while still on the caller's thread, and hop to the main actor with
    /// just those — `Notification`/`VLCMediaPlayer` themselves aren't `Sendable` so they can't cross.
    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        guard let player = aNotification.object as? VLCMediaPlayer else { return }
        let playerID = ObjectIdentifier(player)
        let state = player.state
        let totalLengthMs = player.media.map { Int($0.length.intValue) }
        Task { @MainActor [weak self] in
            guard let self, self.activePlayerID == playerID else { return }
            self.handleStateChanged(state: state, totalLengthMs: totalLengthMs)
        }
    }

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {
        guard let player = aNotification.object as? VLCMediaPlayer else { return }
        let playerID = ObjectIdentifier(player)
        let currentMS = Int(player.time.intValue)
        Task { @MainActor [weak self] in
            guard let self, self.activePlayerID == playerID else { return }
            self.handleTimeChanged(currentMS: currentMS)
        }
    }

    private func handleStateChanged(state: VLCMediaPlayerState, totalLengthMs: Int?) {
        let isHLS = (url?.pathExtension.lowercased() == "m3u8")

        switch state {
        case .opening:
            print("🌐 VLC Player: opening...")
            startStallWatchdog()

        case .buffering:
            // Also covers a mid-playback rebuffer that never completes.
            startStallWatchdog()

        case .esAdded:
            print("➕ VLC Player: elementary stream added")
            // Not proof of life before the clock has moved (see handleTimeChanged): until then the
            // watchdog stays armed and the retry budget is not refilled, or a stream that opens but
            // never plays would reset its own budget on every reload and retry for ever.
            if didSendPlaybackEvent {
                cancelStallWatchdog()
                noteStreamIsHealthy()
            }

        case .playing:
            print("▶️ VLC Player: stream playing")
            isPaused = false
            #if os(iOS) || os(tvOS)
            AudioSessionHold.shared.release()
            #endif
            // As for .esAdded: only after the clock has moved once. Back from a pause or a rebuffer it has.
            if didSendPlaybackEvent {
                cancelStallWatchdog()
                noteStreamIsHealthy()
            }
            // Put a recovered file back where it was. Only ever set for non-live media, and cleared
            // immediately so a later genuine seek is not fought over.
            if resumeAfterReloadMS > 0 {
                print("⏩ VLC Player: restoring position after reload")
                mediaPlayer?.time = VLCTime(int: Int32(resumeAfterReloadMS))
                resumeAfterReloadMS = 0
            }
            NotificationCenter.default.post(
                name: .playerPlaybackResumed,
                object: nil,
                userInfo: ["url": url as Any]
            )
            // Known by now for a file; announced with the first clock movement (handleTimeChanged).
            if !isHLS, totalMinutes == 0 {
                totalMinutes = (totalLengthMs ?? 0) / 1000 / 60
            }

        case .paused:
            print("⏸️ VLC Player: stream paused")
            isPaused = true
            cancelStallWatchdog()
            NotificationCenter.default.post(
                name: .playerPlaybackPaused,
                object: nil,
                userInfo: ["url": url as Any]
            )

        case .stopped:
            // No-op: stop is also triggered by our own reload/teardown paths, so it
            // doesn't reliably mean "playback ended" and isn't posted as an event.
            print("⏹️ VLC Player: stream stopped")
            cancelStallWatchdog()

        case .ended:
            print("⏏️ VLC Player: stream ended")
            cancelStallWatchdog()
            // Unlike `.stopped`, which our own reload and teardown paths also raise, this state only
            // arrives when the media ran out. That makes it the one signal a host can trust to mean
            // "finished", which is what lets a caller leave the player on its own.
            NotificationCenter.default.post(
                name: .playerPlaybackEnded,
                object: nil,
                userInfo: ["url": url as Any]
            )

        case .error:
            // A stream that hangs long enough usually lands here rather than staying in `.buffering`,
            // so this shares the stall path's retry budget instead of failing straight to the UI.
            print("⚠️ VLC Player: error")
            cancelStallWatchdog()
            recoverOrReportFailure(reason: "playback error")

        @unknown default:
            print("❓ VLC Player: unknown state [\(state.rawValue)]")
        }
    }

    private func handleTimeChanged(currentMS: Int) {
        // Real progress means the stream is alive, whatever state libVLC last reported. A report of 0
        // is not progress: that is where the clock sits while libVLC fills its cache.
        guard currentMS > 0 else { return }
        cancelStallWatchdog()
        noteStreamIsHealthy()
        // Playback has started when the clock first moves, not at `.playing` or `.esAdded`. libVLC
        // reports both as soon as the stream opens and the first picture decodes, then holds that picture
        // still while it fills its cache: measured on 24 Dec 2026 against ErsatzTV's MPEG-TS, the time
        // stayed at 0 for the whole 6.6 s fill and began counting the moment buffering finished. Hiding
        // the spinner on either event left that first frame frozen on screen for the fill. Announced
        // here, the spinner stays up until the picture moves.
        if !didSendPlaybackEvent {
            didSendPlaybackEvent = true
            NotificationCenter.default.post(
                name: .playerPlaybackStarted,
                object: nil,
                userInfo: ["url": url as Any]
            )
        }
        lastPositionMS = currentMS
        updateSkippable(atMS: currentMS)
        let currentMinute = currentMS / 1000 / 60
        if currentMinute > lastPublishedMinute {
            lastPublishedMinute = currentMinute
            NotificationCenter.default.post(
                name: .playerPlaybackTimeChanged,
                object: nil,
                userInfo: [
                    "total": totalMinutes,
                    "current": currentMinute
                ]
            )
        }
    }
}

/// Serial, so that repeatedly reloading a wedged stream queues the blocking `stop()` calls onto one
/// thread. On the global concurrent queue each hung `stop()` parks a worker for the full socket
/// timeout, and libdispatch responds by spinning up more threads — on top of libVLC's own.
private let vlcTeardownQueue = DispatchQueue(
    label: "com.digitaldementia.VideoPlayerKit.teardown",
    qos: .utility
)

extension VLCMediaPlayer {
    /// Stops playback on a background queue so a stuck network/demux thread can't block the calling
    /// (typically main) thread while libVLC unwinds a slow or hung connection attempt, then releases
    /// the final reference back on the main queue so `dealloc` doesn't run off-main.
    ///
    /// Callers must clear `delegate` and `drawable` first — see `VLCPlaybackCoordinator.retire(_:)`.
    func retireAsync() {
        vlcTeardownQueue.async { [self] in
            self.stop()
            DispatchQueue.main.async {
                withExtendedLifetime(self) {}
            }
        }
    }
}
