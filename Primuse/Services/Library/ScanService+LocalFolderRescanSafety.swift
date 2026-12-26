import Darwin
import Foundation
import PrimuseKit

struct LocalFolderRescanRootSnapshot: Sendable, Equatable {
    let exists: Bool
    let isDirectory: Bool
    let isEmptyDirectory: Bool
    let deviceID: dev_t
    let inode: ino_t
    let isMountPoint: Bool

    init(
        exists: Bool,
        isDirectory: Bool,
        isEmptyDirectory: Bool,
        deviceID: dev_t = 0,
        inode: ino_t = 0,
        isMountPoint: Bool = false
    ) {
        self.exists = exists
        self.isDirectory = isDirectory
        self.isEmptyDirectory = isEmptyDirectory
        self.deviceID = deviceID
        self.inode = inode
        self.isMountPoint = isMountPoint
    }

    static func capture(at url: URL) -> Self {
        let path = url.path
        var info = Darwin.stat()
        guard fstatat(AT_FDCWD, path, &info, 0) == 0 else {
            return Self(exists: false, isDirectory: false, isEmptyDirectory: false)
        }
        let isDir = (info.st_mode & S_IFMT) == S_IFDIR
        guard isDir else {
            return Self(
                exists: true,
                isDirectory: false,
                isEmptyDirectory: false,
                deviceID: info.st_dev,
                inode: info.st_ino
            )
        }
        var parentInfo = Darwin.stat()
        let parentPath = url.deletingLastPathComponent().path
        let isMount = fstatat(AT_FDCWD, parentPath, &parentInfo, 0) == 0 && parentInfo.st_dev != info.st_dev
        let isEmpty = Self.directoryHasNoVisibleEntries(atPath: path)
        return Self(
            exists: true,
            isDirectory: true,
            isEmptyDirectory: isEmpty,
            deviceID: info.st_dev,
            inode: info.st_ino,
            isMountPoint: isMount
        )
    }

    private static func directoryHasNoVisibleEntries(atPath path: String) -> Bool {
        guard let dir = Darwin.opendir(path) else { return true }
        defer { Darwin.closedir(dir) }
        while let entry = Darwin.readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." || name == ".DS_Store" { continue }
            return false
        }
        return true
    }
}

enum LocalFolderRescanSafety {
    static let emptySubtreeSuppressionFloor = 4

    /// Guards single-shot `performFolderRescan` against wiping songs when an
    /// external drive or child mountpoint (`~/Music/NAS`) disconnects or swaps
    /// mounts (`ARCHITECTURE.md` §4). Defer mass disappearances to full-source
    /// multi-witness deletion confirmation.
    static func shouldSuppressSingleShotPrune(
        priorScopedCount: Int,
        visitedCount: Int,
        removedCount: Int,
        preSnapshots: [String: LocalFolderRescanRootSnapshot],
        postSnapshots: [String: LocalFolderRescanRootSnapshot]
    ) -> Bool {
        guard priorScopedCount > 0, removedCount > 0 else { return false }
        if visitedCount == 0,
           priorScopedCount >= emptySubtreeSuppressionFloor {
            return true
        }
        for (root, pre) in preSnapshots {
            guard pre.exists, pre.isDirectory,
                  let post = postSnapshots[root],
                  post.exists, post.isDirectory else {
                return true
            }
            if pre.deviceID != post.deviceID || pre.inode != post.inode {
                return true
            }
        }
        let lostAtLeastHalf = removedCount * 2 >= priorScopedCount
        if lostAtLeastHalf,
           postSnapshots.values.contains(where: {
               $0.isMountPoint
                   || ($0.isEmptyDirectory && priorScopedCount >= ServerCatalogDeletionConfirmationPolicy.massDisappearanceFloor)
           }) {
            return true
        }
        if removedCount >= ServerCatalogDeletionConfirmationPolicy.massDisappearanceFloor,
           Double(removedCount) >= Double(priorScopedCount) * ServerCatalogDeletionConfirmationPolicy.massDisappearanceRatio {
            return true
        }
        return false
    }
}

extension ScanService {
    @concurrent
    nonisolated static func scanLocalSubtreeSafely(
        _ local: LocalFileSource,
        roots: Set<String>,
        existingCatalog: ScanExistingSongsFromCatalog,
        state: SourceSyncState,
        epoch: Int64,
        scanStartedAt: Date
    ) async throws -> (upserts: [Song], removedIDs: Set<String>, index: SourceSyncIndex, suppressedMassPrune: Bool) {
        func isInScope(_ path: String) -> Bool {
            roots.contains { SourceDirectorySelectionPolicy.covers($0, path, for: .local) }
        }
        try await local.connect()
        let orderedRoots = roots.sorted()
        var preSnapshots: [String: LocalFolderRescanRootSnapshot] = [:]
        for root in orderedRoots {
            if let rootURL = try? await local.localURL(for: root) {
                preSnapshots[root] = LocalFolderRescanRootSnapshot.capture(at: rootURL)
            } else {
                preSnapshots[root] = LocalFolderRescanRootSnapshot(exists: false, isDirectory: false, isEmptyDirectory: false)
            }
        }

        var priorScopedIDs: Set<String> = []
        for pos in existingCatalog.start.ids.indices where existingCatalog.start.isLibraryRow(at: pos) {
            if isInScope(existingCatalog.start.paths[pos]) {
                priorScopedIDs.insert(existingCatalog.start.ids[pos])
            }
        }
        var visited: [Song] = []
        var visitedIDs: Set<String> = []
        var upserts: [Song] = []
        for root in orderedRoots {
            let stream = try await local.scanSongs(from: root, existingCatalog: existingCatalog, scanStartedAt: scanStartedAt)
            for try await row in stream {
                try Task.checkCancellation()
                var song = row.song
                guard isInScope(song.filePath) else { continue }
                if row.titleMetadataInspected, !song.isCueTrack, song.fileFormat != .flac,
                   let url = try? await local.localURL(for: song.filePath),
                   let slices = BoundedLocalTagSliceReader.readSlices(from: url),
                   let parsed = EmbeddedTagMetadataParser.parse(
                       head: slices.head,
                       tail: slices.tail,
                       fileExtension: url.pathExtension.isEmpty ? song.fileFormat.rawValue : url.pathExtension
                   ) {
                    song.comment = song.comment ?? parsed.comment; song.mood = song.mood ?? parsed.mood
                    song.language = song.language ?? parsed.language; song.composer = song.composer ?? parsed.composer
                    song.bpm = song.bpm ?? parsed.bpm
                }
                let old = priorScopedIDs.contains(song.id) ? existingCatalog.startSong(song.id) : nil
                if let old {
                    song.contentMetadata = SongContentMetadata.merging(previous: old.contentMetadata, incoming: song.contentMetadata)
                    song = SongUserMetadataPolicy.preservingUserEdits(from: old, in: song)
                    song.dateAdded = old.dateAdded
                }
                visited.append(song); visitedIDs.insert(song.id)
                if old != song { upserts.append(song) }
            }
        }
        try existingCatalog.checkFailure()

        var postSnapshots: [String: LocalFolderRescanRootSnapshot] = [:]
        for root in orderedRoots {
            if let rootURL = try? await local.localURL(for: root) {
                postSnapshots[root] = LocalFolderRescanRootSnapshot.capture(at: rootURL)
            } else {
                postSnapshots[root] = LocalFolderRescanRootSnapshot(exists: false, isDirectory: false, isEmptyDirectory: false)
            }
        }

        let rawRemovedIDs = priorScopedIDs.subtracting(visitedIDs)
        if LocalFolderRescanSafety.shouldSuppressSingleShotPrune(
            priorScopedCount: priorScopedIDs.count,
            visitedCount: visitedIDs.count,
            removedCount: rawRemovedIDs.count,
            preSnapshots: preSnapshots,
            postSnapshots: postSnapshots
        ) {
            plog("⏸ Local folder rescan suppressed single-shot prune of \(rawRemovedIDs.count)/\(priorScopedIDs.count) song(s); deferring to full-source confirmation")
            return (upserts, [], state.index, true)
        }

        var rebuilt = state
        for entry in state.index.values where isInScope(entry.path) && !(entry.isDirectory && roots.contains(entry.path)) {
            rebuilt.index[entry.stableKey] = nil
        }
        rebuilt.scanEpoch = epoch
        let index = restoringLegacyPathIndex(
            base: rebuilt,
            sourceID: state.sourceID,
            scopeFingerprint: state.scopeFingerprint,
            identityScopeFingerprint: state.identityScopeFingerprint ?? state.scopeFingerprint,
            songs: visited,
            directories: orderedRoots
        )
        return (upserts, rawRemovedIDs, index?.index ?? rebuilt.index, false)
    }
}
