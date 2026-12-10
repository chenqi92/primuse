import Foundation
import Testing
@testable import PrimuseKit

@Suite("CommentAPIServer via Palveni Connect")
struct CommentAPIServerPalveniConnectTests {
    private func binding(scheme: String = "http", originalHost: String? = nil) -> PalveniConnectBinding {
        PalveniConnectBinding(
            controlURL: "https://connect.example",
            nodeID: "node-1",
            nodeName: "NAS",
            serviceID: "comments",
            serviceName: "Comments",
            scheme: scheme,
            originalHost: originalHost
        )
    }

    @Test("tunneled URL keeps path and query and swaps scheme, host and port")
    func tunneledURL() throws {
        let original = try #require(CommentAPIServerPolicy.requestURL(
            address: "http://user:pw@192.168.1.5:3000/api/comments?token=abc",
            title: "A+B",
            artist: "Singer",
            album: nil,
            duration: nil
        ))
        let tunneled = try #require(CommentAPIServerPolicy.tunneledRequestURL(original, binding: binding(), port: 50123))
        let components = try #require(URLComponents(url: tunneled, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "http")
        #expect(components.host == "127.0.0.1")
        #expect(components.port == 50123)
        #expect(components.user == nil)
        #expect(components.password == nil)
        #expect(components.path == "/api/comments")
        #expect(components.percentEncodedQuery == URLComponents(url: original, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
    }

    @Test("tunneled URL follows the binding's scheme and refuses a zero port")
    func tunneledURLSchemeAndPort() throws {
        let original = try #require(URL(string: "http://comments.home.example/api?title=x"))
        let https = try #require(CommentAPIServerPolicy.tunneledRequestURL(original, binding: binding(scheme: "HTTPS"), port: 443))
        #expect(https.scheme == "https")
        #expect(CommentAPIServerPolicy.tunneledRequestURL(original, binding: binding(), port: 0) == nil)
        #expect(CommentAPIServerPolicy.tunneledRequestURL(original, binding: binding(scheme: "ftp"), port: 80) == nil)
    }

    @Test("TLS hostname comes from the binding, then the comment address, and only for HTTPS")
    func tlsHostname() throws {
        let original = try #require(URL(string: "https://Comments.Home.Example:8443/api"))
        #expect(CommentAPIServerPolicy.tunnelTLSValidationHostname(originalURL: original, binding: binding()) == nil)
        #expect(CommentAPIServerPolicy.tunnelTLSValidationHostname(originalURL: original, binding: binding(scheme: "https")) == "comments.home.example")
        #expect(
            CommentAPIServerPolicy.tunnelTLSValidationHostname(
                originalURL: original,
                binding: binding(scheme: "https", originalHost: "nas.example.org")
            ) == "nas.example.org"
        )
    }

    @Test("binding survives encoding, and an unreadable binding leaves the server usable")
    func codable() throws {
        let server = CommentAPIServer(id: "s1", name: "Home", address: "http://192.168.1.5:3000/c", palveniConnect: binding())
        let decoded = try JSONDecoder().decode(CommentAPIServer.self, from: JSONEncoder().encode(server))
        #expect(decoded.palveniConnect == binding())
        #expect(decoded.usablePalveniConnectBinding == binding())

        let legacy = #"{"id":"s2","address":"http://192.168.1.5:3000/c","palveniConnect":{"nodeID":"n"}}"#
        let tolerant = try JSONDecoder().decode(CommentAPIServer.self, from: Data(legacy.utf8))
        #expect(tolerant.palveniConnect == nil)
        #expect(tolerant.address == "http://192.168.1.5:3000/c")

        var unusable = server
        unusable.palveniConnect?.serviceID = " "
        #expect(unusable.usablePalveniConnectBinding == nil)
    }
}
