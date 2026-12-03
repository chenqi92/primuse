import Foundation
import Testing
@testable import PrimuseKit

@Suite("Server identity pin policy")
struct ServerIdentityPinPolicyTests {
    private func pin(_ identity: String, _ strength: ServerIdentityPin.Strength, family: String = "mediabrowser") -> ServerIdentityPin {
        ServerIdentityPin(family: family, identity: identity, strength: strength, learnedAt: Date(timeIntervalSince1970: 0))
    }

    @Test("Only private routes whose transport does not authenticate the server are checked")
    func requiresCheck() {
        #expect(ServerIdentityPinPolicy.requiresCheck(scope: .privateNetwork, transportAuthenticatesServer: false))
        #expect(!ServerIdentityPinPolicy.requiresCheck(scope: .privateNetwork, transportAuthenticatesServer: true))
        for scope in [ServerIdentityAddressPolicy.Scope.loopback, .overlay, .publicNetwork] {
            #expect(!ServerIdentityPinPolicy.requiresCheck(scope: scope, transportAuthenticatesServer: false))
        }
    }

    @Test("Authenticated transports and overlays learn the strongest automatic pin")
    func learningStrength() {
        #expect(ServerIdentityPinPolicy.learningStrength(scope: .publicNetwork, transportAuthenticatesServer: true) == .authenticatedTransport)
        #expect(ServerIdentityPinPolicy.learningStrength(scope: .privateNetwork, transportAuthenticatesServer: true) == .authenticatedTransport)
        #expect(ServerIdentityPinPolicy.learningStrength(scope: .overlay, transportAuthenticatesServer: false) == .authenticatedTransport)
        #expect(ServerIdentityPinPolicy.learningStrength(scope: .privateNetwork, transportAuthenticatesServer: false) == .firstUse)
        #expect(ServerIdentityPinPolicy.learningStrength(scope: .publicNetwork, transportAuthenticatesServer: false) == .firstUse)
        #expect(ServerIdentityPinPolicy.learningStrength(scope: .loopback, transportAuthenticatesServer: false) == .firstUse)
    }

    @Test("Verdict table")
    func verdicts() {
        #expect(ServerIdentityPinPolicy.verdict(pinned: nil, observation: .identity("abc")) == .firstUse(learnable: "abc"))
        #expect(ServerIdentityPinPolicy.verdict(pinned: nil, observation: .absent) == .firstUse(learnable: nil))
        #expect(ServerIdentityPinPolicy.verdict(pinned: pin("abc", .firstUse), observation: .identity("abc")) == .match)
        #expect(ServerIdentityPinPolicy.verdict(pinned: pin("abc", .firstUse), observation: .identity("xyz"))
            == .mismatch(observed: "xyz", pinned: "abc"))
        // 之前那台一定给得出身份;应答了却给不出的不是它。
        #expect(ServerIdentityPinPolicy.verdict(pinned: pin("abc", .userConfirmed), observation: .absent)
            == .mismatch(observed: nil, pinned: "abc"))
    }

    @Test("Learning only ever strengthens a pin")
    func pinAfterLearning() {
        let firstUse = pin("abc", .firstUse)
        let strong = pin("abc", .authenticatedTransport)
        #expect(ServerIdentityPinPolicy.pinAfterLearning(existing: nil, learned: firstUse) == firstUse)
        #expect(ServerIdentityPinPolicy.pinAfterLearning(existing: firstUse, learned: strong) == strong)
        #expect(ServerIdentityPinPolicy.pinAfterLearning(existing: strong, learned: firstUse) == nil)
        #expect(ServerIdentityPinPolicy.pinAfterLearning(existing: firstUse, learned: firstUse) == nil)
    }

    @Test("A different identity replaces a pin only with at least as much evidence")
    func replacingIdentity() {
        let tofu = pin("abc", .firstUse)
        let strongOld = pin("abc", .authenticatedTransport)
        let strongNew = pin("xyz", .authenticatedTransport)
        let confirmed = pin("abc", .userConfirmed)
        // 首次信任时可能就碰上了冒充者:HTTPS 线路上看到的身份更可信。
        #expect(ServerIdentityPinPolicy.pinAfterLearning(existing: tofu, learned: strongNew) == strongNew)
        // 服务器重装后在 HTTPS 线路上看到的新身份。
        #expect(ServerIdentityPinPolicy.pinAfterLearning(existing: strongOld, learned: strongNew) == strongNew)
        // 没有认证服务器的线路改不了任何钉。
        #expect(ServerIdentityPinPolicy.pinAfterLearning(existing: tofu, learned: pin("xyz", .firstUse)) == nil)
        // 用户明确信任过的,自动学习改不了。
        #expect(ServerIdentityPinPolicy.pinAfterLearning(existing: confirmed, learned: strongNew) == nil)
        // 换了协议家族的钉不算数。
        let plex = pin("xyz", .firstUse, family: "plex")
        #expect(ServerIdentityPinPolicy.pinAfterLearning(existing: confirmed, learned: plex) == plex)
    }

    @Test("Notices the user chose to keep blocking are not surfaced again")
    func surfacing() {
        var notice = ServerIdentityNotice(
            sourceID: "s", address: "192.168.1.10:8096", family: "mediabrowser",
            observedIdentity: "xyz", pinnedIdentity: "abc",
            firstDetectedAt: Date(), lastDetectedAt: Date()
        )
        #expect(ServerIdentityPinPolicy.shouldSurface(notice))
        notice.keepsNotConnecting = true
        #expect(!ServerIdentityPinPolicy.shouldSurface(notice))
        #expect(ServerIdentityPinPolicy.isSameEncounter(notice, address: "192.168.1.10:8096", observed: "xyz"))
        #expect(!ServerIdentityPinPolicy.isSameEncounter(notice, address: "192.168.1.10:8096", observed: "other"))
    }
}
