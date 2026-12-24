//
//  VideoPlayerProfile.swift
//

#if os(macOS)
import VLCKit
#elseif os(iOS)
import MobileVLCKit
#elseif os(tvOS)
import TVVLCKit
#endif

/// Caching trades buffer depth against how long the picture takes to appear, but on these providers
/// the trade is hard to measure: repeat runs against one 1080p59 HLS channel put time to first
/// video output anywhere between 4 and 10 seconds at a fixed setting, so server response dominates
/// whatever this is set to. 7000 is a judgement call — deeper than the old 1500/3000, and short
/// enough that it is not the thing making startup slow.
public enum VideoPlayerProfile {
    case precise
    case adaptive

    internal var vlc: VLCPlayerProfile {
        switch self {
        case .precise:
            return VLCPlayerProfile(networkCaching: 7000, liveCaching: 7000,
                                    clockJitter: 5000, clockSynchro: 0,
                                    skipFrames: false, dropLateFrames: false, hurryUp: false)
        case .adaptive:
            return VLCPlayerProfile(networkCaching: 7000, liveCaching: 7000,
                                    clockJitter: 500, clockSynchro: 0,
                                    skipFrames: true, dropLateFrames: true, hurryUp: true)
        }
    }
}

internal struct VLCPlayerProfile {
    // Matches the user agent the HockeyStreams scraper validates streams with
    static let browserUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    let networkCaching: Int
    let liveCaching: Int
    let clockJitter: Int
    let clockSynchro: Int
    let skipFrames: Bool
    let dropLateFrames: Bool
    let hurryUp: Bool

    var options: [String: Any] {
        [
            "network-caching": networkCaching,
            "live-caching": liveCaching,
            "clock-jitter": clockJitter,
            "clock-synchro": clockSynchro,
            "skip-frames": skipFrames,
            "drop-late-frames": dropLateFrames,
            "avcodec-hurry-up": hurryUp,
            "avcodec-skip-frame": 0,
            "avcodec-skip-idct": 0,
            "avcodec-hw": "any",
            "http-reconnect": true,
            // NOT http-continuous: with it enabled VLC re-requests the HLS playlist in a loop and
            // never fetches a segment at all. Measured against this provider — 0 segments in 25s
            // with it on, 13-14 with it off, at any caching value.
        ]
    }

    /// `startAt` opens the media that many seconds in. Resuming by seeking once playback has begun
    /// costs a second buffer fill (1.5 s measured over the LAN with VLC 3.0.24, on top of 2.4 s to
    /// start) and shows the first frames of the start on the way.
    ///
    /// `liveDelay` starts a live HLS stream that many seconds behind its newest segment. VLC's own
    /// is 15. A server that transcodes as it goes runs barely ahead of real time once it has caught
    /// up: ErsatzTV (HLS Segmenter, initial segment count 6), measured on 20 Dec 2026, bursts about
    /// 40 s of 4 s segments at the start and then makes one every 4 s, which leaves a player that
    /// joins near the live edge 1.9 s ahead of the transcoder for good -- less than the 7 s
    /// live-caching wants, so it stalls briefly over and over. Started at the front of what the
    /// burst made instead, it keeps that lead for the whole session.
    func createPlayer(url: URL, referer: URL?, startAt: Int? = nil, liveDelay: Int? = nil, caching: Int? = nil) -> VLCMediaPlayer {
        let player = VLCMediaPlayer()
        let media = VLCMedia(url: LocalHostResolver.resolving(url))

        if let referer, !referer.absoluteString.isEmpty {
            media.addOption(":http-referrer=\(referer.absoluteString)")
            // VLC's HLS demuxer fetches segments with its own HTTP code, which drops the referer (and user
            // agent), so hosts that check them on segments answer 403. Routing segments through the regular
            // HTTP access module sends both on every request.
            media.addOption(":adaptive-use-access")
            // Several of these CDNs refuse VLC's own user agent outright
            media.addOption(":http-user-agent=\(Self.browserUserAgent)")
        }

        // `caching` replaces the profile's network and live caching for one stream. The 7000 above is
        // set for internet sources; a LAN source that delivers at real time does not need it, and every
        // second of it is a second of spinner at the start. Measured 24 Dec 2026 on ErsatzTV's MPEG-TS
        // with VLC 3.0.24: at 7000 the fill took 6.5 s after the first byte, at 2000 it took 1.6 s, with
        // no rebuffers over 2.5 minutes on an HD channel or an SD one.
        var opts = options
        if let caching, caching > 0 {
            opts["network-caching"] = caching
            opts["live-caching"] = caching
        }
        media.addOptions(opts)
        if let liveDelay, liveDelay > 0 {
            media.addOption(":adaptive-livedelay=\(liveDelay * 1000)")
            // VLC buffers no more than adaptive-maxbuffer (30 s by default) ahead, so a longer delay
            // raises it to match rather than being cut short by it.
            if liveDelay > 30 { media.addOption(":adaptive-maxbuffer=\((liveDelay + 10) * 1000)") }
        }
        if let startAt, startAt > 0 { media.addOption(":start-time=\(startAt)") }
        player.media = media
        return player
    }
}
