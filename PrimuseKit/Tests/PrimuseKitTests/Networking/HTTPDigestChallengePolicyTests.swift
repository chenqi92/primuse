import CryptoKit
import Foundation
import Testing
@testable import PrimuseKit

@Suite("HTTP Digest challenge policy")
struct HTTPDigestChallengePolicyTests {
    @Test("Parses multiple challenges and prefers SHA-256 over MD5")
    func prefersStrongestAlgorithm() throws {
        let header = """
        Basic realm="Legacy", Digest realm="NAS, Audio", nonce="md5-nonce", qop="auth", algorithm=MD5, Digest realm="NAS, Audio", nonce="sha256-nonce", opaque="op-1", qop="auth, auth-int", algorithm=SHA-256, stale=true
        """
        let challenges = HTTPDigestChallengePolicy.parseChallenges(from: header)
        #expect(challenges.count == 2)
        #expect(challenges[0].algorithm == .md5)
        #expect(challenges[0].realm == "NAS, Audio")
        #expect(challenges[1].algorithm == .sha256)
        #expect(challenges[1].opaque == "op-1")
        #expect(challenges[1].qopOptions == ["auth", "auth-int"])
        #expect(challenges[1].isStale)

        let url = try #require(URL(string: "https://nas.example.com/dav/"))
        let response = try #require(HTTPURLResponse(
            url: url,
            statusCode: 401,
            httpVersion: "HTTP/1.1",
            headerFields: ["WWW-Authenticate": header]
        ))
        let preferred = try #require(HTTPDigestChallengePolicy.preferredChallenge(from: response))
        #expect(preferred.algorithm == .sha256)
        #expect(preferred.nonce == "sha256-nonce")
    }

    @Test("Builds RFC 7616 SHA-256 qop=auth digest response matching independent calculation")
    func buildsExpectedSHA256AuthHeader() throws {
        let challenge = HTTPDigestChallengePolicy.Challenge(
            realm: "NAS",
            nonce: "dcd98b7102dd2f0e8b11d0f600bfb0c093",
            opaque: "5ccc069c403ebaf9f0171e9517f40e41",
            algorithm: .sha256,
            qopOptions: ["auth"]
        )
        let url = try #require(URL(string: "https://nas.example.com/dav/Track%201.flac?v=2"))
        let cnonce = "0a4f113b"
        let header = try #require(HTTPDigestChallengePolicy.authorizationHeader(
            for: challenge,
            username: "alice",
            password: "secret",
            method: "GET",
            url: url,
            nonceCount: 3,
            cnonce: cnonce
        ))

        func sha256Hex(_ text: String) -> String {
            SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let ha1 = sha256Hex("alice:NAS:secret")
        let ha2 = sha256Hex("GET:/dav/Track%201.flac?v=2")
        let expectedResponse = sha256Hex("\(ha1):\(challenge.nonce):00000003:\(cnonce):auth:\(ha2)")

        #expect(header.hasPrefix("Digest "))
        #expect(header.contains("username=\"alice\""))
        #expect(header.contains("uri=\"/dav/Track%201.flac?v=2\""))
        #expect(header.contains("nc=00000003"))
        #expect(header.contains("cnonce=\"\(cnonce)\""))
        #expect(header.contains("opaque=\"5ccc069c403ebaf9f0171e9517f40e41\""))
        #expect(header.contains("qop=auth"))
        #expect(header.contains("algorithm=SHA-256"))
        #expect(header.contains("response=\"\(expectedResponse)\""))
        #expect(HTTPDigestChallengePolicy.extractDigestNonce(fromAuthorizationHeader: header) == challenge.nonce)
    }

    @Test("Supports MD5-sess, auth-int, and legacy challenge without qop")
    func supportsSessionAuthIntAndNoQop() throws {
        let url = try #require(URL(string: "https://nas.example.com/dav/"))
        let body = Data("<propfind/>".utf8)
        let sessionChallenge = HTTPDigestChallengePolicy.Challenge(
            realm: "Realm",
            nonce: "n1",
            algorithm: .md5Sess,
            qopOptions: ["auth-int"]
        )
        let authIntHeader = try #require(HTTPDigestChallengePolicy.authorizationHeader(
            for: sessionChallenge,
            username: "bob",
            password: "pw",
            method: "PROPFIND",
            url: url,
            body: body,
            cnonce: "c1"
        ))
        #expect(authIntHeader.contains("algorithm=MD5-sess"))
        #expect(authIntHeader.contains("qop=auth-int"))

        let legacyChallenge = HTTPDigestChallengePolicy.Challenge(
            realm: "Legacy",
            nonce: "n2",
            algorithm: .md5,
            qopOptions: []
        )
        let legacyHeader = try #require(HTTPDigestChallengePolicy.authorizationHeader(
            for: legacyChallenge,
            username: "bob",
            password: "pw",
            method: "GET",
            url: url,
            cnonce: "c2"
        ))
        #expect(!legacyHeader.contains("qop="))
        #expect(!legacyHeader.contains("nc="))

        let unsupportedQop = HTTPDigestChallengePolicy.Challenge(
            realm: "Unsupported",
            nonce: "n3",
            algorithm: .sha256,
            qopOptions: ["custom-qop"]
        )
        #expect(HTTPDigestChallengePolicy.authorizationHeader(
            for: unsupportedQop,
            username: "bob",
            password: "pw",
            method: "GET",
            url: url
        ) == nil)
    }

    @Test("Decodes Basic authorization credentials including colons in passwords")
    func decodesBasicCredentials() {
        let encoded = Data("user:p:a:s:s".utf8).base64EncodedString()
        let parsed = HTTPDigestChallengePolicy.basicCredentials(fromAuthorizationHeader: "Basic \(encoded)")
        #expect(parsed?.username == "user")
        #expect(parsed?.password == "p:a:s:s")
        #expect(HTTPDigestChallengePolicy.basicCredentials(fromAuthorizationHeader: "Digest nonce=\"abc\"") == nil)
        #expect(HTTPDigestChallengePolicy.basicCredentials(fromAuthorizationHeader: nil) == nil)
    }
}
