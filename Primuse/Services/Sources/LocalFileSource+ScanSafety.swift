import CryptoKit
import Darwin
import Foundation
import PrimuseKit

/// Captures mount device/inode/volume identity before enumerating a local folder
/// so mid-scan drive disconnects or submount drops throw `SourceError.pathNotFound`
/// instead of returning a truncated authoritative file list (`EXT-P0-1`).
struct VolumeMountSnapshot: Sendable, Equatable {
    let rootPath: String
    let device: dev_t
    let inode: ino_t
    let volumeIdentifierArchive: Data?

    init(capturing url: URL) throws {
        let target = url.resolvingSymlinksInPath()
        let probePath = FileManager.default.fileExists(atPath: target.path) ? target.path : url.path
        var info = stat()
        guard stat(probePath, &info) == 0 else { throw SourceError.pathNotFound(url.path) }
        self.rootPath = probePath
        self.device = info.st_dev
        self.inode = info.st_ino
        self.volumeIdentifierArchive = Self.archivedVolumeIdentifier(atPath: probePath)
    }

    func isUnchanged() -> Bool {
        var info = stat()
        guard stat(rootPath, &info) == 0, info.st_dev == device, info.st_ino == inode else { return false }
        if let expected = volumeIdentifierArchive {
            guard let current = Self.archivedVolumeIdentifier(atPath: rootPath), current == expected else { return false }
        }
        return true
    }

    func verifyUnchanged(reportedPath: String? = nil) throws {
        guard isUnchanged() else { throw SourceError.pathNotFound(reportedPath ?? rootPath) }
    }

    static func isVolumeDisconnectOrIOError(_ error: Error) -> Bool {
        guard let posix = extractPOSIXCode(from: error as NSError) else { return false }
        let fatalCodes: Set<Int32> = [
            EIO, ENXIO, ETIMEDOUT, ENODEV, ESTALE, ENOTCONN, EHOSTDOWN, EHOSTUNREACH, ENETDOWN, ENETUNREACH, EBADF,
        ]
        return fatalCodes.contains(Int32(posix))
    }

    private static func extractPOSIXCode(from nsError: NSError) -> Int? {
        if nsError.domain == NSPOSIXErrorDomain { return nsError.code }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError { return extractPOSIXCode(from: underlying) }
        return nil
    }

    private static func archivedVolumeIdentifier(atPath path: String) -> Data? {
        guard let raw = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier else {
            return nil
        }
        return try? NSKeyedArchiver.archivedData(withRootObject: raw, requiringSecureCoding: false)
    }
}

extension LocalFileSource {
    struct FileInodeIdentity: Hashable, Sendable {
        let device: dev_t
        let inode: ino_t

        static func capture(atPath path: String) -> FileInodeIdentity? {
            var info = stat()
            guard stat(path, &info) == 0, info.st_ino != 0 else { return nil }
            return FileInodeIdentity(device: info.st_dev, inode: info.st_ino)
        }
    }

    private static let relevantScanExtensions: Set<String> = {
        var set = PrimuseConstants.supportedAudioExtensions
        set.formUnion(PrimuseConstants.supportedMusicVideoExtensions)
        set.formUnion(PrimuseConstants.supportedStreamDescriptorExtensions)
        set.formUnion(PrimuseConstants.supportedVirtualTrackExtensions)
        set.formUnion(PrimuseConstants.supportedCoverExtensions)
        set.formUnion(PrimuseConstants.readableLyricsExtensions)
        set.insert("dtswav")
        return set
    }()

    nonisolated static func isRelevantScanFileName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return (!ext.isEmpty && relevantScanExtensions.contains(ext)) || EmbeddedMediaTrackInventory.isStemFileName(name)
    }

    nonisolated static func candidateGeneratedIDs(sourceID: String, path: String) -> [String] {
        let nfc = generateID(sourceID: sourceID, path: path)
        let raw = SHA256.hash(data: Data("\(sourceID):\(path)".utf8)).map { String(format: "%02x", $0) }.joined()
        return raw == nfc ? [nfc] : [nfc, raw]
    }

    nonisolated static func matchExistingCueTracks(
        descriptors: [CueTrackDescriptor], existingTracks: [Song], sourceID: String, audioPath: String
    ) -> [String: CueTrackDescriptor]? {
        guard existingTracks.count == descriptors.count else { return nil }
        let byExactID = Dictionary(
            descriptors.map { ($0.songID(sourceID: sourceID, audioPath: audioPath), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        if existingTracks.allSatisfy({ byExactID[$0.id] != nil }) { return byExactID }
        var claimed = Set<Int>(), matched: [String: CueTrackDescriptor] = [:]
        for existing in existingTracks {
            let existingSheet = existing.cueSheetPath?.precomposedStringWithCanonicalMapping
            guard let idx = descriptors.indices.first(where: { idx in
                guard !claimed.contains(idx) else { return false }
                let desc = descriptors[idx]
                let sameSheet = existingSheet == nil || desc.cuePath.precomposedStringWithCanonicalMapping == existingSheet
                let sameNum = existing.trackNumber == desc.track.number && existing.isoAudioTrack?.key == desc.track.isoAudioTrack?.key
                let sameStart = (existing.cueStartTime != nil && desc.track.startTime != nil)
                    ? abs(existing.cueStartTime! - desc.track.startTime!) < 0.02
                    : existing.cueStartTime == desc.track.startTime
                return sameSheet && sameNum && sameStart
            }) else { return nil }
            claimed.insert(idx)
            matched[existing.id] = descriptors[idx]
        }
        return matched
    }

    nonisolated static func reconcileCueTrackIdentities(
        built: [ConnectorScannedSong], existingTracks: [Song]
    ) -> [ConnectorScannedSong] {
        guard !existingTracks.isEmpty, !built.isEmpty else { return built }
        let priorByID = Dictionary(existingTracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var claimedIDs = Set<String>(), results = built
        for index in results.indices {
            if let existing = priorByID[results[index].song.id] {
                claimedIDs.insert(existing.id)
                var merged = SongUserMetadataPolicy.preservingUserEdits(from: existing, in: results[index].song)
                merged.dateAdded = existing.dateAdded
                results[index] = ConnectorScannedSong(song: merged, displayName: merged.title, titleMetadataInspected: results[index].titleMetadataInspected)
            }
        }
        guard claimedIDs.count < existingTracks.count else { return results }
        func trackKey(_ s: Song) -> String? { s.isoAudioTrack?.key ?? (s.sacdTrackNumber ?? s.trackNumber).map(String.init) }
        let remaining = existingTracks.filter { !claimedIDs.contains($0.id) }
        var usedRemaining = Set<String>()
        for index in results.indices where !claimedIDs.contains(results[index].song.id) {
            let incoming = results[index].song
            let key = trackKey(incoming), incomingSheet = incoming.cueSheetPath?.precomposedStringWithCanonicalMapping
            let available = remaining.filter { !usedRemaining.contains($0.id) && trackKey($0) == key }
            let exact = available.filter { cand in
                let sameSheet = incomingSheet == nil || cand.cueSheetPath?.precomposedStringWithCanonicalMapping == incomingSheet
                let sameStart = (cand.cueStartTime != nil && incoming.cueStartTime != nil)
                    ? abs(cand.cueStartTime! - incoming.cueStartTime!) < 0.02
                    : cand.cueStartTime == incoming.cueStartTime
                return sameSheet && sameStart
            }
            let match: Song? = exact.count == 1 ? exact[0] : (available.count == 1 && available[0].cueStartTime != nil && incoming.cueStartTime != nil && abs(available[0].cueStartTime! - incoming.cueStartTime!) < 0.02 ? available[0] : nil)
            guard let match else { continue }
            usedRemaining.insert(match.id)
            var rebound = incoming
            rebound.id = match.id
            rebound = SongUserMetadataPolicy.preservingUserEdits(from: match, in: rebound)
            rebound.dateAdded = match.dateAdded
            results[index] = ConnectorScannedSong(song: rebound, displayName: rebound.title, titleMetadataInspected: results[index].titleMetadataInspected)
        }
        return results
    }

    @concurrent
    nonisolated static func listDirectorySafe(
        _ directoryURL: URL, parentSourcePath: String, paths: PathResolver
    ) async throws -> [RemoteFileItem] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]
        let contents = try FileManager.default.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: keys)
        let parentIsCanonical = isCanonical(directoryURL)
        let trimmed = parentSourcePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parentPrefix = trimmed.isEmpty ? "" : "/\(trimmed)"
        var items: [RemoteFileItem] = []
        items.reserveCapacity(contents.count)
        for url in contents {
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isSymbolicLink == true {
                var targetStat = stat()
                guard stat(url.path, &targetStat) == 0 else { continue }
                let targetURL = canonicalURL(url)
                guard paths.isInsideAuthorizedRoots(targetURL.path) else { continue }
                let tv = try URL(fileURLWithPath: targetURL.path).resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                let size = Int64(tv.fileSize ?? 0)
                items.append(RemoteFileItem(
                    name: url.lastPathComponent, path: "\(parentPrefix)/\(url.lastPathComponent)",
                    isDirectory: tv.isDirectory ?? false, size: size, modifiedDate: tv.contentModificationDate,
                    revision: localRevision(size: size, modifiedDate: tv.contentModificationDate)
                ))
            } else {
                items.append(try remoteFileItem(
                    for: url, path: paths.relativePath(forListedEntry: url, parentIsCanonical: parentIsCanonical, isSymbolicLink: false)
                ))
            }
        }
        items.sort { $0.name.localizedCompare($1.name) == .orderedAscending }
        return items
    }

    @concurrent
    nonisolated static func buildScanInventorySafe(
        sourceID: String, startURLs: [URL], paths: PathResolver
    ) async throws -> LocalScanInventory {
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey, .attributeModificationDateKey,
        ]
        var filesByParent: [String: [RemoteFileItem]] = [:]
        var attributeDates: [String: Date] = [:]
        var cueURLsByPath: [String: URL] = [:]
        var skippedDirectories: [String] = []
        var canonicalDirectories: Set<String> = []
        var visitedDirectoryInodes: Set<FileInodeIdentity> = []

        struct DeferredSymlinkDir { let sourcePath: String; let targetURL: URL; let inode: FileInodeIdentity }

        func recordFile(name: String, parentKey: String, itemPath: String, physicalURL: URL, values: URLResourceValues) {
            guard isRelevantScanFileName(name) else { return }
            let size = Int64(values.fileSize ?? 0)
            let item = RemoteFileItem(
                name: name, path: itemPath, isDirectory: false, size: size,
                modifiedDate: values.contentModificationDate,
                revision: localRevision(size: size, modifiedDate: values.contentModificationDate)
            )
            filesByParent[parentKey, default: []].append(item)
            attributeDates[item.path] = values.attributeModificationDate
            if PrimuseConstants.supportedVirtualTrackExtensions.contains((name as NSString).pathExtension.lowercased()) {
                cueURLsByPath[item.path] = physicalURL
            }
        }

        func walkTree(
            enumerationRoot: URL, customPrefix: String?, snapshot: VolumeMountSnapshot,
            reportedPath: String, deferredSymlinks: inout [DeferredSymlinkDir]
        ) throws {
            canonicalDirectories.insert(enumerationRoot.path)
            if let rootInode = FileInodeIdentity.capture(atPath: enumerationRoot.path) { visitedDirectoryInodes.insert(rootInode) }
            let rootSlash = enumerationRoot.path.hasSuffix("/") ? enumerationRoot.path : enumerationRoot.path + "/"
            func lexicalSourcePath(for entryURL: URL, isSymlink: Bool) -> String {
                if let customPrefix {
                    let std = entryURL.standardizedFileURL.path
                    let rel = std.hasPrefix(rootSlash) ? String(std.dropFirst(rootSlash.count)) : entryURL.lastPathComponent
                    return "\(customPrefix == "/" ? "" : customPrefix)/\(rel)"
                }
                if isSymlink {
                    let parent = paths.relativePath(for: entryURL.deletingLastPathComponent())
                    return parent == "/" ? "/\(entryURL.lastPathComponent)" : "\(parent)/\(entryURL.lastPathComponent)"
                }
                let parentPath = entryURL.deletingLastPathComponent().standardizedFileURL.path
                return paths.relativePath(forListedEntry: entryURL, parentIsCanonical: canonicalDirectories.contains(parentPath), isSymbolicLink: false)
            }

            var enumerationError: Error?
            guard let enumerator = FileManager.default.enumerator(
                at: enumerationRoot, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles],
                errorHandler: { url, error in
                    if VolumeMountSnapshot.isVolumeDisconnectOrIOError(error) || !snapshot.isUnchanged() {
                        enumerationError = SourceError.pathNotFound(reportedPath)
                        return false
                    }
                    let skips = url.standardizedFileURL.path != enumerationRoot.standardizedFileURL.path
                        && RemoteLocationUnreadableError.listingFailure(error, path: url.path) != nil
                    if skips { skippedDirectories.append(lexicalSourcePath(for: url, isSymlink: false)) } else { enumerationError = error }
                    return skips
                }
            ) else { throw SourceError.pathNotFound(reportedPath) }

            var exhausted = false
            while !exhausted {
                try Task.checkCancellation()
                try autoreleasepool {
                    var batch = 0
                    while batch < 256 {
                        guard let url = enumerator.nextObject() as? URL else { exhausted = true; break }
                        batch += 1
                        let entryValues: URLResourceValues
                        do { entryValues = try url.resourceValues(forKeys: keys) } catch {
                            if VolumeMountSnapshot.isVolumeDisconnectOrIOError(error) || !snapshot.isUnchanged() {
                                throw SourceError.pathNotFound(reportedPath)
                            }
                            continue
                        }
                        if entryValues.isSymbolicLink == true {
                            var targetStat = stat()
                            if stat(url.path, &targetStat) != 0 {
                                let code = errno
                                if code == EIO || code == ENXIO || code == ETIMEDOUT || !snapshot.isUnchanged() {
                                    throw SourceError.pathNotFound(reportedPath)
                                }
                                continue
                            }
                            let targetURL = canonicalURL(url)
                            guard paths.isInsideAuthorizedRoots(targetURL.path) else { continue }
                            let itemPath = lexicalSourcePath(for: url, isSymlink: true)
                            guard let tv = try? URL(fileURLWithPath: targetURL.path).resourceValues(forKeys: keys) else {
                                if !snapshot.isUnchanged() { throw SourceError.pathNotFound(reportedPath) }
                                continue
                            }
                            if tv.isDirectory == true {
                                if ScanSystemFolderPolicy.skips(folderName: url.lastPathComponent) {
                                    skippedDirectories.append(itemPath)
                                } else if targetStat.st_ino != 0 {
                                    deferredSymlinks.append(.init(sourcePath: itemPath, targetURL: targetURL, inode: .init(device: targetStat.st_dev, inode: targetStat.st_ino)))
                                }
                            } else if tv.isRegularFile == true {
                                let pKey = customPrefix != nil ? "sym:\((itemPath as NSString).deletingLastPathComponent)" : url.deletingLastPathComponent().standardizedFileURL.path
                                recordFile(name: url.lastPathComponent, parentKey: pKey, itemPath: itemPath, physicalURL: targetURL, values: tv)
                            }
                            continue
                        }
                        if entryValues.isDirectory == true {
                            if ScanSystemFolderPolicy.skips(folderName: url.lastPathComponent) {
                                enumerator.skipDescendants()
                                skippedDirectories.append(lexicalSourcePath(for: url, isSymlink: false))
                                continue
                            }
                            if let dirInode = FileInodeIdentity.capture(atPath: url.path) { visitedDirectoryInodes.insert(dirInode) }
                            if canonicalDirectories.contains(url.deletingLastPathComponent().standardizedFileURL.path) {
                                canonicalDirectories.insert(url.standardizedFileURL.path)
                            }
                            continue
                        }
                        if entryValues.isRegularFile == true {
                            let itemPath = lexicalSourcePath(for: url, isSymlink: false)
                            let pKey = customPrefix != nil ? "sym:\((itemPath as NSString).deletingLastPathComponent)" : url.deletingLastPathComponent().standardizedFileURL.path
                            recordFile(name: url.lastPathComponent, parentKey: pKey, itemPath: itemPath, physicalURL: url, values: entryValues)
                        }
                    }
                }
            }
            if let enumerationError { throw enumerationError }
        }

        for startURL in startURLs {
            try Task.checkCancellation()
            let snapshot = try VolumeMountSnapshot(capturing: startURL)
            let rawValues = try startURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            let effectiveStart = rawValues.isSymbolicLink == true ? canonicalURL(startURL) : startURL
            let startValues = try URL(fileURLWithPath: effectiveStart.path).resourceValues(forKeys: keys)
            if startValues.isRegularFile == true {
                recordFile(
                    name: startURL.lastPathComponent,
                    parentKey: effectiveStart.deletingLastPathComponent().standardizedFileURL.path,
                    itemPath: paths.relativePath(for: startURL), physicalURL: effectiveStart, values: startValues
                )
                try snapshot.verifyUnchanged(reportedPath: startURL.path)
                continue
            }
            guard startValues.isDirectory == true else {
                throw SourceError.connectionFailed("Local source root is not a readable file or folder: \(startURL.path)")
            }
            var deferredSymlinks: [DeferredSymlinkDir] = []
            try walkTree(
                enumerationRoot: canonicalURL(effectiveStart),
                customPrefix: rawValues.isSymbolicLink == true ? paths.relativePath(for: startURL) : nil,
                snapshot: snapshot, reportedPath: startURL.path, deferredSymlinks: &deferredSymlinks
            )
            var cursor = 0
            while cursor < deferredSymlinks.count {
                let pending = deferredSymlinks[cursor]
                cursor += 1
                guard !visitedDirectoryInodes.contains(pending.inode) else { continue }
                try walkTree(
                    enumerationRoot: pending.targetURL, customPrefix: pending.sourcePath,
                    snapshot: snapshot, reportedPath: startURL.path, deferredSymlinks: &deferredSymlinks
                )
            }
            try snapshot.verifyUnchanged(reportedPath: startURL.path)
        }

        return try finalizeScanInventory(
            sourceID: sourceID, filesByParent: filesByParent, attributeDates: attributeDates,
            cueURLsByPath: cueURLsByPath, skippedDirectories: skippedDirectories
        )
    }
}
