import Foundation
import Testing
@testable import PrimuseKit

@Suite("App distribution channel")
struct AppDistributionChannelTests {
    @Test("TestFlight is told apart from App Store by the sandbox receipt")
    func resolvesReleaseChannelsFromReceiptName() {
        #expect(AppDistributionChannel.resolve(
            isDebugBuild: false,
            receiptFileName: AppDistributionChannel.sandboxReceiptFileName
        ) == .testFlight)
        #expect(AppDistributionChannel.resolve(
            isDebugBuild: false,
            receiptFileName: "receipt"
        ) == .appStore)
    }

    @Test("A Release build without a receipt stays on the conservative side")
    func missingReceiptIsTreatedAsAppStore() {
        // 直接签名装到设备上的 Release 包没有收据。按 appStore 处理, 免得
        // 正式渠道里因为读不到收据反而多露一个诊断入口。
        #expect(AppDistributionChannel.resolve(
            isDebugBuild: false,
            receiptFileName: nil
        ) == .appStore)
        #expect(AppDistributionChannel.resolve(
            isDebugBuild: false,
            receiptFileName: ""
        ) == .appStore)
    }

    @Test("Debug wins over whatever receipt the bundle happens to carry")
    func debugBuildIsAlwaysDevelopment() {
        for receipt in [nil, "receipt", AppDistributionChannel.sandboxReceiptFileName] {
            #expect(AppDistributionChannel.resolve(
                isDebugBuild: true,
                receiptFileName: receipt
            ) == .development)
        }
    }

    @Test("Log export reaches testers but never the App Store build")
    func logExportEntryIsHiddenOnlyOnTheAppStore() {
        #expect(DiagnosticLogExportPolicy.exposesExportEntry(channel: .development))
        #expect(DiagnosticLogExportPolicy.exposesExportEntry(channel: .testFlight))
        #expect(!DiagnosticLogExportPolicy.exposesExportEntry(channel: .appStore))
    }

    @Test("The frame-rate overlay is only for development and TestFlight builds")
    func frameRateOverlayIsHiddenOnTheAppStore() {
        #expect(FrameRateHUDPolicy.isAvailable(channel: .development))
        #expect(FrameRateHUDPolicy.isAvailable(channel: .testFlight))
        #expect(!FrameRateHUDPolicy.isAvailable(channel: .appStore))
    }

    @Test("TestFlight purchase notice requires both local sandbox proof and remote TestFlight confirmation")
    func testFlightPurchaseNoticeRequiresDualConfirmation() {
        // Production / Debug / Ad-Hoc local installs never show the TestFlight notice.
        #expect(!TestFlightPurchaseNoticePolicy.shouldShowNotice(
            isLocalTestFlightSandbox: false,
            remoteTestFlightOnlyBuild: true,
            quotaConfirmsTestFlight: true
        ))
        // Unconfirmed sandbox (such as App Review without TestFlight-only confirmation) stays silent.
        #expect(!TestFlightPurchaseNoticePolicy.shouldShowNotice(
            isLocalTestFlightSandbox: true,
            remoteTestFlightOnlyBuild: nil,
            quotaConfirmsTestFlight: false
        ))
        // Remote build status explicitly marking an App Store submission vetoes cached quota flags.
        #expect(!TestFlightPurchaseNoticePolicy.shouldShowNotice(
            isLocalTestFlightSandbox: true,
            remoteTestFlightOnlyBuild: false,
            quotaConfirmsTestFlight: true
        ))
        // Confirmed either by remote build status or by App Attest quota overview when build status is absent.
        #expect(TestFlightPurchaseNoticePolicy.shouldShowNotice(
            isLocalTestFlightSandbox: true,
            remoteTestFlightOnlyBuild: true,
            quotaConfirmsTestFlight: false
        ))
        #expect(TestFlightPurchaseNoticePolicy.shouldShowNotice(
            isLocalTestFlightSandbox: true,
            remoteTestFlightOnlyBuild: nil,
            quotaConfirmsTestFlight: true
        ))

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let tfSourceOverview = BuiltInAIQuotaOverview(source: .testflight, updatedAt: now)
        let tfBonusOverview = BuiltInAIQuotaOverview(
            source: .free,
            bonuses: [BuiltInAIQuotaBonus(kind: .testflight, displayName: "Plus")],
            updatedAt: now
        )
        let regularOverview = BuiltInAIQuotaOverview(
            source: .free,
            bonuses: [BuiltInAIQuotaBonus(kind: .boost, displayName: "Weekend")],
            updatedAt: now
        )
        #expect(tfSourceOverview.confirmsTestFlightChannel)
        #expect(tfBonusOverview.confirmsTestFlightChannel)
        #expect(!regularOverview.confirmsTestFlightChannel)
    }
}
