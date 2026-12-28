import Foundation

public enum CloudIncrementalChangeLimits {
    /// Incremental sync falls back to a full scan when a single delta batch
    /// expands beyond this bound so pathological bulk restructures don't stall
    /// bounded quick-sync passes.
    public static let maximumChangedEntries = 4_096
    public static let maximumSubtreeDirectories = 4_096
}

public struct CloudIncrementalChangePlan: Sendable, Equatable {
    public var changedParentPaths: Set<String>
    public var changedSubtreeRoots: Set<String>
    public var deletedStableKeys: Set<String>
    public var requiresDeepScan: Bool

    public init(
        changedParentPaths: Set<String> = [],
        changedSubtreeRoots: Set<String> = [],
        deletedStableKeys: Set<String> = [],
        requiresDeepScan: Bool = false
    ) {
        self.changedParentPaths = changedParentPaths
        self.changedSubtreeRoots = changedSubtreeRoots
        self.deletedStableKeys = deletedStableKeys
        self.requiresDeepScan = requiresDeepScan
    }
}

/// Plans incremental Google Drive reconciliation without falling back to a full
/// tree walk on ordinary folder creates, renames, moves, or deletions.
public enum GoogleDriveIncrementalChangePlanner {
    public struct Event: Sendable, Equatable {
        public let fileID: String
        public let name: String?
        public let isFolder: Bool
        public let isRemoved: Bool
        public let parentID: String?

        public init(
            fileID: String,
            name: String? = nil,
            isFolder: Bool,
            isRemoved: Bool,
            parentID: String?
        ) {
            self.fileID = fileID
            self.name = name
            self.isFolder = isFolder
            self.isRemoved = isRemoved
            self.parentID = parentID
        }
    }

    public static func plan(
        events: [Event],
        roots: [String],
        accessMode: GoogleDrivePickerPolicy.AccessMode,
        index: SourceSyncIndex,
        resolveAncestry: @Sendable (String, Set<String>, [String: Bool]) async throws -> (inScope: Bool, updates: [String: Bool])
    ) async throws -> CloudIncrementalChangePlan {
        if accessMode == .pickedFiles {
            var changedParents: Set<String> = []
            var deletedKeys: Set<String> = []
            var liveStableKeys: Set<String> = []
            var requiresDeep = false
            for event in events {
                if event.isRemoved {
                    if let existing = index[event.fileID] {
                        deletedKeys.insert(event.fileID)
                        if let oldParent = existing.parentPath {
                            changedParents.insert(oldParent)
                        }
                    }
                    continue
                }
                deletedKeys.remove(event.fileID)
                liveStableKeys.insert(event.fileID)
                if !event.isFolder {
                    // Under `drive.file`, parent folders are not authorized and reconciling
                    // the flat authorized file list runs a single files.list pass while
                    // keeping `GoogleDrivePickedFilesRemovalPolicy` active.
                    requiresDeep = true
                }
            }
            deletedKeys.subtract(liveStableKeys)
            return CloudIncrementalChangePlan(
                changedParentPaths: changedParents,
                deletedStableKeys: deletedKeys,
                requiresDeepScan: requiresDeep
            )
        }

        let normalizedRoots = Set(roots.map { $0.isEmpty || $0 == "/" ? "root" : $0 })
        // Keep the latest state per fileID in case a single changes sweep touches
        // the same item multiple times, while still noting any folder mutated in
        // this batch so we never trust stale index ancestry for it.
        var latestByID: [String: Event] = [:]
        var orderedIDs: [String] = []
        var mutatedFolderIDs: Set<String> = []
        for event in events {
            if event.isFolder || index[event.fileID]?.isDirectory == true {
                mutatedFolderIDs.insert(event.fileID)
            }
            if latestByID.updateValue(event, forKey: event.fileID) == nil {
                orderedIDs.append(event.fileID)
            }
        }

        // Build the unmutated indexed subtree downward from selected roots so
        // mutating an ancestor (e.g. moving an artist folder out of scope)
        // automatically invalidates all of its descendants too.
        var knownUnmutatedFolders: Set<String> = normalizedRoots
        if !normalizedRoots.contains("root") {
            var childrenByParent: [String: [String]] = [:]
            for item in index.directoryItems {
                if let parent = item.parentPath {
                    childrenByParent[parent, default: []].append(item.path)
                }
            }
            var queue = Array(normalizedRoots)
            while let current = queue.popLast() {
                for child in childrenByParent[current] ?? [] where !mutatedFolderIDs.contains(child) {
                    if knownUnmutatedFolders.insert(child).inserted {
                        queue.append(child)
                    }
                }
            }
        }

        var ancestryCache: [String: Bool] = [:]
        var changedParents: Set<String> = []
        var changedSubtreeRoots: Set<String> = []
        var deletedKeys: Set<String> = []
        var liveStableKeys: Set<String> = []

        func checkParentInScope(_ parent: String) async throws -> Bool {
            if normalizedRoots.contains("root") { return true }
            if let cached = ancestryCache[parent] { return cached }
            if knownUnmutatedFolders.contains(parent) {
                ancestryCache[parent] = true
                return true
            }
            let resolved = try await resolveAncestry(parent, knownUnmutatedFolders, ancestryCache)
            for (folderID, inScope) in resolved.updates {
                ancestryCache[folderID] = inScope
            }
            ancestryCache[parent] = resolved.inScope
            return resolved.inScope
        }

        for fileID in orderedIDs {
            guard let event = latestByID[fileID] else { continue }
            let existing = index[fileID]

            if event.isRemoved {
                if let existing {
                    if existing.isDirectory, normalizedRoots.contains(fileID) {
                        return CloudIncrementalChangePlan(requiresDeepScan: true)
                    }
                    deletedKeys.insert(fileID)
                    if let oldParent = existing.parentPath {
                        changedParents.insert(oldParent)
                    }
                }
                continue
            }

            if event.isFolder, normalizedRoots.contains(fileID) {
                continue
            }

            let inScope: Bool
            if normalizedRoots.contains("root") {
                inScope = true
            } else if let parent = event.parentID {
                inScope = try await checkParentInScope(parent)
            } else {
                inScope = false
            }

            if let oldParent = existing?.parentPath {
                changedParents.insert(oldParent)
            }

            guard inScope else {
                // Item moved outside selected roots: prune it (and any subtree if folder).
                if existing != nil {
                    deletedKeys.insert(fileID)
                }
                continue
            }

            deletedKeys.remove(fileID)
            liveStableKeys.insert(fileID)

            if event.isFolder {
                if let parent = event.parentID {
                    changedParents.insert(parent)
                }
                if existing == nil {
                    // New album folder or folder moved from outside scope into scope:
                    // Drive changes.list does not emit pre-existing children on folder move,
                    // so walk just this subtree rather than the whole drive.
                    changedSubtreeRoots.insert(fileID)
                }
                ancestryCache[fileID] = true
            } else if let parent = event.parentID {
                changedParents.insert(parent)
            }

            if changedParents.count + changedSubtreeRoots.count + deletedKeys.count
                > CloudIncrementalChangeLimits.maximumChangedEntries {
                return CloudIncrementalChangePlan(requiresDeepScan: true)
            }
        }

        deletedKeys.subtract(liveStableKeys)
        return CloudIncrementalChangePlan(
            changedParentPaths: changedParents,
            changedSubtreeRoots: changedSubtreeRoots,
            deletedStableKeys: deletedKeys
        )
    }
}

/// Plans incremental OneDrive `/delta` reconciliation without falling back to a
/// full tree walk on Microsoft Graph's ancestor-folder notifications or new
/// album folders.
public enum OneDriveIncrementalChangePlanner {
    public struct Item: Sendable, Equatable {
        public let id: String
        public let name: String?
        public let isFolder: Bool
        public let isDeleted: Bool
        public let parentID: String?

        public init(
            id: String,
            name: String? = nil,
            isFolder: Bool,
            isDeleted: Bool,
            parentID: String?
        ) {
            self.id = id
            self.name = name
            self.isFolder = isFolder
            self.isDeleted = isDeleted
            self.parentID = parentID
        }
    }

    public static func plan(
        items: [Item],
        roots: [String],
        index: SourceSyncIndex
    ) -> CloudIncrementalChangePlan {
        let normalizedRoots = Set(roots.map { $0.isEmpty || $0 == "/" ? "/" : $0 })
        // Per Microsoft Graph driveItem:delta docs, keep the last occurrence of
        // each item id when the same item appears multiple times across pages.
        var latestByID: [String: Item] = [:]
        var orderedIDs: [String] = []
        for item in items {
            if latestByID.updateValue(item, forKey: item.id) == nil {
                orderedIDs.append(item.id)
            }
        }

        var changedParents: Set<String> = []
        var changedSubtreeRoots: Set<String> = []
        var deletedKeys: Set<String> = []
        var liveStableKeys: Set<String> = []

        for id in orderedIDs {
            guard let item = latestByID[id] else { continue }
            let existing = index[id]

            if item.isDeleted {
                if let existing {
                    if existing.isDirectory, normalizedRoots.contains(id) {
                        return CloudIncrementalChangePlan(requiresDeepScan: true)
                    }
                    deletedKeys.insert(id)
                    if let oldParent = existing.parentPath {
                        changedParents.insert(oldParent)
                    }
                }
                continue
            }

            deletedKeys.remove(id)
            liveStableKeys.insert(id)

            if item.isFolder {
                // Graph /delta emits the delta root itself (with nil parentReference.id
                // or id == selected root) on virtually every change. Ignore root noise.
                if normalizedRoots.contains(id) || (normalizedRoots.contains("/") && item.parentID == nil) {
                    continue
                }
                if let existing {
                    // Graph /delta emits every ancestor folder with bumped mtime/childCount
                    // whenever any nested file changes. Only list parents when the folder
                    // itself moved or was renamed.
                    let parentChanged = item.parentID != nil && existing.parentPath != item.parentID
                    let nameChanged = item.name != nil && existing.displayName != item.name
                    if parentChanged || nameChanged {
                        if let oldParent = existing.parentPath {
                            changedParents.insert(oldParent)
                        }
                        if let newParent = item.parentID {
                            changedParents.insert(newParent)
                        }
                    }
                } else {
                    if let parent = item.parentID {
                        changedParents.insert(parent)
                    }
                    changedSubtreeRoots.insert(id)
                }
            } else {
                if let oldParent = existing?.parentPath {
                    changedParents.insert(oldParent)
                }
                if let parent = item.parentID {
                    changedParents.insert(parent)
                }
            }

            if changedParents.count + changedSubtreeRoots.count + deletedKeys.count
                > CloudIncrementalChangeLimits.maximumChangedEntries {
                return CloudIncrementalChangePlan(requiresDeepScan: true)
            }
        }

        deletedKeys.subtract(liveStableKeys)
        return CloudIncrementalChangePlan(
            changedParentPaths: changedParents,
            changedSubtreeRoots: changedSubtreeRoots,
            deletedStableKeys: deletedKeys
        )
    }
}

/// Plans incremental Dropbox `/files/list_folder/continue` reconciliation:
/// handles folder creations/moves incrementally and resolves deletions in a
/// single streaming pass over `SourceSyncIndex` (avoiding O(D * N) scans).
public enum DropboxIncrementalChangePlanner {
    public enum Tag: Sendable, Equatable {
        case file
        case folder
        case deleted
        case other
    }

    public struct Entry: Sendable, Equatable {
        public let tag: Tag
        public let displayPath: String?
        public let providerID: String?

        public init(tag: Tag, displayPath: String?, providerID: String? = nil) {
            self.tag = tag
            self.displayPath = displayPath
            self.providerID = providerID
        }
    }

    public static func plan(
        entries: [Entry],
        roots: [String],
        index: SourceSyncIndex
    ) -> CloudIncrementalChangePlan {
        let normalizedRoots = Set(roots.map { $0.isEmpty ? "/" : $0 })
        let directoryLookup = SourceSyncCaseInsensitiveDirectoryLookup(index: index, roots: roots)
        var changedParents: Set<String> = []
        var changedSubtreeRoots: Set<String> = []
        var deletedKeys: Set<String> = []
        var liveStableKeys: Set<String> = []
        var liveFolderLowerPaths: Set<String> = []
        var deletedDisplayPathsByLower: [String: String] = [:]

        for entry in entries {
            switch entry.tag {
            case .folder:
                guard let displayPath = entry.displayPath, !displayPath.isEmpty else {
                    return CloudIncrementalChangePlan(requiresDeepScan: true)
                }
                let canonicalPath = directoryLookup.canonicalPath(for: displayPath)
                liveFolderLowerPaths.insert(canonicalPath.lowercased())
                let isSelectedRoot = normalizedRoots.contains {
                    $0.caseInsensitiveCompare(canonicalPath) == .orderedSame
                }
                if let providerID = entry.providerID {
                    deletedKeys.remove(providerID)
                    liveStableKeys.insert(providerID)
                }
                if !isSelectedRoot {
                    let oldEntry = entry.providerID.flatMap { index[$0] }
                    let rawParent = (canonicalPath as NSString).deletingLastPathComponent
                    let parent = directoryLookup.canonicalPath(
                        for: rawParent.isEmpty ? "/" : rawParent,
                        fallback: oldEntry?.parentPath
                    )
                    changedParents.insert(parent)
                    if let oldParent = oldEntry?.parentPath {
                        let canonicalOldParent = directoryLookup.canonicalPath(for: oldParent)
                        if canonicalOldParent != parent {
                            changedParents.insert(canonicalOldParent)
                        }
                    }
                    if oldEntry == nil
                        || oldEntry?.path.caseInsensitiveCompare(canonicalPath) != .orderedSame {
                        changedSubtreeRoots.insert(canonicalPath)
                    } else {
                        changedParents.insert(canonicalPath)
                    }
                }
            case .deleted:
                guard let displayPath = entry.displayPath, !displayPath.isEmpty else {
                    return CloudIncrementalChangePlan(requiresDeepScan: true)
                }
                let lower = directoryLookup.canonicalPath(for: displayPath).lowercased()
                liveFolderLowerPaths.remove(lower)
                deletedDisplayPathsByLower[lower] = displayPath
            case .file:
                guard let displayPath = entry.displayPath, !displayPath.isEmpty else { continue }
                if let providerID = entry.providerID {
                    deletedKeys.remove(providerID)
                    liveStableKeys.insert(providerID)
                }
                let oldParent = entry.providerID.flatMap { index[$0]?.parentPath }
                let rawParent = (displayPath as NSString).deletingLastPathComponent
                let parent = directoryLookup.canonicalPath(
                    for: rawParent.isEmpty ? "/" : rawParent,
                    fallback: oldParent
                )
                changedParents.insert(parent)
                if let oldParent {
                    let canonicalOldParent = directoryLookup.canonicalPath(for: oldParent)
                    if canonicalOldParent != parent {
                        changedParents.insert(canonicalOldParent)
                    }
                }
            case .other:
                continue
            }

            if changedParents.count + changedSubtreeRoots.count + deletedDisplayPathsByLower.count
                > CloudIncrementalChangeLimits.maximumChangedEntries {
                return CloudIncrementalChangePlan(requiresDeepScan: true)
            }
        }

        if !deletedDisplayPathsByLower.isEmpty {
            var matchedLowerPaths: Set<String> = []
            for (key, value) in index {
                let lower = value.path.lowercased()
                guard deletedDisplayPathsByLower[lower] != nil else { continue }
                matchedLowerPaths.insert(lower)
                if value.isDirectory, normalizedRoots.contains(where: { $0.caseInsensitiveCompare(value.path) == .orderedSame }) {
                    return CloudIncrementalChangePlan(requiresDeepScan: true)
                }
                deletedKeys.insert(key)
                if let parent = value.parentPath {
                    changedParents.insert(directoryLookup.canonicalPath(for: parent))
                }
            }
            func isUnderDeletedPath(_ path: String) -> Bool {
                let lower = path.lowercased()
                if liveFolderLowerPaths.contains(lower) { return false }
                if deletedDisplayPathsByLower[lower] != nil { return true }
                var current = (path as NSString).deletingLastPathComponent
                while !current.isEmpty && current != "/" {
                    let ancestorLower = current.lowercased()
                    if liveFolderLowerPaths.contains(ancestorLower) { return false }
                    if deletedDisplayPathsByLower[ancestorLower] != nil { return true }
                    let next = (current as NSString).deletingLastPathComponent
                    if next == current { break }
                    current = next
                }
                return false
            }
            for (lower, displayPath) in deletedDisplayPathsByLower where !matchedLowerPaths.contains(lower) {
                let rawParent = (displayPath as NSString).deletingLastPathComponent
                let canonicalParent = directoryLookup.canonicalPath(for: rawParent.isEmpty ? "/" : rawParent)
                if !isUnderDeletedPath(canonicalParent) {
                    changedParents.insert(canonicalParent)
                }
            }
            changedParents = changedParents.filter { !isUnderDeletedPath($0) }
            changedSubtreeRoots = changedSubtreeRoots.filter { !isUnderDeletedPath($0) }
        }

        deletedKeys.subtract(liveStableKeys)
        if changedParents.count + changedSubtreeRoots.count + deletedKeys.count
            > CloudIncrementalChangeLimits.maximumChangedEntries {
            return CloudIncrementalChangePlan(requiresDeepScan: true)
        }
        return CloudIncrementalChangePlan(
            changedParentPaths: changedParents,
            changedSubtreeRoots: changedSubtreeRoots,
            deletedStableKeys: deletedKeys
        )
    }
}
