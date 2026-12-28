#if os(tvOS)
import Foundation
import PrimuseKit

struct TVRoutedDirectoryListerCandidate: Sendable {
    let kind: SourceConnectionCandidateKind
    let endpoint: SourceConnectionEndpoint?
    let lister: any TVDirectoryLister
}

/// Directory browsing is read-only, so a failed list operation can safely be
/// replayed against the next saved route without duplicating a mutation.
actor TVRoutedDirectoryLister: TVDirectoryLister {
    private let sourceID: String
    private let candidates: [TVRoutedDirectoryListerCandidate]
    private var activeIndex: Int?
    private var routeGeneration: UInt64?

    init(sourceID: String, candidates: [TVRoutedDirectoryListerCandidate]) {
        self.sourceID = sourceID
        self.candidates = candidates
    }

    nonisolated var directoryListingConcurrency: Int {
        candidates.map(\.lister.directoryListingConcurrency).min() ?? 1
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        guard candidates.isEmpty == false else { throw TVScanError.connectFailed }
        let currentGeneration = await SourceConnectionRuntime.shared.routeGeneration()
        if routeGeneration != currentGeneration {
            activeIndex = nil
            routeGeneration = currentGeneration
        }
        var lastError: Error = TVScanError.connectFailed
        let runtime = SourceConnectionRuntime.shared
        var activeKind = await runtime.preferredKind(
            for: sourceID, availableKinds: candidates.map(\.kind)
        )
        if activeIndex == nil, candidates.count > 1, candidates.contains(where: { $0.kind.isAlternative }) {
            let routes = candidates.map { SourceConnectionCandidate(kind: $0.kind, endpoint: $0.endpoint) }
            if let winner = await runtime.probeAdditionalRoutes(routes, for: sourceID) {
                activeKind = winner
            }
            try Task.checkCancellation()
        }
        let orderedIndices = candidates.indices.sorted { lhs, rhs in
            if candidates[lhs].kind == activeKind { return true }
            if candidates[rhs].kind == activeKind { return false }
            if lhs == activeIndex { return true }
            if rhs == activeIndex { return false }
            return lhs < rhs
        }

        for index in orderedIndices {
            do {
                let entries = try await candidates[index].lister.list(path)
                activeIndex = index
                await SourceConnectionRuntime.shared.record(
                    candidates[index].kind,
                    for: sourceID
                )
                return entries
            } catch where PalveniConnectRouteError.isRouteUnavailable(error) {
                continue
            } catch {
                lastError = error
                if TVSourceConnectionFailoverPolicy.abandonsStalledPrivateRoute(
                    after: error,
                    kind: candidates[index].kind,
                    hasAlternative: candidates.count > 1,
                    routeEstablished: activeIndex == index
                ) {
                    await SourceConnectionRuntime.shared.recordLocalHandshakeFailure(for: sourceID)
                    continue
                }
                guard await TVSourceConnectionFailoverPolicy.confirmsUnreachableEndpoint(
                    after: error, endpoint: candidates[index].endpoint
                ) else {
                    throw error
                }
                activeIndex = nil
                await SourceConnectionRuntime.shared.recordFailure(of: candidates[index].kind, for: sourceID)
            }
        }
        throw lastError
    }
}

extension TVSourceScanner {
    /// Upper bound on concurrent cloud-drive directory listings during tvOS scans.
    static let maximumConcurrentDirectoryListings = 4

    static func effectiveDirectoryListingConcurrency(for lister: any TVDirectoryLister) -> Int {
        max(1, min(maximumConcurrentDirectoryListings, lister.directoryListingConcurrency))
    }

    /// Selects up to `concurrency` admitted directories from the front of `queue`
    /// that can be listed concurrently without violating depth limits or already
    /// having prefetched results.
    static func selectConcurrentListingBatch(
        from queue: [DirectoryWork],
        concurrency: Int,
        maximumDepth: Int,
        alreadyPrefetched: Set<String>,
        admits: (String) -> Bool
    ) -> [DirectoryWork] {
        let limit = max(1, min(maximumConcurrentDirectoryListings, concurrency))
        guard let first = queue.first else { return [] }
        if limit == 1 { return [first] }
        var batch: [DirectoryWork] = [first]
        batch.reserveCapacity(limit)
        var seenPaths: Set<String> = [first.path]
        for work in queue.dropFirst() {
            guard batch.count < limit else { break }
            guard work.depth <= maximumDepth,
                  !alreadyPrefetched.contains(work.path),
                  admits(work.path),
                  seenPaths.insert(work.path).inserted else { continue }
            batch.append(work)
        }
        return batch
    }

    /// Lists a bounded batch of directories concurrently while preserving the
    /// input order of results so checkpointing and BFS traversal remain deterministic.
    static func listDirectoryBatch(
        _ works: [DirectoryWork],
        using lister: any TVDirectoryLister,
        concurrency: Int
    ) async -> [(work: DirectoryWork, result: Result<[TVDirEntry], any Error>)] {
        guard !works.isEmpty else { return [] }
        let effectiveConcurrency = max(1, min(maximumConcurrentDirectoryListings, concurrency))
        if works.count == 1 || effectiveConcurrency == 1 {
            var results: [(work: DirectoryWork, result: Result<[TVDirEntry], any Error>)] = []
            results.reserveCapacity(works.count)
            for work in works {
                do {
                    results.append((work, .success(try await lister.list(work.path))))
                } catch {
                    results.append((work, .failure(error)))
                }
            }
            return results
        }

        var ordered = Array<Result<[TVDirEntry], any Error>?>(repeating: nil, count: works.count)
        await withTaskGroup(of: (Int, Result<[TVDirEntry], any Error>).self) { group in
            var nextIndex = 0
            var active = 0
            while nextIndex < works.count || active > 0 {
                while active < effectiveConcurrency, nextIndex < works.count {
                    let index = nextIndex
                    let path = works[index].path
                    nextIndex += 1
                    active += 1
                    group.addTask {
                        do {
                            return (index, .success(try await lister.list(path)))
                        } catch {
                            return (index, .failure(error))
                        }
                    }
                }
                if let (index, result) = await group.next() {
                    active -= 1
                    ordered[index] = result
                }
            }
        }
        return works.enumerated().map { index, work in
            (work, ordered[index] ?? .failure(CancellationError()))
        }
    }
}
#endif
