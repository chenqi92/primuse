import PrimuseKit
import StoreKit
import StoreKitTest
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
        XCTAssertEqual(store.products.map(\.price), [6, 18, 30])
        XCTAssertEqual(store.products.map(\.id), DeveloperTip.allCases.map(\.rawValue))
        XCTAssertTrue(store.products.allSatisfy { !$0.displayName.isEmpty && !$0.displayPrice.isEmpty })
        for tier in DeveloperTip.allCases + [.small] {
            let product = try XCTUnwrap(store.products.first { $0.id == tier.rawValue })
            await store.purchase(product) { try await $0.purchase() }
            XCTAssertEqual(store.payment, .thanked(tier))
            store.resetFeedback()
        }
        XCTAssertEqual(session.allTransactions().count, 4)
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
        let large = try XCTUnwrap(store.products.last)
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
}
