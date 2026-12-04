import Foundation
import Testing
@testable import PrimuseKit

struct PalveniConnectSignInOptionsTests {
    @Test func theDefaultServerLeadsWithPrimuseAIAndTucksPasswordAway() {
        let options = PalveniConnectSignInOptions(isDefaultServer: true, primuseAI: .usable)
        #expect(options.methods == [.primuseAI, .password])
        #expect(options.primary == .primuseAI)
        #expect(options.offersPrimuseAI)
        #expect(options.collapsesPassword)
        #expect(options.note == .primuseAIIsEnough)
    }

    @Test func withoutPrimuseAIThePasswordFormShowsWithTheReason() {
        let off = PalveniConnectSignInOptions(isDefaultServer: true, primuseAI: .needsBuiltInAI)
        #expect(off.methods == [.password])
        #expect(off.primary == .password)
        #expect(!off.offersPrimuseAI)
        #expect(!off.collapsesPassword)
        #expect(off.note == .primuseAINeedsBuiltInAI)

        let unavailable = PalveniConnectSignInOptions(isDefaultServer: true, primuseAI: .unavailable)
        #expect(unavailable.methods == [.password])
        #expect(!unavailable.collapsesPassword)
        #expect(unavailable.note == .primuseAIUnavailable)
    }

    @Test func aSelfHostedServerNeverOffersPrimuseAI() {
        for access: PalveniConnectSignInOptions.PrimuseAIAccess in [.usable, .needsBuiltInAI, .unavailable] {
            let options = PalveniConnectSignInOptions(isDefaultServer: false, primuseAI: access)
            #expect(options.methods == [.password])
            #expect(options.primary == .password)
            #expect(!options.offersPrimuseAI)
            #expect(!options.collapsesPassword)
            #expect(options.note == .accountsFromOperator)
        }
    }

    @Test func theReasonPrimuseAIIsMissingFollowsTheBuiltInAISwitch() {
        typealias Access = PalveniConnectSignInOptions.PrimuseAIAccess
        #expect(Access(canSignIn: true, builtInAI: .ready) == .usable)
        #expect(Access(canSignIn: false, builtInAI: .disabled) == .needsBuiltInAI)
        #expect(Access(canSignIn: false, builtInAI: .needsConsent) == .needsBuiltInAI)
        #expect(Access(canSignIn: false, builtInAI: .unsupported) == .unavailable)
        // 开着也同意了还不能用:地区不给。
        #expect(Access(canSignIn: false, builtInAI: .ready) == .unavailable)
    }

    @Test func everyNoteHasItsOwnString() {
        let notes: [PalveniConnectSignInOptions.Note] = [
            .primuseAIIsEnough, .primuseAINeedsBuiltInAI, .primuseAIUnavailable, .accountsFromOperator,
        ]
        let keys = notes.map(\.localizationKey)
        #expect(Set(keys).count == notes.count)
        #expect(keys.allSatisfy { $0.hasPrefix("palveni_connect_sign_in_") })
    }

    @Test func theDefaultServerIsRecognisedHoweverItWasTyped() {
        let bundled = "https://connect.example.com"
        #expect(PalveniConnectSignInOptions.isDefaultServer("https://connect.example.com", bundled: bundled))
        #expect(PalveniConnectSignInOptions.isDefaultServer("Connect.Example.com/", bundled: bundled))
        #expect(!PalveniConnectSignInOptions.isDefaultServer("https://connect.example.com:3341", bundled: bundled))
        #expect(!PalveniConnectSignInOptions.isDefaultServer("https://my-connect.example.org", bundled: bundled))
        // 没配置,或者 App 没带默认控制端:都按自建的算,不给 Primuse AI。
        #expect(!PalveniConnectSignInOptions.isDefaultServer(nil, bundled: bundled))
        #expect(!PalveniConnectSignInOptions.isDefaultServer("https://connect.example.com", bundled: nil))
    }
}
