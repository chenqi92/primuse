import CryptoKit
import Foundation
import ImageIO
import PrimuseKit

struct RemoteMediaHTTPError: Error, LocalizedError, Sendable {
    let service: String
    let statusCode: Int
    let retryAfter: TimeInterval?

    init(service: String, statusCode: Int, retryAfter: TimeInterval? = nil) {
        self.service = service
        self.statusCode = statusCode
        self.retryAfter = retryAfter
    }

    var errorDescription: String? {
        String(format: String(localized: "error_connection_failed %@"), "\(service) HTTP \(statusCode)")
    }

    static func retryDelay(from response: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        guard let rawValue = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (48...57).contains($0) }),
           let seconds = TimeInterval(value), seconds.isFinite {
            return seconds
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.isLenient = false
        for format in [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ] {
            formatter.dateFormat = format
            if let date = formatter.date(from: value) {
                return max(0, date.timeIntervalSince(now))
            }
        }
        return nil
    }
}

struct RemoteFileItem: Sendable {
    let name: String
    let path: String
    let isDirectory: Bool
    let size: Int64
    let modifiedDate: Date?
    /// Sidecar files (cover.jpg, lyrics.lrc) discovered alongside this audio
    /// item during scan. Cloud connectors populate this from the parent
    /// directory listing so we don't need a fully-downloaded localURL to
    /// detect siblings.
    let sidecarHints: SidecarHints?
    /// Provider content fingerprint — md5 / etag / content_hash / fs_id+
    /// local_mtime. Powers re-scan replacement detection when both size
    /// and mtime are unreliable (Baidu/Aliyun/Dropbox/OneDrive listFiles
    /// often return nil for `modifiedDate`, and a same-size overwrite
    /// would otherwise be missed). Connectors leave this nil when the
    /// list API doesn't expose anything stable.
    let revision: String?
    /// Stable provider item identifier when the display path can change.
    let providerID: String?
    /// Provider-native parent path or folder ID.
    let parentPath: String?

    init(
        name: String,
        path: String,
        isDirectory: Bool,
        size: Int64,
        modifiedDate: Date?,
        sidecarHints: SidecarHints? = nil,
        revision: String? = nil,
        providerID: String? = nil,
        parentPath: String? = nil
    ) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedDate = modifiedDate
        self.sidecarHints = sidecarHints
        self.revision = revision
        self.providerID = providerID
        self.parentPath = parentPath
    }
}

extension RemoteFileItem: SidecarDirectoryItem {
    var sidecarName: String { name }
    var sidecarPath: String { path }
    var sidecarIsDirectory: Bool { isDirectory }
    var sidecarSize: Int64 { size }
    var sidecarModifiedDate: Date? { modifiedDate }
    var sidecarRevision: String? { revision }
    var sidecarProviderID: String? { providerID }
}

struct SidecarHints: Sendable {
    let coverPath: String?
    let lyricsPath: String?
    let mvPath: String?
    let snapshotFingerprint: String?
    /// True when these hints were derived from a complete sibling listing.
    /// This distinguishes "the connector did not inspect sidecars" from an
    /// authoritative observation that a previously referenced sidecar vanished.
    let isAuthoritative: Bool
    /// 列目录看到的封面图版本签名与修改时间。扫描拿它判断这张图有没有原地换过
    /// (`SidecarCoverRevisionTracker`)。
    let coverSignature: String?
    let coverModifiedDate: Date?
    /// 按条目原来所在的文件夹算好、随后压平进一个目录的提示(Google Drive 已选文件,见
    /// `SidecarHintResolver.decorateGroupedByParent`)。压平后的目录里同名文件来自不同文件夹,
    /// 再按它重新找一遍会张冠李戴,所以只有带这个标记的提示原样保留。
    let isResolvedPerOriginalFolder: Bool

    init(
        coverPath: String? = nil,
        lyricsPath: String? = nil,
        mvPath: String? = nil,
        snapshotFingerprint: String? = nil,
        isAuthoritative: Bool = false,
        coverSignature: String? = nil,
        coverModifiedDate: Date? = nil,
        isResolvedPerOriginalFolder: Bool = false
    ) {
        self.coverPath = coverPath
        self.lyricsPath = lyricsPath
        self.mvPath = mvPath
        self.snapshotFingerprint = snapshotFingerprint
        self.isAuthoritative = isAuthoritative
        self.coverSignature = coverSignature
        self.coverModifiedDate = coverModifiedDate
        self.isResolvedPerOriginalFolder = isResolvedPerOriginalFolder
    }

    var isEmpty: Bool {
        coverPath == nil && lyricsPath == nil && mvPath == nil
            && snapshotFingerprint == nil && !isAuthoritative
    }
}

struct ConnectorScannedSong: Sendable {
    let song: Song
    let displayName: String
    /// True only when this exact catalog item carried a non-placeholder title.
    /// A filename/ID fallback used to build `Song.title` does not qualify: those
    /// rows still need the bounded file-header title inspection.
    let titleMetadataInspected: Bool
    /// Provider-native folder topology kept separate from `Song.filePath`.
    /// Server catalogues use opaque playback paths, so interpreting those IDs
    /// as filesystem paths would either flatten the library or expose internal
    /// identifiers. These committed index rows rebuild the visible hierarchy
    /// without changing song identity or playback routing.
    let providerHierarchyItems: [SourceSyncIndexedItem]

    init(
        song: Song,
        displayName: String,
        titleMetadataInspected: Bool,
        folderLocation: ConnectorLibraryFolderLocation? = nil
    ) {
        // 服务端只是如实转发文件里的标签。遇到把整份 LRC 追加进标题的文件,
        // Navidrome、Jellyfin 都会原样返回「歌名 [00:03.696]词:某某」,所以在
        // 落库前统一清一次;走本地读标签的那条路由 `MediaMetadataTextRepair.preferred`
        // 处理,两条路最终用的是同一份判定。
        var song = song
        if let title = MediaMetadataTextRepair.withoutEmbeddedLyricText(song.title),
           title != song.title {
            song.title = title
        }
        if let album = MediaMetadataTextRepair.withoutEmbeddedLyricText(song.albumTitle),
           album != song.albumTitle {
            song.albumTitle = album
        }
        if let artist = MediaMetadataTextRepair.withoutEmbeddedLyricText(song.artistName),
           artist != song.artistName {
            song.artistName = artist
        }
        let displayName = MediaMetadataTextRepair.withoutEmbeddedLyricText(displayName)
            ?? displayName
        self.song = song
        self.displayName = displayName
        self.titleMetadataInspected = titleMetadataInspected
        self.providerHierarchyItems = folderLocation.map {
            ConnectorLibraryFolderHierarchy.indexedItems(
                for: song,
                displayName: displayName,
                location: $0
            )
        } ?? []
    }

    private init(copying scanned: ConnectorScannedSong, songID: String) {
        var song = scanned.song
        let previousID = song.id
        song.id = songID
        self.song = song
        self.displayName = scanned.displayName
        self.titleMetadataInspected = scanned.titleMetadataInspected
        // The song's own hierarchy row carries its ID; folders do not.
        self.providerHierarchyItems = scanned.providerHierarchyItems.map { item in
            guard !item.isDirectory, item.songIDs == [previousID] else { return item }
            var rekeyed = item
            rekeyed.stableKey = "hierarchy-song:\(songID)"
            rekeyed.songIDs = [songID]
            return rekeyed
        }
    }

    func carryingSongIdentity(_ songID: String) -> ConnectorScannedSong {
        ConnectorScannedSong(copying: self, songID: songID)
    }

    /// Keeps the library row's song ID when the server renamed the song's id.
    /// See `SubsonicSongIdentityCarryPolicy`.
    func carryingSongIdentity(
        isExistingSongID: (String) -> Bool,
        songIDsByServerSongID: [String: String]
    ) -> ConnectorScannedSong {
        guard let carried = SubsonicSongIdentityCarryPolicy.carriedSongID(
            for: song,
            isExistingSongID: isExistingSongID,
            songIDsByServerSongID: songIDsByServerSongID
        ) else { return self }
        return ConnectorScannedSong(copying: self, songID: carried)
    }
}

struct ConnectorLibraryFolderComponent: Sendable, Equatable {
    let stableID: String
    let displayName: String

    init(stableID: String, displayName: String) {
        self.stableID = stableID
        self.displayName = displayName
    }
}

struct ConnectorLibraryFolderLocation: Sendable, Equatable {
    let rootStableID: String
    let rootDisplayName: String?
    let components: [ConnectorLibraryFolderComponent]

    init(
        rootStableID: String,
        rootDisplayName: String?,
        components: [ConnectorLibraryFolderComponent]
    ) {
        self.rootStableID = rootStableID
        self.rootDisplayName = rootDisplayName
        self.components = components
    }
}

/// A provider may expose the same audio item below several selected roots or
/// virtual containers. Prefer the most specific placement and use only stable
/// identities as a tie-breaker so scan order cannot move songs between roots.
enum ConnectorProviderHierarchySelectionPolicy {
    static func prefers(
        candidate: [SourceSyncIndexedItem],
        over existing: [SourceSyncIndexedItem]
    ) -> Bool {
        let candidateDepth = folderDepth(candidate)
        let existingDepth = folderDepth(existing)
        if candidateDepth != existingDepth {
            return candidateDepth > existingDepth
        }
        let candidateIdentity = stableIdentity(candidate)
        let existingIdentity = stableIdentity(existing)
        if candidateIdentity != existingIdentity {
            return candidateIdentity < existingIdentity
        }
        return displayIdentity(candidate) < displayIdentity(existing)
    }

    private static func folderDepth(_ items: [SourceSyncIndexedItem]) -> Int {
        items.lazy.filter { $0.isDirectory && $0.parentPath != nil }.count
    }

    private static func stableIdentity(_ items: [SourceSyncIndexedItem]) -> String {
        items.map(\.stableKey).joined(separator: "\u{1F}")
    }

    private static func displayIdentity(_ items: [SourceSyncIndexedItem]) -> String {
        items.compactMap(\.displayName).joined(separator: "\u{1F}")
    }
}

/// Turns provider metadata into a credential-free hierarchy snapshot. Physical
/// paths are accepted only when they are relative to a provider-declared
/// library root; otherwise the connector's own artist/album taxonomy is used.
/// This lets every server keep its native scraping model without leaking a NAS
/// mount prefix or forcing a single Primuse filename convention onto it.
enum ConnectorLibraryFolderHierarchy {
    private struct RelativeFolderResolution {
        let matchedRootIdentity: String?
        let components: [String]
    }

    static func location(
        rootStableID: String,
        rootDisplayName: String?,
        providerFilePath: String?,
        declaredLibraryRoots: [String] = [],
        acceptsProviderRelativePath: Bool = false,
        fallbackComponents: [ConnectorLibraryFolderComponent]
    ) -> ConnectorLibraryFolderLocation {
        let pathResolution = providerFilePath.flatMap {
            relativeFolderComponents(
                filePath: $0,
                declaredLibraryRoots: declaredLibraryRoots,
                acceptsProviderRelativePath: acceptsProviderRelativePath
            )
        }
        let components: [ConnectorLibraryFolderComponent]
        if let pathResolution, !pathResolution.components.isEmpty {
            let rootIdentity = pathResolution.matchedRootIdentity ?? "provider-relative"
            components = pathResolution.components.enumerated().map { offset, name in
                ConnectorLibraryFolderComponent(
                    stableID: "\(rootIdentity):path:\(pathResolution.components.prefix(offset + 1).joined(separator: "/"))",
                    displayName: name
                )
            }
        } else {
            components = sanitizedFallbackComponents(fallbackComponents)
        }
        return ConnectorLibraryFolderLocation(
            rootStableID: rootStableID,
            rootDisplayName: safeDisplayName(rootDisplayName),
            components: components
        )
    }

    static func stableNameIdentity(_ value: String) -> String {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .folding(
                options: [.caseInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            .lowercased()
        return digest(normalized)
    }

    static func indexedItems(
        for song: Song,
        displayName: String,
        location: ConnectorLibraryFolderLocation
    ) -> [SourceSyncIndexedItem] {
        let rootPath = "server-root:\(digest(location.rootStableID))"
        var items = [
            SourceSyncIndexedItem(
                stableKey: "hierarchy-root:\(rootPath)",
                path: rootPath,
                displayName: safeDisplayName(location.rootDisplayName),
                parentPath: nil,
                isDirectory: true,
                size: 0,
                modifiedDate: nil,
                revision: nil
            ),
        ]
        var parentPath = rootPath
        var identity = location.rootStableID
        for component in location.components {
            guard let displayName = safeDisplayName(component.displayName) else { continue }
            identity += "\u{1F}\(component.stableID)"
            let folderPath = "server-folder:\(digest(identity))"
            items.append(
                SourceSyncIndexedItem(
                    stableKey: "hierarchy-folder:\(folderPath)",
                    path: folderPath,
                    displayName: displayName,
                    parentPath: parentPath,
                    isDirectory: true,
                    size: 0,
                    modifiedDate: nil,
                    revision: nil
                )
            )
            parentPath = folderPath
        }
        items.append(
            SourceSyncIndexedItem(
                stableKey: "hierarchy-song:\(song.id)",
                path: song.filePath,
                displayName: safeDisplayName(displayName),
                parentPath: parentPath,
                isDirectory: false,
                songIDs: [song.id],
                size: song.fileSize,
                modifiedDate: song.lastModified,
                revision: song.revision
            )
        )
        return items
    }

    private static func relativeFolderComponents(
        filePath: String,
        declaredLibraryRoots: [String],
        acceptsProviderRelativePath: Bool
    ) -> RelativeFolderResolution? {
        let rawPath = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pathPassesSafetyInspection(rawPath) else { return nil }
        let normalizedPath = normalizedSeparators(filePath)
        guard !normalizedPath.isEmpty else { return nil }

        let relativePath: String?
        let matchedRoot = declaredLibraryRoots
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter(pathPassesSafetyInspection)
            .map(normalizedSeparators)
            .filter { !$0.isEmpty && isAbsolutePath($0) }
            .sorted(by: { $0.count > $1.count })
            .first(where: { isPath(normalizedPath, inside: $0) })
        let matchedRootIdentity: String?
        if let matchedRoot {
            let root = trimmedTrailingSeparators(matchedRoot)
            relativePath = String(normalizedPath.dropFirst(root.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let canonicalRoot = isWindowsAbsolutePath(root) || isUNCAbsolutePath(root)
                ? root.lowercased()
                : root
            matchedRootIdentity = "provider-root:\(digest(canonicalRoot))"
        } else if acceptsProviderRelativePath, !isAbsolutePath(normalizedPath) {
            relativePath = normalizedPath
            matchedRootIdentity = nil
        } else {
            relativePath = nil
            matchedRootIdentity = nil
        }

        guard let relativePath else { return nil }
        let rawComponents = relativePath.split(separator: "/").map(String.init)
        guard rawComponents.count > 1 else {
            return RelativeFolderResolution(
                matchedRootIdentity: matchedRootIdentity,
                components: []
            )
        }
        var folders: [String] = []
        for component in rawComponents.dropLast() {
            guard let name = safeDisplayName(component) else { return nil }
            folders.append(name)
        }
        return RelativeFolderResolution(
            matchedRootIdentity: matchedRootIdentity,
            components: folders
        )
    }

    private static func sanitizedFallbackComponents(
        _ components: [ConnectorLibraryFolderComponent]
    ) -> [ConnectorLibraryFolderComponent] {
        var result: [ConnectorLibraryFolderComponent] = []
        var seen = Set<String>()
        for component in components {
            guard let name = safeDisplayName(component.displayName),
                  !isPlaceholder(name),
                  seen.insert("\(component.stableID)\u{1F}\(name)").inserted else { continue }
            result.append(
                ConnectorLibraryFolderComponent(
                    stableID: component.stableID,
                    displayName: name
                )
            )
        }
        return result
    }

    private static func safeDisplayName(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        guard value != ".",
              value != "..",
              !value.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
              }) else { return nil }
        return value
    }

    private static func pathPassesSafetyInspection(_ value: String) -> Bool {
        let inspected = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inspected.isEmpty,
              !containsPercentEncodedByte(inspected),
              !inspected.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
              }) else { return false }
        let separatorsNormalized = inspected.replacingOccurrences(of: "\\", with: "/")
        guard !separatorsNormalized.contains("://") else { return false }
        return !separatorsNormalized.split(separator: "/", omittingEmptySubsequences: false)
            .contains { $0 == "." || $0 == ".." }
    }

    private static func containsPercentEncodedByte(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count >= 3 else { return false }
        for index in 0..<(bytes.count - 2) where bytes[index] == 0x25 {
            if isHexadecimalByte(bytes[index + 1]), isHexadecimalByte(bytes[index + 2]) {
                return true
            }
        }
        return false
    }

    private static func isHexadecimalByte(_ value: UInt8) -> Bool {
        (0x30...0x39).contains(value)
            || (0x41...0x46).contains(value)
            || (0x61...0x66).contains(value)
    }

    private static func isPlaceholder(_ value: String) -> Bool {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty
            || normalized == "unknown"
            || normalized == "[unknown artist]"
            || normalized == "[unknown album]"
    }

    private static func normalizedSeparators(_ path: String) -> String {
        var value = path.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        let hasUNCPrefix = value.hasPrefix("//")
        if hasUNCPrefix {
            value.removeFirst(2)
            while value.hasPrefix("/") { value.removeFirst() }
        }
        while value.contains("//") {
            value = value.replacingOccurrences(of: "//", with: "/")
        }
        return hasUNCPrefix ? "//" + value : value
    }

    private static func trimmedTrailingSeparators(_ path: String) -> String {
        var value = path
        while value.count > 1,
              value.hasSuffix("/"),
              !isWindowsVolumeRoot(value) {
            value.removeLast()
        }
        return value
    }

    private static func isPath(_ path: String, inside root: String) -> Bool {
        let root = trimmedTrailingSeparators(root)
        guard !root.isEmpty else { return false }
        if root == "/" { return path.hasPrefix("/") && !isUNCAbsolutePath(path) }
        if isWindowsVolumeRoot(root) {
            return path.lowercased().hasPrefix(root.lowercased())
        }
        let isWindowsPath = isWindowsAbsolutePath(path) && isWindowsAbsolutePath(root)
        let isUNCPath = isUNCAbsolutePath(path) && isUNCAbsolutePath(root)
        let lhs = isWindowsPath || isUNCPath ? path.lowercased() : path
        let rhs = isWindowsPath || isUNCPath ? root.lowercased() : root
        return lhs == rhs || lhs.hasPrefix(rhs + "/")
    }

    private static func isAbsolutePath(_ path: String) -> Bool {
        if path.hasPrefix("//") { return isUNCAbsolutePath(path) }
        if path.hasPrefix("/") { return true }
        return isWindowsAbsolutePath(path)
    }

    private static func isUNCAbsolutePath(_ path: String) -> Bool {
        guard path.hasPrefix("//") else { return false }
        let components = path.dropFirst(2).split(separator: "/")
        return components.count >= 2
    }

    private static func isWindowsAbsolutePath(_ path: String) -> Bool {
        let prefix = Array(path.prefix(3))
        return prefix.count == 3
            && prefix[0].isLetter
            && prefix[1] == ":"
            && prefix[2] == "/"
    }

    private static func isWindowsVolumeRoot(_ path: String) -> Bool {
        isWindowsAbsolutePath(path) && path.count == 3
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(16)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

/// A CUE file plus the directory listing it came from. Keeping siblings here
/// is important for cloud providers whose `RemoteFileItem.path` is an opaque
/// item ID: FILE "album.dts" can still be resolved by name without inventing
/// a path from the CUE text.
struct RemoteCueSheetItem: Sendable {
    let item: RemoteFileItem
    let siblings: [RemoteFileItem]
}

enum SidecarHintResolver {
    typealias DirectoryIndex = SidecarDirectoryIndex<RemoteFileItem>

    /// 统一的扫描项判定: 音频文件返回带 sidecar hints 的 item; 无同名音频的
    /// 视频文件(mp4/m4v/mov)返回 mvPath 指向自身的 item —— 上层把它当曲目
    /// yield, 建出的 Song 即独立 MV(isStandaloneMusicVideo)。其余返回 nil。
    static func scannableItem(_ item: RemoteFileItem, index: DirectoryIndex) -> RemoteFileItem? {
        guard item.isDirectory == false else { return nil }
        let ext = (item.name as NSString).pathExtension.lowercased()
        if PrimuseConstants.supportedAudioExtensions.contains(ext)
            || EmbeddedMediaTrackInventory.isStemFileName(item.name)
            || PrimuseConstants.supportedStreamDescriptorExtensions.contains(ext) {
            return decoratedAudioItem(item, index: index)
        }
        if PrimuseConstants.supportedMusicVideoExtensions.contains(ext) {
            return standaloneVideoItem(item, index: index)
        }
        return nil
    }

    /// Pre-computes authoritative per-parent sidecar hints before flattening items
    /// from multiple remote folders (such as Google Drive `drive.file` selections)
    /// into a single root directory listing.
    ///
    /// 分组字典和结果的上界都是传进来的条目数,也就是这个源的已授权文件数,不随曲库增长。
    static func decorateGroupedByParent(
        _ items: [RemoteFileItem],
        normalizedParentPath: String
    ) -> [RemoteFileItem] {
        var groups: [String: [RemoteFileItem]] = [:]
        for item in items {
            let bucketKey: String
            if let parent = item.parentPath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !parent.isEmpty {
                bucketKey = "parent:\(parent)"
            } else {
                // Files without an exposed Drive parent cannot reliably share folder-level
                // sidecars with unrelated parentless files.
                bucketKey = "orphan:\(item.path)"
            }
            groups[bucketKey, default: []].append(item)
        }

        let indexes = groups.mapValues { DirectoryIndex($0) }
        return items.map { item in
            let bucketKey: String
            if let parent = item.parentPath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !parent.isEmpty {
                bucketKey = "parent:\(parent)"
            } else {
                bucketKey = "orphan:\(item.path)"
            }
            let index = indexes[bucketKey] ?? DirectoryIndex([item])
            let decorated: RemoteFileItem
            let ext = (item.name as NSString).pathExtension.lowercased()
            if !item.isDirectory,
               PrimuseConstants.supportedAudioExtensions.contains(ext)
                || EmbeddedMediaTrackInventory.isStemFileName(item.name)
                || PrimuseConstants.supportedStreamDescriptorExtensions.contains(ext) {
                decorated = decoratedAudioItem(item, index: index)
            } else if !item.isDirectory,
                      PrimuseConstants.supportedMusicVideoExtensions.contains(ext) {
                if let standalone = standaloneVideoItem(item, index: index) {
                    decorated = standalone
                } else {
                    decorated = RemoteFileItem(
                        name: item.name,
                        path: item.path,
                        isDirectory: false,
                        size: item.size,
                        modifiedDate: item.modifiedDate,
                        sidecarHints: SidecarHints(isAuthoritative: true),
                        revision: item.revision,
                        providerID: item.providerID,
                        parentPath: item.parentPath
                    )
                }
            } else {
                decorated = item
            }

            return RemoteFileItem(
                name: decorated.name,
                path: decorated.path,
                isDirectory: decorated.isDirectory,
                size: decorated.size,
                modifiedDate: decorated.modifiedDate,
                sidecarHints: decorated.sidecarHints.map { hints in
                    SidecarHints(
                        coverPath: hints.coverPath,
                        lyricsPath: hints.lyricsPath,
                        mvPath: hints.mvPath,
                        snapshotFingerprint: hints.snapshotFingerprint,
                        isAuthoritative: hints.isAuthoritative,
                        coverSignature: hints.coverSignature,
                        coverModifiedDate: hints.coverModifiedDate,
                        isResolvedPerOriginalFolder: true
                    )
                },
                revision: decorated.revision,
                providerID: decorated.providerID,
                parentPath: normalizedParentPath
            )
        }
    }

    /// 无同名音频的视频文件独立成曲; 有同名音频时它是那首歌的 sidecar,
    /// 返回 nil 以免同一文件既挂 mvPath 又重复成曲。
    private static func standaloneVideoItem(
        _ item: RemoteFileItem,
        index: DirectoryIndex
    ) -> RemoteFileItem? {
        if let hints = item.sidecarHints, hints.isResolvedPerOriginalFolder {
            return hints.mvPath == item.path ? item : nil
        }
        let basename = (item.name as NSString).deletingPathExtension
        guard !index.containsAudioOrStream(basename: basename) else { return nil }

        let cover = resolvedCover(for: item, basename: basename, index: index)
        let lyricsPath = item.sidecarHints?.lyricsPath
                ?? index.sameNameLyrics(basename: basename)?.path
        let hints = SidecarHints(
            coverPath: cover.path,
            lyricsPath: lyricsPath,
            mvPath: item.path,
            snapshotFingerprint: index.snapshotFingerprint(
                selectedPaths: [cover.path, lyricsPath]
            ),
            isAuthoritative: true,
            coverSignature: cover.signature,
            coverModifiedDate: cover.modifiedDate
        )
        return RemoteFileItem(
            name: item.name,
            path: item.path,
            isDirectory: false,
            size: item.size,
            modifiedDate: item.modifiedDate,
            sidecarHints: hints,
            revision: item.revision,
            providerID: item.providerID,
            parentPath: item.parentPath
        )
    }

    /// A CUE image's sync fingerprint also covers the per-track lyric files
    /// beside it: they never share its name, so the ordinary same-name
    /// fingerprint would not notice one being added, edited or removed.
    static func cueImageItem(_ item: RemoteFileItem, index: DirectoryIndex) -> RemoteFileItem {
        guard index.cueTrackLyricsFingerprint != nil else { return item }
        let hints = item.sidecarHints
        return RemoteFileItem(
            name: item.name,
            path: item.path,
            isDirectory: item.isDirectory,
            size: item.size,
            modifiedDate: item.modifiedDate,
            sidecarHints: SidecarHints(
                coverPath: hints?.coverPath,
                lyricsPath: hints?.lyricsPath,
                mvPath: hints?.mvPath,
                snapshotFingerprint: index.snapshotFingerprint(
                    selectedPaths: [hints?.coverPath, hints?.lyricsPath, hints?.mvPath],
                    includingCueTrackLyrics: true
                ),
                isAuthoritative: hints?.isAuthoritative ?? true,
                coverSignature: hints?.coverSignature,
                coverModifiedDate: hints?.coverModifiedDate
            ),
            revision: item.revision,
            providerID: item.providerID,
            parentPath: item.parentPath
        )
    }

    /// 这首歌的封面图:连接器自己给的优先,其次同名图、文件夹封面。
    private static func resolvedCover(
        for item: RemoteFileItem,
        basename: String,
        index: DirectoryIndex
    ) -> (path: String?, signature: String?, modifiedDate: Date?) {
        if let hints = item.sidecarHints, let path = hints.coverPath {
            return (path, hints.coverSignature, hints.coverModifiedDate)
        }
        guard let cover = index.sameNameCover(basename: basename) ?? index.folderCover() else {
            return (nil, nil, nil)
        }
        return (cover.path, cover.sidecarRevisionSignature, cover.modifiedDate)
    }

    private static func decoratedAudioItem(
        _ item: RemoteFileItem,
        index: DirectoryIndex
    ) -> RemoteFileItem {
        guard item.isDirectory == false else { return item }
        if item.sidecarHints?.isResolvedPerOriginalFolder == true { return item }

        let basename = (item.name as NSString).deletingPathExtension
        let cover = resolvedCover(for: item, basename: basename, index: index)
        let lyricsPath = item.sidecarHints?.lyricsPath
                ?? index.sameNameLyrics(basename: basename)?.path
        let mvPath = item.sidecarHints?.mvPath
                ?? index.sameNameMusicVideo(basename: basename)?.path
        let hints = SidecarHints(
            coverPath: cover.path,
            lyricsPath: lyricsPath,
            mvPath: mvPath,
            snapshotFingerprint: index.snapshotFingerprint(
                selectedPaths: [cover.path, lyricsPath, mvPath]
            ),
            isAuthoritative: true,
            coverSignature: cover.signature,
            coverModifiedDate: cover.modifiedDate
        )
        guard hints.isEmpty == false else { return item }

        return RemoteFileItem(
            name: item.name,
            path: item.path,
            isDirectory: item.isDirectory,
            size: item.size,
            modifiedDate: item.modifiedDate,
            sidecarHints: hints,
            revision: item.revision,
            providerID: item.providerID,
            parentPath: item.parentPath
        )
    }
}

enum RangeFetchPriority: Sendable {
    case userInitiated
    case background
}

struct EmbeddedMetadataWritebackResult: Sendable, Equatable {
    let fileSize: Int64
    let modifiedDate: Date?
    /// Provider-native revision after replacement. Filesystems that do not
    /// expose a durable revision token leave this nil and rely on size/mtime
    /// conflict checks plus the mandatory byte-for-byte remote readback.
    let revision: String?
    let fileSHA256: String
    let verification: EmbeddedMetadataVerification
    var filePath: String? = nil
    /// The file's tags just before this write, read from the working copy.
    /// Undo restores these, not the library row, which can lag the file.
    var previousTags: EmbeddedMetadataVerification? = nil
    /// 刮削写入时文件里已经有（或一样）的内容不再写，什么都没替换。
    var assetsUnchanged = false
    /// 刮削写入时歌词这一项怎么处理的；`.leftForFieldReplace` 要调用方接着按字段替换。
    var assetLyrics: EmbeddedAssetLyricsHandling = .notIncluded
}

enum EmbeddedMetadataWritebackSourceError: LocalizedError, Equatable {
    case unsupported
    case missingStrongRevision
    case conflict
    case invalidResponse
    case remoteVerificationFailed

    var errorDescription: String? {
        switch self {
        case .unsupported:
            return String(localized: "metadata_writeback_error_unsupported")
        case .missingStrongRevision:
            return String(localized: "metadata_writeback_error_missing_revision")
        case .conflict:
            return String(localized: "metadata_writeback_error_conflict")
        case .invalidResponse:
            return String(localized: "metadata_writeback_error_invalid_state")
        case .remoteVerificationFailed:
            return String(localized: "metadata_writeback_error_remote_verification")
        }
    }
}

enum ArtworkFetchPurpose: Sendable {
    case thumbnail
    case fullResolution
    case originalAnimation
}

protocol MusicSourceConnector: Sendable {
    var sourceID: String { get }
    var supportsSidecarWriting: Bool { get }
    /// Safe parallel directory reads for this connector's transport/session model.
    var directoryListingConcurrency: Int { get }
    func canRenameSongFile(_ song: Song) async -> Bool
    func renameSongFile(_ song: Song, stem: String) async throws -> SongFileRenameResult
    func connect() async throws
    func disconnect() async
    func listFiles(at path: String) async throws -> [RemoteFileItem]
    func localURL(for path: String) async throws -> URL
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error>
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error>
    func scanCueSheets(from path: String) async throws -> AsyncThrowingStream<RemoteCueSheetItem, Error>

    /// Returns a remote HTTP(S) URL that can be streamed directly by AVFoundation.
    /// Sources that support streaming (e.g. Synology) return the URL; others return nil.
    func streamingURL(for path: String) async throws -> URL?

    /// Returns a direct HTTP(S) URL for an image file (cover art sidecar).
    /// Used by CachedArtworkView to load covers without downloading to local cache.
    func imageURL(for path: String) async throws -> URL?

    /// Returns an unmodified source artwork URL when the source exposes one.
    /// A nil result deliberately falls back to `imageURL(for:)`; connectors
    /// whose thumbnail endpoint transforms images should override this.
    func originalArtworkURL(for path: String) async throws -> URL?

    /// Resolves and downloads one bounded artwork object inside the connector
    /// operation. Adaptive wrappers can therefore observe a failed image request
    /// and retry it on the alternate route instead of returning a stale LAN URL
    /// that fails later outside the router.
    func fetchArtworkData(
        for reference: String,
        maximumBytes: Int,
        purpose: ArtworkFetchPurpose
    ) async throws -> Data?

    /// Write data to a remote path. Used by sidecar file writing (cover art, lyrics).
    func writeFile(data: Data, to path: String) async throws
    func writeFile(
        data: Data,
        to path: String,
        priority: RangeFetchPriority
    ) async throws
    /// Writes one lyric sidecar and returns the exact remote object that was
    /// observed after the mutation. The synthetic upload path is never reused
    /// as proof for providers whose reads require opaque object IDs.
    func writeLyricsSidecar(
        data: Data,
        target: LyricsSidecarTarget,
        priority: RangeFetchPriority
    ) async throws -> LyricsSidecarWriteReceipt
    /// Confirms that a completed sidecar upload resolves to the exact bytes
    /// requested by the caller. Path-addressed connectors use the shared
    /// readback implementation; opaque-ID providers may verify inside
    /// `writeFile` and acknowledge that verification here.
    func verifySidecarWrite(data: Data, at path: String) async throws

    /// Rewrites selected embedded metadata in the media object and replaces it
    /// on the source with optimistic concurrency and a post-write byte check.
    /// `writesTextTags` is false for saves that only touch the embedded lyrics,
    /// so the file's own title, artist and the rest stay as they are.
    func writeEmbeddedMetadata(
        original: Song,
        updated: Song,
        coverData: Data?,
        lyrics: EmbeddedLyricsEdit,
        writesTextTags: Bool
    ) async throws -> EmbeddedMetadataWritebackResult

    func writeEmbeddedPictures(_ edits: [String: Data], for song: Song) async throws -> EmbeddedMetadataWritebackResult

    /// Rewrites only the embedded comment, with the same guarded whole-file
    /// replacement as `writeEmbeddedMetadata`; every other tag stays as it is.
    func writeEmbeddedComment(
        _ comment: EmbeddedLyricsEdit,
        for song: Song
    ) async throws -> EmbeddedMetadataWritebackResult

    /// 刮削把封面、歌词写进音频文件：同一套整文件事务，替换前按 `policy` 看文件里已有的，
    /// 已有的不换（只补缺失时）、一样的不重写；什么都不用写时不替换文件。
    func writeEmbeddedAssets(
        original: Song,
        coverData: Data?,
        lyrics: EmbeddedLyricsEdit,
        policy: EmbeddedAssetWritePolicy
    ) async throws -> EmbeddedMetadataWritebackResult

    /// The file's current identity and tags, read on their own after a guarded
    /// rewrite found the file changed. Default in `EmbeddedMetadataWritebackCoordinator.swift`.
    func embeddedMetadataSnapshot(for path: String) async throws -> EmbeddedMetadataFileSnapshot

    /// Delete a remote file. Used by song deletion to remove the source audio
    /// file and safe same-name sidecars.
    func deleteFile(at path: String) async throws

    /// 文件页里给整个目录改名、删除。本机、WebDAV、SMB 实现;其余源默认不支持。
    func canMutateDirectories() async -> Bool
    /// Root used in file listings, which may be an SFTP home directory.
    func fileMutationRootPath() async throws -> String?
    /// 同一层里改名。目标已经存在时必须失败,不能覆盖。
    func renameDirectory(at path: String, to newPath: String) async throws
    /// 连同里面的文件和子目录一起删掉。不能删源的根目录。
    func deleteDirectory(at path: String) async throws
    /// 把文件或目录挪到同一个源里的另一个位置(名字不变)。目标已经存在时必须失败。
    func moveItem(at path: String, to newPath: String, isDirectory: Bool) async throws
    /// Copy a shared sidecar, preserving the original and refusing to replace an existing target.
    func copyFileWithoutReplacing(at path: String, to newPath: String) async throws

    /// Delete several remote files in one source operation. Connectors whose
    /// provider exposes a batch API override this together with
    /// `preferredDeleteBatchSize`; the default preserves the existing serial
    /// behaviour for SMB/NFS/WebDAV and other stateful filesystems.
    func deleteFiles(at paths: [String]) async throws
    var preferredDeleteBatchSize: Int { get }

    /// Count audio files in a directory (recursive). Default implementation uses scanAudioFiles.
    func countAudioFiles(in path: String) async throws -> Int

    /// Fetch a byte range of a remote file. Playback and sparse caches require
    /// the returned bytes to match the requested window exactly.
    /// - Parameters:
    ///   - path: Remote path identifier (same as `localURL` accepts).
    ///   - offset: Starting byte offset. Negative values mean "from the end"
    ///     (e.g. `-262144` is the last 256KB) where the connector supports it.
    ///   - length: Number of bytes to fetch.
    /// Default implementation falls back to a full download via `localURL`,
    /// which is correct but slow — cloud connectors should override.
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data
    func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        priority: RangeFetchPriority
    ) async throws -> Data

    /// Fetches a bounded byte window for tag, duration, CUE, or format
    /// inspection. Playback keeps using `fetchRange`, whose response validation
    /// must remain strict enough for sparse-cache writes.
    func fetchMetadataRange(
        path: String,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent
    ) async throws -> Data

    /// 批量预热下载链接 / 元数据。给定一组 path, connector 提前 batch 拿
    /// (并 cache) 后续 fetchRange 需要的 dlink / CDN URL / 鉴权信息。
    ///
    /// 出现意义: 百度网盘 filemetas API 单次 fsids 数组最多 100 个, batch
    /// 后单次调用能换 100 首歌的 dlink, 1w 首库下省 99% API 配额。其他
    /// connector 不需要这个 (NAS 直连 / WebDAV 都没单 path 一次的限速)。
    ///
    /// 默认实现 noop, 不强制 connector 实现。失败不抛错 ── 仅是优化, 失败
    /// 时 backfill 仍能走 single-path 慢路径。
    func prefetchMetadata(paths: [String]) async
}

/// Connectors whose directory protocol can occasionally return a valid but
/// incomplete snapshot use an independent listing before a previously-seen
/// child is treated as deleted.
protocol DestructiveDirectoryListingConfirmingConnector: MusicSourceConnector {
    func listFiles(
        at path: String,
        confirmingPreviouslyObservedPaths paths: Set<String>
    ) async throws -> [RemoteFileItem]
}

struct RemoteDirectoryHTTPStatusError: Error, LocalizedError, Sendable {
    let service: String
    let statusCode: Int
    /// 服务端 Retry-After 要求等的秒数。
    let retryAfter: TimeInterval?
    private let explicitRateLimit: Bool

    init(service: String, statusCode: Int, retryAfter: TimeInterval? = nil,
         isRateLimited: Bool = false) {
        self.service = service
        self.statusCode = statusCode
        self.retryAfter = retryAfter
        self.explicitRateLimit = isRateLimited
    }

    var isRateLimited: Bool {
        explicitRateLimit || RemoteDirectoryRateLimitPolicy.isRateLimited(statusCode: statusCode)
    }

    var errorDescription: String? {
        PMString("error.remoteDirectory.http", service, String(statusCode))
    }
}

/// 元数据 Range 读取拿到的 HTTP 状态, 连同真正回这个状态的主机一起。
///
/// 挂载代理自己报的 500 和跟随 302 之后由对象存储/CDN 报的 500, 在界面上
/// 原本长得一模一样。分不清是哪一端, 就没法判断该去查网关还是查后端 ——
/// 所以把最终响应的主机带进错误描述里。
struct RemoteMetadataHTTPStatusError: Error, LocalizedError, Sendable {
    let service: String
    let statusCode: Int
    /// 最终响应的 host[:port]。取不到 URL 时为 nil。
    let origin: String?
    /// 这个响应是不是跟随重定向之后、由源站以外的主机给出的。
    let followedRedirect: Bool

    init(service: String, statusCode: Int, origin: String? = nil, followedRedirect: Bool = false) {
        self.service = service
        self.statusCode = statusCode
        self.origin = origin
        self.followedRedirect = followedRedirect
    }

    /// 不带本地化前缀的技术细节。
    var statusDetail: String {
        var message = "\(service) metadata request failed: HTTP \(statusCode)"
        if let origin, !origin.isEmpty {
            message += followedRedirect ? " (redirected to \(origin))" : " (\(origin))"
        }
        return message
    }

    /// 沿用 `SourceError.connectionFailed` 的措辞, 界面上这条错误的样子没变,
    /// 只是多了一截"谁回的这个状态"。
    var errorDescription: String? {
        String(format: String(localized: "error_connection_failed %@"), statusDetail)
    }
}

enum RemoteDirectoryTransportErrorPolicy {
    static func isRetryable(_ error: Error) -> Bool {
        if OperationCancellationPolicy.isCancellation(error) { return false }
        if let status = error as? RemoteDirectoryHTTPStatusError {
            return CloudHTTPRetryPolicy.shouldRetry(statusCode: status.statusCode)
        }
        if let sourceError = error as? SourceError {
            switch sourceError {
            case .connectionFailed, .timeout:
                return true
            case .authenticationFailed, .credentialUnavailable, .pathNotFound, .fileNotFound:
                return false
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return CloudHTTPRetryPolicy.shouldRetry(urlErrorCode: nsError.code)
        }
        if nsError.domain == NSPOSIXErrorDomain {
            return [
                Int(ECONNRESET), Int(EPIPE), Int(ENOTCONN), Int(ETIMEDOUT),
                Int(ENETRESET), Int(ECONNABORTED),
            ].contains(nsError.code)
        }
        return false
    }
}

/// One of a song's lyric files as the directory listing shows it.
struct LyricsSidecarTranslation: Sendable, Equatable {
    let path: String
    let fileName: String
    let size: Int64
}

struct LyricsSidecarDocument: Sendable, Equatable {
    let name: String
    /// Address `fetchRange` reads it at.
    let path: String
    let size: Int64
    let modifiedDate: Date?
    var translation: LyricsSidecarTranslation? = nil
}

struct LyricsSidecarTarget: Sendable, Equatable {
    /// Stable address accepted by the provider's upload operation. ID-backed
    /// sources commonly encode the source item plus a suffix here.
    var targetPath: String
    let fileName: String
    /// Directory/container accepted by `listFiles(at:)`. Opaque-ID providers
    /// must supply the source item's actual parent ID instead of deriving this
    /// from the synthetic upload address.
    let containerPath: String
    let exists: Bool
    /// Address of the currently existing sidecar, when one exists. This can be
    /// different from `targetPath` on providers whose reads/deletes require the
    /// uploaded item's own opaque ID.
    let existingPath: String?
    let existingSize: Int64?
    /// Address of the `<base>.ttml`/`.lrc` beside a read-only document. Only a provider
    /// whose `targetPath` is an encoded address supplies it; a plain path or
    /// an ID-plus-suffix address is rewritten textually instead.
    var writableSiblingPath: String?
    /// The song's own base name. A language-tagged document such as
    /// `song.en.vtt` is saved as `song.ttml`, and the base cannot be guessed
    /// from the document's name: a song genuinely called `A.en` would lose its
    /// sidecar to `A.ttml`.
    let songBaseName: String?
    /// Address of the track that translates an `-orig` subtitle document. It
    /// rides along with the read view because this is the only place that has
    /// the directory listing the companion has to be found in.
    let translationPath: String?
    /// Its listed name: on an ID-addressed provider `translationPath` is an
    /// opaque identifier, and the language tag only exists in the name.
    let translationFileName: String?
    let translationSize: Int64?
    /// Where a save goes when the document read here is shared by several
    /// songs: a CUE virtual track that only has the image's album-wide
    /// `<image>.lrc` gets its own per-track file instead of rewriting the
    /// lyrics of every other track.
    var separateWritePath: String?
    let separateWriteFileName: String?
    /// Every lyric file of the song in the listing this target was resolved
    /// from, in the order the lyric sources page numbers them. Empty where a
    /// resolver cannot tell (a CUE virtual track reads one assigned file).
    let documents: [LyricsSidecarDocument]

    /// Source image name checked again by ID-addressed providers before uploading a track's file.
    var cueImageBaseName: String?
    var unresolvedCueTrack = false

    var canModifyCurrentDocument: Bool { !unresolvedCueTrack && separateWritePath == nil }

    var expectedAudioBaseName: String {
        cueImageBaseName ?? (fileName as NSString).deletingPathExtension
    }

    init(
        targetPath: String,
        fileName: String,
        containerPath: String? = nil,
        exists: Bool,
        existingPath: String? = nil,
        existingSize: Int64? = nil,
        writableSiblingPath: String? = nil,
        songBaseName: String? = nil,
        translationPath: String? = nil,
        translationFileName: String? = nil,
        translationSize: Int64? = nil,
        separateWritePath: String? = nil,
        separateWriteFileName: String? = nil,
        documents: [LyricsSidecarDocument] = [],
        cueImageBaseName: String? = nil
    ) {
        self.targetPath = targetPath
        self.fileName = fileName
        self.containerPath = containerPath
            ?? ((targetPath as NSString).deletingLastPathComponent.isEmpty
                ? "/"
                : (targetPath as NSString).deletingLastPathComponent)
        self.exists = exists
        self.existingPath = exists ? existingPath : nil
        self.existingSize = exists ? existingSize : nil
        self.writableSiblingPath = writableSiblingPath
        self.songBaseName = songBaseName
        self.translationPath = translationPath
        self.translationFileName = translationFileName
        self.translationSize = translationSize
        self.separateWritePath = separateWritePath
        self.separateWriteFileName = separateWriteFileName
        self.documents = documents
        self.cueImageBaseName = cueImageBaseName
    }
}

struct LyricsSidecarWriteReceipt: Sendable, Equatable {
    let requestedTargetPath: String
    let writtenPath: String
    let fileName: String
    let containerPath: String
    let remoteSize: Int64
    let readback: Data
}

enum LyricsSidecarTargetPolicy {
    /// 写回、编辑器打开原文的上限。
    static let maximumContentByteCount = 4 * 1_024 * 1_024
    /// 有声书、播客的文字稿只读来显示时的上限:一本几十小时的书,TTML 文字稿
    /// 十几 MB 很常见(#420)。编辑和写回仍按上面的 4 MB。
    static let maximumSpokenWordReadByteCount = 32 * 1_024 * 1_024

    @MainActor
    static func maximumReadByteCount(for song: Song) -> Int {
        SpokenWordStore.shared.isSpokenWord(song)
            ? maximumSpokenWordReadByteCount
            : maximumContentByteCount
    }

    static func resolve(
        for song: Song,
        using connector: any MusicSourceConnector,
        request: LyricsDocumentRequest
    ) async throws -> LyricsSidecarTarget {
        let preferredTargetPath = preferredTargetPath(for: song)
        let directory = (preferredTargetPath as NSString).deletingLastPathComponent
        let containerPath = directory.isEmpty ? "/" : directory
        let songBase = (((song.filePath as NSString).lastPathComponent) as NSString)
            .deletingPathExtension
        let items = try await connector.listFiles(at: containerPath)
        return try await resolveListing(
            for: song, songBase: songBase, containerPath: containerPath, items: items,
            using: connector, request: request, defaultPath: preferredTargetPath
        )
    }

    /// The song's current lyric document — or the one `request` names. This
    /// is the read view: a read-only format such as `.vtt` is returned here so
    /// the editor and the loader see what the user actually has, and
    /// `writeTarget(for:)` keeps it out of the write path.
    static func uniqueExistingItem(
        baseName: String,
        in items: [RemoteFileItem],
        request: LyricsDocumentRequest
    ) throws -> RemoteFileItem? {
        let candidates = uniqueFiles(in: items)
        switch LyricsSidecarSelectionPolicy.select(
            request,
            baseName: baseName,
            names: candidates.map(\.name)
        ) {
        case .none:
            return nil
        case .item(let index):
            return candidates[index]
        case .conflict:
            throw EmbeddedMetadataWritebackSourceError.conflict
        }
    }

    /// Every lyric file of the song in the listing, numbered the way the
    /// lyric sources page shows them.
    static func documents(baseName: String, in items: [RemoteFileItem]) -> [LyricsSidecarDocument] {
        let candidates = uniqueFiles(in: items)
        let names = candidates.map(\.name)
        let documents = LyricsSidecarSelectionPolicy.documents(baseName: baseName, names: names)
        guard !documents.isEmpty else { return [] }
        let index = LanguageTaggedLyricsIndex(fileNames: names)
        return documents.map { position in
            let item = candidates[position]
            let companion = index.translationTrack(forPrimary: item.name, baseName: baseName)
                .flatMap { name in candidates.first { $0.name == name } }
            return LyricsSidecarDocument(
                name: item.name, path: item.path, size: item.size, modifiedDate: item.modifiedDate,
                translation: companion.map { LyricsSidecarTranslation(path: $0.path, fileName: $0.name, size: $0.size) }
            )
        }
    }

    /// A provider may list the same object twice; sorting keeps the choice
    /// reproducible when two candidates are otherwise equal.
    private static func uniqueFiles(in items: [RemoteFileItem]) -> [RemoteFileItem] {
        var uniqueByPath: [String: RemoteFileItem] = [:]
        for item in items where !item.isDirectory {
            uniqueByPath[item.path] = item
        }
        return uniqueByPath.values.sorted { $0.path < $1.path }
    }

    /// The track that translates the document `uniqueExistingItem` just
    /// picked, when the listing holds one. It changes nothing about which
    /// document the song reads; it only travels with it so the loader can
    /// attach it line by line.
    static func translationTrackItem(
        forPrimary existing: RemoteFileItem?,
        baseName: String,
        in items: [RemoteFileItem]
    ) -> RemoteFileItem? {
        guard let existing else { return nil }
        let candidates = uniqueFiles(in: items)
        guard let index = LyricsSidecarSelectionPolicy.translationTrack(
            forPrimary: existing.name,
            baseName: baseName,
            names: candidates.map(\.name)
        ) else { return nil }
        return candidates[index]
    }

    /// The write view of the same document. Sidecar writeback serializes LRC
    /// or TTML, so a read-only document is never the file that gets replaced:
    /// the save creates `<base>.ttml` (or `.lrc` beside an `.elrc`) next to
    /// it and leaves it untouched. The translated companion is not part of a
    /// save either, so the write view does not carry it.
    static func writeTarget(for target: LyricsSidecarTarget) throws -> LyricsSidecarTarget {
        guard !target.unresolvedCueTrack else { throw EmbeddedMetadataWritebackSourceError.conflict }
        if let path = target.separateWritePath, let fileName = target.separateWriteFileName {
            return LyricsSidecarTarget(
                targetPath: path,
                fileName: fileName,
                containerPath: target.containerPath,
                exists: false,
                existingPath: nil,
                existingSize: nil,
                songBaseName: CueTrackLyricsSidecarPolicy.documentBaseName(ofFileName: fileName),
                cueImageBaseName: target.cueImageBaseName
            )
        }
        guard !LyricsSidecarSelectionPolicy.isWritableDocument(fileName: target.fileName) else {
            return target
        }
        let replacement: (targetPath: String, fileName: String)
        if let siblingPath = target.writableSiblingPath {
            replacement = (
                siblingPath,
                LyricsSidecarSelectionPolicy.writableFileName(
                    replacing: target.fileName,
                    baseName: target.songBaseName
                )
            )
        } else if let rewritten = LyricsSidecarSelectionPolicy.writableReplacement(
            targetPath: target.targetPath,
            fileName: target.fileName,
            baseName: target.songBaseName
        ) {
            replacement = rewritten
        } else {
            // Without an address the rewrite can be proved on, refusing is the
            // only answer that cannot destroy the source document.
            throw EmbeddedMetadataWritebackSourceError.conflict
        }
        return LyricsSidecarTarget(
            targetPath: replacement.targetPath,
            fileName: replacement.fileName,
            containerPath: target.containerPath,
            exists: false,
            existingPath: nil,
            existingSize: nil,
            songBaseName: target.songBaseName,
            cueImageBaseName: target.cueImageBaseName
        )
    }

    /// All connectors select from the same listing. ID-based and encoded-path sources
    /// supply the upload address for a name; reads still use the listed item's own path.
    static func resolveListing(
        for song: Song, songBase: String, containerPath: String, items: [RemoteFileItem],
        using connector: any MusicSourceConnector, request: LyricsDocumentRequest,
        defaultPath: String? = nil, address: (@Sendable (String) -> String)? = nil
    ) async throws -> LyricsSidecarTarget {
        var target: LyricsSidecarTarget
        if song.isCueTrack, let assigned = try await cueTrackTarget(
            for: song, songBase: songBase,
            audioFileName: items.first(where: { $0.path == song.filePath && !$0.isDirectory })?.name,
            containerPath: containerPath, items: items, using: connector
        ) {
            target = assigned
            target.cueImageBaseName = songBase
        } else if song.isCueTrack, let stored = storedCueTrackDocument(for: song, containerPath: containerPath, items: items) {
            target = stored
            target.unresolvedCueTrack = true
        } else {
            let existing = try uniqueExistingItem(baseName: songBase, in: items, request: request)
            target = documentTarget(existing, defaultName: defaultPath.map { ($0 as NSString).lastPathComponent } ?? "\(songBase).lrc",
                baseName: songBase, container: containerPath, items: items,
                documents: song.isCueTrack ? [] : documents(baseName: songBase, in: items))
            if let defaultPath, existing == nil { target.targetPath = defaultPath }
            target.unresolvedCueTrack = song.isCueTrack
        }
        if let address {
            target.targetPath = address(target.fileName)
            target.separateWritePath = target.separateWriteFileName.map(address)
            if !LyricsSidecarSelectionPolicy.isWritableDocument(fileName: target.fileName) {
                target.writableSiblingPath = address(LyricsSidecarSelectionPolicy.writableFileName(
                    replacing: target.fileName, baseName: target.songBaseName
                ))
            }
        }
        return target
    }

    /// A CUE virtual track's own lyric document, chosen by the same
    /// `CueTrackLyricsSidecarPolicy` rules the scanners use, so the editor
    /// reads and writes the file the library plays. Without one, the read view
    /// stays on the image's album-wide `<image>.lrc` (if any) but a save gets
    /// a new per-track file. Nil means the track identity could not be verified.
    private static func cueTrackTarget(
        for song: Song,
        songBase: String,
        audioFileName: String? = nil,
        containerPath: String,
        items: [RemoteFileItem],
        using connector: any MusicSourceConnector
    ) async throws -> LyricsSidecarTarget? {
        guard let cuePath = song.cueSheetPath else { return nil }
        let sheet: RemoteFileItem
        if let listed = items.first(where: { !$0.isDirectory && $0.path == cuePath }) {
            sheet = listed
        } else if (cuePath as NSString).pathExtension.lowercased() == "cue" {
            // A CUE can refer to an image in a subdirectory. The scanner kept
            // the sheet's address even though it isn't among the audio's siblings.
            sheet = RemoteFileItem(name: (cuePath as NSString).lastPathComponent, path: cuePath,
                                   isDirectory: false, size: 0, modifiedDate: nil)
        } else { return nil }
        let cue: CueSheet?
        do {
            if song.isDiscImageTrack {
                let embedded = try await ISOAudioReader.sheet(fileName: sheet.name, size: sheet.size) { offset, length in
                    try await connector.fetchMetadataRange(path: sheet.path, offset: offset, length: length)
                }
                var external: [ISOAlbumMetadataPolicy.Sidecar] = []
                for item in items where !item.isDirectory && (item.name as NSString).pathExtension.lowercased() == "cue"
                    && item.size <= Int64(CueSheetScanCache.maximumSheetBytes) {
                    let data = try await connector.fetchMetadataRange(
                        path: item.path, offset: 0,
                        length: min(max(item.size, 64 * 1024), Int64(CueSheetScanCache.maximumSheetBytes))
                    )
                    if let parsed = CueSheetParser.parse(data: data) {
                        external.append(.init(name: item.name, sheet: parsed))
                    }
                }
                if let embedded {
                    let tagged = try await SACDMetadataXML.loading(
                        into: embedded, imageFileName: sheet.name,
                        files: items.filter { !$0.isDirectory }.map { .init(name: $0.name, path: $0.path, size: $0.size) }
                    ) { file, offset, length in
                        try await connector.fetchMetadataRange(path: file.path, offset: offset, length: length)
                    }
                    cue = ISOAlbumMetadataPolicy.merging(tagged, imageFileName: sheet.name, sidecars: external)
                } else {
                    cue = nil
                }
            } else {
                let limit = Int64(CueSheetScanCache.maximumSheetBytes)
                guard sheet.size <= limit else { return nil }
                let data = try await connector.fetchMetadataRange(
                    path: sheet.path, offset: 0, length: sheet.size > 0 ? sheet.size : limit
                )
                cue = CueSheetParser.parse(data: data)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
        let audioName = audioFileName ?? (song.filePath as NSString).lastPathComponent
        guard let cue,
              let cueFile = cue.files.first(where: {
                  (($0.name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent)
                      .caseInsensitiveCompare(audioName) == .orderedSame
              }) ?? (cue.files.count == 1 ? cue.files.first : nil) else {
            return nil
        }
        let tracks = cueFile.tracks
            .filter { $0.type == "AUDIO" && $0.startTime != nil }
            .map { track in
                CueTrackLyricsSidecarPolicy.Track(
                    number: track.number,
                    title: track.title,
                    performer: track.performer ?? cue.performer
                )
            }
        guard let identity = cue.track(
            audioFileName: audioName, startTime: song.isDiscImageTrack ? nil : song.cueStartTime,
            number: song.sacdTrackNumber ?? song.trackNumber, imageTrackKey: song.isoAudioTrack?.key
        ), let track = tracks.first(where: { $0.number == identity.number }) else { return nil }

        let files = uniqueFiles(in: items)
        let candidates = CueTrackLyricsSidecarPolicy.candidateIndices(in: files.map(\.name))
            .map { files[$0] }
        let cueSheetCount = files.filter {
            PrimuseConstants.supportedVirtualTrackExtensions.contains(
                ($0.name as NSString).pathExtension.lowercased()
            )
        }.count
        let assigned = CueTrackLyricsSidecarPolicy.assignments(
            tracks: tracks,
            audioBaseName: songBase,
            cueBaseName: (sheet.name as NSString).deletingPathExtension,
            candidateNames: candidates.map(\.name),
            cueImageCount: max(cueSheetCount, 1)
        )
        if let index = assigned[track.number] {
            let document = candidates[index]
            let baseName = CueTrackLyricsSidecarPolicy.documentBaseName(ofFileName: document.name)
            return documentTarget(document, defaultName: document.name, baseName: baseName, container: containerPath, items: items)
        }

        let newFileName = CueTrackLyricsSidecarPolicy.newDocumentFileName(
            for: track,
            audioBaseName: songBase
        )
        // The policy did not give this name to the track, so a file already
        // carrying it belongs to someone else; overwriting it is never right.
        guard !files.contains(where: {
            $0.name.caseInsensitiveCompare(newFileName) == .orderedSame
        }) else {
            throw EmbeddedMetadataWritebackSourceError.conflict
        }
        let album = try uniqueExistingItem(baseName: songBase, in: items, request: .catalog(pinned: nil))
        let baseName = album == nil ? CueTrackLyricsSidecarPolicy.documentBaseName(ofFileName: newFileName) : songBase
        return documentTarget(album, defaultName: newFileName, baseName: baseName, container: containerPath,
                              items: items, separateWriteName: album == nil ? nil : newFileName)
    }

    /// The per-track file the scanner recorded, for when the sheet itself
    /// cannot be read right now. It still has to be in the listing.
    private static func storedCueTrackDocument(
        for song: Song,
        containerPath: String,
        items: [RemoteFileItem]
    ) -> LyricsSidecarTarget? {
        guard let reference = song.lyricsFileName,
              CueTrackLyricsSidecarPolicy.referencesTrackDocument(reference, audioPath: song.filePath) else {
            return nil
        }
        let referenceName = (reference as NSString).lastPathComponent
        let matches = items.filter { item in
            !item.isDirectory
                && (item.path == reference
                    || (!reference.contains("/")
                        && item.name.caseInsensitiveCompare(referenceName) == .orderedSame))
        }
        guard matches.count == 1, let document = matches.first else { return nil }
        let baseName = CueTrackLyricsSidecarPolicy.documentBaseName(ofFileName: document.name)
        return documentTarget(document, defaultName: document.name, baseName: baseName, container: containerPath, items: items)
    }

    private static func documentTarget(
        _ document: RemoteFileItem?, defaultName: String, baseName: String, container: String,
        items: [RemoteFileItem], documents: [LyricsSidecarDocument] = [], separateWriteName: String? = nil
    ) -> LyricsSidecarTarget {
        let companion = translationTrackItem(forPrimary: document, baseName: baseName, in: items)
        return LyricsSidecarTarget(
            targetPath: document?.path ?? (container as NSString).appendingPathComponent(defaultName),
            fileName: document?.name ?? defaultName, containerPath: container, exists: document != nil,
            existingPath: document?.path, existingSize: document?.size, songBaseName: baseName,
            translationPath: companion?.path, translationFileName: companion?.name, translationSize: companion?.size,
            separateWritePath: separateWriteName.map { (container as NSString).appendingPathComponent($0) },
            separateWriteFileName: separateWriteName, documents: documents
        )
    }

    private static func preferredTargetPath(for song: Song) -> String {
        let songDirectory = (song.filePath as NSString).deletingLastPathComponent
        let songBase = ((song.filePath as NSString).lastPathComponent as NSString)
            .deletingPathExtension

        if let reference = song.lyricsFileName, !reference.isEmpty {
            let resolvedReference = reference.contains("/")
                ? reference
                : (songDirectory as NSString).appendingPathComponent(reference)
            let referenceDirectory = (resolvedReference as NSString).deletingLastPathComponent
            let referenceName = (resolvedReference as NSString).lastPathComponent
            let referenceBase = (referenceName as NSString).deletingPathExtension
            let referenceExtension = (referenceName as NSString).pathExtension.lowercased()
            // A remembered reference only decides where a *new* document goes,
            // so a read-only extension must not be carried over here either.
            if referenceDirectory == songDirectory,
               referenceBase.caseInsensitiveCompare(songBase) == .orderedSame,
               PrimuseConstants.supportedLyricsExtensions.contains(referenceExtension) {
                return resolvedReference
            }
        }
        return (songDirectory as NSString).appendingPathComponent("\(songBase).lrc")
    }
}

protocol LyricsSidecarTargetResolving: MusicSourceConnector {
    func lyricsSidecarTarget(
        for song: Song,
        request: LyricsDocumentRequest
    ) async throws -> LyricsSidecarTarget
}

extension LyricsSidecarTargetResolving {
    /// The song's current document, honouring the file the listener picked.
    func lyricsSidecarTarget(for song: Song) async throws -> LyricsSidecarTarget {
        try await lyricsSidecarTarget(for: song, request: .current(for: song))
    }
}

extension LyricsDocumentRequest {
    /// The song's current document, with the file the listener picked on the
    /// lyric sources page. A CUE virtual track reads the file assigned to
    /// it, so it has no choice to honour.
    static func current(for song: Song) -> Self {
        .current(pinned: song.isCueTrack
            ? nil
            : LyricsDocumentPinStore.shared.effectiveFileName(forSongID: song.id))
    }

    static func catalog(for song: Song) -> Self {
        .catalog(pinned: song.isCueTrack
            ? nil
            : LyricsDocumentPinStore.shared.effectiveFileName(forSongID: song.id))
    }
}

/// A read-only document the listener picked would be saved as a new
/// `.ttml`/`.lrc` beside it, but a file of that name is already there and
/// belongs to the song as another source. Writing would overwrite it.
struct LyricsSidecarReplacementCollision: LocalizedError, Equatable {
    let documentName: String
    let replacementName: String

    var errorDescription: String? {
        String(
            format: String(localized: "lyrics_sources_readonly_collision %@ %@"),
            documentName,
            replacementName
        )
    }
}

extension MusicSourceConnector {
    var supportsSidecarWriting: Bool { false }
    var directoryListingConcurrency: Int { self is any OAuthCloudSource ? 4 : 1 }
    var preferredDeleteBatchSize: Int { 1 }

    /// 默认 noop ── 大多数 connector 不需要预热, 单次 fetchRange 自带的
    /// metadata resolve 已经够。只有受限速 / batch API 收益高的源 (百度网盘)
    /// 才 override。
    func prefetchMetadata(paths: [String]) async {}

    func streamingURL(for path: String) async throws -> URL? { nil }
    func imageURL(for path: String) async throws -> URL? {
        // Default: use streamingURL as fallback (works for any file)
        try await streamingURL(for: path)
    }

    func originalArtworkURL(for path: String) async throws -> URL? { nil }

    func fetchArtworkData(
        for reference: String,
        maximumBytes: Int,
        purpose: ArtworkFetchPurpose
    ) async throws -> Data? {
        try await defaultArtworkData(for: reference, maximumBytes: maximumBytes, purpose: purpose)
    }

    func defaultArtworkData(
        for reference: String,
        maximumBytes: Int,
        purpose: ArtworkFetchPurpose,
        preferredURL: URL? = nil
    ) async throws -> Data? {
        guard maximumBytes > 0 else { return nil }

        let data: Data
        let originalURL = purpose == .originalAnimation
            ? try await originalArtworkURL(for: reference)
            : nil
        let resolvedURL: URL?
        if let preferredURL {
            resolvedURL = preferredURL
        } else if let originalURL {
            resolvedURL = originalURL
        } else {
            resolvedURL = try await imageURL(for: reference)
        }
        if let url = resolvedURL {
            if url.isFileURL {
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard values.isRegularFile == true,
                      let size = values.fileSize,
                      size > 0,
                      size <= maximumBytes else {
                    throw SourceError.connectionFailed("Artwork file is empty or too large")
                }
                data = try Data(contentsOf: url, options: .mappedIfSafe)
            } else {
                var request = URLRequest(url: url)
                request.timeoutInterval = 10
                request.setValue("image/*", forHTTPHeaderField: "Accept")
                request.cachePolicy = .reloadIgnoringLocalCacheData
                let result = try await TrustedHTTPTransport.data(
                    for: request,
                    session: SourceArtworkDataTransport.session,
                    maxBytes: maximumBytes
                )
                if let http = result.1 as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    let failure = HTTPResponseFailure(statusCode: http.statusCode,
                                                      retryAfter: HTTPResponseFailure.retryDelay(from: http))
                    if failure.isRateLimitFailure { throw failure }
                }
                guard let http = result.1 as? HTTPURLResponse,
                      (200...299).contains(http.statusCode),
                      result.0.isEmpty == false else {
                    let status = (result.1 as? HTTPURLResponse).map { String($0.statusCode) } ?? "none"
                    throw SourceError.connectionFailed(
                        "Artwork request returned an invalid response (HTTP \(status), \(result.0.count) bytes)"
                    )
                }
                if let mimeType = http.mimeType?.lowercased(),
                   mimeType.hasPrefix("text/")
                    || mimeType.contains("json")
                    || mimeType.contains("xml") {
                    throw SourceError.connectionFailed(
                        "Artwork endpoint returned non-image data (\(mimeType), \(result.0.count) bytes)"
                    )
                }
                data = result.0
            }
        } else {
            // SMB/NFS and opaque cloud references do not expose a direct URL.
            // Keep this byte read inside the routed operation as well, otherwise
            // successful connection setup could hide a wrong same-address NAS.
            data = try await fetchRange(
                path: reference,
                offset: 0,
                length: Int64(maximumBytes),
                priority: .background
            )
        }

        guard data.isEmpty == false,
              data.count <= maximumBytes,
              SourceArtworkDataValidator.isRecognizedImage(data) else {
            throw SourceError.connectionFailed("Artwork endpoint returned invalid image data")
        }
        return data
    }

    func countAudioFiles(in path: String) async throws -> Int {
        var count = 0
        let stream = try await scanAudioFiles(from: path)
        for try await _ in stream { count += 1 }
        return count
    }

    /// Generic recursive CUE walk built on listFiles. Media-server connectors
    /// use their own SongScanningConnector path and never invoke this; file,
    /// NAS and cloud connectors gain CUE discovery without duplicating it in
    /// every protocol implementation.
    func scanCueSheets(from path: String) async throws -> AsyncThrowingStream<RemoteCueSheetItem, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var pendingDirectories = [path]
                    var visited: Set<String> = []
                    while let directory = pendingDirectories.popLast() {
                        try Task.checkCancellation()
                        guard visited.insert(directory).inserted else { continue }
                        let siblings = try await listFiles(at: directory)
                        for item in siblings {
                            if item.isDirectory {
                                pendingDirectories.append(item.path)
                            } else if PrimuseConstants.supportedCueSheetExtensions.contains(
                                (item.name as NSString).pathExtension.lowercased()
                            ) {
                                continuation.yield(RemoteCueSheetItem(item: item, siblings: siblings))
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    func writeFile(data: Data, to path: String) async throws {
        throw SourceError.connectionFailed("This source does not support file writing")
    }

    /// Connectors without independent I/O lanes preserve their existing write
    /// behaviour. Stateful connectors such as SMB override this overload so a
    /// sidecar upload cannot queue behind playback reads on the foreground lane.
    func writeFile(
        data: Data,
        to path: String,
        priority: RangeFetchPriority
    ) async throws {
        try await writeFile(data: data, to: path)
    }

    func writeLyricsSidecar(
        data: Data,
        target: LyricsSidecarTarget,
        priority: RangeFetchPriority
    ) async throws -> LyricsSidecarWriteReceipt {
        guard !data.isEmpty,
              data.count <= LyricsSidecarTargetPolicy.maximumContentByteCount else {
            throw EmbeddedMetadataWritebackSourceError.remoteVerificationFailed
        }
        try await writeFile(data: data, to: target.targetPath, priority: priority)

        var lastError: Error = EmbeddedMetadataWritebackSourceError.remoteVerificationFailed
        for delay in [0, 150, 450, 1_000, 2_000] {
            if delay > 0 {
                try await Task.sleep(for: .milliseconds(delay))
            }
            try Task.checkCancellation()
            do {
                let matches = try await listFiles(at: target.containerPath).filter {
                    !$0.isDirectory
                        && $0.name.caseInsensitiveCompare(target.fileName) == .orderedSame
                }
                guard matches.count <= 1 else {
                    throw EmbeddedMetadataWritebackSourceError.conflict
                }
                guard let written = matches.first,
                      written.size > 0,
                      written.size <= Int64(LyricsSidecarTargetPolicy.maximumContentByteCount) else {
                    throw EmbeddedMetadataWritebackSourceError.remoteVerificationFailed
                }
                let readback = try await fetchRange(
                    path: written.path,
                    offset: 0,
                    length: written.size,
                    priority: .background
                )
                guard readback.count == Int(written.size) else {
                    throw EmbeddedMetadataWritebackSourceError.remoteVerificationFailed
                }
                return LyricsSidecarWriteReceipt(
                    requestedTargetPath: target.targetPath,
                    writtenPath: written.path,
                    fileName: written.name,
                    containerPath: target.containerPath,
                    remoteSize: written.size,
                    readback: readback
                )
            } catch let error as EmbeddedMetadataWritebackSourceError {
                if case .conflict = error { throw error }
                lastError = error
            } catch {
                if let denial = MetadataWriteFailurePolicy.denial(error) {
                    throw EmbeddedMetadataCoordinatedWritebackError.accessDenied(
                        source: "Lyrics", stage: .readback, reason: denial
                    )
                }
                lastError = error
            }
        }
        throw lastError
    }

    func verifySidecarWrite(data: Data, at path: String) async throws {
        guard !data.isEmpty else {
            throw EmbeddedMetadataWritebackSourceError.remoteVerificationFailed
        }
        let readback = try await fetchRange(
            path: path,
            offset: 0,
            length: Int64(data.count) + 1,
            priority: .background
        )
        guard readback == data else {
            throw EmbeddedMetadataWritebackSourceError.remoteVerificationFailed
        }
    }

    func writeEmbeddedMetadata(
        original: Song,
        updated: Song,
        coverData: Data?,
        lyrics: EmbeddedLyricsEdit,
        writesTextTags: Bool
    ) async throws -> EmbeddedMetadataWritebackResult {
        throw EmbeddedMetadataWritebackSourceError.unsupported
    }

    func writeEmbeddedPictures(_ edits: [String: Data], for song: Song) async throws -> EmbeddedMetadataWritebackResult {
        throw EmbeddedMetadataWritebackSourceError.unsupported
    }

    func writeEmbeddedComment(
        _ comment: EmbeddedLyricsEdit,
        for song: Song
    ) async throws -> EmbeddedMetadataWritebackResult {
        throw EmbeddedMetadataWritebackSourceError.unsupported
    }

    func writeEmbeddedAssets(
        original: Song,
        coverData: Data?,
        lyrics: EmbeddedLyricsEdit,
        policy: EmbeddedAssetWritePolicy
    ) async throws -> EmbeddedMetadataWritebackResult {
        throw EmbeddedMetadataWritebackSourceError.unsupported
    }

    func deleteFile(at path: String) async throws {
        throw SourceError.connectionFailed("This source does not support file deletion")
    }

    func deleteFiles(at paths: [String]) async throws {
        for path in paths {
            try await deleteFile(at: path)
        }
    }

    /// Default fallback: download the whole file via `localURL` then slice.
    /// Correct but slow. Cloud connectors override this with HTTP Range.
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        guard length > 0 else { return Data() }
        // A speculative seed must never become the complete download this
        // fallback performs.
        if SpeculativeRangeRead.isActive { throw SpeculativeRangeReadError.rangeUnsupported }
        let url = try await localURL(for: path)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        let actualOffset: UInt64
        if offset < 0 {
            actualOffset = UInt64(max(0, fileSize + offset))
        } else {
            guard SafeByteRange.exclusiveEnd(offset: offset, length: length) != nil else {
                return Data()
            }
            actualOffset = UInt64(offset)
        }
        try handle.seek(toOffset: actualOffset)
        // `readData(ofLength:)` raises an Objective-C exception when the read
        // fails (a Files-provider item that cannot be materialized, a drive
        // that went away), which Swift cannot catch. This one throws instead.
        return try handle.read(upToCount: Int(length)) ?? Data()
    }

    func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        priority: RangeFetchPriority
    ) async throws -> Data {
        try await fetchRange(path: path, offset: offset, length: length)
    }

    func fetchMetadataRange(
        path: String,
        offset: Int64,
        length: Int64
    ) async throws -> Data {
        try await fetchMetadataRange(
            path: path,
            offset: offset,
            length: length,
            intent: .bulkBounded
        )
    }

    func fetchMetadataRange(
        path: String,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent
    ) async throws -> Data {
        try await fetchRange(
            path: path,
            offset: offset,
            length: length,
            priority: .background
        )
    }

    /// Reads a bounded stream descriptor without ever treating the wrapper as
    /// media. A fresh connector Range read is preferred so regenerated OpenList
    /// links are not hidden behind an old whole-file download cache.
    func readSTRMDescriptor(path: String, knownSize: Int64? = nil) async throws -> STRMDescriptor {
        if let knownSize, knownSize > Int64(STRMDescriptorParser.maximumByteCount) {
            throw STRMDescriptorError.tooLarge(
                actualByteCount: Int(clamping: knownSize),
                maximumByteCount: STRMDescriptorParser.maximumByteCount
            )
        }
        let requestedLength = max(
            1,
            min(knownSize ?? Int64(STRMDescriptorParser.maximumByteCount),
                Int64(STRMDescriptorParser.maximumByteCount))
        )
        let data = try await fetchMetadataRange(path: path, offset: 0, length: requestedLength)
        return try STRMDescriptorParser.parse(data)
    }
}

private enum SourceArtworkDataTransport {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        configuration.httpMaximumConnectionsPerHost = 4
        return URLSession(
            configuration: configuration,
            delegate: SmartSSLDelegate(redirectPolicy: .media),
            delegateQueue: nil
        )
    }()
}

enum SourceArtworkDataValidator {
    /// Navidrome's light grey square with a white five-point star is a valid
    /// image response, but it must not mask a real fallback or become an avatar.
    static func isDefaultArtistPlaceholder(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 16
              ] as CFDictionary), image.width == 16, image.height == 16 else { return false }
        var pixels = [UInt8](repeating: 0, count: 16 * 16 * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: 16, height: 16, bitsPerComponent: 8,
                bytesPerRow: 64, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            return true
        }
        guard rendered else { return false }
        let background = [0, 15, 240, 255].map { Int(pixels[$0 * 4]) }.reduce(0, +) / 4
        guard (210...248).contains(background) else { return false }
        let mask: [Int] = [0, 0, 0, 0, 0x0180, 0x0180, 0x0bc0, 0x0ff0,
                           0x07e0, 0x03c0, 0x07e0, 0x0420, 0, 0, 0, 0]
        var differences = 0
        var brightest = 0
        for index in 0..<256 {
            let red = Int(pixels[index * 4])
            let green = Int(pixels[index * 4 + 1])
            let blue = Int(pixels[index * 4 + 2])
            guard pixels[index * 4 + 3] >= 250,
                  max(red, green, blue) - min(red, green, blue) <= 8,
                  red >= background - 8 else { return false }
            brightest = max(brightest, red)
            let foreground = red > (background + 255) / 2
            let expected = mask[index / 16] & (1 << (index % 16)) != 0
            if foreground != expected { differences += 1 }
        }
        return brightest >= 250 && differences <= 8
    }

    static func isRecognizedImage(_ data: Data) -> Bool {
        ArtworkImageCompatibility.isCompleteImage(data)
            && !ArtworkImageCompatibility.hasRedundantJPEGSampling(data)
    }
}

protocol SongScanningConnector: MusicSourceConnector {
    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error>
}

struct ServerCatalogScanStatus: Sendable, Equatable {
    let isScanning: Bool
    let itemCount: Int64?
    let lastCompletedScanAt: Date?
    /// Fingerprint of what the catalogue holds (per-library totals and newest
    /// rows) for servers that keep no scan clock. Changes when rows arrive or
    /// leave; stays put while nothing does.
    var contentRevision: String? = nil
    /// Rows saved since the `changedSince` the caller passed, or nil when the
    /// server cannot say (or answered in a way that cannot be a filtered count).
    var changedItemCount: Int? = nil
    /// The server's clock at the time of the check, from its `Date` header.
    var serverObservedAt: Date? = nil
}

enum ServerCatalogScanRequestResult: Sendable, Equatable {
    case accepted(ServerCatalogScanStatus)
    case unsupported
    case permissionDenied
}

/// Read-only server state used to decide whether an authoritative local
/// catalogue refresh is necessary. This capability never starts a server scan,
/// and its cost must not grow with the catalogue: a status call, or a handful
/// of one-row requests. `changedSince` asks servers that can filter by save
/// time how many rows changed after it; the others ignore it.
protocol ServerCatalogChangeDetectingConnector: MusicSourceConnector {
    func fetchServerCatalogScanStatus(changedSince: Date?) async throws -> ServerCatalogScanStatus
}

/// 标准媒体服务器实时曲库搜索能力。仅调用服务端自有标准曲库检索接口。
protocol ServerSongSearchingConnector: MusicSourceConnector {
    func searchServerSongs(query: String, limit: Int) async throws -> [Song]
}

/// 按需读取媒体服务器单曲的真实服务端文件路径。
protocol ServerSongPathProvidingConnector: MusicSourceConnector {
    func fetchServerFilePath(for path: String) async throws -> String?
}

/// Explicit, opt-in server mutation used only by Navidrome's launch refresh.
/// Unsupported implementations and non-admin accounts return a capability
/// result so local catalogue refresh can continue without surfacing a false
/// credential failure.
protocol ServerCatalogScanRequestingConnector: MusicSourceConnector {
    func requestServerCatalogScan() async throws -> ServerCatalogScanRequestResult
}

/// Resolves an OpenList `.strm` source-relative target against the connector's
/// configured WebDAV origin. Keeping this as a capability preserves the
/// behavior when WebDAV is wrapped by adaptive route selection.
protocol OpenListSTRMResolvingConnector: MusicSourceConnector {
    func openListSTRMURL(for reference: String) async throws -> URL?
    func localOpenListSTRMURL(for reference: String) async throws -> URL
    /// Downloads into a temporary file while enforcing `maximumBytes` during
    /// transport. The caller owns and must remove or move the returned URL.
    func downloadBoundedOpenListSTRM(
        for reference: String,
        maximumBytes: Int64
    ) async throws -> URL
    func fetchOpenListSTRMMetadataRange(
        for reference: String,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent
    ) async throws -> Data
}

extension OpenListSTRMResolvingConnector {
    func fetchOpenListSTRMMetadataRange(
        for reference: String,
        offset: Int64,
        length: Int64
    ) async throws -> Data {
        try await fetchOpenListSTRMMetadataRange(
            for: reference,
            offset: offset,
            length: length,
            intent: .bulkBounded
        )
    }
}

/// Lets local and mounted-file connectors compare cheap fingerprints before opening media.
protocol ExistingSongAwareScanningConnector: SongScanningConnector {
    func scanSongs(from path: String, existingSongs: [Song]) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error>
    func scanSongs(from path: String, existingCatalog: ScanExistingSongsFromCatalog) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error>
}

extension ExistingSongAwareScanningConnector {
    func scanSongs(from path: String, existingCatalog: ScanExistingSongsFromCatalog) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        try await scanSongs(from: path, existingSongs: existingCatalog.start.ids.compactMap { existingCatalog.startSong($0) })
    }
}

enum PagedSongCatalogError: Error, Sendable, Equatable {
    case unavailable
    case snapshotChangedDuringPagination
    /// The server is rebuilding its own library right now. Nothing read in
    /// this window is a stable catalogue, so the walk waits instead of
    /// spending its snapshot retries.
    case serverScanInProgress
}

struct PagedSongCatalogPage: Sendable {
    let songs: [ConnectorScannedSong]
    /// Includes non-audio rows that occupy the server's offset window, so
    /// duplicate/moving-page detection remains aligned with `nextOffset`.
    let itemIDs: [String]
    let nextOffset: Int?
}

/// Songs can be published while optional album metadata is still being read.
/// The caller applies the enrichment before committing the final snapshot.
protocol ServerCatalogEnrichingConnector: MusicSourceConnector {
    func beginCatalogEnrichment(scanID: UUID, revision: String?) async throws
    func finishCatalogEnrichment(
        scanID: UUID,
        progress: (@Sendable (Int) async -> Void)?
    ) async throws -> ServerCatalogEnrichment?
    func endCatalogEnrichment(scanID: UUID) async
}

/// A whole-library connector whose `scanSongs` walk keeps going when the
/// catalogue moves under it (see `CatalogWalkDriftTracker`). Asked once the
/// scan's streams have finished: a walk that drifted may add and update rows
/// but must not remove any. Taking the observation clears it; one left behind
/// by a failed scan only costs the next scan its removals.
protocol CatalogDriftReportingConnector: MusicSourceConnector {
    func takeCatalogDriftObservation() async -> Bool
}

/// 整库走查顺带读到的服务端评分(条目 id → 1…5,0 = 未评分)。取走即清空;
/// 由评分同步在扫描提交之后按基线决定要不要采纳(#172)。
protocol ServerRatingObservingConnector: MusicSourceConnector {
    func takeObservedServerRatings() async -> [String: Int]
    /// 同一次走查里每首歌属于服务端哪张专辑(歌曲条目 id → 专辑 id),用来把服务端的
    /// 专辑评分对到本机的专辑上。取走即清空;不报专辑的源返回空。
    func takeObservedSongAlbumIDs() async -> [String: String]
}

extension ServerRatingObservingConnector {
    func takeObservedSongAlbumIDs() async -> [String: String] { [:] }
}

/// 服务端的专辑评分(#172)。目前只有 Navidrome。
protocol ServerAlbumRatingConnector: MusicSourceConnector {
    /// 打过分的专辑(服务端专辑 id → 1…5)。服务端的专辑列表不带评分时返回 nil ——
    /// 那不等于「都没评分」,不能拿来清本机的评分。
    func fetchRatedServerAlbums() async throws -> [String: Int]?
    /// nil 表示没评分;专辑不存在、响应不对时抛错。
    func fetchServerAlbumRating(albumID: String) async throws -> Int?
    /// 写入 1…5,nil 清除;写完读回确认,返回服务端确认后的值。
    func setServerAlbumRating(albumID: String, rating: Int?) async throws -> Int?
}

/// 按库组织的服务器(Jellyfin/Emby 的库、Plex 的分区、Audiobookshelf 的 library)。
/// 源设置里按库选「音乐 / 有声 / 不同步」要先列出库;整库走查读过哪些库也记下来,
/// 扫描收尾时取走,服务端标成有声书的库第一次见到就默认归到有声。
protocol ServerLibraryListingConnector: MusicSourceConnector {
    /// 账号能看到的、装音频的库,带服务端声明的内容类型。
    func fetchServerLibraries() async throws -> [ServerLibraryDescriptor]
    /// 上一次整库走查读过的库;取走即清空,没走过就是 nil。
    func takeObservedServerLibraries() async -> [ServerLibraryDescriptor]?
}

/// 服务端记的一条收听进度,已经换算到本机一首歌(书里的一个文件 / 播客的一集)上。
struct ServerListeningProgress: Sendable, Equatable {
    let songPath: String
    /// 这首歌内的位置(秒)。
    let position: TimeInterval
    let duration: TimeInterval
    let isFinished: Bool
    /// 服务端最后一次改这条进度的时间;本机与它按最后写入者获胜合并。
    let updatedAt: Date
}

/// 服务端自己记着每本书 / 每一集收听进度的源(Audiobookshelf、Ting Reader)。Audiobookshelf 的进度是整本书的
/// 时间轴,连接器负责和本机按文件记的位置互相换算;Ting Reader 按章记,一一对应。
protocol ServerListeningProgressConnector: MusicSourceConnector {
    /// 服务端记的进度,只回 `songPaths` 里有的条目。
    func fetchServerListeningProgress(for songPaths: [String]) async throws -> [ServerListeningProgress]
    /// `songPath` 所在那本书(Ting Reader 一本书、Audiobookshelf 一个条目)每一条在服务端的进度,现取。
    /// 续播时拿来看别的设备是不是已经听到了这本书的另一条。
    func fetchServerBookListeningProgress(containing songPath: String) async throws -> [ServerListeningProgress]
    /// 把本机这首歌的位置报到服务端。
    func reportListeningProgress(songPath: String, position: TimeInterval, duration: TimeInterval, isFinished: Bool) async throws
}

protocol TingReaderProgressConnector: MusicSourceConnector {
    func fetchRecentListeningProgress() async throws -> [TingReaderListeningProgress]
}

/// 服务端按书设了片头 / 片尾跳过秒数的源(Ting Reader)。
protocol ServerSpokenWordIntroOutroConnector: MusicSourceConnector {
    /// `songPath` 所在那本书现在的设置;书已经不在了是 nil。
    func fetchSpokenWordIntroOutro(songPath: String) async throws -> SpokenWordIntroOutro?
}

/// 服务端给得出章节标记的源:流式播放时本机没有文件可解析,章节从这里来。
protocol ServerChapterProvidingConnector: MusicSourceConnector {
    func fetchServerChapters(songPath: String) async throws -> [MediaChapter]
}

/// Authoritative catalogue pages that can be staged without publishing a
/// partial source snapshot. The caller persists `resumeState` only together
/// with all songs returned through that page.
protocol ResumablePagedSongCatalogConnector: MusicSourceConnector {
    func stableSongCatalogRevision() async throws -> String?
    func songCatalogPage(from path: String, offset: Int) async throws -> PagedSongCatalogPage
    func songCatalogPage(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage
    func preferredSongCatalogPageSize() async throws -> Int
    /// Rows the flattened catalogue is expected to yield, when the provider
    /// reports a total. It turns the scan card from an open-ended counter into
    /// real progress, which is the difference between "1106" and "1106 / 70234"
    /// on a library that takes minutes to walk. Nil keeps the open counter.
    func expectedSongCatalogCount() async throws -> Int?
}

extension ResumablePagedSongCatalogConnector {
    func expectedSongCatalogCount() async throws -> Int? { nil }
    func preferredSongCatalogPageSize() async throws -> Int { SubsonicCatalogPagingPolicy.pageSize }
    func songCatalogPage(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage {
        try await songCatalogPage(from: path, offset: offset)
    }
}

struct SongCatalogChanges: Sendable {
    var upserts: [ConnectorScannedSong]
    // crash-pattern: allow song-id-collection-property transient single-pass server catalogue ID set returned during incremental sync
    var authoritativeSongIDs: Set<String>?
    var hierarchyItems: [SourceSyncIndexedItem]
    var marker: ServerCatalogSyncMarker
}

/// A catalogue that can describe what changed since a previous pass instead of re-transferring every row.
protocol IncrementalSongCatalogConnector: ResumablePagedSongCatalogConnector {
    func songCatalogChanges(since marker: ServerCatalogSyncMarker, knownSongs: [Song], progress: SongCatalogChangeProgress?) async throws -> SongCatalogChanges
    func songCatalogChanges(since marker: ServerCatalogSyncMarker, knownEntries: [(id: String, filePath: String)], progress: SongCatalogChangeProgress?) async throws -> SongCatalogChanges
}

extension IncrementalSongCatalogConnector {
    func songCatalogChanges(since marker: ServerCatalogSyncMarker, knownEntries: [(id: String, filePath: String)], progress: SongCatalogChangeProgress?) async throws -> SongCatalogChanges {
        try await songCatalogChanges(since: marker, knownSongs: knownEntries.map { Song(id: $0.id, title: "", fileFormat: .mp3, filePath: $0.filePath, sourceID: sourceID) }, progress: progress)
    }
}

/// Reports how far a change pass has got, in rows compared against the
/// catalogue. Finding a deletion means reading the complete id listing, which
/// on a large library is a minute of requests the card would otherwise spend
/// on a motionless label.
typealias SongCatalogChangeProgress = @Sendable (_ checkedCount: Int, _ totalCount: Int) -> Void

struct IncrementalSourceChanges: Sendable {
    var cursors: [String: String]
    var changedParentPaths: Set<String>
    var deletedStableKeys: Set<String>
    var requiresDeepScan: Bool
    var reconciledIndex: SourceSyncIndex?
    var identityAliases: [String: String]?
    var rootIdentities: [SourceSyncRootIdentity]?
    var missingStableKeys: [String: Int]?
    var reconciliation: SourceSyncReconciliation?
    var telemetry: SourceSyncTelemetry?

    init(
        cursors: [String: String],
        changedParentPaths: Set<String> = [],
        deletedStableKeys: Set<String> = [],
        requiresDeepScan: Bool = false,
        reconciledIndex: SourceSyncIndex? = nil,
        identityAliases: [String: String]? = nil,
        rootIdentities: [SourceSyncRootIdentity]? = nil,
        missingStableKeys: [String: Int]? = nil,
        reconciliation: SourceSyncReconciliation? = nil,
        telemetry: SourceSyncTelemetry? = nil
    ) {
        self.cursors = cursors
        self.changedParentPaths = changedParentPaths
        self.deletedStableKeys = deletedStableKeys
        self.requiresDeepScan = requiresDeepScan
        self.reconciledIndex = reconciledIndex
        self.identityAliases = identityAliases
        self.rootIdentities = rootIdentities
        self.missingStableKeys = missingStableKeys
        self.reconciliation = reconciliation
        self.telemetry = telemetry
    }
}

/// Native provider change feed. Implementations return directory scopes to
/// reconcile; they never mutate the library or persist a cursor themselves.
protocol IncrementalMusicSourceConnector: MusicSourceConnector {
    func initialChangeCursors(for roots: [String]) async throws -> [String: String]
    func changes(
        since cursors: [String: String],
        roots: [String],
        index: SourceSyncIndex
    ) async throws -> IncrementalSourceChanges
}

/// Marker for connectors whose new songs should derive their local ID from a
/// provider-stable item ID. Existing rows still win through the migration
/// index, preserving every playlist/history/cache reference.
protocol StableProviderSongIdentityConnector: MusicSourceConnector {}

struct SourceRootResolution: Sendable {
    var effectiveRoots: [String]
    var identities: [SourceSyncRootIdentity]
}

enum SourceRootResolutionError: Error, Sendable {
    case requiresReselection(String)
    /// Google Drive:令牌和源的配置对不上(半迁移),或者已授权文件列表答不上来。不返回不完整的
    /// 列表,扫描就此结束、一首不删,源上提示重新选择文件。
    case pickedFilesReselectionRequired
    /// Google Drive:旧的整盘授权被 Google 停用了,要改用选择文件。
    case googleDriveLegacyAccessDisabled
}

extension SourceRootResolutionError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .requiresReselection:
            return nil
        case .pickedFilesReselectionRequired:
            return String(localized: "gdrive_reselection_required")
        case .googleDriveLegacyAccessDisabled:
            return String(localized: "gdrive_legacy_access_disabled")
        }
    }
}

protocol PersistentRootIdentityConnector: MusicSourceConnector {
    func resolveRootIdentities(
        configuredRoots: [String],
        previous: [SourceSyncRootIdentity]
    ) async throws -> SourceRootResolution
}

enum BaiduSnapshotExecutionError: Error, Sendable {
    case budgetExhausted(BaiduSnapshotBudgetStopReason, SourceSyncTelemetry)
    case snapshotRestartRequired(SourceSyncTelemetry)
    case reconciliationRequiresDeepScan(SourceSyncTelemetry)
}

/// Snapshot traversal is resumable but remains uncommitted until the complete
/// selected tree has been listed. This is intentionally not described as a
/// native provider delta feed: Baidu does not expose one.
protocol ResumableSnapshotMusicSourceConnector: MusicSourceConnector {
    /// A format marker for the last committed complete snapshot. This is not a
    /// provider cursor and must never be used to advertise native change-feed
    /// support or schedule background periodic synchronization.
    func initialSnapshotMarker(for roots: [String]) async throws -> [String: String]
    func snapshotChanges(
        from state: SourceSyncState,
        roots: [String],
        rootIdentities: [SourceSyncRootIdentity],
        resumeState: BaiduSnapshotResumeState?,
        budget: BaiduSnapshotRefreshBudget,
        progress: @escaping @Sendable (
            BaiduSnapshotResumeState,
            SourceSyncTelemetry
        ) async -> Void
    ) async throws -> IncrementalSourceChanges
}

/// Tracks provider requests across the authoritative directory reads that
/// materialize a completed snapshot diff. This phase must finish atomically;
/// the app lifecycle cancels it and the completed snapshot remains resumable.
protocol SnapshotReconciliationBudgetConnector: MusicSourceConnector {
    func beginSnapshotReconciliationBudget(
        _ budget: BaiduSnapshotRefreshBudget,
        consumed: SourceSyncTelemetry?
    ) async
    func reserveSnapshotReconciliationDirectory() async throws
    func checkSnapshotReconciliationBudget() async throws
    func finishSnapshotReconciliationBudget() async -> SourceSyncTelemetry?
}

/// A song-scanning connector whose API supplies useful metadata on every
/// scan. Existing user-enriched rows are preserved, but missing or visibly
/// corrupted server fields may be refreshed without requiring file changes.
protocol RefreshingMetadataSongConnector: SongScanningConnector {}

struct MediaServerWritebackResult: Sendable {
    var metadataWritten = false
    var coverWritten = false
    var lyricsWritten = false
    var lyricsRemoved = false
    var unsupported: [String] = []
    var errors: [String] = []
    var fieldResults: [TagMetadataFieldWritebackResult] = []

    var succeeded: Bool {
        errors.isEmpty
    }
}

/// Native metadata writeback for media-server libraries. This is separate
/// from sidecar file writing because Jellyfin/Emby/Plex expose item APIs and
/// opaque IDs rather than writable source-directory paths.
protocol MediaServerWritebackConnector: MusicSourceConnector {
    func writeScrapedMetadata(
        original: Song,
        updated: Song,
        coverData: Data?,
        lyricsLines: [LyricLine]?,
        lyricsContent: String?
    ) async -> MediaServerWritebackResult

    func removeLyrics(for song: Song) async -> MediaServerWritebackResult
}

/// 服务端曲库源(Subsonic / Navidrome、Jellyfin / Emby / Plex 等)向服务器回报播放的能力。
/// Navidrome 不把单纯的 stream 视为一次播放, 必须显式 scrobble 才会更新
/// 播放次数 / "最近播放" / 转发到服务端配置的 Last.fm·ListenBrainz。
/// - submission == false → "正在播放" (now playing, 不计入历史)
/// - submission == true  → "已播放" (计入播放次数 / 历史), `playedAt` 是听满的那一刻,
///   服务器接受播放时间的就照它记(补报时不能记成补报的时间)。
/// 没送到就抛错, 调用方据此决定「已播放」要不要留着补报; 这类源里没有某种回报的直接返回。
/// 调用方从不在播放路径上等它。
protocol ServerScrobblingConnector: MusicSourceConnector {
    func scrobble(songPath: String, submission: Bool, playedAt: Date) async throws
}

/// 播放回报没送到的原因(待补报队列靠它分辨要不要留着)。
enum ServerPlaybackReportError: Error, Sendable, Equatable {
    /// 路径里读不出服务器上的曲目 id。
    case invalidSongReference
    /// 这个源暂时拿不到能回报的连接器(凭据读不出、线路还没定、源正在改配置)。
    case connectorUnavailable
    /// 服务器回了这个 HTTP 状态。
    case httpStatus(Int)
    /// 服务器回应了, 但明确不收(应用层错误码)。
    case rejected(String)
    /// 服务器回应了, 说自己出错了(应用层的通用错误)。
    case serverFailure(String)
}

enum ServerListeningStatsConnectorError: LocalizedError, Equatable, Sendable {
    case invalidSnapshot
    case accountAmbiguous
    case historyChangedDuringPagination

    var errorDescription: String? {
        switch self {
        case .invalidSnapshot:
            return String(localized: "stats_server_error_invalid_snapshot")
        case .accountAmbiguous:
            return String(localized: "stats_server_error_account_ambiguous")
        case .historyChangedDuringPagination:
            return String(localized: "stats_server_error_history_changed")
        }
    }
}

/// A read-only, fully collected listening snapshot for one authenticated server account.
/// Connectors must not return partial pages and must never merge local playback history.
protocol ServerListeningStatsConnector: MusicSourceConnector {
    func fetchServerListeningStats() async throws -> ServerListeningStatsPayload
}

/// 服务端上的一份用户歌单。`trackIDs` 是**服务端原生 item ID**(Subsonic 的
/// child id / Jellyfin 的 item id), 不是 Primuse 的 `Song.id` —— connector 不
/// 认识本地曲库, 由 `ServerPlaylistSyncService` 通过
/// `ServerPlaylistIdentity.serverItemID(fromFilePath:)` 建索引换算。
struct ServerPlaylist: Sendable {
    /// 服务端歌单 ID, 用来派生稳定的本地镜像歌单 ID。
    let id: String
    let name: String
    /// nil 表示此来源没有提供简介；空字符串表示服务器已清空简介。
    let descriptionText: String?
    /// Source-owned playlist image reference. It remains source-relative or
    /// connector-rewritable so credentials and routes can be refreshed later.
    let coverArtReference: String?
    /// 服务端返回的曲目顺序, 保持原样。
    let trackIDs: [String]
    /// 未扫描入库的曲目仍可用这些元数据显示占位；顺序以 trackIDs 为准。
    let tracks: [ExternalPlaylistTrack]
    /// 服务端自报的曲目数(Subsonic `songCount`)。与 `trackIDs.count` 不一致
    /// 说明响应被截断; 用来区分"服务端歌单真的空了"和"这次没取到曲目",
    /// 后者不能清空已有镜像。
    let reportedTrackCount: Int?
    /// 当前账户不能往里加歌(别人的歌单、智能歌单)。只对支持追加的源有意义。
    let isReadOnly: Bool
    /// 服务端按规则生成的歌单(Navidrome `.nsp`), 谁都不能手动加歌。
    let isSmartPlaylist: Bool
    /// 服务端曲目 ID → 能直接按这个 ID 播放的歌(仅歌单内插件在线曲目)。
    // crash-pattern: allow library-array-property bounded by collection-only online tracks inside a single server playlist response
    let playableSongs: [String: Song]

    init(
        id: String,
        name: String,
        coverArtReference: String? = nil,
        trackIDs: [String],
        tracks: [ExternalPlaylistTrack] = [],
        reportedTrackCount: Int? = nil,
        isReadOnly: Bool = false,
        isSmartPlaylist: Bool = false,
        playableSongs: [String: Song] = [:],
        descriptionText: String? = nil
    ) {
        self.id = id
        self.name = name
        self.descriptionText = descriptionText
        self.coverArtReference = coverArtReference
        self.trackIDs = trackIDs
        self.tracks = tracks
        self.reportedTrackCount = reportedTrackCount
        self.isReadOnly = isReadOnly || isSmartPlaylist
        self.isSmartPlaylist = isSmartPlaylist
        self.playableSongs = playableSongs
    }

    func withReadOnly(_ isReadOnly: Bool) -> ServerPlaylist {
        ServerPlaylist(
            id: id,
            name: name,
            coverArtReference: coverArtReference,
            trackIDs: trackIDs,
            tracks: tracks,
            reportedTrackCount: reportedTrackCount,
            isReadOnly: isReadOnly,
            isSmartPlaylist: isSmartPlaylist,
            playableSongs: playableSongs,
            descriptionText: descriptionText
        )
    }
}

protocol ServerPlaylistDescriptionConnector: MusicSourceConnector {
    func updateServerPlaylistDescription(id: String, description: String) async throws -> ServerPlaylist
}

/// 一次服务端歌单同步所见到的快照。
///
/// `failedPlaylistIDs` 是已经出现在服务端歌单列表中、但本次无法完整取得曲目
/// 明细的歌单。调用方必须保留这些 ID 对应的现有本地镜像；只有既不在
/// `playlists`、也不在 `failedPlaylistIDs` 中且索引完整时，才可以视为已从服务端删除。
struct ServerPlaylistSnapshot: Sendable {
    let playlists: [ServerPlaylist]
    let failedPlaylistIDs: Set<String>
    let isIndexComplete: Bool

    init(playlists: [ServerPlaylist], failedPlaylistIDs: Set<String> = [], isIndexComplete: Bool = true) {
        self.playlists = playlists
        self.failedPlaylistIDs = failedPlaylistIDs
        self.isIndexComplete = isIndexComplete
    }

    /// 群晖 Audio Station 保留未入库条目，自报数量按读取到的成员计，
    /// 不会让镜像被当成「被截断」而一直不更新。
    init(_ audioStation: SynologyAudioStationPlaylistMirrorSnapshot) {
        self.init(
            playlists: audioStation.playlists.map(ServerPlaylist.init),
            failedPlaylistIDs: audioStation.failedPlaylistIDs,
            isIndexComplete: audioStation.isIndexComplete
        )
    }

    /// 道理鱼:iPhone、Mac 的连接器与电视端共用。
    init(_ daoLiYu: DaoLiYuPlaylistSnapshot) {
        self.init(
            playlists: daoLiYu.playlists.map(ServerPlaylist.init),
            failedPlaylistIDs: daoLiYu.failedPlaylistIDs,
            isIndexComplete: daoLiYu.isIndexComplete
        )
    }
}

extension ServerPlaylist {
    init(_ audioStation: SynologyAudioStationPlaylistMirror) {
        self.init(
            id: audioStation.id, name: audioStation.name,
            trackIDs: audioStation.trackIDs, tracks: audioStation.tracks, reportedTrackCount: audioStation.trackIDs.count,
            isReadOnly: audioStation.isSmart, isSmartPlaylist: audioStation.isSmart
        )
    }

    init(_ daoLiYu: DaoLiYuPlaylist) {
        self.init(
            id: daoLiYu.id, name: daoLiYu.name,
            trackIDs: daoLiYu.trackIDs, tracks: daoLiYu.tracks, reportedTrackCount: daoLiYu.trackIDs.count
        )
    }
}

/// 服务端曲库源暴露用户歌单的能力 (Subsonic getPlaylists/getPlaylist,
/// Jellyfin/Emby/Plex 的 playlist item API)。
///
/// 只读: Primuse 侧的编辑不回写服务端, 镜像歌单在下次扫描时被服务端内容覆盖。
protocol ServerPlaylistConnector: MusicSourceConnector {
    func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot
    /// 逐个读歌单明细的源在每读全一个时交出它, 让界面先显示; 最终快照照旧返回,
    /// 只有它能决定删掉哪些镜像。一次拿到全部的源用默认实现, 不回调。
    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot
}

typealias ServerPlaylistProgress = @Sendable (ServerPlaylist) async -> Void

extension ServerPlaylistConnector {
    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        try await fetchServerPlaylists()
    }
}

/// 往服务端已有歌单里追加歌曲(Subsonic `updatePlaylist`、Emby / Jellyfin
/// `POST /Playlists/{id}/Items`、Plex `PUT /playlists/{id}/items`、Songloft
/// `POST /playlists/{id}/songs`、Audio Station `updatesongs`、飞牛 `/playlist/add-track`、道理鱼
/// `POST /playlists/{id}/tracks/batch`)。只追加, 不删不排序 ——
/// 镜像歌单其余的编辑仍以服务端为准。返回追加后服务端的完整明细, 调用方用它
/// 直接刷新本地镜像。
protocol ServerPlaylistAppendingConnector: MusicSourceConnector {
    func appendToServerPlaylist(id: String, itemIDs: [String]) async throws -> ServerPlaylist
}

enum ServerPlaylistRemovalResult: Sendable {
    case updated(ServerPlaylist)
    case readOnly(ServerPlaylist)
}

protocol ServerPlaylistRemovingConnector: MusicSourceConnector {
    func removeFromServerPlaylist(id: String, itemIDs: Set<String>) async throws -> ServerPlaylistRemovalResult
}

enum ServerPlaylistReorderResult: Sendable {
    /// 服务器已按新先后保存, 带着回读核对过的明细。
    case updated(ServerPlaylist)
    /// 智能歌单或别人的歌单, 当前账户改不了, 没有写。
    case readOnly(ServerPlaylist)
    /// 服务器上的明细和排序时依据的不一样了(别处刚加、删或排过), 没有写。
    case changed(ServerPlaylist)
}

/// 服务器歌单换先后(#449, Subsonic 系)。只换先后, 交上去的必须是服务器眼下明细的一个排列,
/// 写完回读核对; 不支持的写法由连接器自己退回别的写法, 不让调用方分辨服务器版本。
protocol ServerPlaylistReorderingConnector: MusicSourceConnector {
    /// 排序前读一次明细, 先后原样; 有读不出的条目时报错, 不拿残缺的明细去重写。
    func serverPlaylistForReordering(id: String) async throws -> ServerPlaylist
    /// 把 `expectedTrackIDs`(排序时读到的明细)换成 `orderedTrackIDs` 的先后。写之前再读一次,
    /// 和 `expectedTrackIDs` 不完全一样就不写、返回 `.changed`。
    func reorderServerPlaylist(
        id: String,
        expectedTrackIDs: [String],
        orderedTrackIDs: [String]
    ) async throws -> ServerPlaylistReorderResult
}

enum ServerPlaylistReorderError: LocalizedError, Equatable {
    case readOnly
    case changedOnServer

    var errorDescription: String? {
        switch self {
        case .readOnly: String(localized: "server_playlist_reorder_read_only")
        case .changedOnServer: String(localized: "server_playlist_reorder_changed")
        }
    }
}

/// 在服务端新建一个空歌单(Subsonic `createPlaylist`、Emby / Jellyfin `POST /Playlists`、
/// Audio Station `create`)。加歌仍走 `appendToServerPlaylist`, 去重、分批与回读确认都在那一步;
/// 返回的歌单 id 与 `fetchServerPlaylists` 里的同一套, 能直接派生本地镜像。
protocol ServerPlaylistCreatingConnector: ServerPlaylistAppendingConnector {
    func createServerPlaylist(named name: String) async throws -> ServerPlaylist
}

enum ServerPlaylistAppendError: LocalizedError, Equatable {
    /// 智能歌单或别人的歌单, 服务端不让当前账户改。
    case readOnly
    /// 请求成功了, 但回读的歌单里没有刚加的歌。
    case notConfirmed
    /// 这类服务器不能从 Primuse 新建歌单(Plex、Songloft、飞牛、道理鱼)。
    case creationUnsupported

    var errorDescription: String? {
        switch self {
        case .readOnly: String(localized: "server_playlist_append_read_only")
        case .notConfirmed: String(localized: "server_playlist_append_not_confirmed")
        case .creationUnsupported: String(localized: "server_playlist_create_unsupported")
        }
    }
}

/// Public-link creation exposed by a media server. Capability probing is a
/// real authenticated endpoint call because a compatible server may disable
/// sharing globally or deny it for the current account at runtime.
protocol ServerMediaSharingConnector: MusicSourceConnector {
    func serverMediaSharingAvailability() async throws -> ServerMediaSharingAvailability
    func createServerMediaShare(_ request: ServerMediaShareRequest) async throws -> ServerMediaShare
}

/// Authoritative favorite item IDs for one media-server account. Favorites are
/// user data rather than ordinary playlists, so mutations must round-trip to
/// the server and return a refreshed snapshot before the local liked state is
/// considered confirmed.
struct ServerFavoriteSnapshot: Sendable {
    let itemIDs: [String]
    /// 有条目认不出、被跳过时为 false：这份清单只能证明哪些歌被收藏，证明不了哪些被取消。
    let isComplete: Bool
    // crash-pattern: allow library-array-property bounded by collection-only online tracks inside a single server favorites response
    let playableSongs: [String: Song]

    init(itemIDs: [String], isComplete: Bool = true, playableSongs: [String: Song] = [:]) {
        self.itemIDs = itemIDs
        self.isComplete = isComplete
        self.playableSongs = playableSongs
    }
}

/// Server-side favorite annotations exposed independently from playlists.
/// Emby uses its user-item API; Navidrome/Subsonic use star/unstar with a song
/// `id`. The mutation returns a fresh authoritative snapshot so callers can
/// recover from stale UI state and verify that the server accepted the value.
protocol ServerFavoriteConnector: MusicSourceConnector {
    func fetchServerFavorites() async throws -> ServerFavoriteSnapshot
    func setServerFavorite(itemID: String, isFavorite: Bool) async throws -> ServerFavoriteSnapshot
}

/// 服务端收藏着的一张专辑 / 一位艺人（专辑与艺人的「喜欢」，见 `LibraryFavorite`）。
struct ServerCollectionFavorite: Sendable, Hashable {
    let kind: LibraryFavoriteKind
    let itemID: String
    /// 专辑名；艺人为空串。
    let albumTitle: String
    /// 专辑艺术家 / 艺人名。
    let artistName: String
}

struct ServerArtistReference: Sendable, Hashable {
    let id: String
    let name: String
}

/// 一首歌在服务端所属的专辑与艺人：本机点的喜欢要先从歌反查出服务端的 id 才写得上去
/// （扫描入库时服务端的专辑 id 会被本机的专辑编号覆盖，没有存）。
struct ServerCollectionMembership: Sendable {
    let albumID: String?
    let artists: [ServerArtistReference]
}

/// 专辑 / 艺人收藏：Subsonic 系是 `star`/`unstar` 带 `albumId` / `artistId`，
/// Jellyfin/Emby 是同一组 FavoriteItems 端点换成专辑、艺人的条目 id。
protocol ServerCollectionFavoriteConnector: MusicSourceConnector {
    func fetchServerCollectionFavorites() async throws -> [ServerCollectionFavorite]
    func serverCollectionMembership(songItemID: String) async throws -> ServerCollectionMembership
    func setServerCollectionFavorite(kind: LibraryFavoriteKind, itemID: String, isFavorite: Bool) async throws
}

/// 目录里不带文件大小的源(Ting Reader)按路径问一次大小。离线下载要先知道大小才能按 Range
/// 分段下、算得出要留多少空间;不知道大小的自动传输会被拒绝。
protocol RemoteFileSizeProvidingConnector: MusicSourceConnector {
    /// 字节数;服务端不报时为 nil。
    func remoteFileSize(forPath path: String) async throws -> Int64?
}

/// 服务端按书收藏的有声书源(Ting Reader)。和书架上的收藏双向对账,见 `ServerBookFavoriteSyncService`。
protocol ServerBookFavoriteConnector: MusicSourceConnector {
    /// 服务端收藏着的书(服务端书 id)。
    func fetchServerBookFavorites() async throws -> Set<String>
    /// 两个方向都要幂等:已经是这个状态时照样算成功。
    func setServerBookFavorite(bookID: String, isFavorite: Bool) async throws
}

/// Nil represents a cleared rating; missing songs and malformed responses throw.
protocol ServerRatingConnector: MusicSourceConnector {
    func fetchServerRating(itemID: String) async throws -> Int?
    func setServerRating(itemID: String, rating: Int?) async throws -> Int?
}

/// One radio station exposed by a server library. `streamURL` is used for
/// credential-free internet-radio URLs. `sourcePlaybackPath` is used when the
/// connector must mint an authenticated URL at playback time (Jellyfin/Emby
/// Live TV); at least one of the two must be present.
struct ServerRadioStation: Sendable {
    let id: String
    let name: String
    let streamURL: String?
    let homepageURL: String?
    let coverArtReference: String?
    let sourcePlaybackPath: String?
    let streamFormat: RadioStreamFormat
    let bitRate: Int?
    /// 服务端自己给这个台分的文件夹(如 Audio Station 的「我的最爱」),见 `ServerRadioFolderPolicy`。
    let serverFolderName: String?

    init(
        id: String,
        name: String,
        streamURL: String? = nil,
        homepageURL: String? = nil,
        coverArtReference: String? = nil,
        sourcePlaybackPath: String? = nil,
        streamFormat: RadioStreamFormat = .automatic,
        bitRate: Int? = nil,
        serverFolderName: String? = nil
    ) {
        self.id = id
        self.name = name
        self.streamURL = streamURL
        self.homepageURL = homepageURL
        self.coverArtReference = coverArtReference
        self.sourcePlaybackPath = sourcePlaybackPath
        self.streamFormat = streamFormat
        self.bitRate = bitRate
        self.serverFolderName = serverFolderName
    }
}

/// `nil` from the connector means the server does not implement a compatible
/// radio API. An empty non-nil snapshot is authoritative and removes stale
/// mirrors for that source.
struct ServerRadioStationSnapshot: Sendable {
    let stations: [ServerRadioStation]
    let failedStationIDs: Set<String>
    /// 服务端全部的文件夹,包括这次没有台的:台在服务端换了文件夹时,据此认出
    /// 镜像原来那个文件夹是同步给的、可以跟着换。
    let serverFolderNames: [String]

    init(
        stations: [ServerRadioStation],
        failedStationIDs: Set<String> = [],
        serverFolderNames: [String] = []
    ) {
        self.stations = stations
        self.failedStationIDs = failedStationIDs
        self.serverFolderNames = serverFolderNames
    }
}

protocol ServerRadioConnector: MusicSourceConnector {
    func fetchServerRadioStations() async throws -> ServerRadioStationSnapshot?
}

/// 音乐服务器原生相似歌曲 / 即时电台接口（Subsonic / Navidrome `getSimilarSongs2`，
/// Jellyfin / Emby `/Items/{id}/InstantMix`）。不支持或无结果时返回空数组，调用方回退本地相似度。
protocol ServerSimilarSongsConnector: MusicSourceConnector {
    func fetchSimilarSongIDs(for path: String, limit: Int) async throws -> [String]
    func serverSongID(for path: String) -> String?
}

/// Authenticated radio streams are resolved at the last possible moment so a
/// token or route-specific session URL never enters local/CloudKit snapshots.
protocol ServerRadioStreamResolvingConnector: MusicSourceConnector {
    func resolveServerRadioStream(stationID: String, forceRefresh: Bool) async throws -> URL
}

struct ServerLyricsCapabilities: Equatable, Sendable {
    let canRead: Bool
    let canWrite: Bool
    let canDelete: Bool
    /// `Song.filePath` 能否被当作真实文件路径并据此查找同目录 sidecar。
    let supportsSiblingSidecarLookup: Bool

    static let readOnlyDocument = ServerLyricsCapabilities(
        canRead: true,
        canWrite: false,
        canDelete: false,
        supportsSiblingSidecarLookup: false
    )

    static let unavailable = ServerLyricsCapabilities(
        canRead: false,
        canWrite: false,
        canDelete: false,
        supportsSiblingSidecarLookup: false
    )
}

/// 服务端可以交付已配对的歌词行，也可以交付原始文本文档。
protocol ServerLyricsConnector: MusicSourceConnector {
    var serverLyricsCapabilities: ServerLyricsCapabilities { get }
    func fetchServerLyrics(for path: String) async -> String?
    func readServerLyrics(for path: String) async -> ServerLyricsReadResult
}

extension ServerLyricsConnector {
    var serverLyricsCapabilities: ServerLyricsCapabilities { .readOnlyDocument }

    func readServerLyrics(for path: String) async -> ServerLyricsReadResult {
        if let content = await fetchServerLyrics(for: path) {
            return .content(content)
        }
        // Legacy connectors expose absence and transport errors through the
        // same optional. Keep that state conservative until they opt into the
        // three-state API.
        return .unavailable
    }
}

/// 手动「重新读取服务器文字稿」前,服务端那边准备的结果(#461)。
enum ServerTranscriptRegistration: Equatable, Sendable {
    /// 服务端登记着这首音频旁边的文字稿。
    case registered
    /// 服务端没有登记。附带请它重新扫描这一本的结果。
    case missing(ServerTranscriptRescan)
    /// 连不上服务端。
    case unavailable
}

enum ServerTranscriptRescan: Equatable, Sendable {
    /// 扫描过了,仍然没有。
    case rescanned
    /// 账号没有扫描权限(只有管理员能扫描)。
    case notPermitted
    /// 扫描请求没有成功。
    case failed
    /// 资料库根目录下单个音频文件成的一本:旁边的文件不归它,扫描也登记不上。
    case singleFileItem
}

/// 音乐源服务器上和音频同目录、同名的外部文字稿(Audiobookshelf,#461)。平时的读取走
/// `ServerLyricsConnector.readServerLyrics`;这里是手动重新读取和批量导入另外要的两件事。
protocol ServerTranscriptFileConnector: ServerLyricsConnector {
    /// 重新向服务端取这一本;音频旁边没登记文字稿时请服务端扫描一次再看。
    func prepareServerTranscriptReload(for path: String) async -> ServerTranscriptRegistration
    /// 这首的音频在服务端的文件名(歌曲路径是合成的),批量导入按它对文件名。
    func serverAudioFileName(for path: String) async -> String?
}

protocol RemoteCoverSidecarLocating: MusicSourceConnector {
    func existingCoverSidecar(for path: String) async throws -> RemoteFileItem?
}

/// Implemented by connectors whose `Song.filePath` is an opaque provider
/// identifier rather than a human-readable path. Scraping can ask for the
/// real upstream filename when old rows have already persisted the opaque id
/// as `Song.title`.
protocol RemoteFileDisplayNameProviding: MusicSourceConnector {
    func displayName(for path: String) async throws -> String?
}

/// Implemented by cloud connectors whose identity is rooted in an OAuth
/// account (Baidu / Aliyun / Dropbox / OneDrive / Google Drive). Lets the
/// upper layer ask "which user does this token belong to" so multiple
/// MusicMount instances pointing at the same upstream account can be
/// coalesced under a single CloudAccount entity.
///
/// Local / NAS connectors (Synology, SMB, WebDAV, FTP, SFTP, NFS, S3,
/// MediaServer, UPnP) do NOT adopt this protocol — their identity is
/// already tied to host/credentials, no extra dedup hop needed.
protocol OAuthCloudSource: MusicSourceConnector {
    /// Stable account identifier issued by the OAuth provider. MUST be
    /// the same value across token refresh and across devices logged
    /// into the same account. Each connector documents which provider
    /// field it returns:
    /// - Baidu Pan: `uk` (from xpan/nas?method=uinfo)
    /// - Aliyun Drive: `id` (from oauth/users/info, OIDC sub)
    /// - Dropbox: `account_id` (from users/get_current_account)
    /// - OneDrive: `id` (from Microsoft Graph /me)
    /// - Google Drive: `sub` (from oauth2/v3/userinfo)
    func accountIdentifier() async throws -> String
}

enum SourceStreamQuery {
    static let transcoded = "primuse_transcoded"
    /// 只标记「按网络策略转码」出来的流。`transcoded` 还覆盖 WMA 这类
    /// 「本地解不了才转码」的存量路径, 两者必须能分开 —— 本功能新增的每一处
    /// 判断都只认这个键, 存量 WMA 行为因此一行不变。
    static let adaptive = AdaptiveStreamQualityPolicy.adaptiveStreamQueryKey
}

/// 能按「用户设置 + 当前网络」改变取流音质的连接器。
///
/// 判定本身留在 `SourceManager`: 同一个结论还要决定走不走 Range 取流、
/// 要不要后台预取原文件, 两边一旦各算各的就会出现「按原文件大小对转码流做
/// Range」这种越界。连接器只负责把已经定好的结论拼进 URL。
///
/// 这是细化协议 —— 共享的 `MusicSourceConnector.streamingURL(for:)` 签名
/// 一行未动, 其余连接器无需任何改动。
protocol NetworkAdaptiveTranscodingConnector: MusicSourceConnector {
    func streamingURL(for path: String, transcode: SourceTranscodePlan) async throws -> URL?
}

/// The caller owns the returned file and must remove it after processing.
protocol TemporaryAudioProcessingConnector: MusicSourceConnector {
    func temporaryAudioProcessingURL(for path: String) async throws -> URL
}

/// 共享判定: NAS download 端点在会话失效时常回 HTTP 200 + JSON / HTML 登录页。
/// 把这种 body 切片当 chunk 会损坏 .partial 缓存, 所以先嗅探内容类型。
func httpMediaResponseLooksLikeErrorBody(_ http: HTTPURLResponse, data: Data) -> Bool {
    let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
    if contentType.contains("application/json")
        || contentType.contains("text/html")
        || contentType.hasPrefix("text/") {
        return true
    }
    // A middle Range starts inside encoded audio; '<' and '{' are ordinary
    // sample bytes there, not document signatures. Range validity is checked
    // by the caller before any bytes are cached.
    if http.statusCode == 206,
       let range = http.value(forHTTPHeaderField: "Content-Range"),
       range.range(of: #"^bytes\s+[1-9][0-9]*-[0-9]+/[0-9]+$"#,
                   options: [.regularExpression, .caseInsensitive]) != nil {
        return false
    }
    // Inspect an actual text prefix instead of a single byte, even when the
    // server labels its login page as application/octet-stream or audio/*.
    let bytes = data.prefix(512)
    // The inspection window can end inside a UTF-8 scalar in a login page.
    let maximumTrim = data.count > bytes.count ? 3 : 0
    guard let prefix = (0...maximumTrim).lazy.compactMap({
              String(data: bytes.dropLast($0), encoding: .utf8)
          }).first,
          !prefix.unicodeScalars.contains(where: {
              $0.value < 0x20 && $0 != "\n" && $0 != "\r" && $0 != "\t"
          }) else { return false }
    let text = prefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return text.hasPrefix("{") || text.hasPrefix("[") || text.hasPrefix("<")
}

/// 文件页的目录操作没能做的原因。
enum SourceFolderMutationError: LocalizedError, Equatable {
    case unsupported
    case destinationExists
    case invalidName
    /// 这个目录是扫描目录或者里面有扫描目录:改名等于改扫描范围。
    case containsScanRoots
    /// 正在播放的这一首没法先停下(投屏、交叉淡入淡出中)。
    case playbackBusy
    /// 服务器只删掉了一部分。
    case partiallyDeleted
    /// 挪进它自己(或它下面)、或者挪回原处。
    case invalidDestination
    case cueAudioMove

    var errorDescription: String? {
        switch self {
        case .unsupported: String(localized: "source_folder_error_unsupported")
        case .destinationExists: String(localized: "source_folder_error_exists")
        case .invalidName: String(localized: "source_folder_error_invalid_name")
        case .containsScanRoots: String(localized: "source_folder_error_scan_root")
        case .playbackBusy: String(localized: "song_file_rename_busy")
        case .partiallyDeleted: String(localized: "source_folder_error_partial_delete")
        case .invalidDestination: String(localized: "source_move_error_destination")
        case .cueAudioMove: String(localized: "source_move_error_cue")
        }
    }
}

extension MusicSourceConnector {
    func canMutateDirectories() async -> Bool { false }

    func fileMutationRootPath() async throws -> String? {
        self is any PathFileRenameConnector ? "/" : nil
    }

    func renameDirectory(at path: String, to newPath: String) async throws {
        throw SourceFolderMutationError.unsupported
    }

    func deleteDirectory(at path: String) async throws {
        throw SourceFolderMutationError.unsupported
    }

    func moveItem(at path: String, to newPath: String, isDirectory: Bool) async throws {
        throw SourceFolderMutationError.unsupported
    }

    func copyFileWithoutReplacing(at path: String, to newPath: String) async throws {
        throw SourceFolderMutationError.unsupported
    }
}

/// 音乐服务器的「服务器管理」(#148):管理员账号在 Primuse 里管用户、分配媒体库。
/// 现在有 Navidrome(Subsonic 连接器认出它之后)、Jellyfin、Emby。服务器不支持时
/// `serverAdminAccess()` 返回 nil;错误一律是 `ServerAdmin.Failure`。
protocol ServerAdminConnector: MusicSourceConnector {
    func serverAdminAccess() async throws -> ServerAdmin.Access?
    func serverAdminUsers() async throws -> [ServerAdmin.User]
    /// 服务器不分库(Navidrome 0.58 之前)时返回 nil。
    func serverAdminLibraries() async throws -> [ServerAdmin.Library]?
    func createServerAdminUser(_ draft: ServerAdmin.Draft) async throws
    func updateServerAdminUser(id: String, _ draft: ServerAdmin.Draft) async throws
    func deleteServerAdminUser(id: String) async throws
}

