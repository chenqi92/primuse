import Foundation
import Testing
@testable import PrimuseKit

@Suite("DLNA media cleartext & HTTP prompt grace policy")
struct DLNAMediaCleartextPolicyTests {
    @Test("Credential-free public HTTP DLNA streams are allowed without interactive prompt")
    func allowsCredentialFreePublicStream() throws {
        let url = try #require(URL(string: "http://ws.stream.qqmusic.qq.com:80/C400001.m4a?vkey=abc"))
        #expect(DLNAMediaCleartextPolicy.allowsUnpromptedCleartextMediaRequest(
            url: url,
            headerNames: ["Range", "User-Agent", "Accept-Encoding"],
            initialWasPublicHost: true
        ))
    }

    @Test("Embedded URL credentials or auth/cookie headers are rejected")
    func rejectsCredentials() throws {
        let embedded = try #require(URL(string: "http://user:secret@ws.stream.qqmusic.qq.com:80/stream.flac"))
        #expect(!DLNAMediaCleartextPolicy.allowsUnpromptedCleartextMediaRequest(
            url: embedded,
            headerNames: [],
            initialWasPublicHost: true
        ))

        let clean = try #require(URL(string: "http://ws.stream.qqmusic.qq.com:80/stream.flac"))
        for forbidden in ["Authorization", "cookie", "Proxy-Authorization", "Cookie2"] {
            #expect(!DLNAMediaCleartextPolicy.allowsUnpromptedCleartextMediaRequest(
                url: clean,
                headerNames: ["Range", forbidden],
                initialWasPublicHost: true
            ))
        }
    }

    @Test("Public DLNA stream cannot redirect into loopback or private LAN addresses")
    func blocksPublicToPrivateRedirects() throws {
        for target in [
            "http://127.0.0.1:8080/admin",
            "http://192.168.0.1/router",
            "http://10.0.0.5:5000/api",
            "http://nas.local/music.flac",
            "http://100.88.1.2:8096/stream",
        ] {
            let redirected = try #require(URL(string: target))
            #expect(!DLNAMediaCleartextPolicy.allowsUnpromptedCleartextMediaRequest(
                url: redirected,
                headerNames: [],
                initialWasPublicHost: true
            ), "Expected \(target) to be blocked")
        }

        // Direct LAN controller local file URL (initial host is already LAN) remains allowed.
        let lanDirect = try #require(URL(string: "http://192.168.0.132:57645/local-song.flac"))
        #expect(DLNAMediaCleartextPolicy.allowsUnpromptedCleartextMediaRequest(
            url: lanDirect,
            headerNames: ["Range"],
            initialWasPublicHost: false
        ))
    }

    @Test("Presented HTTP trust prompt holds across transient waiter cancellation")
    func promptGraceDisposition() {
        #expect(InsecureHTTPPromptGracePolicy.dispositionOnWaiterCancelled(
            remainingWaiterCount: 1,
            isCurrentlyPresented: true,
            graceDuration: 15
        ) == .keepActiveWithRemainingWaiters)

        #expect(InsecureHTTPPromptGracePolicy.dispositionOnWaiterCancelled(
            remainingWaiterCount: 0,
            isCurrentlyPresented: true,
            graceDuration: 15
        ) == .holdPresentedForGracePeriod(15))

        #expect(InsecureHTTPPromptGracePolicy.dispositionOnWaiterCancelled(
            remainingWaiterCount: 0,
            isCurrentlyPresented: false,
            graceDuration: 15
        ) == .dismissImmediately)
    }
}
