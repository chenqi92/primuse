import Foundation
import GRDB

public struct Artist: Codable, Identifiable, Hashable, Sendable {
    public var id: String // SHA256 of normalized name
    public var name: String
    public var albumCount: Int
    public var songCount: Int
    public var thumbnailPath: String?

    public init(
        id: String,
        name: String,
        albumCount: Int = 0,
        songCount: Int = 0,
        thumbnailPath: String? = nil
    ) {
        self.id = id
        self.name = name
        self.albumCount = albumCount
        self.songCount = songCount
        self.thumbnailPath = thumbnailPath
    }
}

extension Artist: FetchableRecord, PersistableRecord {
    public static var databaseTableName: String { "artists" }
}

/// A compact marker stored in `Song.artistArtworkFileName` when directory
/// scanning found one or more exact artist-name image matches. Keeping the
/// matched artist name with each connector reference lets a collaboration
/// track contribute different automatic artwork to each credited artist while
/// still using the existing single persisted Song column.
public struct AutomaticArtistArtworkReference: Codable, Hashable, Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        public let normalizedArtistName: String
        public let reference: String
        public let cacheDiscriminator: String

        public init(
            normalizedArtistName: String,
            reference: String,
            cacheDiscriminator: String
        ) {
            self.normalizedArtistName = normalizedArtistName
            self.reference = reference
            self.cacheDiscriminator = cacheDiscriminator
        }
    }

    private static let prefix = "primuse-automatic-artist-artwork:"
    public let entries: [Entry]

    public init(entries: [Entry]) {
        self.entries = entries
    }

    public static func make(entries: [Entry]) -> String? {
        var seenNames: Set<String> = []
        let unique = entries.filter {
            !$0.normalizedArtistName.isEmpty
                && !$0.reference.isEmpty
                && seenNames.insert($0.normalizedArtistName).inserted
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard !unique.isEmpty,
              let data = try? encoder.encode(Self(entries: unique)) else {
            return nil
        }
        return prefix + data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func resolve(_ value: String?) -> Self? {
        guard let value, value.hasPrefix(prefix) else { return nil }
        var encoded = String(value.dropFirst(prefix.count))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = (4 - encoded.count % 4) % 4
        if padding > 0 { encoded.append(String(repeating: "=", count: padding)) }
        guard let data = Data(base64Encoded: encoded),
              let decoded = try? JSONDecoder().decode(Self.self, from: data),
              !decoded.entries.isEmpty else { return nil }
        return decoded
    }

    public func entry(forArtistName artistName: String) -> Entry? {
        let key = SourceArtistArtworkCatalog.normalizedArtistName(artistName)
        return entries.first { $0.normalizedArtistName == key }
    }
}

/// The scan-derived topology needed to resolve an image only when it lives in
/// the song's own directory or one of that directory's ancestors. It is kept
/// separately from CloudKit artwork overrides: source files remain automatic
/// candidates, while a user-selected/uploaded override always wins above them.
public struct SourceArtistArtworkCatalog: Codable, Equatable, Sendable {
    public struct Candidate: Codable, Equatable, Sendable {
        public let normalizedArtistName: String
        public let reference: String
        public let cacheDiscriminator: String
    }

    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png"]
    private static let ignoredNames: Set<String> = [
        "album", "albumart", "artwork", "cover", "folder", "front",
        "thumb", "thumbnail",
    ]

    public let sourceID: String
    public let directoryParents: [String: String]
    public let songParentDirectories: [String: String]
    public let candidatesByDirectory: [String: [Candidate]]

    /// 整源的目录层级,每首歌都记着自己在哪个目录,大小与歌曲数同阶。
    /// 只有之后还要与局部扫描合并(`merging`,电视)时才需要;整源替换用 `resolvable(sourceID:index:)`。
    public init(
        sourceID: String,
        index: some SourceSyncIndexContents
    ) {
        var songParentDirectories: [String: String] = [:]
        let candidates = Self.candidates(from: Self.imageFiles(in: index), in: index) { songIDs, parent in
            for songID in songIDs where !songID.isEmpty {
                songParentDirectories[songID] = parent
            }
        }
        self.init(
            sourceID: sourceID, directoryParents: Self.folderParents(in: index),
            songParentDirectories: songParentDirectories, candidatesByDirectory: candidates
        )
    }

    /// 与 `init(sourceID:index:)` 给每首歌的引用相同,但只记往上走能碰到歌手图的歌与目录;一张歌手图都没有时整份为空。
    ///
    /// 这份表常驻内存,也写进快照。以前只要源里有一张同名图片(服务器上一首歌名以 `.jpg` 结尾也算),
    /// 整源每首歌都要记一行:85 万首时常驻一两百 MB,快照一次编码几十 MB。
    public static func resolvable(
        sourceID: String,
        index: some SourceSyncIndexContents
    ) -> SourceArtistArtworkCatalog {
        let images = imageFiles(in: index)
        guard !images.isEmpty else { return empty(sourceID: sourceID) }
        let directoryParents = Self.folderParents(in: index)
        // 与同目录的音频比对名字、收歌的目录同一遍做完:上百万行的索引多走一遍就是几秒处理器时间。这时还不知道
        // 哪些图片会被比掉,先按图片所在的目录收,最后再筛一次。
        var reach = DirectoryReach(directoryParents: directoryParents, targets: Set(images.map(\.directory)))
        var songParentDirectories: [String: String] = [:]
        let candidates = Self.candidates(from: images, in: index) { songIDs, parent in
            let isReachable = reach.reachesTarget(from: parent)
            for songID in songIDs where !songID.isEmpty {
                if isReachable {
                    songParentDirectories[songID] = parent
                } else if !songParentDirectories.isEmpty {
                    // 同一首歌在索引里出现几次时以最后一次的目录为准,同 `init`。
                    songParentDirectories[songID] = nil
                }
            }
        }
        return SourceArtistArtworkCatalog(
            sourceID: sourceID, directoryParents: directoryParents,
            songParentDirectories: songParentDirectories, candidatesByDirectory: candidates
        ).keepingOnlyResolvable()
    }

    /// 旧版本存下的整张表瘦到 `resolvable(sourceID:index:)` 那样:每首歌得到的引用不变。
    public func keepingOnlyResolvable() -> SourceArtistArtworkCatalog {
        guard !candidatesByDirectory.isEmpty else { return Self.empty(sourceID: sourceID) }
        var reach = DirectoryReach(directoryParents: directoryParents, targets: Set(candidatesByDirectory.keys))
        func kept(_ rows: [String: String]) -> [String: String] {
            // 每次启动都核对一遍;已经瘦过的原样留着,不再抄出第二份。
            if rows.values.allSatisfy({ reach.reachesTarget(from: $0) }) { return rows }
            return rows.filter { reach.reachesTarget(from: $0.value) }
        }
        return SourceArtistArtworkCatalog(
            sourceID: sourceID, directoryParents: kept(directoryParents),
            songParentDirectories: kept(songParentDirectories), candidatesByDirectory: candidatesByDirectory
        )
    }

    /// 常驻的行数:歌与目录各一行。
    public var residentRowCount: Int { directoryParents.count + songParentDirectories.count }

    private static func empty(sourceID: String) -> SourceArtistArtworkCatalog {
        SourceArtistArtworkCatalog(
            sourceID: sourceID, directoryParents: [:], songParentDirectories: [:], candidatesByDirectory: [:]
        )
    }

    /// 从一个目录往上走(含它自己)会不会碰到 `targets` 里的目录;每个目录只算一次。
    private struct DirectoryReach {
        let directoryParents: [String: String]
        let targets: Set<String>
        private var known: [String: Bool] = [:]

        init(directoryParents: [String: String], targets: Set<String>) {
            self.directoryParents = directoryParents
            self.targets = targets
        }

        mutating func reachesTarget(from directory: String) -> Bool {
            if let answer = known[directory] { return answer }
            var walked: Set<String> = []
            var current: String? = directory
            var found = false
            while let step = current, walked.insert(step).inserted {
                if let answer = known[step] {
                    found = answer
                    break
                }
                if targets.contains(step) {
                    found = true
                    break
                }
                current = directoryParents[step]
            }
            for step in walked { known[step] = found }
            return found
        }
    }

    /// 名字像歌手图的图片文件;同目录的音频叫不叫这个名字还没看。
    private struct ImageFile {
        let directory: String
        let stem: String
        let normalizedStem: String
        let reference: String
        let cacheDiscriminator: String
    }

    /// 逐条给出索引里的条目,边走边放掉自动释放对象:上百万行的文件名拆分一趟走完再放,会攒出几百 MB。
    private static func forEachItem<Index: SourceSyncIndexContents>(
        in index: Index, _ body: (SourceSyncIndexedItem) -> Void
    ) {
        var iterator = index.values.makeIterator()
        var more = true
        while more {
            more = autoreleasepool { () -> Bool in
                for _ in 0..<LibraryScale.rowsPerAutoreleasePool {
                    guard let item = iterator.next() else { return false }
                    body(item)
                }
                return true
            }
        }
    }

    /// 目录 → 上级目录。只读目录条目,紧凑索引按行标志跳过文件行。
    private static func folderParents(in index: some SourceSyncIndexContents) -> [String: String] {
        var parents: [String: String] = [:]
        index.forEachDirectoryItem { item in
            if let parent = item.parentPath { parents[item.path] = parent }
        }
        return parents
    }

    private static func imageFiles(in index: some SourceSyncIndexContents) -> [ImageFile] {
        var images: [ImageFile] = []
        forEachItem(in: index) { item in
            guard !item.isDirectory,
                  let parent = item.parentPath,
                  let name = item.displayName,
                  let normalizedStem = candidateName(forFileName: name) else { return }
            let stem = (name as NSString).deletingPathExtension
            images.append(ImageFile(
                directory: parent, stem: stem, normalizedStem: normalizedStem, reference: item.path,
                cacheDiscriminator: [
                    item.stableKey,
                    item.revision ?? "",
                    String(item.size),
                    item.modifiedDate.map { String($0.timeIntervalSinceReferenceDate) } ?? "",
                ].joined(separator: "\u{1F}")
            ))
        }
        return images
    }

    /// 与同目录音频同名的图片(单曲封面)不算歌手图。只收有图片的目录里的音频名字。
    /// 走的这一遍顺带把每一行的歌与它所在的目录交给 `visitSongs`。
    private static func candidates(
        from images: [ImageFile], in index: some SourceSyncIndexContents,
        visitSongs: (_ songIDs: [String], _ parent: String) -> Void
    ) -> [String: [Candidate]] {
        let directories = Set(images.map(\.directory))
        var audioBasenamesByDirectory: [String: Set<String>] = [:]
        forEachItem(in: index) { item in
            guard let parent = item.parentPath else { return }
            if !item.songIDs.isEmpty { visitSongs(item.songIDs, parent) }
            guard directories.contains(parent), let name = item.displayName else { return }
            let fileName = name as NSString
            let ext = fileName.pathExtension.lowercased()
            guard PrimuseConstants.supportedAudioExtensions.contains(ext)
                    || PrimuseConstants.supportedStreamDescriptorExtensions.contains(ext) else { return }
            audioBasenamesByDirectory[parent, default: []].insert(
                normalizedArtistName(fileName.deletingPathExtension)
            )
        }

        var candidatesByDirectory: [String: [Candidate]] = [:]
        for image in images {
            let audioBasenames = audioBasenamesByDirectory[image.directory] ?? []
            guard !audioBasenames.contains(image.normalizedStem) else { continue }
            if image.stem.lowercased().hasSuffix("-cover"),
               audioBasenames.contains(normalizedArtistName(String(image.stem.dropLast("-cover".count)))) {
                continue
            }
            candidatesByDirectory[image.directory, default: []].append(Candidate(
                normalizedArtistName: image.normalizedStem,
                reference: image.reference,
                cacheDiscriminator: image.cacheDiscriminator
            ))
        }
        for directory in candidatesByDirectory.keys {
            candidatesByDirectory[directory]?.sort {
                if $0.normalizedArtistName != $1.normalizedArtistName {
                    return $0.normalizedArtistName < $1.normalizedArtistName
                }
                return $0.reference < $1.reference
            }
        }
        return candidatesByDirectory
    }

    public func merging(_ update: SourceArtistArtworkCatalog) -> SourceArtistArtworkCatalog {
        guard sourceID == update.sourceID else { return self }
        return SourceArtistArtworkCatalog(
            sourceID: sourceID,
            directoryParents: directoryParents.merging(update.directoryParents) { _, new in new },
            songParentDirectories: songParentDirectories.merging(update.songParentDirectories) { _, new in new },
            candidatesByDirectory: candidatesByDirectory.merging(update.candidatesByDirectory) { _, new in new }
        )
    }

    private init(sourceID: String, directoryParents: [String: String],
                 songParentDirectories: [String: String], candidatesByDirectory: [String: [Candidate]]) {
        self.sourceID = sourceID
        self.directoryParents = directoryParents
        self.songParentDirectories = songParentDirectories
        self.candidatesByDirectory = candidatesByDirectory
    }

    public static func isSupportedCandidateFileName(_ name: String) -> Bool {
        guard !name.hasPrefix(".") else { return false }
        let fileName = name as NSString
        return !fileName.deletingPathExtension.isEmpty
            && imageExtensions.contains(fileName.pathExtension.lowercased())
    }

    /// 通用封面不参与艺人匹配。目录扫描可据此跳过只有专辑封面的子树。
    public static func candidateName(forFileName name: String) -> String? {
        guard isSupportedCandidateFileName(name) else { return nil }
        let stem = normalizedArtistName((name as NSString).deletingPathExtension)
        return stem.isEmpty || ignoredNames.contains(stem) ? nil : stem
    }

    public static func normalizedArtistName(_ value: String) -> String {
        ArtistIdentityPolicy.groupingKey(value)
    }

    public func automaticReference(
        forSongID songID: String,
        artistNames: [String]
    ) -> String? {
        guard !artistNames.isEmpty,
              let startingDirectory = songParentDirectories[songID] else {
            return nil
        }

        var entries: [AutomaticArtistArtworkReference.Entry] = []
        var seenArtistNames: Set<String> = []
        for artistName in artistNames {
            let normalizedName = Self.normalizedArtistName(artistName)
            guard !normalizedName.isEmpty,
                  seenArtistNames.insert(normalizedName).inserted else { continue }
            var directory: String? = startingDirectory
            var visitedDirectories: Set<String> = []
            while let current = directory,
                  visitedDirectories.insert(current).inserted {
                if let candidate = candidatesByDirectory[current]?.first(where: {
                    $0.normalizedArtistName == normalizedName
                }) {
                    entries.append(.init(
                        normalizedArtistName: normalizedName,
                        reference: candidate.reference,
                        cacheDiscriminator: candidate.cacheDiscriminator
                    ))
                    break
                }
                directory = directoryParents[current]
            }
        }
        return AutomaticArtistArtworkReference.make(entries: entries)
    }
}

/// Keeps an artist's opaque server ID and one related song together, without
/// merging the local identities of track artists and album artists.
public struct SubsonicArtistArtworkRequest: Codable, Equatable, Sendable {
    public let artistID: String?
    public let artistName: String?
    public let songPath: String?
    private static let prefix = "subsonic-artist-context/"
    public static let legacyPrefix = "subsonic-artist/"
    public static let refreshInterval: TimeInterval = 6 * 60 * 60

    public init(artistID: String?, artistName: String? = nil, songPath: String? = nil) {
        self.artistID = artistID
        self.artistName = artistName
        self.songPath = songPath
    }

    public static func resolve(_ reference: String) -> Self? {
        if reference.hasPrefix(legacyPrefix) {
            let id = String(reference.dropFirst(legacyPrefix.count))
            return id.isEmpty ? nil : Self(artistID: id)
        }
        guard reference.hasPrefix(prefix),
              let data = Data(base64Encoded: String(reference.dropFirst(prefix.count))),
              let request = try? JSONDecoder().decode(Self.self, from: data),
              request.artistID?.isEmpty == false || request.songPath?.hasPrefix("/songs/") == true else { return nil }
        return request
    }

    public var reference: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).map { Self.prefix + $0.base64EncodedString() }
    }

    public static func contextualReference(artist: Artist, song: Song?) -> String? {
        let owned = SourceOwnedArtworkReference.resolve(artist.thumbnailPath)
        guard let song, song.filePath.hasPrefix("/songs/"),
              owned.map({ $0.sourceID == song.sourceID }) ?? true else { return artist.thumbnailPath }
        let songReference = song.artistArtworkFileName ?? ""
        let songIsSubsonic = resolve(songReference) != nil
            || AutomaticArtistArtworkReference.resolve(songReference)?.entries.contains {
                resolve($0.reference) != nil
            } == true
        guard let request = owned.flatMap({ resolve($0.reference) })
                ?? (owned == nil && songIsSubsonic ? Self(artistID: nil) : nil),
              let reference = Self(artistID: request.artistID, artistName: artist.name, songPath: song.filePath).reference
        else { return artist.thumbnailPath }
        return SourceOwnedArtworkReference.make(
            sourceID: song.sourceID, reference: reference, cacheDiscriminator: owned?.cacheDiscriminator
        )
    }

    public static func isServerArtist(_ reference: String?) -> Bool {
        SourceOwnedArtworkReference.resolve(reference).flatMap { resolve($0.reference) } != nil
    }

    public static func cacheID(artistID: String, reference: String) -> String {
        let version = isServerArtist(reference) ? "server-artist-v2\u{1F}" : ""
        return version + artistID + "\u{1F}" + reference
    }

    public static func refreshToken(reference: String?, now: Date = Date()) -> String {
        isServerArtist(reference) ? "v2-\(Int(now.timeIntervalSince1970 / refreshInterval))" : ""
    }
}
