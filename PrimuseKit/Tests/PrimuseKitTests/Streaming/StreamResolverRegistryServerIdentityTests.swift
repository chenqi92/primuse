import Foundation
import Testing
@testable import PrimuseKit

@Suite("Stream resolver registry server identity")
struct StreamResolverRegistryServerIdentityTests {
    private func source(type: MusicSourceType, host: String, port: Int?, ssl: Bool, basePath: String? = nil) -> MusicSource {
        var source = MusicSource(name: "Test", type: type)
        source.host = host
        source.port = port
        source.useSsl = ssl
        source.basePath = basePath
        return source
    }

    @Test("Media servers get a target at the resolver's service root")
    func target() throws {
        let jellyfin = source(type: .jellyfin, host: "192.168.1.10", port: 8096, ssl: false, basePath: "/jellyfin")
        let target = try #require(StreamResolverRegistry.serverIdentityTarget(for: jellyfin))
        #expect(target.baseURL.absoluteString.hasPrefix("http://192.168.1.10:8096/jellyfin"))
        #expect(target.scope == .privateNetwork)
        #expect(!target.transportAuthenticatesServer)
        #expect(target.address == "192.168.1.10:8096")
    }

    @Test("Protocols without a pre-auth identity get no target")
    func uncovered() {
        #expect(StreamResolverRegistry.serverIdentityTarget(for: source(type: .navidrome, host: "192.168.1.10", port: 4533, ssl: false)) == nil)
        #expect(StreamResolverRegistry.serverIdentityTarget(for: source(type: .webdav, host: "192.168.1.10", port: 5005, ssl: false)) == nil)
    }

    @Test("Cleartext never authenticates the server; HTTPS does off tvOS and on public hosts")
    func transportAuthentication() throws {
        #expect(!StreamResolverRegistry.resolverTransportAuthenticatesServer(try #require(URL(string: "http://192.168.1.10:8096"))))
        #expect(StreamResolverRegistry.resolverTransportAuthenticatesServer(try #require(URL(string: "https://music.example.com"))))
        let privateTLS = try #require(URL(string: "https://192.168.1.10:8920"))
        #if os(tvOS)
        #expect(!StreamResolverRegistry.resolverTransportAuthenticatesServer(privateTLS))
        #else
        #expect(StreamResolverRegistry.resolverTransportAuthenticatesServer(privateTLS))
        #endif
    }
}
