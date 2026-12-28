import PrimuseKit
import StoreKit
import StoreKitTest
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class DeveloperTipStoreTests: XCTestCase {
    private enum TestError: Error { case localStoreUnavailable }

    private func session() async throws -> SKTestSession {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "DeveloperTips", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.storefront = "CHN"
        session.locale = Locale(identifier: "zh_CN")
        session.clearTransactions()
        // 宿主可能已先连到 Apple 沙盒。只有读到本地配置独有的描述才允许用例发起购买。
        for _ in 0..<20 {
            let product = try await Product.products(for: [DeveloperTip.small.rawValue]).first
            if product?.description.hasPrefix("Xcode ") == true { return session }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw TestError.localStoreUnavailable
    }

    func testDisabledStoreStaysHiddenEvenWhenStoreKitHasProducts() async throws {
        let session = try await session()
        defer { session.clearTransactions(); session.resetToDefaultState() }
        let products = try await Product.products(for: [DeveloperTip.small.rawValue])
        let product = try XCTUnwrap(products.first)
        let store = DeveloperTipStore(isEnabled: false)
        store.start()
        await store.refresh()
        await store.purchase(product) { _ in
            XCTFail("Disabled tips must not present a purchase")
            return .userCancelled
        }
        XCTAssertFalse(store.isAvailable)
        XCTAssertTrue(store.products.isEmpty)
        XCTAssertFalse(store.loading)
        XCTAssertEqual(store.payment, .idle)
        XCTAssertTrue(session.allTransactions().isEmpty)
    }

    func testLocalizedOffersCanBePurchasedRepeatedlyAndAreFinished() async throws {
        let session = try await session()
        defer { session.clearTransactions(); session.resetToDefaultState() }
        let store = DeveloperTipStore()
        store.start()
        XCTAssertFalse(store.isAvailable)
        await store.refresh()
        XCTAssertEqual(store.products.map(\.price), [6, 18, 30, 68])
        XCTAssertEqual(store.products.map(\.id), DeveloperTip.allCases.map(\.rawValue))
        XCTAssertTrue(store.products.allSatisfy { !$0.displayName.isEmpty && !$0.displayPrice.isEmpty })
        for tier in DeveloperTip.allCases + [.small] {
            let product = try XCTUnwrap(store.products.first { $0.id == tier.rawValue })
            await store.purchase(product) { try await $0.purchase() }
            XCTAssertEqual(store.payment, .thanked(tier))
            store.resetFeedback()
        }
        XCTAssertEqual(session.allTransactions().count, 5)
        // StoreKit 测试 / TestFlight 沙盒虚拟付款不发放纪念徽章。
        XCTAssertTrue(store.badgeLedger.summary.earned.isEmpty)
        XCTAssertEqual(store.badgeLedger.summary.total.count, 0)
        // StoreKit 测试环境在 finish 返回后仍可能短暂保留旧的未完成交易快照。
        for _ in 0..<50 {
            var hasUnfinishedTip = false
            for await result in StoreKit.Transaction.unfinished {
                if case .verified(let transaction) = result, DeveloperTip(rawValue: transaction.productID) != nil {
                    hasUnfinishedTip = true
                }
            }
            if !hasUnfinishedTip { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("A verified tip is still unfinished")
    }

    func testSecondTapAndPendingPaymentCannotStartAnotherCharge() async throws {
        let session = try await session()
        defer { session.clearTransactions(); session.resetToDefaultState() }
        let store = DeveloperTipStore()
        await store.refresh()
        let small = try XCTUnwrap(store.products.first)
        let large = try XCTUnwrap(store.products.first { $0.id == DeveloperTip.large.rawValue })
        await store.purchase(small) { _ in
            await store.purchase(large) { _ in XCTFail("Duplicate purchase"); return .userCancelled }
            return .userCancelled
        }
        XCTAssertEqual(store.payment, .idle)
        await store.purchase(large) { _ in throw StoreKitError.networkError(URLError(.notConnectedToInternet)) }
        XCTAssertEqual(store.payment, .failed)
        await store.purchase(large) { _ in .pending }
        XCTAssertEqual(store.payment, .pending(.large))
        await store.purchase(small) { _ in XCTFail("Already awaiting approval"); return .userCancelled }
        XCTAssertTrue(session.allTransactions().isEmpty)
    }

    func testForegroundRefreshAfterSwitchingStorefrontRejectsStalePrice() async throws {
        let session = try await session()
        defer { session.clearTransactions(); session.resetToDefaultState() }
        let store = DeveloperTipStore()
        store.start()
        await store.refresh()
        let initial = try XCTUnwrap(store.products.first)
        XCTAssertEqual(initial.priceFormatStyle.currencyCode, "CNY")
        session.locale = Locale(identifier: "en_US")
        session.storefront = "USA"
        // 切区后即便没有收到 Storefront.updates，回到购买页也应取到新价格。
        await store.refresh()
        let current = try XCTUnwrap(store.products.first)
        XCTAssertEqual(current.priceFormatStyle.currencyCode, "USD")
        XCTAssertNotEqual(current.displayPrice, initial.displayPrice)
        await store.purchase(initial) { _ in XCTFail("Stale price"); return .userCancelled }
        XCTAssertEqual(store.payment, .idle)
        await store.purchase(current) { selected in
            XCTAssertEqual(selected.priceFormatStyle.currencyCode, "USD")
            return .pending
        }
        XCTAssertEqual(store.payment, .pending(.small))
    }

    func testMismatchedPurchaseCannotTriggerThanks() async throws {
        let session = try await session()
        defer { session.clearTransactions(); session.resetToDefaultState() }
        let store = DeveloperTipStore()
        await store.refresh()
        let product = try XCTUnwrap(store.products.first)
        let other = try await session.buyProduct(identifier: DeveloperTip.large.rawValue)
        await store.purchase(product) { _ in .success(.verified(other)) }
        XCTAssertEqual(store.payment, .unverified)
        await other.finish()
    }

    func testDeferredApprovalCompletesThroughTransactionListener() async throws {
        let session = try await session()
        defer { session.clearTransactions(); session.resetToDefaultState() }
        session.askToBuyEnabled = true
        let store = DeveloperTipStore()
        store.start()
        await store.refresh()
        let product = try XCTUnwrap(store.products.first)
        await store.purchase(product) { try await $0.purchase() }
        XCTAssertEqual(store.payment, .pending(.small))
        let transaction = try XCTUnwrap(session.allTransactions().first)
        try session.approveAskToBuyTransaction(identifier: transaction.identifier)
        for _ in 0..<100 where store.payment == .pending(.small) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(store.payment, .thanked(.small))
    }

    func testTestFlightNoticeAndThankYouRequireConfirmedSandboxAndNonAppReviewState() async throws {
        let session = try await session()
        defer { session.clearTransactions(); session.resetToDefaultState() }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let unconfirmedSandbox = DeveloperTipStore(
            testFlightProbe: DeveloperTipTestFlightProbe(
                isLocalTestFlightSandbox: { true },
                remoteTestFlightOnlyBuild: { nil }
            )
        )
        await unconfirmedSandbox.refresh()
        await unconfirmedSandbox.refreshTestFlightNotice()
        XCTAssertFalse(unconfirmedSandbox.showsTestFlightNotice())
        XCTAssertTrue(unconfirmedSandbox.showsTestFlightNotice(
            quotaOverview: BuiltInAIQuotaOverview(source: .testflight, updatedAt: now)
        ))

        let appReviewVetoed = DeveloperTipStore(
            testFlightProbe: DeveloperTipTestFlightProbe(
                isLocalTestFlightSandbox: { true },
                remoteTestFlightOnlyBuild: { false }
            )
        )
        await appReviewVetoed.refreshTestFlightNotice()
        XCTAssertFalse(appReviewVetoed.showsTestFlightNotice(
            quotaOverview: BuiltInAIQuotaOverview(source: .testflight, updatedAt: now)
        ))

        let confirmedTestFlight = DeveloperTipStore(
            testFlightProbe: DeveloperTipTestFlightProbe(
                isLocalTestFlightSandbox: { true },
                remoteTestFlightOnlyBuild: { true }
            )
        )
        await confirmedTestFlight.refresh()
        await confirmedTestFlight.refreshTestFlightNotice()
        XCTAssertTrue(confirmedTestFlight.showsTestFlightNotice())
        XCTAssertFalse(confirmedTestFlight.showsTestFlightThankYou())

        let product = try XCTUnwrap(confirmedTestFlight.products.first)
        await confirmedTestFlight.purchase(product) { try await $0.purchase() }
        XCTAssertEqual(confirmedTestFlight.payment, .thanked(.small))
        XCTAssertTrue(confirmedTestFlight.showsTestFlightThankYou())
        XCTAssertFalse(appReviewVetoed.showsTestFlightThankYou())

        confirmedTestFlight.resetFeedback()
        XCTAssertFalse(confirmedTestFlight.showsTestFlightThankYou())
    }

    func testProductionTipsUnlockAndAccumulateBadgesAcrossDevicesViaCloudKVS() async throws {
        let session = try await session()
        defer { session.clearTransactions(); session.resetToDefaultState() }

        let macSuite = "TipBadgeMac-\(UUID().uuidString)"
        let iosSuite = "TipBadgeIOS-\(UUID().uuidString)"
        let macDefaults = try XCTUnwrap(UserDefaults(suiteName: macSuite))
        let iosDefaults = try XCTUnwrap(UserDefaults(suiteName: iosSuite))
        defer {
            macDefaults.removePersistentDomain(forName: macSuite)
            iosDefaults.removePersistentDomain(forName: iosSuite)
        }
        for defaults in [macDefaults, iosDefaults] {
            defaults.set(true, forKey: CloudSyncChannel.masterDefaultsKey)
            defaults.set(true, forKey: CloudSyncChannel.settings.defaultsKey)
        }

        let sharedKVS = TipTestCloudKVStore()
        let macCloud = CloudKVSSync(store: sharedKVS, defaults: macDefaults, observing: nil)
        let iosCloud = CloudKVSSync(store: sharedKVS, defaults: iosDefaults, observing: nil)

        let macStore = DeveloperTipStore(
            badgeDefaults: macDefaults,
            cloudSync: macCloud,
            syncsBadgesWithCloud: true,
            countsAsProduction: { _ in true }
        )
        let iosStore = DeveloperTipStore(
            badgeDefaults: iosDefaults,
            cloudSync: iosCloud,
            syncsBadgesWithCloud: true,
            countsAsProduction: { _ in true }
        )

        await macStore.refresh()
        await iosStore.refresh()

        let mediumOnMac = try XCTUnwrap(macStore.products.first { $0.id == DeveloperTip.medium.rawValue })
        await macStore.purchase(mediumOnMac) { try await $0.purchase() }
        XCTAssertEqual(macStore.badgeLedger.summary.earned, [.resonance])
        XCTAssertEqual(macStore.newlyUnlockedBadge, .resonance)
        macStore.resetFeedback()

        iosCloud.catchUp()
        XCTAssertEqual(iosStore.badgeLedger.summary[.resonance].count, 1)
        XCTAssertEqual(iosStore.badgeLedger.summary[.resonance].amounts, ["CNY": 18])

        let largeOnIOS = try XCTUnwrap(iosStore.products.first { $0.id == DeveloperTip.large.rawValue })
        await iosStore.purchase(largeOnIOS) { try await $0.purchase() }
        XCTAssertEqual(iosStore.badgeLedger.summary.earned, [.resonance, .goldenVinyl])
        XCTAssertEqual(iosStore.newlyUnlockedBadge, .goldenVinyl)
        iosStore.resetFeedback()

        let mediumOnIOS = try XCTUnwrap(iosStore.products.first { $0.id == DeveloperTip.medium.rawValue })
        for _ in 0..<2 {
            await iosStore.purchase(mediumOnIOS) { try await $0.purchase() }
            XCTAssertNil(iosStore.newlyUnlockedBadge)
            iosStore.resetFeedback()
        }
        macCloud.catchUp()
        let summary = macStore.badgeLedger.summary
        XCTAssertEqual(summary, iosStore.badgeLedger.summary)
        XCTAssertEqual(summary[.resonance].stage, 2)
        XCTAssertEqual(summary[.resonance].amounts, ["CNY": 54])
        XCTAssertEqual(summary[.goldenVinyl].stage, 1)
        XCTAssertEqual(summary[.goldenVinyl].amounts, ["CNY": 30])
        XCTAssertEqual(summary.total.count, 4)
        XCTAssertEqual(summary.total.amounts, ["CNY": 84])
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "SKIncludeConsumableInAppPurchaseHistory") as? Bool, true)
        let fresh = DeveloperTipStore(countsAsProduction: { _ in true })
        await fresh.reconcileHistoricalTransactions()
        XCTAssertEqual(fresh.badgeLedger.summary, summary)
        await fresh.reconcileHistoricalTransactions()
        XCTAssertEqual(fresh.badgeLedger.summary, summary)
    }

    func testRefundOfFinishedTipReversesOnlyItsOwnStageAndAmount() async throws {
        let session = try await session()
        defer { session.clearTransactions(); session.resetToDefaultState() }
        let store = DeveloperTipStore(countsAsProduction: { _ in true })
        for tier in [DeveloperTip.medium, .medium, .medium, .small] {
            let transaction = try await session.buyProduct(identifier: tier.rawValue)
            await transaction.finish()
        }
        // StoreKitTest 完成购买后，Transaction.all 可能仍只返回较早的几笔。
        for _ in 0..<40 {
            await store.reconcileHistoricalTransactions()
            if store.badgeLedger.summary.total.count == 4 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(store.badgeLedger.summary.total.count, 4)
        XCTAssertEqual(store.badgeLedger.summary[.resonance].stage, 2)
        XCTAssertEqual(store.badgeLedger.summary.total.amounts, ["CNY": 60])
        let medium = try XCTUnwrap(session.allTransactions().first { $0.productIdentifier == DeveloperTip.medium.rawValue })
        try session.refundTransaction(identifier: medium.identifier)
        for _ in 0..<40 {
            await store.reconcileHistoricalTransactions()
            if store.badgeLedger.summary.total.count == 3 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let summary = store.badgeLedger.summary
        XCTAssertEqual(summary[.resonance].stage, 1)
        XCTAssertEqual(summary[.resonance].amounts, ["CNY": 36])
        XCTAssertEqual(summary[.firstNote].count, 1)
        XCTAssertEqual(summary.total.count, 3)
        XCTAssertEqual(summary.total.amounts, ["CNY": 42])
    }

    func testMedalArtworkAndStatisticsRender() throws {
        for badge in DeveloperTipBadge.allCases {
            for stage in 1...4 {
                for side in ["front", "reverse"] {
                    let key = "Tip-\(badge.rawValue)-\(side)-\(stage)"
                    XCTAssertNotNil(UIImage(named: key), key)
                }
            }
        }
        var ledger = DeveloperTipBadgeLedger()
        let purchases: [(DeveloperTip, Int, Decimal)] = [(.small, 1, 6), (.medium, 3, 18), (.large, 5, 30), (.extraLarge, 10, 68)]
        for (tier, count, price) in purchases {
            for _ in 0..<count {
                let index = ledger.records.count + 1
                ledger.recordVerifiedTransaction(
                    id: UInt64(index), productID: tier.rawValue, purchasedAt: Int64(index),
                    isProductionEnvironment: true, isRevoked: false,
                    amount: DeveloperTipAmount(price: price, currency: "CNY")
                )
            }
        }
        var frontHeight: CGFloat = 0
        for reverse in [false, true] {
            let image = ImageRenderer(content: DeveloperTipBadgeShowcase(summary: ledger.summary, flipped: reverse)
                .frame(width: 332).padding(12).background(Color(uiColor: .systemBackground))
                .environment(\.locale, Locale(identifier: "zh-Hans")))
            image.scale = 2
            let preview = try XCTUnwrap(image.uiImage)
            if reverse {
                XCTAssertGreaterThan(preview.size.height, frontHeight)
            } else {
                frontHeight = preview.size.height
                XCTAssertGreaterThan(frontHeight, 300)
            }
            let attachment = XCTAttachment(image: preview)
            attachment.name = reverse ? "Tip reverse" : "Tip front"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}

private final class TipTestCloudKVStore: CloudKeyValueStore, @unchecked Sendable {
    var dictionaryRepresentation: [String: Any] = [:]
    func object(forKey key: String) -> Any? { dictionaryRepresentation[key] }
    func set(_ value: Any?, forKey key: String) {
        if let value { dictionaryRepresentation[key] = value }
        else { dictionaryRepresentation.removeValue(forKey: key) }
    }
    func removeObject(forKey key: String) { dictionaryRepresentation.removeValue(forKey: key) }
    func double(forKey key: String) -> Double { dictionaryRepresentation[key] as? Double ?? 0 }
    func string(forKey key: String) -> String? { dictionaryRepresentation[key] as? String }
    func synchronize() -> Bool { true }
}
