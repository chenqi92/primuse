import Foundation
import PrimuseKit

extension DrimeSource {
    typealias ParentLookup = @MainActor @Sendable (_ sourceID: String, _ entryID: String) -> String?

    nonisolated static func indexedParent(of id: String, in index: SourceSyncIndex?) -> String? {
        guard let entry = index?[id] ?? index?["path:\(id)"], entry.path == id, !entry.isDirectory else { return nil }
        return DrimeAPIProtocol.normalizedEntryID(entry.parentPath)
    }

    private func walkPages(in folderID: String?, token: String, visit: ([DrimeFileEntry]) -> Bool) async throws {
        var page = 1
        while true {
            try Task.checkCancellation()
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
        try await walkPages(in: folderID, token: token) { page in
            results.append(contentsOf: page)
            return true
        }
        return results
    }

    func fileEntry(for path: String, token: String) async throws -> DrimeFileEntry {
        guard let id = DrimeAPIProtocol.normalizedEntryID(path) else { throw CloudDriveError.fileNotFound(path) }
        if let entry = entriesByID[id] { return entry }

        // An index hit only narrows the search. Names, URLs and revisions must come from a live listing.
        var match: DrimeFileEntry?
        if let parent = await parentLookup?(sourceID, id) {
            do {
                try await walkPages(in: parent, token: token) { page in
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

        // Drime may return the entire media body from /file-entries/{id}. Search listings only.
        var pendingFolderIDs: [String?] = [nil]
        var visitedFolderIDs: Set<String> = []
        var index = 0
        while index < pendingFolderIDs.count {
            let folderID = pendingFolderIDs[index]
            index += 1
            if let folderID, !visitedFolderIDs.insert(folderID).inserted { continue }
            try await walkPages(in: folderID, token: token) { page in
                match = page.first { $0.id == id }
                if match != nil { return false }
                pendingFolderIDs.append(contentsOf: page.lazy.filter(\.isDirectory).map { Optional($0.id) })
                return true
            }
            if let match {
                entriesByID[id] = match
                return match
            }
        }
        throw CloudDriveError.fileNotFound(path)
    }
}

/// Keep a few nearby listing pages for subsequent ranges and adjacent tracks.
struct DrimeEntryCache {
    static let capacity = 3 * DrimeAPIProtocol.defaultPageSize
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
