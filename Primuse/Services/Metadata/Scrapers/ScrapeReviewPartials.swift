import Foundation

/// 结果页边搜边显示时交来的一份结果（到那时为止的全部）。
typealias ScrapeReviewProgress = @Sendable (ScrapeReviewCatalog) async -> Void

/// 结果页边搜边显示：一次搜索陆续交来的结果（每份都是到那时为止的全部）先摆出第一份有内容的，
/// 之后的最多每 `interval` 并一次，免得卡片一下一下地跳；中间来的几份只取最新的那份。
/// 换了一次搜索或者搜完了就 `finish()`，之后再来的一概不管。
@MainActor
final class ScrapeReviewPartials {
    private let interval: Duration
    private let apply: @MainActor (ScrapeReviewCatalog) -> Void
    private var pending: ScrapeReviewCatalog?
    private var lastApplied: ContinuousClock.Instant?
    private var flush: Task<Void, Never>?
    private(set) var isFinished = false

    init(interval: Duration = .milliseconds(200), apply: @escaping @MainActor (ScrapeReviewCatalog) -> Void) {
        self.interval = interval
        self.apply = apply
    }

    func receive(_ snapshot: ScrapeReviewCatalog) {
        guard !isFinished, !snapshot.options.isEmpty else { return }
        pending = snapshot
        guard let lastApplied, ContinuousClock.now - lastApplied < interval else {
            drain()
            return
        }
        guard flush == nil else { return }
        let due = lastApplied + interval
        flush = Task { [weak self] in
            try? await Task.sleep(until: due, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.drain()
        }
    }

    func finish() {
        isFinished = true
        pending = nil
        flush?.cancel()
        flush = nil
    }

    private func drain() {
        flush = nil
        guard !isFinished, let snapshot = pending else { return }
        pending = nil
        lastApplied = .now
        apply(snapshot)
    }
}
