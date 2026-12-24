//
//  VideoPlayer.swift
//

import SwiftUI


@MainActor
@ViewBuilder
public func VideoPlayer(profile: VideoPlayerProfile = .precise, url: String, referer: String, isLive: Bool, isMuted: Bool, seekInterval: Int = 30, skippable: [SkipRange] = [], startAt: Int? = nil, liveDelay: Int? = nil, caching: Int? = nil) -> some View {
    #if canImport(UIKit)
    UIViewVLCPlayer(profile: profile, url: url, referer: referer, isLive: isLive, isMuted: isMuted, seekInterval: seekInterval, skippable: skippable, startAt: startAt, liveDelay: liveDelay, caching: caching)
    #elseif canImport(AppKit)
    NSViewVLCPlayer(profile: profile, url: url, referer: referer, isLive: isLive, isMuted: isMuted, seekInterval: seekInterval, skippable: skippable, startAt: startAt, liveDelay: liveDelay, caching: caching)
    #endif
}
