import Foundation
import Testing
@testable import PrimuseKit

struct PalveniConnectSignInOptionsTests {
    typealias Options = PalveniConnectSignInOptions

    @Test func theDefaultServerLeadsWithThePalveniAccountAndKeepsPrimuseAIAsAShortcut() {
        let options = Options(isDefaultServer: true, primuseAI: .usable, offersPalveniAccount: true)
        #expect(options.methods == [.palveniAccount, .primuseAI, .password])
        #expect(options.primary == .palveniAccount)
        #expect(options.offersPalveniAccount)
        #expect(options.offersPrimuseAI)
        #expect(options.offersOneTapSignIn)
        #expect(options.collapsesPassword)
        #expect(options.note == .palveniAccount)
    }

    @Test func withoutPrimuseAIThePalveniAccountStillLeadsAndPasswordStaysTucked() {
        for access: Options.PrimuseAIAccess in [.needsBuiltInAI, .unavailable] {
            let options = Options(isDefaultServer: true, primuseAI: access, offersPalveniAccount: true)
            #expect(options.methods == [.palveniAccount, .password])
            #expect(options.primary == .palveniAccount)
            #expect(!options.offersPrimuseAI)
            #expect(options.collapsesPassword)
            #expect(options.note == .palveniAccount)
        }
    }

    /// Apple TV 开不了网页登录窗口:照旧是 Primuse AI 在前、账号密码收起。
    @Test func withoutAWebSignInTheDefaultServerLeadsWithPrimuseAI() {
        let options = Options(isDefaultServer: true, primuseAI: .usable, offersPalveniAccount: false)
        #expect(options.methods == [.primuseAI, .password])
        #expect(options.primary == .primuseAI)
        #expect(!options.offersPalveniAccount)
        #expect(options.offersPrimuseAI)
        #expect(options.collapsesPassword)
        #expect(options.note == .primuseAIIsEnough)
    }

    @Test func withNeitherOneTapWayThePasswordFormShowsWithTheReason() {
        let off = Options(isDefaultServer: true, primuseAI: .needsBuiltInAI, offersPalveniAccount: false)
        #expect(off.methods == [.password])
        #expect(off.primary == .password)
        #expect(!off.offersPrimuseAI)
        #expect(!off.offersOneTapSignIn)
        #expect(!off.collapsesPassword)
        #expect(off.note == .primuseAINeedsBuiltInAI)

        let unavailable = Options(isDefaultServer: true, primuseAI: .unavailable, offersPalveniAccount: false)
        #expect(unavailable.methods == [.password])
        #expect(!unavailable.collapsesPassword)
        #expect(unavailable.note == .primuseAIUnavailable)
    }

    @Test func aSelfHostedServerOnlyTakesUsernameAndPassword() {
        for access: Options.PrimuseAIAccess in [.usable, .missingStoreReceipt, .needsBuiltInAI, .unavailable] {
            for web in [true, false] {
                let options = Options(isDefaultServer: false, primuseAI: access, offersPalveniAccount: web)
                #expect(options.methods == [.password])
                #expect(options.primary == .password)
                #expect(!options.offersPalveniAccount)
                #expect(!options.offersPrimuseAI)
                #expect(!options.offersOneTapSignIn)
                #expect(!options.collapsesPassword)
                #expect(options.note == .accountsFromOperator)
            }
        }
    }

    @Test func aBuildWithoutAStoreReceiptKeepsPrimuseAIButExplainsIt() {
        // iPhone、Mac:Palveni 账号照旧在前,Primuse AI 还在,旁边说明。
        let web = Options(isDefaultServer: true, primuseAI: .missingStoreReceipt, offersPalveniAccount: true)
        #expect(web.methods == [.palveniAccount, .primuseAI, .password])
        #expect(web.primuseAICaveat == .missingStoreReceipt)
        #expect(web.collapsesPassword)
        // Apple TV:账号密码提到前面展开,Primuse AI 退到后面。
        let tv = Options(isDefaultServer: true, primuseAI: .missingStoreReceipt, offersPalveniAccount: false)
        #expect(tv.methods == [.password, .primuseAI])
        #expect(tv.primary == .password)
        #expect(!tv.collapsesPassword)
        #expect(tv.primuseAICaveat == .missingStoreReceipt)
        // 能正常用时没有说明;自建控制端上不给 Primuse AI,也就没有说明。
        #expect(Options(isDefaultServer: true, primuseAI: .usable, offersPalveniAccount: true).primuseAICaveat == nil)
        #expect(Options(isDefaultServer: false, primuseAI: .missingStoreReceipt, offersPalveniAccount: true).primuseAICaveat == nil)
        #expect(Options(isDefaultServer: true, primuseAI: .needsBuiltInAI, offersPalveniAccount: true).primuseAICaveat == nil)
    }

    @Test func theMissingReceiptOnlyCountsForTheSameBuildAndOnlyWhenPrimuseAIIsOtherwiseUsable() {
        typealias Access = Options.PrimuseAIAccess
        #expect(Access.storeReceiptMissing(recordedBuild: "1.20.0(140)", currentBuild: "1.20.0(140)"))
        #expect(!Access.storeReceiptMissing(recordedBuild: "1.20.0(140)", currentBuild: "1.20.0(141)"))
        #expect(!Access.storeReceiptMissing(recordedBuild: nil, currentBuild: "1.20.0(140)"))
        #expect(!Access.storeReceiptMissing(recordedBuild: "", currentBuild: ""))
        #expect(Access(canSignIn: true, builtInAI: .ready, storeReceiptMissing: true) == .missingStoreReceipt)
        #expect(Access(canSignIn: false, builtInAI: .disabled, storeReceiptMissing: true) == .needsBuiltInAI)
        #expect(Access(canSignIn: false, builtInAI: .ready, storeReceiptMissing: true) == .unavailable)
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
            .palveniAccount, .primuseAIIsEnough, .primuseAINeedsBuiltInAI, .primuseAIUnavailable, .accountsFromOperator,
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
