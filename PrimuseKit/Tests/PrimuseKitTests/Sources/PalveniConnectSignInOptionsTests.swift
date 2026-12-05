import Foundation
import Testing
@testable import PrimuseKit

struct PalveniConnectSignInOptionsTests {
    typealias Options = PalveniConnectSignInOptions
    typealias Consent = PalveniConnectSignInOptions.RemoteAccessConsent

    @Test func theDefaultServerLeadsWithOneTapRemoteAccessAndTucksThePasswordAway() {
        let options = Options(isDefaultServer: true, primuseAI: .usable)
        #expect(options.methods == [.primuseAI, .password])
        #expect(options.primary == .primuseAI)
        #expect(options.offersPrimuseAI)
        #expect(options.offersOneTapSignIn)
        #expect(options.collapsesPassword)
        #expect(options.note == .remoteAccess)
        #expect(options.primuseAICaveat == nil)
    }

    /// 以前内置 AI 没打开、没同意或者地区不给时只剩账号密码;现在一键开启和内置 AI 无关,这些情况都一样。
    @Test func oneTapRemoteAccessNoLongerDependsOnBuiltInAI() {
        let usable = Options(isDefaultServer: true, primuseAI: .init(storeReceiptMissing: false))
        #expect(usable == Options(isDefaultServer: true, primuseAI: .usable))
        #expect(usable.methods == [.primuseAI, .password])
    }

    @Test func aSelfHostedServerOnlyTakesUsernameAndPassword() {
        for access: Options.PrimuseAIAccess in [.usable, .missingStoreReceipt] {
            let options = Options(isDefaultServer: false, primuseAI: access)
            #expect(options.methods == [.password])
            #expect(options.primary == .password)
            #expect(!options.offersPrimuseAI)
            #expect(!options.offersOneTapSignIn)
            #expect(!options.collapsesPassword)
            #expect(options.note == .accountsFromOperator)
            #expect(options.primuseAICaveat == nil)
        }
    }

    /// 拿不出购买凭证的版本:一键开启照旧在前、账号密码照旧收着,按钮旁边说明一句。
    @Test func aBuildWithoutAStoreReceiptKeepsOneTapFirstButExplainsIt() {
        let options = Options(isDefaultServer: true, primuseAI: .missingStoreReceipt)
        #expect(options.methods == [.primuseAI, .password])
        #expect(options.primary == .primuseAI)
        #expect(options.collapsesPassword)
        #expect(options.primuseAICaveat == .missingStoreReceipt)
        #expect(options.note == .remoteAccess)
    }

    @Test func theMissingReceiptOnlyCountsForTheSameBuild() {
        typealias Access = Options.PrimuseAIAccess
        #expect(Access.storeReceiptMissing(recordedBuild: "1.20.0(140)", currentBuild: "1.20.0(140)"))
        #expect(!Access.storeReceiptMissing(recordedBuild: "1.20.0(140)", currentBuild: "1.20.0(141)"))
        #expect(!Access.storeReceiptMissing(recordedBuild: nil, currentBuild: "1.20.0(140)"))
        #expect(!Access.storeReceiptMissing(recordedBuild: "", currentBuild: ""))
        #expect(Access(storeReceiptMissing: true) == .missingStoreReceipt)
        #expect(Access(storeReceiptMissing: false) == .usable)
    }

    @Test func everyNoteHasItsOwnString() {
        let notes: [Options.Note] = [.remoteAccess, .accountsFromOperator]
        let keys = notes.map(\.localizationKey)
        #expect(Set(keys).count == notes.count)
        #expect(keys.allSatisfy { $0.hasPrefix("palveni_connect_sign_in_") })
    }

    @Test func theDefaultServerIsRecognisedHoweverItWasTyped() {
        let bundled = "https://connect.example.com"
        #expect(Options.isDefaultServer("https://connect.example.com", bundled: bundled))
        #expect(Options.isDefaultServer("Connect.Example.com/", bundled: bundled))
        #expect(!Options.isDefaultServer("https://connect.example.com:3341", bundled: bundled))
        #expect(!Options.isDefaultServer("https://my-connect.example.org", bundled: bundled))
        // 没配置,或者 App 没带默认控制端:都按自建的算,不给一键开启。
        #expect(!Options.isDefaultServer(nil, bundled: bundled))
        #expect(!Options.isDefaultServer("https://connect.example.com", bundled: nil))
    }

    // MARK: - 一键开启的同意

    @Test func theConsentCountsOnlyForTheCurrentVersionOrNewer() {
        #expect(!Consent.isGiven(storedVersion: 0))
        #expect(!Consent.isGiven(storedVersion: -1))
        #expect(!Consent.isGiven(storedVersion: Consent.currentVersion - 1))
        #expect(Consent.isGiven(storedVersion: Consent.currentVersion))
        // 别的设备装了更新的 App,同步过来的是更高的版本:也算同意了。
        #expect(Consent.isGiven(storedVersion: Consent.currentVersion + 1))
    }

    /// 和内置 AI 的同意分开存:撤回内置 AI 不影响远程访问,反过来也一样。
    @Test func theConsentHasItsOwnVersionedKey() {
        #expect(Consent.storageKey.hasPrefix("palveniConnect."))
        #expect(Consent.storageKey.hasSuffix(".v1"))
        #expect(Consent.storageKey != "ai.builtIn.consent.v1")
    }

    @Test func everyConsentPointHasItsOwnStrings() {
        let points = Consent.points
        #expect(!points.isEmpty)
        #expect(Set(points.map(\.id)).count == points.count)
        let keys = points.flatMap { [$0.titleKey, $0.detailKey] }
        #expect(Set(keys).count == keys.count)
        #expect(keys.allSatisfy { $0.hasPrefix("palveni_connect_consent_") })
        #expect(points.allSatisfy { !$0.systemImage.isEmpty })
    }
}
