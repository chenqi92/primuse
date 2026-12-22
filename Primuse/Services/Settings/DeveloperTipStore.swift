import Foundation
import Observation
import StoreKit

enum DeveloperTip: String, CaseIterable, Sendable {
    case small = "com.welape.yuanyin.tip.small"
    case medium = "com.welape.yuanyin.tip.medium"
    case large = "com.welape.yuanyin.tip.large"
}

enum TipPayment: Equatable {
    case idle
    case purchasing(DeveloperTip)
    case pending(DeveloperTip)
    case thanked(DeveloperTip)
    case failed
    case unverified
}

@MainActor
@Observable
final class DeveloperTipStore {
    private let isEnabled: Bool
    private(set) var products: [Product] = []
    private(set) var loading = false
    private(set) var payment = TipPayment.idle
    @ObservationIgnored private var requestedProducts = false
    @ObservationIgnored private var productRequest: Task<Void, Never>?
    @ObservationIgnored private var transactionListener: Task<Void, Never>?
    @ObservationIgnored private var storefrontListener: Task<Void, Never>?

    init(isEnabled: Bool = DeveloperTipStore.enabledForBuild) {
        self.isEnabled = isEnabled
    }

    deinit {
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

    static let shared = DeveloperTipStore()

    var isAvailable: Bool { !products.isEmpty }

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
        payment = .idle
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
        if isCurrentPayment {
            payment = transaction.revocationDate == nil ? .thanked(tier) : .failed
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
