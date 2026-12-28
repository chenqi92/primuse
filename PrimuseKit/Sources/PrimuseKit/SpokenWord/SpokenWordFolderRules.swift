import CryptoKit
import Foundation

/// A folder the listener marked as spoken word or podcast when choosing what to scan.
///
/// A tag is a stronger hint than a file's genre and weaker than a per-song
/// correction: a folder called "有声书" may still hold one stray song the
/// listener has put right by hand. Only untagged folders fall back to the
/// file extension and genre; an explicit music tag also takes precedence.
///
/// Tags travel in the same synced table as per-song corrections, under keys no
/// song id can take. Older versions keep entries they do not understand when
/// they merge and push that table, whereas a new section of the document would
/// be dropped by them — and the tags with it.
public enum SpokenWordFolderTag {
    private static let prefix = "folder\u{1F}"
    private static let separator: Character = "\u{1F}"

    public static func overrideKey(sourceID: String, path: String) -> String {
        prefix + sourceID + String(separator) + path
    }

    public static func isFolderKey(_ key: String) -> Bool { key.hasPrefix(prefix) }

    public static func parse(overrideKey key: String) -> (sourceID: String, path: String)? {
        guard key.hasPrefix(prefix) else { return nil }
        let body = key.dropFirst(prefix.count)
        guard let split = body.firstIndex(of: separator) else { return nil }
        let sourceID = String(body[..<split])
        let path = String(body[body.index(after: split)...])
        guard !sourceID.isEmpty, !path.isEmpty else { return nil }
        return (sourceID, path)
    }

    /// The tagged folders by source, from the correction table.
    public static func spokenWordFolders(in overrides: [String: ListeningContentKind]) -> [String: [String]] {
        var folders: [String: [String]] = [:]
        for (key, kind) in overrides where kind == .spokenWord {
            guard let parsed = parse(overrideKey: key) else { continue }
            folders[parsed.sourceID, default: []].append(parsed.path)
        }
        return folders.mapValues { $0.sorted() }
    }

    /// Every explicit choice, including music and server-library tags.
    public static func folderTags(in overrides: [String: ListeningContentKind]) -> [String: [String: ListeningContentKind]] {
        var folders: [String: [String: ListeningContentKind]] = [:]
        for (key, kind) in overrides {
            guard let parsed = parse(overrideKey: key) else { continue }
            folders[parsed.sourceID, default: [:]][parsed.path] = kind
        }
        return folders
    }

    /// Whether folder tags make sense for this kind of source: its songs'
    /// paths must be real folder paths. Sources that hand out item ids or
    /// whole server libraries have no folder to match against; they are
    /// tagged as a whole or per server library instead (below).
    public static func supportsTags(_ descriptor: LibraryFolderSourceDescriptor) -> Bool {
        descriptor.pathSemantics == .hierarchical
    }

    /// 选目录页能不能给目录打标签。路径型源按路径匹配;按文件 ID 寻址的网盘
    /// 路径里没有目录,靠扫描索引记下的父目录链匹配(`SpokenWordFolderTopology`)。
    public static func supportsFolderTags(for sourceType: MusicSourceType) -> Bool {
        sourceType.libraryFolderPathSemantics == .hierarchical
            || sourceType.usesOpaqueDirectoryIdentifiers
    }

    /// Sources without folder paths can still be tagged as a whole ("this
    /// Navidrome only holds audiobooks") or per server library (a Jellyfin
    /// books library next to a music library). Both reuse the folder key
    /// space with reserved paths, so they travel and merge like folder tags.
    public static func supportsWholeSourceTag(_ descriptor: LibraryFolderSourceDescriptor) -> Bool {
        descriptor.pathSemantics == .opaque
    }

    /// Whether `path` is one of the reserved tag paths rather than a folder.
    public static func isReservedPath(_ path: String) -> Bool {
        path == wholeSourcePath || libraryID(fromTagPath: path) != nil
    }

    /// 编辑音乐源时能否设置整个来源的内容类型(音乐 / 有声书 / 播客 / 环境音)。
    public static func supportsWholeSourceContentChoice(for sourceType: MusicSourceType) -> Bool {
        sourceType != .appleMusic && sourceType != .appleMusicLibrary
    }

    /// The tag path meaning "every song of this source".
    public static let wholeSourcePath = "/"
    private static let libraryPathPrefix = "/libraries/"

    /// The tag path for one server library; matched against `Song.serverLibraryID`.
    public static func libraryPath(libraryID: String) -> String {
        libraryPathPrefix + libraryID
    }

    public static func libraryID(fromTagPath path: String) -> String? {
        guard path.hasPrefix(libraryPathPrefix) else { return nil }
        let id = String(path.dropFirst(libraryPathPrefix.count))
        guard !id.isEmpty, !id.contains("/") else { return nil }
        return id
    }
}

extension ListeningContentKind {
    /// 只说放在哪儿、不说怎么听的两种文件夹标签:「其他」(只在目录里列出来)和「不放进资料库」。
    public var isPlacementOnly: Bool { self == .folderOnly || self == .excluded }
}

/// 选目录页上一行目录的标签。标签按最近一级生效(`SpokenWordFolderRules`、
/// `SpokenWordFolderTopology.fileKinds`):没自己打标签的子目录跟着最近一级打了标签的上级走。
public struct SpokenWordFolderTagState: Equatable, Sendable {
    /// 这一级自己的标签;nil = 没打,跟着上级。
    public var own: ListeningContentKind?
    /// 上级给的;没有打了标签的上级时是音乐(交回文件自己推断)。
    public var inherited: ListeningContentKind
    /// 给出 `inherited` 的那一级上级(原样);没有时为 nil。
    public var inheritedFrom: String?

    public init(own: ListeningContentKind?, inherited: ListeningContentKind = .music, inheritedFrom: String? = nil) {
        self.own = own
        self.inherited = inherited
        self.inheritedFrom = inheritedFrom
    }

    /// 这一级里的内容实际按什么归类。
    public var kind: ListeningContentKind { own ?? inherited }

    /// 没自己的标签、显示的是上级的有声/播客。上级本身标的是音乐时不算——那和没标签看起来一样。
    public var followsParent: Bool { own == nil && inheritedFrom != nil && inherited != .music }

    /// 有明确上级标签且选择相同时继续继承;没有上级标签时,选音乐也保存为明确选择。
    ///
    /// 「其他」「不放进资料库」改回音乐、上级又没有标签时只去掉标签:标之前多半什么都没标,里面的有声书、播客靠文件自己
    /// 认出来,存成明确的音乐,它们回来就成了歌。这时再选一次音乐照旧存下来。
    public func storedTag(choosing kind: ListeningContentKind) -> ListeningContentKind? {
        if let own, own.isPlacementOnly, kind == .music, inheritedFrom == nil { return nil }
        return inheritedFrom != nil && kind == inherited ? nil : kind
    }

    /// `tags` 是这个源的目录标签(路径 → 类别,含显式的音乐);`ancestors` 是浏览到这一行
    /// 经过的各级目录(外层在前),按 ID 寻址的网盘只能靠它认出上级。
    public static func resolve(
        path: String,
        ancestors: [String],
        sourceType: MusicSourceType?,
        tags: [String: ListeningContentKind]
    ) -> SpokenWordFolderTagState {
        let candidates = tags.keys.filter {
            SpokenWordFolderTag.libraryID(fromTagPath: $0) == nil
        }
        let own = candidates
            .filter { SourceDirectorySelectionPolicy.isSamePath($0, path) }
            .min()
            .flatMap { tags[$0] }
        guard let parent = SourceDirectorySelectionPolicy.nearestEnclosing(
            of: path,
            among: candidates.sorted(),
            ancestors: ancestors,
            for: sourceType
        ), let inherited = tags[parent] else {
            return SpokenWordFolderTagState(own: own)
        }
        return SpokenWordFolderTagState(own: own, inherited: inherited, inheritedFrom: parent)
    }
}

/// 按文件 ID 寻址的网盘(Google Drive、阿里、115、123…)里目录的上下级:歌曲路径就是
/// 文件 ID,里面没有目录,只能靠扫描时记下的父目录一层层往上找 —— 与文件夹视图、
/// 专辑艺术家推断用的是同一份扫描索引。UPnP 分书也用这一份:路径是资源地址,
/// 目录是扫描时走过的容器(只用于分书,不参与目录标签)。
public struct SpokenWordFolderTopology: Equatable, Sendable {
    /// 文件 ID → 所在目录。
    public let fileParents: [String: String]
    /// 目录 → 上级目录。
    public let directoryParents: [String: String]
    /// 文件或目录 → 显示名。分书要按目录和文件名认书、排章节(`SpokenWordBookItemFolders`)。
    public let names: [String: String]
    /// 扫描根(选择目录页勾的目录)→ 名字,不知道时为空串(用目录 ID 代替)。扫描索引里
    /// 没有扫描根这一行;直接放在所选目录里的书要靠它成书(`scanRootNames`)。
    public let rootNames: [String: String]

    public init(
        fileParents: [String: String],
        directoryParents: [String: String],
        names: [String: String] = [:],
        rootNames: [String: String] = [:]
    ) {
        self.fileParents = fileParents
        self.directoryParents = directoryParents
        self.names = names
        self.rootNames = rootNames
    }

    public init(syncIndex: some SourceSyncIndexContents, rootNames: [String: String] = [:]) {
        self.init(
            fileParents: AlbumArtistFolderIndex.parents(fromSyncIndex: syncIndex),
            directoryParents: Self.directoryParents(fromSyncIndex: syncIndex),
            names: Self.names(fromSyncIndex: syncIndex),
            rootNames: rootNames
        )
    }

    public var isEmpty: Bool { fileParents.isEmpty }

    /// 分书用的那一份:同样的上下级,加上名字。
    public var bookItemFolders: SpokenWordBookItemFolders {
        SpokenWordBookItemFolders(
            fileParents: fileParents,
            directoryParents: directoryParents,
            names: names,
            rootNames: rootNames
        )
    }

    /// 一个源的扫描根交给 `rootNames` 的样子:每个扫描目录 → 随源存的名字,没有就是空串。
    /// 整个音乐源("/")不是网盘里的某个目录,不算 —— 网盘根下的文件和任何源顶层的文件一样各自成书。
    public static func scanRootNames(
        scannedDirectories: [String],
        displayNames: [String: String]
    ) -> [String: String] {
        var result: [String: String] = [:]
        for directory in scannedDirectories where !SourceDirectorySelectionPolicy.isRootPath(directory) {
            let name = displayNames[directory]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if name.isEmpty, result[directory] != nil { continue }
            result[directory] = name
        }
        return result
    }

    /// 条目 → 显示名。同一条目被两行列出时取较小的那个名字,启动之间结论不变。
    public static func names(fromSyncIndex index: some SourceSyncIndexContents) -> [String: String] {
        var result: [String: String] = [:]
        for item in index.values {
            guard let name = item.displayName, !name.isEmpty else { continue }
            if let existing = result[item.path], existing <= name { continue }
            result[item.path] = name
        }
        return result
    }

    /// 目录 → 上级目录。同一目录被两行列出时取较小的那个,启动之间结论不变。
    public static func directoryParents(
        fromSyncIndex index: some SourceSyncIndexContents
    ) -> [String: String] {
        var result: [String: String] = [:]
        for item in index.values where item.isDirectory {
            guard let parent = item.parentPath, !parent.isEmpty, parent != item.path else { continue }
            if let existing = result[item.path], existing <= parent { continue }
            result[item.path] = parent
        }
        return result
    }

    /// 落在任一标签目录(含它的各级子目录)里的文件。
    public func files(inside taggedFolders: Set<String>) -> Set<String> {
        guard !taggedFolders.isEmpty else { return [] }
        var verdicts: [String: Bool] = [:]
        var result = Set<String>()
        for (file, parent) in fileParents where isInside(parent, taggedFolders, &verdicts) {
            result.insert(file)
        }
        return result
    }

    /// The nearest tagged ancestor wins when books and podcasts share a scan root.
    public func fileKinds(in tags: [String: ListeningContentKind]) -> [String: ListeningContentKind] {
        guard !tags.isEmpty else { return [:] }
        var verdicts: [String: ListeningContentKind] = [:]
        var untagged = Set<String>()
        var result: [String: ListeningContentKind] = [:]
        for (file, parent) in fileParents {
            var chain: [String] = []
            var current: String? = parent
            var kind: ListeningContentKind?
            var visited = Set<String>()
            while let id = current, chain.count < 256, visited.insert(id).inserted {
                if untagged.contains(id) { break }
                if let known = tags[id] ?? verdicts[id] {
                    kind = known
                    break
                }
                chain.append(id)
                current = directoryParents[id]
            }
            if let kind {
                for id in chain { verdicts[id] = kind }
                result[file] = kind
            } else {
                untagged.formUnion(chain)
            }
        }
        return result
    }

    private func isInside(
        _ folder: String,
        _ taggedFolders: Set<String>,
        _ verdicts: inout [String: Bool]
    ) -> Bool {
        var chain: [String] = []
        var current: String? = folder
        var verdict = false
        // 上限兼防环:提供方偶尔把目录列成自己的祖先,走到上限就当不在里面。
        while let id = current, chain.count < 256 {
            if let known = verdicts[id] {
                verdict = known
                break
            }
            chain.append(id)
            if taggedFolders.contains(id) {
                verdict = true
                break
            }
            current = directoryParents[id]
        }
        for id in chain { verdicts[id] = verdict }
        return verdict
    }
}

/// Answers "is this song inside a folder tagged spoken word?" for the
/// library's classification pass, off the main actor.
///
/// Four shapes of rule, by how a source addresses its songs:
/// - folder paths (SMB, WebDAV, local…): the tagged folder is a scan root and
///   a song matches by path prefix;
/// - folder ids (item-id cloud drives): the files found under the tagged
///   folders through the scan index, worked out by `SpokenWordFolderTopology`;
/// - whole source (Navidrome and other id-addressed catalogues): every song
///   of the source matches; also the shape a source *type* declares, such as
///   an audiobook server, where nothing needs tagging at all;
/// - server library (Jellyfin / Emby / Plex / Audiobookshelf): a song matches
///   by the library id the connector stamped on it.
public struct SpokenWordFolderRules: Equatable, Sendable {
    public static let empty = SpokenWordFolderRules(folders: [:], sources: [])

    public let fingerprint: String
    /// 有没有标成「不放进资料库」的。绝大多数曲库没有,各处按它一步放过。
    public let hasExclusions: Bool
    let policies: [String: LibraryFolderPathPolicy]
    let rootKinds: [String: [String: ListeningContentKind]]
    let wholeSources: [String: ListeningContentKind]
    let audiobookshelfSourceIDs: Set<String>
    struct LibraryTag: Equatable, Sendable {
        let kind: ListeningContentKind
        let explicitBook: Bool
    }
    let libraryKinds: [String: [String: LibraryTag]]
    let taggedFileKinds: [String: [String: ListeningContentKind]]
    /// 有「其他」「不放进资料库」标签的源去掉这两种标签之后剩下的那一份:里面的歌怎么播照再往外一级的标签(`listeningKind`)。
    private let listeningPolicies: [String: LibraryFolderPathPolicy]
    /// 各个文件夹比过的答案(`taggedKind`),与各源名字里带点的标签文件夹(`LibraryFolderPathPolicy.folderPart`)。
    private let answers = SpokenWordFolderAnswers()
    private let dottedRootEndings: [String: Set<String>]

    public init(
        folders: [String: [String]],
        sources: [LibraryFolderSourceDescriptor],
        declaredSpokenWordSourceIDs: Set<String> = [],
        taggedFolderFiles: [String: Set<String>] = [:]
    ) {
        self.init(
            folderTags: folders.mapValues { Dictionary($0.map { ($0, ListeningContentKind.spokenWord) }, uniquingKeysWith: { first, _ in first }) },
            sources: sources,
            declaredSpokenWordSourceIDs: declaredSpokenWordSourceIDs,
            taggedFileKinds: taggedFolderFiles.mapValues { Dictionary(uniqueKeysWithValues: $0.map { ($0, ListeningContentKind.spokenWord) }) }
        )
    }

    public init(
        folderTags: [String: [String: ListeningContentKind]],
        sources: [LibraryFolderSourceDescriptor],
        declaredSpokenWordSourceIDs: Set<String> = [],
        audiobookshelfSourceIDs: Set<String> = [],
        hasPodcastDecision: (String, String) -> Bool = { _, _ in false },
        taggedFileKinds: [String: [String: ListeningContentKind]] = [:]
    ) {
        var policies: [String: LibraryFolderPathPolicy] = [:]
        var listeningPolicies: [String: LibraryFolderPathPolicy] = [:]
        var rootKinds: [String: [String: ListeningContentKind]] = [:]
        var wholeSources = Dictionary(uniqueKeysWithValues: declaredSpokenWordSourceIDs.map { ($0, ListeningContentKind.spokenWord) })
        var libraryKinds: [String: [String: LibraryTag]] = [:]
        for source in sources {
            guard let tags = folderTags[source.sourceID], !tags.isEmpty else { continue }
            if SpokenWordFolderTag.supportsTags(source) {
                let paths = tags.keys.sorted()
                policies[source.sourceID] = LibraryFolderPathPolicy(
                    scanRoots: paths, semantics: source.pathSemantics, encoding: source.pathEncoding
                )
                let heard = paths.filter { tags[$0]?.isPlacementOnly != true }
                if heard.count < paths.count, !heard.isEmpty {
                    listeningPolicies[source.sourceID] = LibraryFolderPathPolicy(
                        scanRoots: heard, semantics: source.pathSemantics, encoding: source.pathEncoding
                    )
                }
                for path in paths {
                    let policy = LibraryFolderPathPolicy(
                        scanRoots: [path], semantics: source.pathSemantics, encoding: source.pathEncoding
                    )
                    if let root = policy.scanRoots.first,
                       rootKinds[source.sourceID]?[root.identityPath] == nil {
                        rootKinds[source.sourceID, default: [:]][root.identityPath] = tags[path]
                    }
                }
                if let whole = tags[SpokenWordFolderTag.wholeSourcePath] {
                    wholeSources[source.sourceID] = whole
                }
            } else if SpokenWordFolderTag.supportsWholeSourceTag(source) {
                for (path, kind) in tags {
                    if path == SpokenWordFolderTag.wholeSourcePath {
                        wholeSources[source.sourceID] = kind
                    } else if let libraryID = SpokenWordFolderTag.libraryID(fromTagPath: path) {
                        let explicitBook = kind == .spokenWord && audiobookshelfSourceIDs.contains(source.sourceID)
                            && hasPodcastDecision(source.sourceID, libraryID)
                        libraryKinds[source.sourceID, default: [:]][libraryID] = LibraryTag(kind: kind, explicitBook: explicitBook)
                    }
                }
            }
        }
        let filteredTaggedFiles = taggedFileKinds.filter { !$0.value.isEmpty }
        self.policies = policies
        self.rootKinds = rootKinds
        self.wholeSources = wholeSources
        self.audiobookshelfSourceIDs = audiobookshelfSourceIDs
        self.libraryKinds = libraryKinds
        self.taggedFileKinds = filteredTaggedFiles
        self.listeningPolicies = listeningPolicies
        self.dottedRootEndings = policies.mapValues(\.dottedRootEndings).filter { !$0.value.isEmpty }
        let excludesFolders = rootKinds.values.contains { $0.values.contains(.excluded) }
        let excludesLibraries = libraryKinds.values.contains { tags in tags.values.contains { $0.kind == .excluded } }
        let excludesFiles = filteredTaggedFiles.values.contains { $0.values.contains(.excluded) }
        self.hasExclusions = excludesFolders || excludesLibraries || excludesFiles || wholeSources.values.contains(.excluded)
        self.fingerprint = Self.makeFingerprint(
            policies: policies,
            rootKinds: rootKinds,
            wholeSources: wholeSources,
            audiobookshelfSourceIDs: audiobookshelfSourceIDs,
            libraryKinds: libraryKinds,
            taggedFileKinds: filteredTaggedFiles
        )
    }

    private static func makeFingerprint(
        policies: [String: LibraryFolderPathPolicy],
        rootKinds: [String: [String: ListeningContentKind]],
        wholeSources: [String: ListeningContentKind],
        audiobookshelfSourceIDs: Set<String>,
        libraryKinds: [String: [String: LibraryTag]],
        taggedFileKinds: [String: [String: ListeningContentKind]]
    ) -> String {
        guard !policies.isEmpty || !wholeSources.isEmpty || !audiobookshelfSourceIDs.isEmpty
                || !libraryKinds.isEmpty || !taggedFileKinds.isEmpty else {
            return "empty"
        }
        var hasher = SHA256()
        func write(_ text: String) { hasher.update(data: Data(text.utf8)) }
        write("P:")
        for sourceID in policies.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            guard let policy = policies[sourceID] else { continue }
            write("\u{1}\(sourceID)\u{2}\(policy.semantics)\u{2}\(policy.encoding)")
            for root in policy.scanRoots {
                write("\u{3}\(root.normalizedPath)\u{4}\(root.identityPath)")
            }
        }
        write("\u{0}R:")
        for sourceID in rootKinds.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            guard let roots = rootKinds[sourceID] else { continue }
            write("\u{1}\(sourceID)")
            for path in roots.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                if let kind = roots[path] { write("\u{2}\(path)=\(kind.rawValue)") }
            }
        }
        write("\u{0}W:")
        for sourceID in wholeSources.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            if let kind = wholeSources[sourceID] { write("\u{1}\(sourceID)=\(kind.rawValue)") }
        }
        write("\u{0}A:")
        for sourceID in audiobookshelfSourceIDs.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            write("\u{1}\(sourceID)")
        }
        write("\u{0}L:")
        for sourceID in libraryKinds.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            guard let libs = libraryKinds[sourceID] else { continue }
            write("\u{1}\(sourceID)")
            for libID in libs.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                if let tag = libs[libID] {
                    write("\u{2}\(libID)=\(tag.kind.rawValue)")
                    if tag.explicitBook { write("\u{3}book") }
                }
            }
        }
        write("\u{0}F:")
        for sourceID in taggedFileKinds.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            guard let files = taggedFileKinds[sourceID] else { continue }
            write("\u{1}\(sourceID)")
            for file in files.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                if let kind = files[file] { write("\u{2}\(file)=\(kind.rawValue)") }
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public var isEmpty: Bool {
        policies.isEmpty && wholeSources.isEmpty && libraryKinds.isEmpty && taggedFileKinds.isEmpty
    }

    public func kind(sourceID: String, filePath: String, serverLibraryID: String? = nil) -> ListeningContentKind? {
        let tag = serverLibraryID.flatMap { libraryKinds[sourceID]?[$0] }
        if let tag, tag.explicitBook { return .spokenWord }
        let kind = tag?.kind ?? taggedKind(sourceID: sourceID, filePath: filePath)
        // 旧版给 ABS 书库和播客库都存了有声书标签。已入库的单集引用或播客节目代表引用保留了服务端的类型。
        if kind == .spokenWord, audiobookshelfSourceIDs.contains(sourceID) {
            if filePath.contains("/episodes/"),
               case .episode? = AudiobookshelfAPIProtocol.trackReference(from: filePath)?.kind {
                return .podcast
            }
            if AudiobookshelfAPIProtocol.catalogEntryReference(from: filePath)?.kind == .podcast {
                return .podcast
            }
        }
        return kind
    }

    private func taggedKind(sourceID: String, filePath: String) -> ListeningContentKind? {
        if let kind = taggedFileKinds[sourceID]?[filePath] { return kind }
        guard let policy = policies[sourceID] else { return wholeSources[sourceID] }
        // 同一个文件夹里的歌只比一次;文件名自己会左右结果的那几首照旧各比各的。
        guard let folder = policy.folderPart(of: filePath, dottedRootEndings: dottedRootEndings[sourceID] ?? []) else {
            return matchedKind(sourceID: sourceID, filePath: filePath, policy: policy)
        }
        if let known = answers.kind(sourceID: sourceID, folder: folder) { return known }
        let kind = matchedKind(sourceID: sourceID, filePath: filePath, policy: policy)
        answers.note(kind, sourceID: sourceID, folder: folder)
        return kind
    }

    /// 拿整条路径去比各个标签文件夹。
    func matchedKind(sourceID: String, filePath: String, policy: LibraryFolderPathPolicy) -> ListeningContentKind? {
        #if DEBUG
        SpokenWordFolderMatches.note()
        #endif
        let placement = policy.placement(for: filePath)
        guard placement.category == .folder, let root = placement.scanRoot else { return wholeSources[sourceID] }
        return rootKinds[sourceID]?[root.identityPath]
    }

    public func containsSong(sourceID: String, filePath: String, serverLibraryID: String? = nil) -> Bool {
        kind(sourceID: sourceID, filePath: filePath, serverLibraryID: serverLibraryID) != nil
    }

    /// 这首歌在不在标成「不放进资料库」的文件夹里。最近一级的标签说了算:里面另外标成音乐、有声书的子文件夹不算。
    public func excludes(_ song: Song) -> Bool {
        hasExclusions
            && kind(sourceID: song.sourceID, filePath: song.filePath, serverLibraryID: song.serverLibraryID) == .excluded
    }

    /// 按路径寻址的源里,直接放在这个文件夹里的文件在不在资料库之外。按文件编号寻址的网盘这里认不出(路径里没有文件夹)。
    public func excludesFiles(inFolder path: String, sourceID: String) -> Bool {
        guard hasExclusions else { return false }
        let file = path.hasSuffix("/") ? path + "file" : path + "/file"
        return kind(sourceID: sourceID, filePath: file) == .excluded
    }

    /// 「其他」「不放进资料库」的文件夹里的歌按再往外一级的标签算什么;外面没有标签时 nil(交回文件自己推断)。
    func listeningKind(sourceID: String, filePath: String) -> ListeningContentKind? {
        if let placement = listeningPolicies[sourceID]?.placement(for: filePath), placement.category == .folder,
           let root = placement.scanRoot {
            return rootKinds[sourceID]?[root.identityPath]
        }
        guard let whole = wholeSources[sourceID], !whole.isPlacementOnly else { return nil }
        return whole
    }
}

/// Everything the classification pass needs besides the song itself.
public struct SpokenWordClassificationInputs: Equatable, Sendable {
    public var overrides: [String: ListeningContentKind]
    public var folderRules: SpokenWordFolderRules
    /// Songs a source keeps only because a mirrored playlist lists them — an
    /// Apple Music playlist entry that is not in the listener's library. They
    /// stay playable, searchable and in their playlists, but join neither the
    /// music lists nor the spoken-word shelf, as in the source's own app.
    // crash-pattern: allow song-id-collection-property 仅存在于镜像歌单而不入主曲库的曲目 ID 集合(CollectionOnlySongStore)
    public var collectionOnlySongIDs: Set<String>
    /// Sources whose made-up item paths name no folder
    /// (`SpokenWordBookSourcePaths`). Classification does not read it; it is
    /// here so a change regroups the books along with everything else.
    public var catalogPathSourceIDs: Set<String>
    /// `SpokenWordBookSourcePaths.itemFoldersRevision`: the folders of item-id
    /// cloud drives the books are grouped by. Not read either, for the same reason.
    public var itemFoldersRevision: Int
    /// Cross-launch deterministic digest of `SpokenWordBookSourcePaths` item folders.
    public var itemFoldersFingerprint: String
    /// 设置里的「单独归类环境音」。关掉时不做任何环境音识别:手动归属、目录标签、流派说是环境音的
    /// 一律按普通音乐算(手动归属与标签照旧记着,重新打开后恢复)。
    public var separatesAmbient: Bool
    /// 「自动归为环境音」的规则。排在单曲更正与目录标签之后、文件推断之前,只能把歌归进环境音;
    /// `separatesAmbient` 关着时不看。要整首歌才能判断,所以只有 `kind(of:)` 这几个接口用它。
    public var ambientRules: AmbientSoundRules

    public init(
        overrides: [String: ListeningContentKind] = [:],
        folderRules: SpokenWordFolderRules = .empty,
        collectionOnlySongIDs: Set<String> = [],
        catalogPathSourceIDs: Set<String> = [],
        itemFoldersRevision: Int = 0,
        itemFoldersFingerprint: String? = nil,
        separatesAmbient: Bool = true,
        ambientRules: AmbientSoundRules = .empty
    ) {
        self.overrides = overrides
        self.folderRules = folderRules
        self.collectionOnlySongIDs = collectionOnlySongIDs
        self.catalogPathSourceIDs = catalogPathSourceIDs
        self.itemFoldersRevision = itemFoldersRevision
        self.itemFoldersFingerprint = itemFoldersFingerprint
            ?? SpokenWordBookSourcePaths.itemFoldersFingerprint(forRevision: itemFoldersRevision)
        self.separatesAmbient = separatesAmbient
        self.ambientRules = ambientRules
    }

    public static let empty = SpokenWordClassificationInputs()

    /// 启动预览和已显示的少量候选没有目录的 kind 列，按与歌曲列表相同的规则判断。
    public func isLibraryMusic(_ song: Song) -> Bool {
        !collectionOnlySongIDs.contains(song.id) && kind(of: song) == .music
    }

    /// 整首歌的类别:「不放进资料库」的文件夹 → 单曲更正 → 目录 / 整源 / 分库标签 → 环境音规则 → 文件(扩展名、流派)。
    /// 从前手动归过类的歌也跟着它的文件夹一起不放进资料库;归类照旧记着,改回来时还在。
    public func kind(of song: Song) -> ListeningContentKind {
        var verdicts: [String: ListeningContentKind] = [:]
        return kind(of: song, genreVerdicts: &verdicts)
    }

    /// 整库遍历用:结果与上面一致,流派判定按原始字符串记在 `genreVerdicts` 里。
    public func kind(of song: Song, genreVerdicts: inout [String: ListeningContentKind]) -> ListeningContentKind {
        let folder = folderKind(sourceID: song.sourceID, filePath: song.filePath, serverLibraryID: song.serverLibraryID)
        if folder == .excluded { return .excluded }
        if let override = overrides[song.id] { return applyingAmbientSwitch(override) }
        if let folder { return folder }
        if matchesAmbientRules(song) { return .ambient }
        return fileKind(filePath: song.filePath, genre: song.genre, genreVerdicts: &genreVerdicts)
    }

    /// 怎么播、算哪一类收听:同 `kind(of:)`,只是「其他」「不放进资料库」的文件夹里的歌照它本来是什么算(单曲更正 → 外面
    /// 那一级的标签 → 环境音规则 → 文件)。那两个标签只管资料库里列不列它;从目录、文件页放的照旧按歌或按书播、按它统计。
    public func listeningKind(of song: Song) -> ListeningContentKind {
        let kind = kind(of: song)
        guard kind.isPlacementOnly else { return kind }
        return heardKind(songID: song.id, sourceID: song.sourceID, filePath: song.filePath)
            ?? (matchesAmbientRules(song) ? .ambient : fileKind(filePath: song.filePath, genre: song.genre))
    }

    /// 同上,手上只有几个字段、没有整首歌时用(不看环境音规则,同下面的 `kind(songID:…)`)。
    public func listeningKind(
        songID: String, sourceID: String, filePath: String, genre: String?, serverLibraryID: String? = nil
    ) -> ListeningContentKind {
        let kind = kind(songID: songID, sourceID: sourceID, filePath: filePath, genre: genre, serverLibraryID: serverLibraryID)
        guard kind.isPlacementOnly else { return kind }
        return heardKind(songID: songID, sourceID: sourceID, filePath: filePath) ?? fileKind(filePath: filePath, genre: genre)
    }

    private func heardKind(songID: String, sourceID: String, filePath: String) -> ListeningContentKind? {
        if let override = overrides[songID], !override.isPlacementOnly { return applyingAmbientSwitch(override) }
        guard let kind = folderRules.listeningKind(sourceID: sourceID, filePath: filePath),
              kind != .ambient || separatesAmbient else { return nil }
        return kind
    }

    /// 去掉单曲更正以后会是什么(「回到自动」回到的就是它):目录标签、环境音规则、文件。
    public func inferredKind(of song: Song) -> ListeningContentKind {
        if let kind = folderKind(sourceID: song.sourceID, filePath: song.filePath, serverLibraryID: song.serverLibraryID) {
            return kind
        }
        if matchesAmbientRules(song) { return .ambient }
        return fileKind(filePath: song.filePath, genre: song.genre)
    }

    /// 这个文件夹是不是标成了「不放进资料库」(上级标了、它自己没标别的也算)。按文件编号寻址的网盘只认得出它自己的标签。
    public func excludesFolder(_ path: String, sourceID: String) -> Bool {
        overrides[SpokenWordFolderTag.overrideKey(sourceID: sourceID, path: path)] == .excluded
            || folderRules.excludesFiles(inFolder: path, sourceID: sourceID)
    }

    /// 环境音规则此刻会不会把这首歌归进环境音(开关关着时不会)。不看单曲更正和目录标签。
    public func matchesAmbientRules(_ song: Song) -> Bool {
        separatesAmbient && ambientRules.matches(song)
    }

    /// Per-song correction, then folder / library / source tag, then what the file says.
    /// 只有几个字段、没有整首歌时用:不看环境音规则(这类歌不在曲库里,目录也不会按规则给它们归类)。
    public func kind(
        songID: String,
        sourceID: String,
        filePath: String,
        genre: String?,
        serverLibraryID: String? = nil
    ) -> ListeningContentKind {
        let folder = folderKind(sourceID: sourceID, filePath: filePath, serverLibraryID: serverLibraryID)
        if folder == .excluded { return .excluded }
        if let override = overrides[songID] { return applyingAmbientSwitch(override) }
        return folder ?? fileKind(filePath: filePath, genre: genre)
    }

    /// What the song would be without a per-song correction: the tags, then
    /// the file. A correction is only worth storing when it differs from
    /// this, and "return to inference" means returning to exactly this.
    public func inferredKind(
        sourceID: String,
        filePath: String,
        genre: String?,
        serverLibraryID: String? = nil
    ) -> ListeningContentKind {
        folderKind(sourceID: sourceID, filePath: filePath, serverLibraryID: serverLibraryID)
            ?? fileKind(filePath: filePath, genre: genre)
    }

    /// 整库遍历用: 结果与上面一致, 流派判定按原始字符串记在 `genreVerdicts` 里。
    public func kind(
        songID: String,
        sourceID: String,
        filePath: String,
        genre: String?,
        serverLibraryID: String? = nil,
        genreVerdicts: inout [String: ListeningContentKind]
    ) -> ListeningContentKind {
        let folder = folderKind(sourceID: sourceID, filePath: filePath, serverLibraryID: serverLibraryID)
        if folder == .excluded { return .excluded }
        if let override = overrides[songID] { return applyingAmbientSwitch(override) }
        return folder ?? fileKind(filePath: filePath, genre: genre, genreVerdicts: &genreVerdicts)
    }

    private func fileKind(filePath: String, genre: String?) -> ListeningContentKind {
        applyingAmbientSwitch(SpokenWordContentPolicy.classify(filePath: filePath, genre: genre))
    }

    /// 文件自己说的:有声书扩展名,再看流派。与 `SpokenWordContentPolicy.classify` 一致,流派判定记在 `genreVerdicts` 里。
    private func fileKind(
        filePath: String,
        genre: String?,
        genreVerdicts: inout [String: ListeningContentKind]
    ) -> ListeningContentKind {
        if SpokenWordContentPolicy.pathHasAudiobookExtension(filePath) { return .spokenWord }
        guard let genre else { return .music }
        if let verdict = genreVerdicts[genre] { return verdict }
        let verdict = applyingAmbientSwitch(SpokenWordContentPolicy.genreKind(genre) ?? .music)
        genreVerdicts[genre] = verdict
        return verdict
    }

    /// 关闭「单独归类环境音」时,环境音目录挡住上级标签并交回文件推断;明确的音乐标签仍然生效。
    private func folderKind(sourceID: String, filePath: String, serverLibraryID: String?) -> ListeningContentKind? {
        guard let kind = folderRules.kind(sourceID: sourceID, filePath: filePath, serverLibraryID: serverLibraryID) else {
            return nil
        }
        return kind == .ambient && !separatesAmbient ? nil : kind
    }

    private func applyingAmbientSwitch(_ kind: ListeningContentKind) -> ListeningContentKind {
        kind == .ambient && !separatesAmbient ? .music : kind
    }
}
