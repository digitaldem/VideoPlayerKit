//
//  LocalHostResolver.swift
//  VideoPlayerKit
//

import Foundation

/// Swaps a `.local` host for its IPv4 address before VLC sees the URL.
///
/// VLC looks the host up itself, for both address families, on every connection it makes -- opening
/// the file and again for each seek. An mDNS host that publishes no IPv6 address never answers the
/// IPv6 half, and Apple's resolver waits five seconds for it before using the IPv4 answer it already
/// has. corsair's library server is such a host, on purpose: IPv6 there breaks the iPhone's
/// connectivity. Measured on 1 Dec 2026: 5.0 s per request by name, 0.005 s asking for IPv4 alone,
/// and a resume from Up Next makes at least two requests.
enum LocalHostResolver {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: (address: String, at: Date)] = [:]
    /// Long enough that seeks and reloads in one viewing reuse the answer, short enough that a
    /// server given a new DHCP lease is found again on the next thing played.
    private static let ttl: TimeInterval = 300
    /// The lookup takes 5 ms warm and about 100 ms cold. It runs while the player is being built on
    /// the main thread, so a host that is down must not hold that up: past this the URL goes to VLC
    /// unchanged and VLC looks it up as it always did.
    private static let maxWait: TimeInterval = 0.3
    /// After a miss, how long to go straight to VLC rather than wait again -- a stream that keeps
    /// failing reloads several times, and each reload would otherwise freeze the screen once more.
    private static let missTTL: TimeInterval = 30
    nonisolated(unsafe) private static var misses: [String: Date] = [:]

    /// `url` with a `.local` host replaced by its IPv4 address; any other URL, or one whose host
    /// cannot be found in time, unchanged.
    static func resolving(_ url: URL) -> URL {
        guard let host = url.host?.lowercased(), host.hasSuffix(".local"),
              let address = address(for: host) else { return url }
        return replacingHost(of: url, with: address)
    }

    static func replacingHost(of url: URL, with address: String) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.host = address
        return parts.url ?? url
    }

    private static func address(for host: String) -> String? {
        lock.lock()
        let hit = cache[host]
        let missed = misses[host]
        lock.unlock()
        if let hit, Date().timeIntervalSince(hit.at) < ttl { return hit.address }
        if let missed, Date().timeIntervalSince(missed) < missTTL { return hit?.address }

        let done = DispatchSemaphore(value: 0)
        let found = Found()
        DispatchQueue.global(qos: .userInitiated).async {
            found.address = lookupIPv4(host)
            done.signal()
        }
        // On a timeout a stale answer is still better than the five-second wait.
        guard done.wait(timeout: .now() + maxWait) == .success, let address = found.address else {
            lock.lock()
            misses[host] = Date()
            lock.unlock()
            return hit?.address
        }
        lock.lock()
        cache[host] = (address, Date())
        lock.unlock()
        return address
    }

    private static func lookupIPv4(_ host: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(result) }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(first.pointee.ai_addr, first.pointee.ai_addrlen, &buffer, socklen_t(buffer.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(cString: buffer)
    }
}

/// Written by the lookup, read after the semaphore; the semaphore orders the two.
private final class Found: @unchecked Sendable {
    var address: String?
}
