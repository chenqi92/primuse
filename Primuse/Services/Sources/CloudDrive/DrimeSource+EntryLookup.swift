import Foundation
import PrimuseKit

extension DrimeSource {
    typealias ParentLookup = @MainActor @Sendable (_ sourceID: String, _ entryID: String) -> String?

    /// 缓存和同步索引都未命中时的兜底 BFS 上限：避免单次播放/元数据读触发整盘全目录爬行。
    static let defaultMaxLookupVisitedFolders = 64
    static let defaultMaxLookupPages = 128
    /// 本机没有这首歌的目录索引（Apple TV、曲库从别的设备同步来、还没在这台上扫描过）时，翻目录是唯一找得到文件的办法，
    /// 上限放宽到一般曲库翻得完；照上面那个上限，文件夹稍多的曲库就只会得到「找不到文件」。
    static let unindexedMaxLookupVisitedFolders = 2_000
    static let unindexedMaxLookupPages = 4_000

    nonisolated static func indexedParent(of id: String, in index: SourceSyncIndex?) -> String? {
        guard let entry = index?[id] ?? index?["path:\(id)"], entry.path == id, !entry.isDirectory else { return nil }
        return DrimeAPIProtocol.normalizedEntryID(entry.parentPath)
    }

    private func walkPages(
        in folderID: String?,
        token: String,
        remainingPages: inout Int?,
        visit: ([DrimeFileEntry]) -> Bool
    ) async throws {
        var page = 1
        while true {
            try Task.checkCancellation()
            if let budget = remainingPages {
                guard budget > 0 else { return }
                remainingPages = budget - 1
            }
            let current = try await listing(in: folderID, page: page, token: token)
            let entries = current.data.filter { !$0.id.isEmpty && !$0.name.isEmpty }
            for entry in entries { entriesByID[entry.id] = entry }
            guard visit(entries), current.currentPage < current.lastPage else { return }
            guard current.currentPage >= page else { throw CloudDriveError.invalidResponse }
            page = current.currentPage + 1
        }
    }

    func fileEntries(in folderID: String?, token: String) async throws -> [DrimeFileEntry] {
        var results: [DrimeFileEntry] = []
        var unlimited: Int? = nil
        try await walkPages(in: folderID, token: token, remainingPages: &unlimited) { page in
            results.append(contentsOf: page)
            return true
        }
        return results
    }

    /// Warms `entriesByID` for a batch of file IDs by grouping them by their
    /// indexed parent folder (`parentLookup`) and listing each unique folder once.
    /// Avoids per-song listings and never triggers a full-drive BFS on cache miss.
    func prefetchMetadata(paths: [String]) async {
        guard let parentLookup else { return }
        let uncachedIDs = paths.compactMap { path -> String? in
            guard let id = DrimeAPIProtocol.normalizedEntryID(path),
                  entriesByID[id] == nil else { return nil }
            return id
        }
        guard !uncachedIDs.isEmpty else { return }

        var uniqueParents: [String] = []
        var seenParents = Set<String>()
        for id in uncachedIDs {
            guard !Task.isCancelled else { return }
            if let parent = await parentLookup(sourceID, id),
               seenParents.insert(parent).inserted {
                uniqueParents.append(parent)
            }
        }
        guard !uniqueParents.isEmpty else { return }

        let token: String
        do {
            token = try await accessToken()
        } catch {
            return
        }

        for parent in uniqueParents {
            guard !Task.isCancelled else { return }
            do {
                _ = try await fileEntries(in: parent, token: token)
            } catch let failure as HTTPResponseFailure where failure.isRateLimited || failure.statusCode == 429 {
                plog("⚠️ Drime prefetchMetadata rate-limited; stopping prefetch")
                return
            } catch CloudDriveError.rateLimited {
                plog("⚠️ Drime prefetchMetadata rate-limited; stopping prefetch")
                return
            } catch {
                guard !Task.isCancelled else { return }
                plog("⚠️ Drime prefetchMetadata failed for folder \(parent): \(error.localizedDescription)")
            }
        }
    }

    func fileEntry(
        for path: String,
        token: String,
        maxVisitedFolders: Int? = nil,
        maxPages: Int? = nil
    ) async throws -> DrimeFileEntry {
        guard let id = DrimeAPIProtocol.normalizedEntryID(path) else { throw CloudDriveError.fileNotFound(path) }
        if let entry = entriesByID[id] { return entry }

        // An index hit only narrows the search. Names, URLs and revisions must come from a live listing.
        var match: DrimeFileEntry?
        let indexedParent = await parentLookup?(sourceID, id)
        if let parent = indexedParent {
            do {
                var unlimited: Int? = nil
                try await walkPages(in: parent, token: token, remainingPages: &unlimited) { page in
                    match = page.first { $0.id == id }
                    return match == nil
                }
                if let match {
                    entriesByID[id] = match
                    return match
                }
            } catch CloudDriveError.apiError(404, _) {
                // The indexed folder may have been removed since the last scan.
            }
        }

        // Drime may return the entire media body from /file-entries/{id}. Search listings only,
        // bounded to a finite folder/page budget so cold misses never crawl an entire drive.
        let isIndexed = indexedParent != nil
        let folderLimit = max(1, maxVisitedFolders
            ?? (isIndexed ? Self.defaultMaxLookupVisitedFolders : Self.unindexedMaxLookupVisitedFolders))
        var remainingPages: Int? = max(1, maxPages
            ?? (isIndexed ? Self.defaultMaxLookupPages : Self.unindexedMaxLookupPages))
        var pendingFolderIDs: [String?] = [nil]
        var queuedFolderIDs: Set<String> = []
        var visitedFolderIDs: Set<String> = []
        var visitedCount = 0
        var index = 0
        while index < pendingFolderIDs.count, visitedCount < folderLimit, (remainingPages ?? 1) > 0 {
            try Task.checkCancellation()
            let folderID = pendingFolderIDs[index]
            index += 1
            if let folderID, !visitedFolderIDs.insert(folderID).inserted { continue }
            visitedCount += 1
            try await walkPages(in: folderID, token: token, remainingPages: &remainingPages) { page in
                match = page.first { $0.id == id }
                if match != nil { return false }
                let slotsRemaining = folderLimit - pendingFolderIDs.count
                if slotsRemaining > 0 {
                    for entry in page where entry.isDirectory {
                        guard pendingFolderIDs.count < folderLimit else { break }
                        if !visitedFolderIDs.contains(entry.id), queuedFolderIDs.insert(entry.id).inserted {
                            pendingFolderIDs.append(entry.id)
                        }
                    }
                }
                return true
            }
            if let match {
                entriesByID[id] = match
                return match
            }
        }
        throw CloudDriveError.fileNotFound(path)
    }

    func mediaURL(for path: String, token: String) async throws -> URL {
        let entry = try await resolvedFileEntry(for: path, token: token)
        guard let url = DrimeAPIProtocol.mediaURL(reference: entry.url) else {
            throw CloudDriveError.fileNotFound(path)
        }
        return url
    }

    nonisolated static func isStaleMediaURLError(_ error: Error) -> Bool {
        switch error {
        case CloudDriveError.apiError(let code, _):
            return code == 403 || code == 404 || code == 410
        case CloudDriveError.fileNotFound, CloudDriveError.permissionDenied:
            return true
        default:
            return false
        }
    }

    func fetchRangeWithStaleURLRetry(
        path: String,
        offset: Int64,
        length: Int64,
        priority: RangeFetchPriority = .userInitiated
    ) async throws -> Data {
        let token = try await accessToken()
        let entryID = DrimeAPIProtocol.normalizedEntryID(path)
        let hadCachedEntry = entryID.map { entriesByID[$0] != nil } ?? false
        func performOnce() async throws -> Data {
            let url = try await mediaURL(for: path, token: token)
            if let mediaSession {
                return try await helper.rangeRequest(
                    url: url, offset: offset, length: length,
                    accessToken: token, priority: priority, session: mediaSession
                )
            }
            return try await helper.rangeRequest(
                url: url, offset: offset, length: length,
                accessToken: token, priority: priority
            )
        }
        do {
            return try await performOnce()
        } catch {
            let mapped = Self.remapTransportError(error, permission: .fileRead)
            guard hadCachedEntry, let entryID, Self.isStaleMediaURLError(mapped) else { throw mapped }
            entriesByID.removeValue(forKey: entryID)
            do { return try await performOnce() }
            catch { throw Self.remapTransportError(error, permission: .fileRead) }
        }
    }

    func downloadLocalURLWithStaleURLRetry(for path: String) async throws -> URL {
        if helper.hasCached(path: path) { return helper.cachedURL(for: path) }
        let token = try await accessToken()
        let entryID = DrimeAPIProtocol.normalizedEntryID(path)
        let hadCachedEntry = entryID.map { entriesByID[$0] != nil } ?? false
        func performOnce() async throws -> URL {
            let url = try await mediaURL(for: path, token: token)
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 300
            if let mediaSession {
                return try await helper.downloadToCache(request: request, for: path, session: mediaSession)
            }
            return try await helper.downloadToCache(request: request, for: path)
        }
        do {
            return try await performOnce()
        } catch {
            let mapped = Self.remapTransportError(error, permission: .fileRead)
            guard hadCachedEntry, let entryID, Self.isStaleMediaURLError(mapped) else { throw mapped }
            entriesByID.removeValue(forKey: entryID)
            do { return try await performOnce() }
            catch { throw Self.remapTransportError(error, permission: .fileRead) }
        }
    }
}

/// Keep nearby listing pages for subsequent ranges, backfill batches, and adjacent tracks.
struct DrimeEntryCache {
    static let capacity = 1_024
    private var entries: [String: DrimeFileEntry] = [:]
    private var slots: [String] = []
    private var next = 0

    subscript(id: String) -> DrimeFileEntry? {
        get { entries[id] }
        set {
            guard let newValue else { removeValue(forKey: id); return }
            if entries[id] == nil {
                if slots.count < Self.capacity {
                    slots.append(id)
                } else {
                    entries.removeValue(forKey: slots[next])
                    slots[next] = id
                    next = (next + 1) % Self.capacity
                }
            }
            entries[id] = newValue
        }
    }

    mutating func removeValue(forKey id: String) {
        guard entries.removeValue(forKey: id) != nil else { return }
        slots.removeAll { $0 == id }
        next = 0
    }

    mutating func removeAll() { self = Self() }
}
