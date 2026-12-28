import Foundation
import PrimuseKit

struct OrderedDirectoryListingItem: Sendable {
    let directory: String
    let listing: Result<[RemoteFileItem], Error>
}

extension ConnectorScanner {
    func expectedPathsForReconcile(
        entriesByParent: [String: [String: SourceSyncIndexedItem]],
        deletedStableKeys: Set<String>
    ) -> [String: Set<String>] {
        guard let confirming = connector as? any DestructiveDirectoryListingConfirmingConnector,
              confirming.requiresDestructiveDirectoryListingConfirmation else {
            return [:]
        }
        var result: [String: Set<String>] = [:]
        result.reserveCapacity(entriesByParent.count)
        for (directory, entries) in entriesByParent {
            let paths = Set(entries.compactMap { key, entry in
                deletedStableKeys.contains(key) ? nil : entry.path
            })
            if !paths.isEmpty {
                result[directory] = paths
            }
        }
        return result
    }

    private nonisolated static func listDirectoryForReconcile(
        _ directory: String,
        connector: any MusicSourceConnector,
        expectedPaths: Set<String>
    ) async throws -> [RemoteFileItem] {
        if !expectedPaths.isEmpty,
           let confirming = connector as? any DestructiveDirectoryListingConfirmingConnector,
           confirming.requiresDestructiveDirectoryListingConfirmation {
            return try await confirming.listFiles(
                at: directory,
                confirmingPreviouslyObservedPaths: expectedPaths
            )
        }
        return try await connector.listFiles(at: directory)
    }

    /// Starts a bounded-concurrency ordered prefetcher for `reconcileChangedDirectories`.
    /// Runs up to `connector.directoryListingConcurrency` listings in parallel while
    /// delivering results in exact `orderedDirectories` order so index, stable-key
    /// validation, and progress remain deterministic.
    func startOrderedDirectoryListings(
        _ orderedDirectories: [String],
        expectedPathsByDirectory: [String: Set<String>]
    ) -> (stream: BoundedAsyncChannel<OrderedDirectoryListingItem>, cancel: @Sendable () -> Void) {
        let concurrency = max(1, min(8, connector.directoryListingConcurrency))
        let listingConnector = connector
        let sourceID = self.sourceID
        let pauses = self.requestPauses
        final class TaskBox: @unchecked Sendable {
            private let lock = NSLock()
            private var task: Task<Void, Never>?
            func set(_ task: Task<Void, Never>) { lock.withLock { self.task = task } }
            func cancel() { lock.withLock { task }?.cancel() }
        }
        let taskBox = TaskBox()
        let stream = BoundedAsyncChannel<OrderedDirectoryListingItem>(capacity: concurrency) { continuation in
            let task = Task {
                defer { continuation.finish() }
                await withTaskGroup(of: (Int, Result<[RemoteFileItem], Error>).self) { group in
                    defer { group.cancelAll() }
                    var nextToSubmit = 0
                    var nextToConsume = 0
                    var ready: [Int: Result<[RemoteFileItem], Error>] = [:]

                    func submitAvailable() {
                        while nextToSubmit < orderedDirectories.count,
                              nextToSubmit - nextToConsume < concurrency,
                              !Task.isCancelled {
                            let index = nextToSubmit
                            let directory = orderedDirectories[index]
                            let expected = expectedPathsByDirectory[directory] ?? []
                            nextToSubmit += 1
                            group.addTask {
                                do {
                                    try Task.checkCancellation()
                                    let items = try await ScanRequestRetry.run(
                                        .folderListing,
                                        sourceID: sourceID,
                                        pauses: pauses
                                    ) {
                                        try await Self.listDirectoryForReconcile(
                                            directory,
                                            connector: listingConnector,
                                            expectedPaths: expected
                                        )
                                    }
                                    return (index, .success(items))
                                } catch {
                                    return (index, .failure(error))
                                }
                            }
                        }
                    }

                    submitAvailable()
                    while nextToConsume < orderedDirectories.count, !Task.isCancelled {
                        if let result = ready.removeValue(forKey: nextToConsume) {
                            let directory = orderedDirectories[nextToConsume]
                            nextToConsume += 1
                            submitAvailable()
                            do {
                                try await continuation.send(.init(directory: directory, listing: result))
                            } catch {
                                return
                            }
                            continue
                        }
                        guard let (completedIndex, listing) = await group.next() else { break }
                        ready[completedIndex] = listing
                    }
                }
            }
            taskBox.set(task)
            continuation.onTermination = { _ in
                taskBox.cancel()
            }
        }
        return (stream, { taskBox.cancel() })
    }

    func fetchSerialDirectoryListing(
        _ directory: String,
        requiresCompleteListings: Bool,
        expectedPaths: Set<String>
    ) async throws -> Result<[RemoteFileItem], Error> {
        if requiresCompleteListings,
           let budgeted = connector as? any SnapshotReconciliationBudgetConnector {
            try await budgeted.reserveSnapshotReconciliationDirectory()
        }
        let listingConnector = connector
        do {
            return .success(try await askingSource(.folderListing) {
                try await Self.listDirectoryForReconcile(
                    directory,
                    connector: listingConnector,
                    expectedPaths: expectedPaths
                )
            })
        } catch {
            return .failure(error)
        }
    }

    func handleDirectoryListing(
        _ listing: Result<[RemoteFileItem], Error>,
        directory: String,
        oldEntries: [String: SourceSyncIndexedItem],
        requiresCompleteListings: Bool,
        confirmedDeletedDirectoryPaths: Set<String>,
        deletedStableKeys: Set<String>,
        retainedMissingKeys: Set<String>
    ) throws -> [RemoteFileItem]? {
        do {
            return try listing.get()
        } catch {
            if !requiresCompleteListings,
               Self.isMissingPathError(error),
               confirmedDeletedDirectoryPaths.contains(directory) {
                return nil
            }
            let unconfirmedMissing = BaiduSnapshotDirectoryReconciliationPolicy.unconfirmedMissingKeys(
                expectedKeys: Set(oldEntries.keys), listedKeys: [],
                confirmedDeletedKeys: deletedStableKeys, retainedMissingKeys: retainedMissingKeys
            )
            guard requiresCompleteListings, Self.isMissingPathError(error) else { throw error }
            guard unconfirmedMissing.isEmpty else {
                throw ConnectorSnapshotReconciliationError.incompleteDirectory(directory, unconfirmedMissing.sorted())
            }
            return nil
        }
    }
}
