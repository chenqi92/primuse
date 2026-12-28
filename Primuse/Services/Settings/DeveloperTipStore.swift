import Foundation
import Observation
import PrimuseKit
import StoreKit

typealias DeveloperTip = DeveloperTipTier

enum TipPayment: Equatable {
    case idle
    case purchasing(DeveloperTip)
    case pending(DeveloperTip)
    case thanked(DeveloperTip)
    case failed
    case unverified
}

struct DeveloperTipTestFlightProbe: Sendable {
    var isLocalTestFlightSandbox: @Sendable () async -> Bool
    var remoteTestFlightOnlyBuild: @Sendable () async -> Bool?

    static let live = DeveloperTipTestFlightProbe(
        isLocalTestFlightSandbox: {
            let isCandidate = await MainActor.run { Bundle.main.isTestFlightInstall }
            guard isCandidate,
                  case .verified(let appTransaction) = try? await AppTransaction.shared else {
                return false
            }
            return appTransaction.environment == .sandbox
        },
        remoteTestFlightOnlyBuild: {
            let (client, build) = await MainActor.run {
                (PalveniDiagnosticsClient.configured(), Bundle.main.appBuildNumber)
            }
            guard let client else { return nil }
            return await client.testFlightOnlyBuild(build: build)
        }
    )
}

@MainActor
@Observable
final class DeveloperTipStore {
    private let isEnabled: Bool
    @ObservationIgnored private let testFlightProbe: DeveloperTipTestFlightProbe
    @ObservationIgnored private let badgeDefaults: UserDefaults?
    @ObservationIgnored private let cloudSync: CloudKVSSync?
    @ObservationIgnored private let syncsBadgesWithCloud: Bool
    @ObservationIgnored private let reconcilesHistoryOnStart: Bool
    @ObservationIgnored private let countsAsProduction: @Sendable (StoreKit.Transaction) -> Bool
    private(set) var products: [Product] = []
    private(set) var loading = false
    private(set) var payment = TipPayment.idle
    private(set) var isLocalTestFlightSandbox = false
    private(set) var remoteTestFlightOnlyBuild: Bool?
    private(set) var lastThankedWasNonProduction = false
    private(set) var badgeLedger = DeveloperTipBadgeLedger()
    private(set) var newlyUnlockedBadge: DeveloperTipBadge?
    @ObservationIgnored private var isRegisteredWithCloud = false
    @ObservationIgnored private var checkedLocalTestFlight = false
    @ObservationIgnored private var testFlightNoticeTask: Task<Void, Never>?
    @ObservationIgnored private var historyReconcileTask: Task<Void, Never>?
    @ObservationIgnored private var requestedProducts = false
    @ObservationIgnored private var productRequest: Task<Void, Never>?
    @ObservationIgnored private var transactionListener: Task<Void, Never>?
    @ObservationIgnored private var storefrontListener: Task<Void, Never>?

    init(
        isEnabled: Bool = DeveloperTipStore.enabledForBuild,
        testFlightProbe: DeveloperTipTestFlightProbe = .live,
        badgeDefaults: UserDefaults? = nil,
        cloudSync: CloudKVSSync? = nil,
        syncsBadgesWithCloud: Bool = false,
        reconcilesHistoryOnStart: Bool = false,
        countsAsProduction: @escaping @Sendable (StoreKit.Transaction) -> Bool = { $0.environment == .production }
    ) {
        self.isEnabled = isEnabled
        self.testFlightProbe = testFlightProbe
        self.badgeDefaults = badgeDefaults
        self.cloudSync = cloudSync
        self.syncsBadgesWithCloud = syncsBadgesWithCloud
        self.reconcilesHistoryOnStart = reconcilesHistoryOnStart
        self.countsAsProduction = countsAsProduction
        if let local = DeveloperTipBadgeLedger.decode(badgeDefaults?.data(forKey: DeveloperTipBadgeLedger.localStorageKey)) {
            self.badgeLedger = local
        }
        if syncsBadgesWithCloud, let cloudSync {
            cloudSync.registerMerging(key: DeveloperTipBadgeLedger.cloudStorageKey) { [weak self] in
                guard let self else { return }
                if self.isRegisteredWithCloud {
                    self.mergeCloudBadges()
                } else {
                    Task { @MainActor [weak self] in self?.mergeCloudBadges() }
                }
            }
            self.isRegisteredWithCloud = true
        }
    }

    deinit {
        testFlightNoticeTask?.cancel()
        historyReconcileTask?.cancel()
        productRequest?.cancel()
        transactionListener?.cancel()
        storefrontListener?.cancel()
    }
}

extension DeveloperTipStore {
    // Apple 审核也会使用沙盒，不能按收据环境屏蔽购买。
    #if DEBUG || PRIMUSE_ENABLE_TIPS
    nonisolated static let enabledForBuild = true
    #else
    nonisolated static let enabledForBuild = false
    #endif

    static let shared = DeveloperTipStore(
        badgeDefaults: .standard,
        cloudSync: .shared,
        syncsBadgesWithCloud: true,
        reconcilesHistoryOnStart: true
    )

    var isAvailable: Bool { !products.isEmpty }

    func showsTestFlightNotice(quotaOverview: BuiltInAIQuotaOverview? = nil) -> Bool {
        TestFlightPurchaseNoticePolicy.shouldShowNotice(
            isLocalTestFlightSandbox: isLocalTestFlightSandbox,
            remoteTestFlightOnlyBuild: remoteTestFlightOnlyBuild,
            quotaConfirmsTestFlight: quotaOverview?.confirmsTestFlightChannel == true
        )
    }

    func showsTestFlightThankYou(quotaOverview: BuiltInAIQuotaOverview? = nil) -> Bool {
        lastThankedWasNonProduction && showsTestFlightNotice(quotaOverview: quotaOverview)
    }

    func refreshTestFlightNotice() async {
        guard isEnabled else { return }
        if checkedLocalTestFlight && (!isLocalTestFlightSandbox || remoteTestFlightOnlyBuild != nil) {
            return
        }
        if testFlightNoticeTask == nil {
            let probe = testFlightProbe
            let alreadyCheckedLocal = checkedLocalTestFlight
            let cachedLocal = isLocalTestFlightSandbox
            testFlightNoticeTask = Task { [weak self] in
                let local = alreadyCheckedLocal ? cachedLocal : await probe.isLocalTestFlightSandbox()
                guard let self, !Task.isCancelled else { return }
                self.checkedLocalTestFlight = true
                self.isLocalTestFlightSandbox = local
                if local {
                    let remote = await probe.remoteTestFlightOnlyBuild()
                    guard !Task.isCancelled else { return }
                    self.remoteTestFlightOnlyBuild = remote
                }
                self.testFlightNoticeTask = nil
            }
        }
        while let task = testFlightNoticeTask {
            await task.value
        }
    }

    func start() {
        guard isEnabled, transactionListener == nil else { return }
        #if DEBUG
        // 宿主单测自行建立 SKTestSession，避免共享监听器抢先连接商店或完成测试交易。
        if self === Self.shared && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
        #endif
        // 启动时接收未完成的交易和延迟批准的购买。其他商品交给各自的处理方。
        transactionListener = Task { [weak self] in
            for await result in StoreKit.Transaction.updates {
                guard let self, !Task.isCancelled else { return }
                await self.receive(result)
            }
        }
        storefrontListener = Task { [weak self] in
            for await _ in Storefront.updates {
                guard let self, !Task.isCancelled else { return }
                guard self.requestedProducts else { continue }
                self.productRequest?.cancel()
                self.productRequest = nil
                self.products = []
                self.beginLoading()
            }
        }
        if reconcilesHistoryOnStart, historyReconcileTask == nil {
            historyReconcileTask = Task { [weak self] in
                await self?.reconcileHistoricalTransactions()
            }
        }
    }

    func refresh() async {
        guard isEnabled else { return }
        if productRequest == nil { beginLoading() }
        // 切换商店可能会替换正在等待的请求，必须等到新商店的价格也已就绪。
        while let request = productRequest {
            await request.value
        }
    }

    private func beginLoading() {
        requestedProducts = true
        loading = true
        productRequest = Task { [weak self] in
            let fetched = AppStore.canMakePayments
                ? try? await Product.products(for: DeveloperTip.allCases.map(\.rawValue))
                : nil
            guard let self, !Task.isCancelled else { return }
            self.products = DeveloperTip.allCases.compactMap { tier in
                fetched?.first { $0.id == tier.rawValue && $0.type == .consumable }
            }
            self.loading = false
            self.productRequest = nil
        }
    }

    func purchase(
        _ product: Product,
        using action: @MainActor (Product) async throws -> Product.PurchaseResult
    ) async {
        guard isEnabled, !loading, payment == .idle || payment == .failed,
              let tier = DeveloperTip(rawValue: product.id),
              let current = products.first(where: { $0.id == product.id }),
              current.displayPrice == product.displayPrice,
              current.priceFormatStyle.currencyCode == product.priceFormatStyle.currencyCode,
              AppStore.canMakePayments else { return }
        lastThankedWasNonProduction = false
        newlyUnlockedBadge = nil
        payment = .purchasing(tier)
        do {
            switch try await action(current) {
            case .success(let result):
                await receive(result, expected: tier)
            case .userCancelled: payment = .idle
            case .pending: payment = .pending(tier)
            @unknown default: payment = .failed
            }
        } catch StoreKitError.userCancelled {
            payment = .idle
        } catch {
            payment = .failed
        }
    }

    func resetFeedback() {
        if case .purchasing = payment { return }
        lastThankedWasNonProduction = false
        newlyUnlockedBadge = nil
        payment = .idle
    }

    func mergeCloudBadges() {
        let remote = DeveloperTipBadgeLedger.decode(
            badgeDefaults?.data(forKey: DeveloperTipBadgeLedger.cloudStorageKey)
        ) ?? DeveloperTipBadgeLedger()
        let merged = badgeLedger.merging(remote)
        if merged != badgeLedger {
            badgeLedger = merged
            persistLocalBadgeLedger()
        }
        let snapshot = merged.cloudSnapshot
        guard syncsBadgesWithCloud,
              let cloudSync,
              let badgeDefaults,
              snapshot != remote,
              let data = snapshot.encoded() else { return }
        badgeDefaults.set(data, forKey: DeveloperTipBadgeLedger.cloudStorageKey)
        cloudSync.markChanged(key: DeveloperTipBadgeLedger.cloudStorageKey)
    }

    private func persistLocalBadgeLedger() {
        guard let badgeDefaults, let data = badgeLedger.encoded() else { return }
        badgeDefaults.set(data, forKey: DeveloperTipBadgeLedger.localStorageKey)
    }

    private func persistBadgeChanges() {
        persistLocalBadgeLedger()
        if syncsBadgesWithCloud { mergeCloudBadges() }
    }

    // 枚举期间可能有付款或 iCloud 回调，结束时和最新账本合并，只落盘一次。
    func reconcileHistoricalTransactions() async {
        var history = DeveloperTipBadgeLedger()
        for await result in StoreKit.Transaction.all {
            guard !Task.isCancelled else { return }
            guard case .verified(let transaction) = result,
                  transaction.productType == .consumable,
                  DeveloperTip(rawValue: transaction.productID) != nil,
                  countsAsProduction(transaction) else { continue }
            history.recordProductionTip(transaction)
        }
        let merged = badgeLedger.merging(history)
        guard merged != badgeLedger else { return }
        badgeLedger = merged
        persistBadgeChanges()
    }

    private func receive(_ result: VerificationResult<StoreKit.Transaction>, expected: DeveloperTip? = nil) async {
        guard case .verified(let transaction) = result,
              let tier = DeveloperTip(rawValue: transaction.productID),
              expected == nil || tier == expected,
              transaction.productType == .consumable else {
            if expected != nil { payment = .unverified }
            return
        }
        let isCurrentPayment = expected == tier || payment == .pending(tier)
        if countsAsProduction(transaction) {
            if badgeLedger.recordProductionTip(transaction) { persistBadgeChanges() }
            if isCurrentPayment, badgeLedger.records[transaction.id] != nil,
               badgeLedger.summary[tier.badge].count == 1 {
                newlyUnlockedBadge = tier.badge
            }
        }
        if isCurrentPayment {
            if transaction.revocationDate == nil {
                lastThankedWasNonProduction = transaction.environment != .production
                payment = .thanked(tier)
            } else {
                lastThankedWasNonProduction = false
                newlyUnlockedBadge = nil
                payment = .failed
            }
        }
        await transaction.finish()
        // 连续打赏时，刚确认的交易仍可能留在未完成列表。只为同一笔已验证交易补一次结束确认。
        guard isCurrentPayment else { return }
        for await item in StoreKit.Transaction.unfinished {
            guard case .verified(let remaining) = item,
                  remaining.id == transaction.id, remaining.productID == transaction.productID,
                  remaining.productType == .consumable else { continue }
            await remaining.finish()
            break
        }
    }
}

private extension DeveloperTipBadgeLedger {
    @discardableResult
    mutating func recordProductionTip(_ transaction: StoreKit.Transaction) -> Bool {
        recordVerifiedTransaction(
            id: transaction.id,
            productID: transaction.productID,
            purchasedAt: Int64(transaction.purchaseDate.timeIntervalSince1970),
            isProductionEnvironment: true,
            isRevoked: transaction.revocationDate != nil,
            amount: DeveloperTipAmount(price: transaction.price, currency: transaction.currency?.identifier)
        )
    }
}
