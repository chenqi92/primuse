import Foundation
import PrimuseKit

extension SMBSource {
    nonisolated static func buildSMBUrl(host: String, port: Int) throws -> URL {
        var connectHost = host
        if SMBURLPolicy.isIPv6Literal(host) {
            if let hostname = reverseResolve(ipv6: host) {
                plog("ℹ️ SMB: Reverse DNS '\(host)' → '\(hostname)'")
                if let ipv4 = forwardResolveIPv4(hostname) {
                    plog("ℹ️ SMB: Resolved '\(hostname)' → '\(ipv4)'")
                    connectHost = ipv4
                } else {
                    plog("ℹ️ SMB: No IPv4 for '\(hostname)', using hostname directly")
                    connectHost = hostname
                }
            } else {
                plog("⚠️ SMB: Reverse DNS failed for '\(host)', using bracketed IPv6")
            }
        }
        guard let url = SMBURLPolicy.serverURL(connectHost: connectHost, port: port) else {
            throw SourceError.connectionFailed("Invalid SMB server configuration")
        }
        return url
    }

    private nonisolated static func forwardResolveIPv4(_ hostname: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM

        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(hostname, nil, &hints, &result)
        defer { if result != nil { freeaddrinfo(result) } }
        guard status == 0, let addrInfo = result else { return nil }

        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(
            addrInfo.pointee.ai_addr,
            socklen_t(addrInfo.pointee.ai_addrlen),
            &buf,
            socklen_t(buf.count),
            nil,
            0,
            NI_NUMERICHOST
        ) == 0 else {
            return nil
        }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private nonisolated static func reverseResolve(ipv6 address: String) -> String? {
        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        guard inet_pton(AF_INET6, address, &addr.sin6_addr) == 1 else { return nil }

        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getnameinfo(
                    sockPtr,
                    socklen_t(MemoryLayout<sockaddr_in6>.size),
                    &buf,
                    socklen_t(buf.count),
                    nil,
                    0,
                    0
                )
            }
        }
        guard rc == 0 else { return nil }
        let name = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return name.contains(":") ? nil : name
    }
}
