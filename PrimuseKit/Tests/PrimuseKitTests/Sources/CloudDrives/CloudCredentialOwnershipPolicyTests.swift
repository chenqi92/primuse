import Foundation
import Testing
@testable import PrimuseKit

@Suite("Apple TV device-owned cloud credential chain")
struct CloudCredentialOwnershipPolicyTests {
    private let bundle = SourceCredential(
        token: "bundle-access", refreshToken: "bundle-refresh", clientID: "bundle-client",
        extra: ["drive_id": "bundle-drive"]
    )
    private let keychain = SourceCredential(
        token: "device-access", refreshToken: "device-refresh", clientID: "device-client",
        clientSecret: "device-secret", extra: ["drive_id": "device-drive", "user_id": "u"]
    )

    @Test("The shared chain keeps the bundle first and only fills gaps from the Keychain")
    func sharedChainPrefersBundle() {
        let merged = CloudCredentialOwnershipPolicy.overlaying(keychain: keychain, onto: bundle, ownsChain: false)
        #expect(merged.token == "bundle-access")
        #expect(merged.refreshToken == "bundle-refresh")
        #expect(merged.clientID == "bundle-client")
        #expect(merged.clientSecret == "device-secret")
        #expect(merged.extra["drive_id"] == "bundle-drive")
        #expect(merged.extra["user_id"] == "u")
    }

    @Test("A chain signed in on this device wins over the bundle")
    func deviceChainWins() {
        let merged = CloudCredentialOwnershipPolicy.overlaying(keychain: keychain, onto: bundle, ownsChain: true)
        #expect(merged.token == "device-access")
        #expect(merged.refreshToken == "device-refresh")
        #expect(merged.clientID == "device-client")
        #expect(merged.extra["drive_id"] == "device-drive")
    }

    @Test("A device login with its own Client ID must not inherit another app's secret")
    func deviceClientWithoutSecret() {
        let device = SourceCredential(token: "access", refreshToken: "rotated", clientID: "own")
        let synced = SourceCredential(clientID: "different", clientSecret: "other-secret")
        let result = CloudCredentialOwnershipPolicy.overlaying(keychain: device, onto: synced, ownsChain: true)
        #expect(result.clientID == "own")
        #expect(result.clientSecret == nil)
        #expect(result.refreshToken == "rotated")
    }

    @Test("Empty Keychain fields never erase what the bundle has")
    func emptyKeychainKeepsBundle() {
        let merged = CloudCredentialOwnershipPolicy.overlaying(
            keychain: SourceCredential(token: "", refreshToken: nil), onto: bundle, ownsChain: true
        )
        #expect(merged == bundle)
    }

    @Test("Only a different synced pair is worth retrying")
    func differentChain() {
        let owned = SourceCredential(token: "a1", refreshToken: "r1")
        #expect(CloudCredentialOwnershipPolicy.isDifferentChain(SourceCredential(token: "a2", refreshToken: "r2"), from: owned))
        #expect(CloudCredentialOwnershipPolicy.isDifferentChain(SourceCredential(token: nil, refreshToken: "r2"), from: owned))
        #expect(!CloudCredentialOwnershipPolicy.isDifferentChain(SourceCredential(token: "a1", refreshToken: "r1"), from: owned))
        #expect(!CloudCredentialOwnershipPolicy.isDifferentChain(SourceCredential(), from: owned))
    }
}
