//
//  AudioSessionHoldTests.swift
//

#if os(iOS) || os(tvOS)
import AVFoundation
import XCTest
@testable import VideoPlayerKit

/// The hold renders silence from Core Audio's real-time thread. Its render block must not belong
/// to the main actor: under Swift 6 the runtime checks that on every call, and the first one --
/// the moment a pause started the hold -- stopped the app (corsair on Apple TV, 28 Nov 2026).
@MainActor
final class AudioSessionHoldTests: XCTestCase {
    func testHoldingRendersOffTheMainActorWithoutCrashing() async throws {
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try AVAudioSession.sharedInstance().setActive(true)
        AudioSessionHold.shared.hold()
        // Long enough for the render thread to call the block many times.
        try await Task.sleep(nanoseconds: 1_000_000_000)
        AudioSessionHold.shared.release()
        AudioSessionHold.shared.hold()
        try await Task.sleep(nanoseconds: 300_000_000)
        AudioSessionHold.shared.release()
    }
}
#endif
