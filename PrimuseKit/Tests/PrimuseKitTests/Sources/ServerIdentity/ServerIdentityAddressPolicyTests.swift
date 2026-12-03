import Foundation
import Testing
@testable import PrimuseKit

@Suite("Server identity address policy")
struct ServerIdentityAddressPolicyTests {
    @Test("RFC 1918, link-local, IPv6 ULA and link-local, and .local names are private", arguments: [
        "10.0.0.5", "10.255.255.255", "172.16.0.1", "172.31.255.254", "192.168.1.10",
        "169.254.10.20", "fd00::5", "fc12:3456::1", "fe80::1", "[fe80::1]", "fe80::1%en0",
        "nas.local", "NAS.Local.", "::ffff:192.168.1.10", "http://192.168.1.10:8096"
    ])
    func privateAddresses(host: String) {
        #expect(ServerIdentityAddressPolicy.scope(ofHost: host) == .privateNetwork)
    }

    @Test("Loopback addresses are exempt", arguments: ["127.0.0.1", "127.8.9.10", "::1", "localhost", "app.localhost"])
    func loopback(host: String) {
        #expect(ServerIdentityAddressPolicy.scope(ofHost: host) == .loopback)
    }

    @Test("Overlay networks authenticate peers themselves", arguments: [
        "100.64.0.1", "100.101.102.103", "100.127.255.254", "fd7a:115c:a1e0::1", "nas.tail1234.ts.net"
    ])
    func overlay(host: String) {
        #expect(ServerIdentityAddressPolicy.scope(ofHost: host) == .overlay)
    }

    @Test("Everything else is public", arguments: [
        "8.8.8.8", "172.15.0.1", "172.32.0.1", "192.169.1.1", "100.63.0.1", "100.128.0.1",
        "2001:db8::1", "nas.example.com", "nas.lan", "mynas", ""
    ])
    func publicAddresses(host: String) {
        #expect(ServerIdentityAddressPolicy.scope(ofHost: host) == .publicNetwork)
    }

    @Test("A URL is classified by the host the connection goes to")
    func urlScope() throws {
        let lan = try #require(URL(string: "http://[fd00::5]:8096/jellyfin"))
        #expect(ServerIdentityAddressPolicy.scope(of: lan) == .privateNetwork)
        // 反代前缀里嵌着的私网地址不算:连接打到外层的公网代理上。
        let proxied = try #require(URL(string: "https://proxy.example.com/http://192.168.1.10:8096"))
        #expect(ServerIdentityAddressPolicy.scope(of: proxied) == .publicNetwork)
    }
}
