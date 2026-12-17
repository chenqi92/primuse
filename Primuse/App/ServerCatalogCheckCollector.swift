import Foundation

/// Gathers the answers of a pull to refresh's parallel checks, and lets the
/// caller stop waiting at a deadline while the checks themselves carry on.
@MainActor
final class ServerCatalogCheckCollector {
    private let expected: Int
    private var outcomes: [String: ServerCatalogAutoRefreshCoordinator.CheckOutcome] = [:]
    private var isFinished = false
    private var continuation: CheckedContinuation<
        [String: ServerCatalogAutoRefreshCoordinator.CheckOutcome],
        Never
    >?

    init(expected: Int) {
        self.expected = expected
    }

    func record(
        _ outcome: ServerCatalogAutoRefreshCoordinator.CheckOutcome,
        for sourceID: String
    ) {
        guard !isFinished else { return }
        outcomes[sourceID] = outcome
        if outcomes.count >= expected { finish() }
    }

    func finish() {
        guard !isFinished else { return }
        isFinished = true
        continuation?.resume(returning: outcomes)
        continuation = nil
    }

    func wait() async -> [String: ServerCatalogAutoRefreshCoordinator.CheckOutcome] {
        if isFinished { return outcomes }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }
}
