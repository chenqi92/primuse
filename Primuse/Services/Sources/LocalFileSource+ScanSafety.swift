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

    /// 这个路径上的歌可能用的编号。编号按扫描时磁盘给出的写法算,文件变动通知里同一个名字可能是另一种写法
    /// (「が」合成一个字符,或分成两个)。算法本身不统一写法:统一了,名字分开写的歌删掉再扫回来会换编号,歌单和喜欢对不上。
    nonisolated static func candidateGeneratedIDs(sourceID: String, path: String) -> [String] {
        [path, path.precomposedStringWithCanonicalMapping, path.decomposedStringWithCanonicalMapping].reduce(into: []) { ids, spelling in
            let id = generateID(sourceID: sourceID, path: spelling)
            if !ids.contains(id) { ids.append(id) }
        }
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

    /// Runs off the actor: playback resolves every track through `connect()`
    /// and `localURL(for:)`, and must not queue behind a directory listing.
    ///
    /// 链接按它指到的文件或文件夹列出，路径也是那边的：和扫描记下的对得上，选中它就是选中那个文件夹。
    /// 断了的、指到源外的、指回上级的不列：打不开，或者会绕着走不出来。
    @concurrent
    nonisolated static func listDirectorySafe(_ directoryURL: URL, paths: PathResolver) async throws -> [RemoteFileItem] {
        let contents = try FileManager.default.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: [
            .isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey,
        ])
        let directory = canonicalURL(directoryURL)
        let parentIsCanonical = isCanonical(directoryURL)
        return try contents.compactMap { url -> RemoteFileItem? in
            let isLink = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink
            guard isLink == true else {
                return try remoteFileItem(
                    for: url, path: paths.relativePath(forListedEntry: url, parentIsCanonical: parentIsCanonical, isSymbolicLink: isLink)
                )
            }
            let target = canonicalURL(url)
            guard FileManager.default.fileExists(atPath: target.path), paths.isInsideAuthorizedRoots(target.path),
                  !contains(directory, inside: target) else { return nil }
            let item = try remoteFileItem(for: target, path: paths.relativePath(for: target))
            return RemoteFileItem(
                name: url.lastPathComponent, path: item.path, isDirectory: item.isDirectory,
                size: item.size, modifiedDate: item.modifiedDate, revision: item.revision
            )
        }.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    struct LocalScanInventory: Sendable {
        var items: [RemoteFileItem]
        var cueURLs: [URL]
        var artistPictures: LocalArtistPictures
        /// Sibling indexes of the directories that hold a CUE sheet, keyed by
        /// the source-relative directory, for per-track lyric lookup.
        var cueDirectoryIndexes: [String: SidecarHintResolver.DirectoryIndex] = [:]
        /// 没进去的文件夹(系统文件夹、没有读权限的、扫描中途被删的),源里的路径:它下面以前扫进来的歌照旧交回去。
        var skippedDirectories: [String] = []
        var siblingNamesByDirPath: [String: [String]] = [:]
    }

    /// One filesystem enumeration gathers audio, STRM, CUE, covers, lyrics and
    /// MV candidates. Directory-local sibling decoration is applied afterward,
    /// so no second recursive walk is needed. Runs off the actor: a launch
    /// reconciliation walks the whole tree while the person is already
    /// changing tracks, and playback resolves each one through this actor.
    ///
    /// 不跟着链接走：它指到的地方看得见就本来会扫到，跟过去同一首歌会以两个路径各出现一次；
    /// 藏着的文件夹要扫，在选文件夹时选中它（或指向它的链接）就行。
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
        // Directories whose listed path is already canonical. The walk starts
        // at a canonical root and reaches a directory before its contents, so
        // a non-symlink directory inside a member is one too.
        var canonicalDirectories: Set<String> = []

        func sourcePath(of url: URL) -> String {
            let parentPath = url.deletingLastPathComponent().standardizedFileURL.path
            return paths.relativePath(forListedEntry: url, parentIsCanonical: canonicalDirectories.contains(parentPath), isSymbolicLink: false)
        }

        func recordFile(name: String, itemPath: String, physicalURL: URL, values: URLResourceValues) {
            guard isRelevantScanFileName(name) else { return }
            let size = Int64(values.fileSize ?? 0)
            let item = RemoteFileItem(
                name: name, path: itemPath, isDirectory: false, size: size,
                modifiedDate: values.contentModificationDate,
                revision: localRevision(size: size, modifiedDate: values.contentModificationDate)
            )
            filesByParent[physicalURL.deletingLastPathComponent().standardizedFileURL.path, default: []].append(item)
            attributeDates[item.path] = values.attributeModificationDate
            if PrimuseConstants.supportedVirtualTrackExtensions.contains((name as NSString).pathExtension.lowercased()) {
                cueURLsByPath[item.path] = physicalURL
            }
        }

        func walk(_ enumerationRoot: URL, snapshot: VolumeMountSnapshot, reportedPath: String) throws {
            canonicalDirectories.insert(enumerationRoot.path)
            var enumerationError: Error?
            guard let enumerator = FileManager.default.enumerator(
                at: enumerationRoot, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles],
                errorHandler: { url, error in
                    if VolumeMountSnapshot.isVolumeDisconnectOrIOError(error) || !snapshot.isUnchanged() {
                        enumerationError = SourceError.pathNotFound(reportedPath)
                        return false
                    }
                    // 根下的文件夹没有读权限、扫描中途被删:跳过它接着往下走(根本身读不了照旧失败)。
                    let skips = url.standardizedFileURL.path != enumerationRoot.standardizedFileURL.path
                        && RemoteLocationUnreadableError.listingFailure(error, path: url.path) != nil
                    if skips { skippedDirectories.append(sourcePath(of: url)) } else { enumerationError = error }
                    return skips
                }
            ) else { throw SourceError.pathNotFound(reportedPath) }

            var isFinished = false
            while !isFinished {
                try Task.checkCancellation()
                try autoreleasepool {
                    for _ in 0..<256 {
                        guard let url = enumerator.nextObject() as? URL else { isFinished = true; return }
                        let values: URLResourceValues
                        do { values = try url.resourceValues(forKeys: keys) } catch {
                            if VolumeMountSnapshot.isVolumeDisconnectOrIOError(error) || !snapshot.isUnchanged() {
                                throw SourceError.pathNotFound(reportedPath)
                            }
                            continue
                        }
                        guard values.isSymbolicLink != true else { continue }
                        if values.isDirectory == true {
                            if ScanSystemFolderPolicy.skips(folderName: url.lastPathComponent) {
                                enumerator.skipDescendants()
                                skippedDirectories.append(sourcePath(of: url))
                            } else if canonicalDirectories.contains(url.deletingLastPathComponent().standardizedFileURL.path) {
                                canonicalDirectories.insert(url.standardizedFileURL.path)
                            }
                        } else if values.isRegularFile == true {
                            recordFile(name: url.lastPathComponent, itemPath: sourcePath(of: url), physicalURL: url, values: values)
                        }
                    }
                }
            }
            if let enumerationError { throw enumerationError }
        }

        for startURL in startURLs {
            try Task.checkCancellation()
            let snapshot = try VolumeMountSnapshot(capturing: startURL)
            // 选中的根本身可以是个链接。
            let isLink = try startURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true
            let start = isLink ? canonicalURL(startURL) : startURL
            let startValues = try URL(fileURLWithPath: start.path).resourceValues(forKeys: keys)
            if startValues.isRegularFile == true {
                recordFile(name: startURL.lastPathComponent, itemPath: paths.relativePath(for: startURL), physicalURL: start, values: startValues)
            } else if startValues.isDirectory == true {
                try walk(canonicalURL(start), snapshot: snapshot, reportedPath: startURL.path)
            } else {
                throw SourceError.connectionFailed("Local source root is not a readable file or folder: \(startURL.path)")
            }
            try snapshot.verifyUnchanged(reportedPath: startURL.path)
        }

        return try finalizeScanInventory(
            sourceID: sourceID, filesByParent: filesByParent, attributeDates: attributeDates,
            cueURLsByPath: cueURLsByPath, skippedDirectories: skippedDirectories
        )
    }
}
