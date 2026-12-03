import Foundation
import Network

/// 一个地址换了网络之后，会不会落到别人的设备上。
///
/// 家里的 `192.168.1.10:8096` 到了朋友家、酒店的 Wi-Fi 上，很可能是另一台机器；
/// 这种地址在发凭据之前要先核对对面是不是之前那台服务器（见 `ServerIdentityGate`）。
///
/// 只算这几类：RFC 1918（10/8、172.16/12、192.168/16）、链路本地（169.254/16、
/// fe80::/10）、IPv6 唯一本地（fc00::/7）和 `.local` 名字。回环地址只到本机；
/// 覆盖网（Tailscale 的 100.64.0.0/10 与 fd7a:115c:a1e0::/48、`.ts.net`）由覆盖网
/// 自己认证对端，这两类都不核对。公网地址靠 TLS，不在这里管。
public enum ServerIdentityAddressPolicy {
    public enum Scope: String, Sendable, Equatable {
        /// 私网地址：凭据发出去之前要核对身份。
        case privateNetwork
        /// 回环地址：只到本机（本机代理、VPN 客户端），不核对。
        case loopback
        /// 覆盖网：对端由覆盖网按密钥认证，不核对。
        case overlay
        /// 公网地址：服务器由 TLS 认证，不核对。
        case publicNetwork
    }

    public static func scope(ofHost rawValue: String) -> Scope {
        guard let host = InsecureHTTPHostPolicy.normalizedHost(rawValue) else { return .publicNetwork }
        if host == "localhost" || host.hasSuffix(".localhost") { return .loopback }
        if PrivateOverlayHostPolicy.isOverlayHost(host) { return .overlay }
        if let ipv6 = IPv6Address(host) {
            return scope(ofIPv6: Array(ipv6.rawValue))
        }
        if let ipv4 = IPv4Address(host) {
            return scope(ofIPv4: Array(ipv4.rawValue))
        }
        if host.hasSuffix(".local") { return .privateNetwork }
        return .publicNetwork
    }

    /// 一个 URL 的主机属于哪一类。反代前缀里嵌着的地址不算：连接打到的是外层主机。
    public static func scope(of url: URL) -> Scope {
        guard let host = url.host(percentEncoded: false), host.isEmpty == false else { return .publicNetwork }
        return scope(ofHost: host)
    }

    private static func scope(ofIPv4 bytes: [UInt8]) -> Scope {
        guard bytes.count == 4 else { return .publicNetwork }
        let first = bytes[0]
        let second = bytes[1]
        if first == 127 { return .loopback }
        if first == 10 { return .privateNetwork }
        if first == 172, (16...31).contains(second) { return .privateNetwork }
        if first == 192, second == 168 { return .privateNetwork }
        if first == 169, second == 254 { return .privateNetwork }
        if first == 100, (64...127).contains(second) { return .overlay }
        return .publicNetwork
    }

    private static func scope(ofIPv6 bytes: [UInt8]) -> Scope {
        guard bytes.count == 16 else { return .publicNetwork }
        if bytes.dropLast().allSatisfy({ $0 == 0 }), bytes[15] == 1 { return .loopback }
        // IPv4 映射地址（::ffff:a.b.c.d）按里面那个 IPv4 算。
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
            return scope(ofIPv4: Array(bytes[12..<16]))
        }
        if (bytes[0] & 0xfe) == 0xfc { return .privateNetwork }
        if bytes[0] == 0xfe, (bytes[1] & 0xc0) == 0x80 { return .privateNetwork }
        return .publicNetwork
    }
}
