//
//  UIViewVLCPlayer.swift
//

import SwiftUI
import AVKit
import AVFoundation
#if os(iOS)
import MobileVLCKit
#elseif os(tvOS)
import TVVLCKit
#endif

#if os(iOS) || os(tvOS)
struct UIViewVLCPlayer: UIViewControllerRepresentable {
    let profile: VideoPlayerProfile
    let url: URL
    let referer: URL?
    let isLive: Bool
    let isMuted: Bool
    let seekInterval: Int
    let skippable: [SkipRange]
    /// Seconds from the start to open at -- a resume point. Read once, when the player is built.
    let startAt: Int?
    /// Seconds behind the newest segment a live HLS stream starts at; nil keeps VLC's 15. Read for
    /// live streams only (VLCPlayerProfile.createPlayer says why it exists).
    let liveDelay: Int?
    /// Milliseconds of network and live caching for this stream, replacing the profile's 7000; nil keeps
    /// the profile's. For sources that deliver steadily, where a deep cache only lengthens the start.
    let caching: Int?

    init(profile: VideoPlayerProfile, url: String, referer: String, isLive: Bool, isMuted: Bool, seekInterval: Int, skippable: [SkipRange] = [], startAt: Int? = nil, liveDelay: Int? = nil, caching: Int? = nil) {
        self.profile = profile
        self.url = URL(string: url) ?? URL(string: "https://invalid-url")!
        self.referer = URL(string: referer)
        self.isLive = isLive
        self.isMuted = isMuted
        self.seekInterval = seekInterval
        self.skippable = skippable
        self.startAt = startAt
        self.liveDelay = liveDelay
        self.caching = caching
    }

    func makeUIViewController(context: Context) -> VLCPlayerViewController {
        #if os(iOS)
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.playback, mode: .moviePlayback, options: [])
            try audioSession.setActive(true)
        } catch {
            print("Failed to set audio session category: \(error)")
        }
        #endif

        let controller = VLCPlayerViewController()
        controller.seekInterval = seekInterval
        let player = profile.vlc.createPlayer(url: url, referer: referer, startAt: isLive ? nil : startAt, liveDelay: isLive ? liveDelay : nil, caching: caching)

        let isLiveStream = self.isLive
        controller.onSeek = { [weak coordinator = context.coordinator] interval in
            if !isLiveStream {
                Task { @MainActor in
                    coordinator?.performSeek(interval: interval)
                }
            }
        }

        controller.mediaPlayer = player
        player.drawable = controller.view
        player.audio?.isMuted = isMuted

        context.coordinator.controller = controller
        context.coordinator.profile = profile
        context.coordinator.url = url
        context.coordinator.referer = referer
        context.coordinator.liveDelay = isLive ? liveDelay : nil
        context.coordinator.caching = caching
        context.coordinator.isLive = isLive
        context.coordinator.isMuted = isMuted
        context.coordinator.seekInterval = seekInterval
        context.coordinator.skipRanges = skippable

        controller.onRetire = { [weak coordinator = context.coordinator] player in
            coordinator?.retire(player)
        }

        context.coordinator.adopt(player)

        if isLive {
            context.coordinator.reloadObserver = NotificationCenter.default.addObserver(
                forName: .playerTriggerReload,
                object: nil,
                queue: .main
            ) { [weak coordinator = context.coordinator] _ in
                Task { @MainActor in
                    coordinator?.performManualReload()
                }
            }
        } else {
            context.coordinator.toggleObserver = NotificationCenter.default.addObserver(
                forName: .playerTogglePlayPause,
                object: nil,
                queue: .main
            ) { [weak coordinator = context.coordinator] _ in
                Task { @MainActor in
                    coordinator?.togglePlayPause()
                }
            }
            context.coordinator.seekObserver = NotificationCenter.default.addObserver(
                forName: .playerSeek,
                object: nil,
                queue: .main
            ) { [weak coordinator = context.coordinator] notification in
                // "position" is an absolute number of seconds from the start; "interval" is a
                // relative jump. Position wins when both are given.
                // "skip" asks for the end of the break playback is in, when it is in one.
                let absolutePosition = notification.userInfo?["position"] as? Int
                let explicitInterval = notification.userInfo?["interval"] as? Int
                let skip = notification.userInfo?["skip"] as? Bool ?? false
                Task { @MainActor in
                    if let absolutePosition {
                        coordinator?.performSeek(toSeconds: absolutePosition)
                    } else if skip, coordinator?.skipCurrentRange() == true {
                        return
                    } else {
                        coordinator?.performSeek(interval: explicitInterval ?? coordinator?.seekInterval ?? 30)
                    }
                }
            }
        }

        return controller
    }

    func updateUIViewController(_ vc: VLCPlayerViewController, context: Context) {
        context.coordinator.controller = vc
        // Only on a change. This runs on every SwiftUI update -- progress ticks, the banner -- and
        // each set is a call into libVLC's audio output on the main thread, which blocks while that
        // output is wedged. Kept on the coordinator too, which a reload builds the new player from.
        if context.coordinator.isMuted != isMuted {
            context.coordinator.isMuted = isMuted
            vc.mediaPlayer?.audio?.isMuted = isMuted
        }
        // The breaks can arrive after the player is built; the coordinator ignores an unchanged list.
        context.coordinator.skipRanges = skippable
    }

    static func dismantleUIViewController(_ uiViewController: VLCPlayerViewController, coordinator: Coordinator) {
        if let toggle = coordinator.toggleObserver {
            NotificationCenter.default.removeObserver(toggle)
            coordinator.toggleObserver = nil
        }
        if let reload = coordinator.reloadObserver {
            NotificationCenter.default.removeObserver(reload)
            coordinator.reloadObserver = nil
        }
        if let seek = coordinator.seekObserver {
            NotificationCenter.default.removeObserver(seek)
            coordinator.seekObserver = nil
        }

        uiViewController.retireCurrentPlayer()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    class VLCPlayerViewController: UIViewController {
        var onPlayPause: (() -> Void)?
        var onSeek: ((Int) -> Void)?
        var onRetire: (@MainActor (VLCMediaPlayer) -> Void)?
        var mediaPlayer: VLCMediaPlayer?
        var seekInterval = 30

        #if os(tvOS)
        private var pausedForBackground = false
        #endif

        override func viewDidLoad() {
            super.viewDidLoad()

            NotificationCenter.default.addObserver(
                self,
                selector: #selector(applicationDidEnterBackground),
                name: UIApplication.didEnterBackgroundNotification,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(applicationWillEnterForeground),
                name: UIApplication.willEnterForegroundNotification,
                object: nil
            )
        }

        @objc private func applicationDidEnterBackground() {
            #if os(iOS)
            // Detach the drawable but keep the player running so audio continues in the background.
            mediaPlayer?.drawable = nil
            #elseif os(tvOS)
            // tvOS apps are expected to stop playback when backgrounded, unlike iOS.
            if mediaPlayer?.isPlaying == true {
                pausedForBackground = true
                mediaPlayer?.pause()
            }
            #endif
        }

        @objc private func applicationWillEnterForeground() {
            #if os(iOS)
            mediaPlayer?.drawable = self.view
            #elseif os(tvOS)
            if pausedForBackground {
                pausedForBackground = false
                mediaPlayer?.play()
            }
            #endif
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            retireCurrentPlayer()
        }

        /// Hands the player to the coordinator for teardown so `delegate`/`drawable` are cleared on
        /// the main thread before the blocking `stop()`. The fallback keeps the same ordering for the
        /// case where the coordinator has already gone away.
        func retireCurrentPlayer() {
            guard let player = mediaPlayer else { return }
            mediaPlayer = nil
            if let onRetire {
                onRetire(player)
            } else {
                player.delegate = nil
                player.drawable = nil
                player.retireAsync()
            }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            var handled = false
            for press in presses {
                #if os(tvOS)
                if press.type == .leftArrow {
                    onSeek?(-seekInterval)
                    handled = true
                } else if press.type == .rightArrow {
                    onSeek?(seekInterval)
                    handled = true
                }
                #endif
            }
            if !handled {
                super.pressesBegan(presses, with: event)
            }
        }
    }

    final class Coordinator: VLCPlaybackCoordinator {
        weak var controller: VLCPlayerViewController?

        override var mediaPlayer: VLCMediaPlayer? { controller?.mediaPlayer }

        override func clearPlayerReference() {
            controller?.mediaPlayer = nil
        }

        override func performReload() {
            guard let controller, let profile, let url else { return }

            controller.retireCurrentPlayer()
            NotificationCenter.default.post(
                name: .playerInitializing,
                object: nil,
                userInfo: ["url": url as Any]
            )

            let newPlayer = profile.vlc.createPlayer(url: url, referer: referer, liveDelay: liveDelay, caching: caching)
            controller.mediaPlayer = newPlayer

            newPlayer.drawable = controller.view
            newPlayer.audio?.isMuted = isMuted

            resetPlaybackTracking()

            adopt(newPlayer)
        }
    }
}
#endif
