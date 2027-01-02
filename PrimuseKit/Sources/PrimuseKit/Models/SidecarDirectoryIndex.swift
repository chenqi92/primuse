import CryptoKit
import Foundation

/// The minimal directory-entry surface needed to resolve covers, lyrics,
/// music videos and CUE dependencies without coupling PrimuseKit to a specific
/// cloud connector model.
public protocol SidecarDirectoryItem: Sendable {
    var sidecarName: String { get }
    var sidecarPath: String { get }
    var sidecarIsDirectory: Bool { get }
    var sidecarSize: Int64 { get }
    var sidecarModifiedDate: Date? { get }
    var sidecarRevision: String? { get }
    var sidecarProviderID: String? { get }
}

extension SidecarDirectoryItem {
    /// 这张图的版本签名(`SidecarCoverRevisionTracker`):内容换了它就变。
    public var sidecarRevisionSignature: String {
        SidecarCoverRevisionTracker.signature(
            providerID: sidecarProviderID,
            revision: sidecarRevision,
            size: sidecarSize,
            modifiedDate: sidecarModifiedDate
        )
    }
}

/// Immutable per-directory lookup data. It is built once per sibling listing;
/// every song in that directory then performs only a bounded number of
/// dictionary/set lookups instead of repeatedly filtering and scanning the
/// entire listing.
public struct SidecarDirectoryIndex<Item: SidecarDirectoryItem>: Sendable {
    private struct IndexedItem: Sendable {
        var item: Item
        var offset: Int
    }

    /// A language-tagged subtitle carries its tag with it: re-deriving it per
    /// song would run the tag check again for every song in the directory.
    private struct TaggedItem: Sendable {
        var item: Item
        var tag: String
        var stem: String
    }

    private let firstItemByLowercasedName: [String: IndexedItem]
    /// Lowercased names that stand for more than one file here: names that differ only by
    /// case or Unicode spelling. Empty in almost every directory.
    private let twinNames: Set<String>
    /// The directory's own name, read off the entries' paths, for a picture
    /// named after it (`FolderCoverNamePolicy`). Nil when the paths are opaque
    /// item IDs: every lookup of the same listing then agrees on the cover.
    private let folderName: String?
    /// Every picture in the directory, by file name, for the named-cover lookup.
    private let imageNames: [String]
    /// The picture named after the directory itself, worked out once.
    private let folderNamedCoverName: String?
    private var firstItemByPath: [String: Item]
    /// 分碟子文件夹自己没有封面图时,上一层专辑文件夹的那张(`inheriting(folderCover:)`)。
    private var inheritedFolderCover: Item?
    private let audioBasenames: Set<String>
    private let languageTaggedLyricsByBasename: [String: [TaggedItem]]
    private let preferredLanguages: [String]
    private let cueFingerprint: String?
    /// Lyric documents that are nobody's same-name sidecar: the only files a
    /// CUE virtual track can claim as its own (`CueTrackLyricsSidecarPolicy`).
    private let cueTrackLyricsCandidates: [Item]

    public let itemCount: Int
    /// One digest over every CUE per-track lyric candidate in the directory.
    /// Nil when there are none, so a directory without such files keeps the
    /// exact fingerprint it had before per-track lyrics were recognized.
    public let cueTrackLyricsFingerprint: String?

    public init(_ items: [Item], preferredLanguages: [String] = Locale.preferredLanguages) {
        var firstItemByLowercasedName: [String: IndexedItem] = [:]
        var twinNames: Set<String> = []
        var imageNames: [String] = []
        var parentPaths: Set<String> = []
        var firstItemByPath: [String: Item] = [:]
        var audioBasenames: Set<String> = []
        var languageTaggedLyricsByBasename: [String: [TaggedItem]] = [:]
        var cuePaths: Set<String> = []
        var fileItems: [Item] = []

        firstItemByLowercasedName.reserveCapacity(items.count)
        firstItemByPath.reserveCapacity(items.count)

        for (offset, item) in items.enumerated() {
            if firstItemByPath[item.sidecarPath] == nil {
                firstItemByPath[item.sidecarPath] = item
            }
            guard !item.sidecarIsDirectory,
                  !ScanSystemFolderPolicy.skipsFile(fileName: item.sidecarName) else { continue }
            fileItems.append(item)
            if parentPaths.count < 2 {
                parentPaths.insert((item.sidecarPath as NSString).deletingLastPathComponent)
            }

            let lowercasedName = item.sidecarName.lowercased()
            if let first = firstItemByLowercasedName[lowercasedName] {
                if !first.item.sidecarName.utf8.elementsEqual(item.sidecarName.utf8) { twinNames.insert(lowercasedName) }
            } else {
                firstItemByLowercasedName[lowercasedName] = IndexedItem(
                    item: item,
                    offset: offset
                )
            }

            let fileName = item.sidecarName as NSString
            let fileExtension = fileName.pathExtension.lowercased()
            if PrimuseConstants.supportedAudioExtensions.contains(fileExtension)
                || EmbeddedMediaTrackInventory.isStemFileName(lowercasedName)
                || PrimuseConstants.supportedStreamDescriptorExtensions.contains(fileExtension) {
                audioBasenames.insert(fileName.deletingPathExtension.lowercased())
            }
            if PrimuseConstants.supportedCueSheetExtensions.contains(fileExtension) {
                cuePaths.insert(item.sidecarPath)
            }
            if PrimuseConstants.supportedCoverExtensions.contains(fileExtension) {
                imageNames.append(item.sidecarName)
            }
            // Only the two subtitle extensions can carry a language suffix, so
            // this costs one set lookup for everything else in the directory.
            if LyricsSidecarSelectionPolicy.languageTaggedExtensions.contains(fileExtension),
               let components = LyricsSidecarSelectionPolicy
                .languageTaggedComponents(ofSidecarNamed: item.sidecarName) {
                languageTaggedLyricsByBasename[components.baseName.lowercased(), default: []]
                    .append(
                        TaggedItem(
                            item: item,
                            tag: components.tag,
                            stem: fileName.deletingPathExtension.lowercased()
                        )
                    )
            }
        }

        self.firstItemByLowercasedName = firstItemByLowercasedName
        self.twinNames = twinNames
        self.imageNames = imageNames
        var resolvedFolderName: String?
        if parentPaths.count == 1, let parent = parentPaths.first, !parent.isEmpty {
            let name = (parent as NSString).lastPathComponent
            resolvedFolderName = name.isEmpty || name == "/" ? nil : name
        }
        self.folderName = resolvedFolderName
        folderNamedCoverName = imageNames.isEmpty ? nil : FolderCoverNamePolicy.namedCover(
            among: imageNames,
            folderName: resolvedFolderName
        )
        self.firstItemByPath = firstItemByPath
        inheritedFolderCover = nil
        self.audioBasenames = audioBasenames
        self.languageTaggedLyricsByBasename = languageTaggedLyricsByBasename
        self.preferredLanguages = preferredLanguages
        itemCount = items.count

        let cueComponents = cuePaths.sorted().map { path in
            Self.fingerprintComponent(
                for: path,
                item: firstItemByPath[path]
            )
        }
        if cueComponents.isEmpty {
            cueFingerprint = nil
        } else {
            let digest = SHA256.hash(
                data: Data(cueComponents.joined(separator: "\u{1E}").utf8)
            )
            cueFingerprint = digest.map { String(format: "%02x", $0) }.joined()
        }

        // Only directories that hold a CUE sheet can have per-track lyrics;
        // every other directory skips the name analysis entirely.
        let trackLyricsCandidates = cuePaths.isEmpty
            ? []
            : CueTrackLyricsSidecarPolicy
                .candidateIndices(in: fileItems.map(\.sidecarName))
                .map { fileItems[$0] }
        cueTrackLyricsCandidates = trackLyricsCandidates
        if trackLyricsCandidates.isEmpty {
            cueTrackLyricsFingerprint = nil
        } else {
            let components = trackLyricsCandidates
                .map { Self.fingerprintComponent(for: $0.sidecarPath, item: $0) }
                .sorted()
            let digest = SHA256.hash(
                data: Data(components.joined(separator: "\u{1E}").utf8)
            )
            cueTrackLyricsFingerprint = digest.map { String(format: "%02x", $0) }.joined()
        }
    }

    public func item(atPath path: String) -> Item? {
        firstItemByPath[path]
    }

    /// 这个目录自己没有封面图时,把 `cover`(上一层专辑文件夹的封面)当作它的文件夹封面。
    /// 指纹和按路径取项都认得它,所以那张图换了,这个目录里的歌照样会重读。
    public func inheriting(folderCover cover: Item?) -> Self {
        guard let cover, folderCover() == nil else { return self }
        var copy = self
        copy.inheritedFolderCover = cover
        if copy.firstItemByPath[cover.sidecarPath] == nil {
            copy.firstItemByPath[cover.sidecarPath] = cover
        }
        return copy
    }

    /// Each CUE virtual track's own lyric document in this directory, keyed by
    /// track number. Tracks without one are absent; the caller falls back to
    /// the album-level `sameNameLyrics(basename:)` of the audio image.
    public func cueTrackLyrics(
        tracks: [CueTrackLyricsSidecarPolicy.Track],
        audioBasename: String,
        cueBasename: String?,
        cueImageCount: Int
    ) -> [Int: Item] {
        guard !cueTrackLyricsCandidates.isEmpty, !tracks.isEmpty else { return [:] }
        let assignments = CueTrackLyricsSidecarPolicy.assignments(
            tracks: tracks,
            audioBaseName: audioBasename,
            cueBaseName: cueBasename,
            candidateNames: cueTrackLyricsCandidates.map(\.sidecarName),
            cueImageCount: cueImageCount,
            preferredLanguages: preferredLanguages
        )
        return assignments.mapValues { cueTrackLyricsCandidates[$0] }
    }

    /// Another file here has the same name apart from case or Unicode spelling.
    public func hasTwin(ofFileNamed name: String) -> Bool {
        !twinNames.isEmpty && twinNames.contains(name.lowercased())
    }

    public func containsAudioOrStream(basename: String) -> Bool {
        audioBasenames.contains(basename.lowercased())
    }

    public func sameNameCover(basename: String) -> Item? {
        let base = basename.lowercased()
        for fileExtension in PrimuseConstants.supportedCoverExtensions {
            let exact = firstItemByLowercasedName["\(base).\(fileExtension)"]
            let suffixed = firstItemByLowercasedName["\(base)-cover.\(fileExtension)"]
            switch (exact, suffixed) {
            case let (exact?, suffixed?):
                // Preserve the old `first(where:)` result when both forms are
                // present with the same preferred extension.
                return exact.offset < suffixed.offset ? exact.item : suffixed.item
            case let (exact?, nil):
                return exact.item
            case let (nil, suffixed?):
                return suffixed.item
            case (nil, nil):
                continue
            }
        }
        return nil
    }

    /// The picture standing for the whole directory: one of the fixed names
    /// (cover, folder…), else one named after the directory itself, else the
    /// album folder's one for a disc subfolder (`inheriting(folderCover:)`).
    public func folderCover() -> Item? {
        for name in PrimuseConstants.folderCoverNames {
            for fileExtension in PrimuseConstants.supportedCoverExtensions {
                if let match = firstItemByLowercasedName["\(name).\(fileExtension)"] {
                    return match.item
                }
            }
        }
        return namedFolderCover() ?? inheritedFolderCover
    }

    /// A picture named after the directory or, when given, the album or book
    /// title (`FolderCoverNamePolicy`).
    public func namedFolderCover(albumTitle: String? = nil) -> Item? {
        let name: String?
        if albumTitle == nil {
            name = folderNamedCoverName
        } else if imageNames.isEmpty {
            name = nil
        } else {
            name = FolderCoverNamePolicy.namedCover(
                among: imageNames,
                folderName: folderName,
                albumTitle: albumTitle
            )
        }
        guard let name else { return nil }
        return firstItemByLowercasedName[name.lowercased()]?.item
    }

    public func sameNameLyrics(basename: String) -> Item? {
        let base = basename.lowercased()
        for fileExtension in PrimuseConstants.readableLyricsExtensions {
            if let match = firstItemByLowercasedName["\(base).\(fileExtension)"] {
                return match.item
            }
        }
        // Nothing carries the song's exact name, so the subtitle ecosystem's
        // `<base>.<lang>.vtt` naming is consulted — that is what yt-dlp writes
        // and what media-server users name their external subtitles.
        guard let tagged = languageTaggedLyricsByBasename[base] else { return nil }
        // `Track.it.vtt` beside `Track.it.flac` is that song's own exact-name
        // sidecar, not the Italian subtitle of `Track.flac`.
        let usable = tagged.filter { !audioBasenames.contains($0.stem) }
        guard let choice = LyricsSidecarSelectionPolicy.bestLanguageTagIndex(
            tags: usable.map(\.tag),
            preferredLanguages: preferredLanguages
        ) else { return nil }
        return usable[choice].item
    }

    public func chineseLRCTranslation(forPrimary name: String) -> Item? {
        guard let companion = LyricsSidecarSelectionPolicy.chineseLRCName(forPrimary: name),
              !audioBasenames.contains((companion as NSString).deletingPathExtension.lowercased()) else { return nil }
        return firstItemByLowercasedName[companion.lowercased()]?.item
    }

    public func sameNameMusicVideo(basename: String) -> Item? {
        let base = basename.lowercased()
        for fileExtension in PrimuseConstants.supportedMusicVideoExtensions {
            let name = "\(base).\(fileExtension)"
            if let match = firstItemByLowercasedName[name], !EmbeddedMediaTrackInventory.isStemFileName(name) {
                return match.item
            }
        }
        return nil
    }

    /// Selected sidecars retain the legacy component format. CUE entries are
    /// represented by one fixed-size digest shared by every song in the
    /// directory, so a CUE edit still invalidates all virtual tracks without
    /// re-concatenating every CUE component for every audio file.
    /// `includingCueTrackLyrics` is for CUE images and their virtual tracks:
    /// adding, editing or removing a per-track lyric file then invalidates
    /// them, while every other song keeps its previous fingerprint.
    public func snapshotFingerprint(
        selectedPaths: [String?],
        includingCueTrackLyrics: Bool = false
    ) -> String? {
        var paths = Set(selectedPaths.compactMap { $0 })
        for path in selectedPaths.compactMap({ $0 }) {
            if let item = firstItemByPath[path], let companion = chineseLRCTranslation(forPrimary: item.sidecarName) {
                paths.insert(companion.sidecarPath)
            }
        }
        var components = paths.sorted().map { path in
            Self.fingerprintComponent(
                for: path,
                item: firstItemByPath[path]
            )
        }
        if let cueFingerprint {
            components.append("cue-sha256-v2\u{1F}\(cueFingerprint)")
        }
        if includingCueTrackLyrics, let cueTrackLyricsFingerprint {
            components.append("cue-lyrics-sha256-v1\u{1F}\(cueTrackLyricsFingerprint)")
        }
        guard !components.isEmpty else { return nil }
        return components.joined(separator: "\u{1E}")
    }

    private static func fingerprintComponent(for path: String, item: Item?) -> String {
        guard let item else { return "missing\u{1F}\(path)" }
        return [
            item.sidecarProviderID ?? "path:\(path.lowercased())",
            path,
            item.sidecarRevision ?? "",
            String(item.sidecarSize),
            item.sidecarModifiedDate.map { String($0.timeIntervalSinceReferenceDate) } ?? "",
        ].joined(separator: "\u{1F}")
    }
}
