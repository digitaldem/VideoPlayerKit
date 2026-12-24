//
//  NSViewVLCPlayer.swift
//

#if os(macOS)
import SwiftUI
import AppKit
import VLCKit

struct NSViewVLCPlayer: NSViewRepresentable {
    typealias NSViewType = PlayerContainerView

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

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PlayerContainerView {
        let containerView = PlayerContainerView()
        let player = profile.vlc.createPlayer(url: url, referer: referer, startAt: isLive ? nil : startAt, liveDelay: isLive ? liveDelay : nil, caching: caching)

        player.drawable = containerView
        player.audio?.isMuted = isMuted

        context.coordinator.containerView = containerView
        context.coordinator.player = player
        context.coordinator.profile = profile
        context.coordinator.url = url
        context.coordinator.referer = referer
        context.coordinator.liveDelay = isLive ? liveDelay : nil
        context.coordinator.caching = caching
        context.coordinator.isLive = isLive
        context.coordinator.isMuted = isMuted
        context.coordinator.seekInterval = seekInterval
        context.coordinator.skipRanges = skippable

        if (isLive) {
            context.coordinator.reloadObserver = NotificationCenter.default.addObserver(
                forName: Notification.Name.playerTriggerReload,
                object: nil,
                queue: .main
            ) { [weak coordinator = context.coordinator] _ in
                MainActor.assumeIsolated {
                    coordinator?.performManualReload()
                }
            }

        } else {
            context.coordinator.toggleObserver = NotificationCenter.default.addObserver(
                forName: Notification.Name.playerTogglePlayPause,
                object: nil,
                queue: .main
            ) { [weak coordinator = context.coordinator] _ in
                MainActor.assumeIsolated {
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
                MainActor.assumeIsolated {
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

        context.coordinator.adopt(player)

        return containerView
    }

    func updateNSView(_ nsView: PlayerContainerView, context: Context) {
        // Only on a change; see UIViewVLCPlayer.updateUIViewController.
        if context.coordinator.isMuted != isMuted {
            context.coordinator.isMuted = isMuted
            context.coordinator.player?.audio?.isMuted = isMuted
        }
        // The breaks can arrive after the player is built; the coordinator ignores an unchanged list.
        context.coordinator.skipRanges = skippable
    }

    static func dismantleNSView(_ nsView: PlayerContainerView, coordinator: Coordinator) {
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

        if let player = coordinator.player {
            coordinator.player = nil
            coordinator.retire(player)
        }
    }

    class PlayerContainerView: NSView {
        var onDisappear: (() -> Void)?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                onDisappear?()
            }
        }
    }

    final class Coordinator: VLCPlaybackCoordinator {
        weak var containerView: PlayerContainerView?
        var player: VLCMediaPlayer?

        override var mediaPlayer: VLCMediaPlayer? { player }

        override func clearPlayerReference() {
            player = nil
        }

        override func performReload() {
            guard let containerView, let profile, let url else { return }

            if let old = player {
                player = nil
                retire(old)
            }
            NotificationCenter.default.post(
                name: .playerInitializing,
                object: nil,
                userInfo: ["url": url as Any]
            )

            let newPlayer = profile.vlc.createPlayer(url: url, referer: referer, liveDelay: liveDelay, caching: caching)
            newPlayer.drawable = containerView
            newPlayer.audio?.isMuted = isMuted

            resetPlaybackTracking()
            player = newPlayer

            adopt(newPlayer)
        }
    }
}
#endif
