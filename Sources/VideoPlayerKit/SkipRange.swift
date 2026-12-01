//
//  SkipRange.swift
//  VideoPlayerKit
//

import Foundation

/// A stretch of a recording the viewer may jump over -- an ad break -- in seconds from the start.
///
/// Handed to `VideoPlayer(skippable:)`. While playback is inside one, the player posts
/// `playerSkippableChanged` so the app can say so, and a `playerSeek` carrying `"skip": true` jumps
/// to its end instead of moving by the interval. Outside every range that same seek is an ordinary
/// interval jump, so the app can send it for every forward press without knowing where playback is.
public struct SkipRange: Equatable, Sendable, Codable {
    public let start: Double
    public let end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }
}

extension Array where Element == SkipRange {
    /// The range playback at `seconds` is inside, if any. The last second does not count: a skip
    /// lands on the end, and a keyframe or two short of it must not leave playback "inside" the
    /// break it just left, offering the same skip again.
    func containing(_ seconds: Double) -> SkipRange? {
        first { $0.start.isFinite && $0.end.isFinite && seconds >= $0.start && seconds < $0.end - 1 }
    }
}
