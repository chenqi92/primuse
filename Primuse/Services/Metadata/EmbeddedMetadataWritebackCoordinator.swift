import CryptoKit
import Foundation
import PrimuseKit

/// The provider-facing identity of one audio object. Adapters should prefer a
/// provider revision (ETag, rev, content hash, etc.); size and mtime are the
/// compatibility fallback for ordinary filesystems.
struct EmbeddedMetadataRemoteFileState: Sendable, Equatable {
    let fileSize: Int64
    let modifiedDate: Date?
    /// Revision persisted by the scanner and returned to the local Song row.
    /// This is often a content hash, which remains useful across provider API
    /// versions and catches same-size, same-mtime replacements.
    let revision: String?
    /// Provider token required by a conditional replacement request. Some
    /// services expose this separately from their content fingerprint (for
    /// example Dropbox `rev` and OneDrive `eTag`).
    let replacementToken: String?
    let isLocalFileRevision: Bool

    init(
        fileSize: Int64,
        modifiedDate: Date?,
        revision: String?,
        replacementToken: String? = nil,
        isLocalFileRevision: Bool = false
    ) {
        self.fileSize = fileSize
        self.modifiedDate = modifiedDate
        self.revision = revision
        self.replacementToken = replacementToken
        self.isLocalFileRevision = isLocalFileRevision
    }

    func matches(_ other: Self) -> Bool {
        switch (replacementToken, other.replacementToken) {
        case let (token?, otherToken?):
            guard token == otherToken else { return false }
        case (nil, nil):
            break
        case (_?, nil), (nil, _?):
            return false
        }
        switch (revision, other.revision) {
        case let (revision?, otherRevision?):
            return revision == otherRevision
        case (nil, nil):
            break
        case (_?, nil), (nil, _?):
            return false
        }
        guard fileSize == other.fileSize else { return false }
        guard let modifiedDate, let otherModifiedDate = other.modifiedDate else {
            return false
        }
        // Several NAS/FTP implementations expose whole-second mtimes.
        return abs(modifiedDate.timeIntervalSince(otherModifiedDate)) < 1
    }

    func matchesScannedSong(_ song: Song) -> Bool {
        if let scanned = song.revision {
            guard let revision else { return false }
            return isLocalFileRevision ? Self.revisionMatches(song, current: revision) : scanned == revision
        }
        return matchesScannedAudio(song)
    }

    /// 本机文件夹源的 revision 还并着同名封面、歌词、MV 文件的指纹(见
    /// `EmbeddedMetadataWritebackAdapter.revisionFoldsSidecarFingerprints`)。刮削、存歌词在歌旁边
    /// 写了这些文件之后，库里记的 revision 就旧了；写回、改名动的只是音频本身，音频还是扫描时
    /// 那一份(大小、修改时间都对得上)就不算冲突。音频真被别处改过照旧拒绝。
    func matchesScannedSong(_ song: Song, revisionFoldsSidecarFingerprints: Bool) -> Bool {
        if matchesScannedSong(song) { return true }
        guard revisionFoldsSidecarFingerprints, let scanned = song.revision,
              matchesScannedAudio(song) else { return false }
        // A sibling write changes the composite digest but leaves the audio's own ctime intact.
        if let saved = Self.stampedLocalRevision(scanned) {
            return saved.changeBits == Self.stampedLocalRevision(revision)?.changeBits
        }
        // Older local rows have no ctime. Their audio digest used millisecond-resolution mtimes.
        guard let savedDate = song.lastModified, let modifiedDate else { return false }
        return abs(savedDate.timeIntervalSince(modifiedDate)) < 0.001
    }

    /// 音频本身(大小、修改时间)还是库里记的那一份。
    func matchesScannedAudio(_ song: Song) -> Bool {
        guard song.fileSize > 0, fileSize > 0, fileSize == song.fileSize else {
            return false
        }
        guard let songDate = song.lastModified, let modifiedDate else { return false }
        return abs(songDate.timeIntervalSince(modifiedDate)) < 1
    }

    static func revisionMatches(_ song: Song, current: String?) -> Bool {
        if song.revision == current { return true }
        // Older local scans stored the size/mtime/sidecar digest alone.
        // A change predating import does not require rereading the library on upgrade.
        guard let stamp = stampedLocalRevision(current),
              song.revision == nil || song.revision == String(stamp.base) else { return false }
        return Double(bitPattern: stamp.changeBits) <= song.dateAdded.timeIntervalSinceReferenceDate
    }

    private static func stampedLocalRevision(_ value: String?) -> (base: Substring, changeBits: UInt64)? {
        guard let value, value.hasPrefix("local:"), let separator = value.firstIndex(of: "|"),
              let bits = UInt64(value[value.index(after: separator)...], radix: 16) else { return nil }
        return (value[..<separator], bits)
    }

    /// 冲突日志用：只说哪一项对不上，不带 ETag 原文与路径。
    func mismatchSummary(againstScanned song: Song) -> String {
        let revisionState: String
        switch (song.revision, revision) {
        case let (scanned?, current?): revisionState = scanned == current ? "same" : "differs"
        case (nil, nil): revisionState = "none"
        case (_?, nil): revisionState = "missingNow"
        case (nil, _?): revisionState = "notScanned"
        }
        let dateDelta = song.lastModified.flatMap { scanned in
            modifiedDate.map { String(format: "%.1f", $0.timeIntervalSince(scanned)) }
        } ?? "-"
        return "revision=\(revisionState) size=\(song.fileSize == fileSize ? "same" : "\(song.fileSize)->\(fileSize)") mtimeDelta=\(dateDelta)"
    }

    func mismatchSummary(against other: Self) -> String {
        let revisionState = revision == other.revision ? "same" : "differs"
        let dateDelta = modifiedDate.flatMap { date in
            other.modifiedDate.map { String(format: "%.1f", $0.timeIntervalSince(date)) }
        } ?? "-"
        return "revision=\(revisionState) size=\(fileSize == other.fileSize ? "same" : "\(fileSize)->\(other.fileSize)") mtimeDelta=\(dateDelta) token=\(replacementToken == other.replacementToken ? "same" : "differs")"
    }

    var hasReliableConflictGuard: Bool {
        revision?.isEmpty == false || (fileSize > 0 && modifiedDate != nil)
    }
}

/// 刮削往音频文件里写封面、歌词时的规矩。整文件事务反正要整首下载，在替换之前看一眼文件里已有的。
struct EmbeddedAssetWritePolicy: Sendable, Equatable {
    /// 文件里已经有封面就不换（只补全缺失时）。远程歌曲的内嵌封面常常还没读到，不能拿在线图把它换掉。
    var keepsExistingCover = false
    /// 文件里已经有歌词就不换（只补全缺失时）。
    var keepsExistingLyrics = false
    /// 要写的和文件里现有的一样就不整首重写。
    var skipsUnchanged = true
    /// 文件里已经有歌词、这一轮又要换时用的按字段替换请求：不整段写歌词（会把几份原文合成一份，或者留下
    /// 旧的那份），只换正在用的那一份。这次只有歌词要写时就在这次事务里按它改（`.replacedByField`）；还要换
    /// 封面时事务里不动歌词，交回 `.leftForFieldReplace`，调用方随后用新的文件身份拿它再写一次。
    /// nil 时照旧整段写。
    var lyricsFieldReplacement: EmbeddedLyricsFieldRequest? = nil

    var tagFields: Set<ScrapeField> = []
    var overwritesTags: Set<ScrapeField> = []
    #if os(iOS) || os(macOS)
    var tagTarget: LyricsWriteback.EditTarget?
    #endif

    func tagsToWrite(_ file: EmbeddedMetadataVerification, proposed: Song) -> Set<TagMetadataWritebackField> {
        var selected: Set<TagMetadataWritebackField> = []
        for field in tagFields where field.hasValue(in: proposed.scrapeFields, hasCover: false, hasLyrics: false) {
            let tag: TagMetadataWritebackField
            switch field {
            case .title: tag = .title
            case .artist: tag = .artist
            case .albumArtist: tag = .albumArtist
            case .album: tag = .album
            case .genre: tag = .genre
            case .year: tag = .year
            case .track: tag = .trackNumber
            case .disc: tag = .discNumber
            case .cover, .lyrics: continue
            }
            let current = TagWriteConflictPolicy.normalized(tag.value(in: file))
            let desired = TagWriteConflictPolicy.normalized(tag.value(in: proposed))
            if current != desired, current == nil || overwritesTags.contains(field) { selected.insert(tag) }
        }
        return selected
    }

    /// 照原样整段替换（手动保存、标签编辑走的路）。
    static let replace = EmbeddedAssetWritePolicy(keepsExistingCover: false, keepsExistingLyrics: false, skipsUnchanged: false)

    /// 文件里有没有任何歌词：读标签读到的各份原文、译文字段；MP3 再按字节数一下歌词帧（读不出文字的也算）。
    static func fileHasLyrics(_ metadata: FileMetadataReader.Metadata, rawLyricsFrameCount: Int?) -> Bool {
        var texts: [String] = []
        if let text = metadata.lyricsText { texts.append(text) }
        if let text = metadata.translatedLyricsText { texts.append(text) }
        texts.append(contentsOf: metadata.lyricsVariants.map(\.text))
        texts.append(contentsOf: Array(metadata.languageTaggedLyrics.values))
        texts.append(contentsOf: Array(metadata.languageTaggedTranslations.values))
        return ScrapedLyricsEmbedPlan.fileHasLyrics(texts: texts, rawFieldCount: rawLyricsFrameCount)
    }

    /// 封面、歌词按规矩筛掉不该写的之后还剩什么。纯判定，便于测试。
    static func filtered(
        coverData: Data?, lyricsText: String?,
        existingCover: Data?, existingLyrics: String?,
        policy: EmbeddedAssetWritePolicy
    ) -> (coverData: Data?, lyricsText: String?) {
        var cover = coverData
        var lyrics = lyricsText
        if let newCover = cover, let current = existingCover, !current.isEmpty,
           policy.keepsExistingCover || (policy.skipsUnchanged && current == newCover) {
            cover = nil
        }
        let currentLyrics = existingLyrics.map(normalizedLyrics) ?? ""
        if let newLyrics = lyrics, !currentLyrics.isEmpty,
           policy.keepsExistingLyrics || (policy.skipsUnchanged && currentLyrics == normalizedLyrics(newLyrics)) {
            lyrics = nil
        }
        return (cover, lyrics)
    }

    static func normalizedLyrics(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}

/// 按 `EmbeddedAssetWritePolicy` 写时（刮削），歌词这一项最后怎么处理的。照原样整段替换时一直是 `.notIncluded`。
enum EmbeddedAssetLyricsHandling: Sendable, Equatable {
    /// 这次没带歌词。
    case notIncluded
    /// 文件里已有（只补缺失）或和现在的一样，没写。
    case kept
    /// 文件里原来没有歌词，和封面一起写进了默认字段。
    case written
    /// 文件里已有歌词、这次只写歌词：在这次事务里按字段换掉了正在用的那一份（写入器的回报按请求 id 取）。
    case replacedByField
    /// 文件里已有歌词、这次还要换封面：事务里没动歌词，留给调用方按字段替换正在用的那一份。
    case leftForFieldReplace
}

enum EmbeddedMetadataWritebackStage: String, Sendable, Equatable {
    case inspect
    case download
    case edit
    case replace
    case readback
}

enum EmbeddedMetadataCoordinatedWritebackError: LocalizedError, Equatable {
    case unsupported
    case conflict
    case invalidRemoteState
    case accessDenied(source: String, stage: EmbeddedMetadataWritebackStage, reason: SourceFileMutationError)
    /// `isTransient`: the underlying failure was a timeout, a dropped
    /// connection or a server error, which may not happen again.
    case operationFailed(
        source: String,
        stage: EmbeddedMetadataWritebackStage,
        detail: String,
        isTransient: Bool = false
    )
    case remoteVerificationFailed(source: String, readbackRetried: Bool = false)

    var errorDescription: String? {
        switch self {
        case .unsupported:
            return String(localized: "metadata_writeback_error_unsupported")
        case .conflict:
            return String(localized: "metadata_writeback_error_conflict")
        case .invalidRemoteState:
            return String(localized: "metadata_writeback_error_invalid_state")
        case .accessDenied(let source, let stage, let reason):
            return String(format: String(localized: "metadata_writeback_error_stage_format"),
                          source, stage.localizedName, reason.localizedDescription)
        case .operationFailed(let source, let stage, let detail, _):
            return String(
                format: String(localized: "metadata_writeback_error_stage_format"),
                source,
                stage.localizedName,
                detail
            )
        case .remoteVerificationFailed(let source, _):
            return String(
                format: String(localized: "metadata_writeback_error_readback_format"),
                source
            )
        }
    }
}

private extension EmbeddedMetadataWritebackStage {
    var localizedName: String {
        switch self {
        case .inspect: return String(localized: "metadata_writeback_stage_inspect")
        case .download: return String(localized: "metadata_writeback_stage_download")
        case .edit: return String(localized: "metadata_writeback_stage_edit")
        case .replace: return String(localized: "metadata_writeback_stage_replace")
        case .readback: return String(localized: "metadata_writeback_stage_readback")
        }
    }
}

/// Minimal surface every writable file source implements. The complete
/// writeback transaction deliberately lives outside individual connectors so
/// providers cannot accidentally omit conflict checks or remote verification.
protocol EmbeddedMetadataWritebackAdapter: MusicSourceConnector {
    /// 扫描时记进歌曲 revision 的，除了音频本身还有同名封面、歌词、MV 文件的指纹。
    static var revisionFoldsSidecarFingerprints: Bool { get }
    /// 替换后下载地址可能暂时指向旧文件。只有整文件摘要不符时才按这些间隔重读。
    static var metadataReadbackRetryDelays: [Duration] { get }
    func metadataReadbackURL(for path: String) async throws -> URL
    func metadataWritebackState(for path: String) async throws -> EmbeddedMetadataRemoteFileState
    func replaceMetadataFile(
        at path: String,
        with localURL: URL,
        expected: EmbeddedMetadataRemoteFileState
    ) async throws
    func replaceMetadataFileReturningPath(
        at path: String,
        with localURL: URL,
        expected: EmbeddedMetadataRemoteFileState
    ) async throws -> String
    /// 换上新文件，接着由调用方整个读回来核对。
    func replaceMetadataFilePendingReadback(
        at path: String,
        with localURL: URL,
        expected: EmbeddedMetadataRemoteFileState
    ) async throws -> EmbeddedMetadataReplacement
    func invalidateMetadataWritebackCache(for path: String) async
    /// 改写之前要做的准备(本机文件:还没下到这台设备的 iCloud 文件先下载)。改名这类只读属性的
    /// 操作不经过这里。
    func prepareForMetadataWriteback(at path: String) async throws
    /// 写回之前先检查是否已知不可写(例如只读 OAuth 范围)，避免先整首下载再被拒。
    func preflightMetadataWriteback(at path: String) async throws
}

/// 一个音频文件此刻的身份和标签。标签保存撞上「编辑期间被别处改过」时单独重读这一首用,
/// 不必让用户去重扫整个音乐源。
struct EmbeddedMetadataFileSnapshot: Sendable {
    let state: EmbeddedMetadataRemoteFileState
    let tags: EmbeddedMetadataVerification

    /// 这一行换成文件现在的身份;标签不动。
    func applyingIdentity(to song: Song) -> Song {
        state.applyingIdentity(to: song)
    }
}

extension EmbeddedMetadataRemoteFileState {
    func applyingIdentity(to song: Song) -> Song {
        var refreshed = song
        refreshed.fileSize = fileSize
        refreshed.lastModified = modifiedDate
        refreshed.revision = revision
        return refreshed
    }
}

#if os(iOS) || os(macOS)
extension SourceManager {
    /// Capture the local audio revision before reading an editable document. An app-container
    /// migration can replace the inode before the editor opens while leaving the library row intact.
    func localLyricsEditingIdentity(for song: Song) async -> Song? {
        guard !song.isCueTrack, !song.isStreamDescriptor,
              let source = await source(withID: song.sourceID), source.type == .local,
              let local = connector(for: source) as? LocalFileSource else { return nil }
        do {
            try await local.connect()
            let state = try await local.metadataWritebackState(for: song.filePath)
            guard state.hasReliableConflictGuard else { return nil }
            return state.applyingIdentity(to: song)
        } catch {
            return nil
        }
    }
}
#endif

extension MusicSourceConnector {
    /// 默认:能做整文件写回的连接器读一遍文件现在的身份和标签;别的连接器不支持。
    func embeddedMetadataSnapshot(for path: String) async throws -> EmbeddedMetadataFileSnapshot {
        guard let adapter = self as? any EmbeddedMetadataWritebackAdapter else {
            throw EmbeddedMetadataCoordinatedWritebackError.unsupported
        }
        return try await EmbeddedMetadataWritebackCoordinator.snapshot(adapter: adapter, path: path)
    }
}

/// A replacement may commit before its verification download fails. Preserve
/// the new address even then, without treating unverified tags as a saved edit.
struct EmbeddedMetadataReplacementReadbackError: LocalizedError {
    let filePath: String
    let fileSize: Int64
    let detail: String

    var errorDescription: String? { detail }
}

/// 换文件换到一半，结果说不清：原文件没有删，可能还在这个备份名上。不算临时故障，不会自动再写一遍。
/// 位置只给用户看，日志里由 `LogRedactionPolicy` 遮掉，所以单独占一行。
struct EmbeddedMetadataRecoveryError: LocalizedError, Equatable {
    let location: String

    var errorDescription: String? {
        String(format: String(localized: "metadata_writeback_error_original_kept_format"), location)
    }
}

/// 新文件换上去了，还没读回来核对。大小和时间对得上也可能是别人的文件，所以原文件还留在源上的（只有 SMB），
/// 要等整个文件读回来一字节不差才调 `discardOriginal`。
struct EmbeddedMetadataReplacement: Sendable {
    let path: String
    /// 原文件留在哪儿；没有另外留的源是 nil。
    var keptOriginal: String? = nil
    var discardOriginal: @Sendable () async -> Void = {}
}

/// 不能原子替换的源（SMB）怎么换上新文件：原文件先改成备份名，新文件再改成原来的名字。
/// 同一次改名只发一遍；要用的名字上已经有文件就不覆盖，那是别人刚放的。
struct EmbeddedMetadataBackupSwap: Sendable {
    let original: String
    let staged: String
    let backup: String
    /// 告诉用户去哪儿找原文件。
    let location: String
    let expected: EmbeddedMetadataRemoteFileState
    /// 改一次名，不覆盖；返回改的那个文件的样子。
    let move: @Sendable (_ from: String, _ to: String) async throws -> EmbeddedMetadataRemoteFileState
    /// 这个错误说明改名肯定没有发生（服务器拒绝了，或者还没发出去）。超时、取消、答复丢了都不算。
    let provesNotMoved: @Sendable (any Error) -> Bool

    /// 新文件和备份都放在原文件旁边，点开头、带随机串：不会和别的文件撞上，也不会被当成歌扫进来。
    static func siblings(of path: String) -> (staged: String, backup: String) {
        let folder = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let nonce = UUID().uuidString
        func sibling(_ kind: String) -> String {
            ((folder.isEmpty ? "/" : folder) as NSString).appendingPathComponent(".\(name).primuse-\(kind)-\(nonce)")
        }
        return (sibling("writeback"), sibling("backup"))
    }

    /// 正常返回：新文件看起来就位了，备份是刚才核对过的那个原文件，等回读核对完再删。抛错：原文件在原来的名字上，
    /// 或者在错误里写的位置。
    func run() async throws {
        let moved: EmbeddedMetadataRemoteFileState
        do {
            moved = try await move(original, backup)
        } catch {
            throw provesNotMoved(error) ? error : EmbeddedMetadataRecoveryError(location: location)
        }
        do {
            // 核对之后、改名之前又被别处换掉了：挪走的是别人的文件，还回去。
            guard expected.matches(moved) else { throw EmbeddedMetadataWritebackSourceError.conflict }
            _ = try await move(staged, original)
        } catch {
            guard (try? await move(backup, original)) != nil,
                  provesNotMoved(error) || error is EmbeddedMetadataWritebackSourceError else {
                throw EmbeddedMetadataRecoveryError(location: location)
            }
            throw error
        }
    }
}

extension EmbeddedMetadataWritebackAdapter {
    static var revisionFoldsSidecarFingerprints: Bool { false }
    static var metadataReadbackRetryDelays: [Duration] { [] }
    func metadataReadbackURL(for path: String) async throws -> URL { try await localURL(for: path) }

    func invalidateMetadataWritebackCache(for path: String) async {}

    func prepareForMetadataWriteback(at path: String) async throws {}

    func preflightMetadataWriteback(at path: String) async throws {}

    func replaceMetadataFileReturningPath(
        at path: String,
        with localURL: URL,
        expected: EmbeddedMetadataRemoteFileState
    ) async throws -> String {
        try await replaceMetadataFile(at: path, with: localURL, expected: expected)
        return path
    }

    func replaceMetadataFilePendingReadback(
        at path: String,
        with localURL: URL,
        expected: EmbeddedMetadataRemoteFileState
    ) async throws -> EmbeddedMetadataReplacement {
        .init(path: try await replaceMetadataFileReturningPath(at: path, with: localURL, expected: expected))
    }

    func writeEmbeddedMetadata(
        original: Song,
        updated: Song,
        coverData: Data?,
        lyrics: EmbeddedLyricsEdit,
        writesTextTags: Bool
    ) async throws -> EmbeddedMetadataWritebackResult {
        try await EmbeddedMetadataWritebackCoordinator.write(
            adapter: self,
            original: original,
            updated: updated,
            coverData: coverData,
            lyrics: lyrics,
            writesTextTags: writesTextTags
        )
    }

    func writeEmbeddedAssets(
        original: Song,
        coverData: Data?,
        lyrics: EmbeddedLyricsEdit,
        policy: EmbeddedAssetWritePolicy
    ) async throws -> EmbeddedMetadataWritebackResult {
        try await EmbeddedMetadataWritebackCoordinator.write(
            adapter: self,
            original: original,
            updated: original,
            coverData: coverData,
            lyrics: lyrics,
            writesTextTags: false,
            assetPolicy: policy
        )
    }

    func writeEmbeddedPictures(_ edits: [String: Data], for song: Song) async throws -> EmbeddedMetadataWritebackResult {
        try await EmbeddedMetadataWritebackCoordinator.write(adapter: self, original: song, updated: song,
            coverData: nil, writesTextTags: false, pictureEdits: edits)
    }

    func writeEmbeddedComment(
        _ comment: EmbeddedLyricsEdit,
        for song: Song
    ) async throws -> EmbeddedMetadataWritebackResult {
        try await EmbeddedMetadataWritebackCoordinator.write(
            adapter: self,
            original: song,
            updated: song,
            coverData: nil,
            lyrics: .keep,
            writesTextTags: false,
            comment: comment
        )
    }

    /// Convenience for path-addressed providers. ID-addressed cloud drives
    /// implement `metadataWritebackState` with their native item lookup API.
    func listedMetadataWritebackState(
        for path: String,
        rootPath: String = "/"
    ) async throws -> EmbeddedMetadataRemoteFileState {
        let parent = (path as NSString).deletingLastPathComponent
        let directory = parent.isEmpty ? rootPath : parent
        // Compared as bytes: `==` also matches the other Unicode spelling (NFC, NFD) of a name, and
        // that file's state would approve replacing this one. Only slashes may differ: QNAP lists a
        // share picked from the root as `//Share`, and the stored path keeps that form.
        func components(_ path: String) -> [[UInt8]] {
            path.utf8.split(separator: UInt8(ascii: "/")).map(Array.init)
        }
        let target = components(parent.isEmpty ? rootPath + "/" + path : path)
        var match: RemoteFileItem?
        for entry in try await listFiles(at: directory) where !entry.isDirectory {
            guard let name = target.last, entry.name.utf8.elementsEqual(name),
                  components(entry.path) == target else { continue }
            guard match == nil else { throw EmbeddedMetadataWritebackSourceError.conflict }
            match = entry
        }
        guard let item = match else { throw SourceError.fileNotFound(path) }
        return EmbeddedMetadataRemoteFileState(
            fileSize: item.size,
            modifiedDate: item.modifiedDate,
            revision: item.revision
        )
    }
}

enum EmbeddedMetadataWritebackCoordinator {
    static func write<Adapter: EmbeddedMetadataWritebackAdapter>(
        adapter: Adapter,
        original: Song,
        updated: Song,
        coverData: Data?,
        lyrics: EmbeddedLyricsEdit = .keep,
        writesTextTags: Bool = true,
        comment: EmbeddedLyricsEdit = .keep,
        assetPolicy: EmbeddedAssetWritePolicy = .replace,
        pictureEdits: [String: Data] = [:],
        sleepBeforeReadback: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> EmbeddedMetadataWritebackResult {
        guard AudioMetadataWritebackPolicy.embeddedFormats.contains(updated.fileFormat),
              !updated.isCueTrack,
              !updated.isStreamDescriptor else {
            throw EmbeddedMetadataCoordinatedWritebackError.unsupported
        }
        if !pictureEdits.isEmpty,
           writesTextTags || coverData != nil || lyrics != .keep || comment != .keep || assetPolicy != .replace {
            throw EmbeddedMetadataCoordinatedWritebackError.unsupported
        }

        let sourceName = displayName(for: Adapter.self)
        try await run(source: sourceName, stage: .replace) {
            try await adapter.preflightMetadataWriteback(at: original.filePath)
        }
        try await run(source: sourceName, stage: .download) {
            try await adapter.prepareForMetadataWriteback(at: original.filePath)
        }
        let initialState = try await run(source: sourceName, stage: .inspect) {
            try await adapter.metadataWritebackState(for: original.filePath)
        }
        guard initialState.hasReliableConflictGuard else {
            throw EmbeddedMetadataCoordinatedWritebackError.invalidRemoteState
        }
        if !initialState.matchesScannedSong(original) {
            guard initialState.matchesScannedSong(
                original,
                revisionFoldsSidecarFingerprints: Adapter.revisionFoldsSidecarFingerprints
            ) else {
                plog("⚠️ Writeback conflict stage=scanned source=\(sourceName) \(initialState.mismatchSummary(againstScanned: original))")
                throw EmbeddedMetadataCoordinatedWritebackError.conflict
            }
            plog("Writeback: only the cover/lyrics files beside the audio changed since the scan source=\(sourceName); audio unchanged, continuing")
        }

        await adapter.invalidateMetadataWritebackCache(for: original.filePath)
        let sourceURL = try await run(source: sourceName, stage: .download) {
            try await adapter.localURL(for: original.filePath)
        }
        // SFBAudioEngine picks its file class by extension, and the working
        // copy is ours to name: an audiobook `.m4b` is written like the `.m4a`
        // it already is. Only this temporary copy is renamed — the edited bytes
        // still go back to the original path under its own name.
        let declaredExtension = sourceURL.pathExtension.isEmpty
            ? updated.fileFormat.rawValue
            : sourceURL.pathExtension
        let fileExtension = AudioFormat.from(fileExtension: declaredExtension)?.rawValue
            ?? declaredExtension
        let workingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse-metadata-writeback-\(UUID().uuidString)")
            .appendingPathExtension(fileExtension)
        defer { try? FileManager.default.removeItem(at: workingURL) }

        try await run(source: sourceName, stage: .download) {
            try FileManager.default.copyItem(at: sourceURL, to: workingURL)
        }
        // 改的是工作副本。连接器为这次写回整首下载的原文件到这里就用完了,
        // 留着既不计入音频缓存上限也不参与淘汰, 批量写回能占掉几个 GB。
        await adapter.invalidateMetadataWritebackCache(for: original.filePath)

        // 刮削的写入先看文件里已有的：只补缺失时已有的不换，和要写的一样时不整首重写；
        // 文件里已有歌词又要换时，这次不整段写歌词，交回调用方按字段替换。
        let changedTags: Set<TagMetadataWritebackField>
        if assetPolicy.tagFields.isEmpty {
            changedTags = TagMetadataWritebackField.changedFields(from: original, to: updated, includesCover: false)
        } else {
            let current = try await run(source: sourceName, stage: .inspect) {
                try EmbeddedMetadataWriter.currentTags(at: workingURL)
            }
            changedTags = assetPolicy.tagsToWrite(current, proposed: updated)
        }
        let writesTags = writesTextTags || !assetPolicy.tagFields.isEmpty && !changedTags.isEmpty
        var writtenCover = coverData
        var writtenLyrics = lyrics
        var assetLyrics = EmbeddedAssetLyricsHandling.notIncluded
        if assetPolicy != .replace, writtenCover != nil || writtenLyrics != .keep || !assetPolicy.tagFields.isEmpty {
            let existing = await FileMetadataReader.read(from: workingURL)
            let kept = EmbeddedAssetWritePolicy.filtered(
                coverData: writtenCover, lyricsText: nil,
                existingCover: existing.coverArtData, existingLyrics: nil,
                policy: assetPolicy
            )
            if writtenCover != nil, kept.coverData == nil {
                plog("Writeback: cover left as the file has it source=\(sourceName) keepsExisting=\(assetPolicy.keepsExistingCover)")
            }
            writtenCover = kept.coverData
            if case .set(let lyricsText) = writtenLyrics {
                var rawLyricsFrameCount: Int?
                if workingURL.pathExtension.lowercased() == "mp3",
                   let data = try? Data(contentsOf: workingURL, options: .mappedIfSafe) {
                    rawLyricsFrameCount = ID3LyricsFramePreservation.lyricsFrameBodies(in: data)?.count
                }
                let fileHasLyrics = EmbeddedAssetWritePolicy.fileHasLyrics(
                    existing, rawLyricsFrameCount: rawLyricsFrameCount
                )
                var incoming = [lyricsText]
                if case .replace(let fieldText, _)? = assetPolicy.lyricsFieldReplacement?.operation {
                    incoming.append(fieldText)
                }
                let plan = ScrapedLyricsEmbedPlan.plan(
                    incoming: incoming,
                    fileChosen: existing.lyricsText,
                    fileHasLyrics: fileHasLyrics,
                    keepsExisting: assetPolicy.keepsExistingLyrics,
                    skipsUnchanged: assetPolicy.skipsUnchanged,
                    replacesByField: assetPolicy.lyricsFieldReplacement != nil
                )
                switch plan {
                case .setInTransaction:
                    assetLyrics = .written
                case .keepExisting, .unchanged:
                    assetLyrics = .kept
                    writtenLyrics = .keep
                case .replaceByField:
                    if writtenCover == nil, !writesTags, comment == .keep,
                       let request = assetPolicy.lyricsFieldReplacement {
                        // 这次只有歌词要写：就在这次事务里按字段改，不用整首再传一遍。
                        assetLyrics = .replacedByField
                        writtenLyrics = .field(request)
                    } else {
                        // 按字段改不能和封面放在同一次写入里：这次只换封面，歌词交回调用方随后单独写。
                        assetLyrics = .leftForFieldReplace
                        writtenLyrics = .keep
                    }
                }
                plog("Writeback: scraped lyrics plan=\(plan.rawValue) fileHasLyrics=\(fileHasLyrics) variants=\(existing.lyricsVariants.count) rawFrames=\(rawLyricsFrameCount.map { "\($0)" } ?? "-") source=\(sourceName)")
            }
            if writtenCover == nil, writtenLyrics == .keep, !writesTags, comment == .keep {
                // 没有要写的：不替换文件，交回文件此刻的身份。
                let currentTags = try? EmbeddedMetadataWriter.currentTags(at: workingURL)
                let digest = try await run(source: sourceName, stage: .edit) {
                    try SHA256FileDigest.hexDigest(at: workingURL)
                }
                let emptyTags = EmbeddedMetadataVerification(
                    title: nil, artist: nil, albumTitle: nil, genre: nil,
                    year: nil, trackNumber: nil, discNumber: nil, coverData: nil
                )
                return EmbeddedMetadataWritebackResult(
                    fileSize: initialState.fileSize,
                    modifiedDate: initialState.modifiedDate,
                    revision: initialState.revision,
                    fileSHA256: digest,
                    verification: currentTags ?? emptyTags,
                    filePath: original.filePath,
                    previousTags: currentTags,
                    assetsUnchanged: true,
                    assetLyrics: assetLyrics
                )
            }
        }

        let edits = EmbeddedMetadataEdits(
            tags: writesTags
                ? EmbeddedMetadataEdits.Tags(
                    title: updated.title,
                    artist: updated.artistName,
                    albumTitle: updated.albumTitle,
                    genre: updated.genre,
                    year: updated.year,
                    trackNumber: updated.trackNumber,
                    discNumber: updated.discNumber,
                    albumArtist: updated.albumArtistName,
                    releaseDateTag: updated.releaseDateTag
                )
                : nil,
            coverData: writtenCover,
            lyrics: writtenLyrics,
            changedFields: changedTags,
            comment: comment,
            pictureEdits: pictureEdits,
            // 只有发起这次写入的任务带着的扩展标签才写进这个文件；歌词按字段、图片集这类单独的写入不带。
            extended: writtenLyrics.isFieldOrOrdered || !pictureEdits.isEmpty
                ? .init() : (EmbeddedExtendedTagScope.current ?? .init())
        )
        let previousTags = try? EmbeddedMetadataWriter.currentTags(at: workingURL)
        let verification = try await run(source: sourceName, stage: .edit) {
            try await Task.detached(priority: .userInitiated) {
                try await EmbeddedMetadataWriter.writeAndVerify(edits, to: workingURL)
            }.value
        }
        let editedSHA256 = try await run(source: sourceName, stage: .edit) {
            try SHA256FileDigest.hexDigest(at: workingURL)
        }

        // Close the download/edit race immediately before the provider starts
        // replacing bytes. Adapters with conditional APIs repeat this check at
        // the server (If-Match, Dropbox update rev, etc.).
        let currentState = try await run(source: sourceName, stage: .inspect) {
            try await adapter.metadataWritebackState(for: original.filePath)
        }
        guard initialState.matches(currentState) else {
            plog("⚠️ Writeback conflict stage=beforeReplace source=\(sourceName) \(initialState.mismatchSummary(against: currentState))")
            throw EmbeddedMetadataCoordinatedWritebackError.conflict
        }

        let (replacementPath, finalState) = try await replaceAndVerify(
            adapter: adapter, path: original.filePath, with: workingURL, expectedSHA256: editedSHA256,
            previousState: initialState, source: sourceName, sleep: sleepBeforeReadback
        )
        return EmbeddedMetadataWritebackResult(
            fileSize: finalState.fileSize,
            modifiedDate: finalState.modifiedDate,
            revision: finalState.revision,
            fileSHA256: editedSHA256,
            verification: verification,
            filePath: replacementPath,
            previousTags: previousTags,
            assetLyrics: assetLyrics
        )
    }

    /// 换上新文件，再整个读回来核对。源上留着的原文件核对过了才删；对不上、读不回来、中途取消都留着，并说出它在哪儿。
    static func replaceAndVerify<Adapter: EmbeddedMetadataWritebackAdapter>(
        adapter: Adapter, path: String, with workingURL: URL, expectedSHA256: String,
        previousState: EmbeddedMetadataRemoteFileState, source: String,
        sleep: @Sendable (Duration) async throws -> Void
    ) async throws -> (path: String, state: EmbeddedMetadataRemoteFileState) {
        let replacement = try await run(source: source, stage: .replace) {
            try await adapter.replaceMetadataFilePendingReadback(at: path, with: workingURL, expected: previousState)
        }
        if replacement.path != path {
            await adapter.invalidateMetadataWritebackCache(for: path)
        }
        do {
            let state = try await verifiedReadback(
                adapter: adapter, path: replacement.path, source: source,
                previousState: previousState, expectedSHA256: expectedSHA256, sleep: sleep
            )
            if replacement.keptOriginal != nil { try Task.checkCancellation() }
            await replacement.discardOriginal()
            return (replacement.path, state)
        } catch {
            if let location = replacement.keptOriginal {
                plog("⚠️ Writeback not confirmed by the readback, the original was kept source=\(source) \(LogRedactionPolicy.errorSummary(error))")
                throw EmbeddedMetadataRecoveryError(location: location)
            }
            guard replacement.path != path else { throw error }
            let size = try? workingURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
            throw EmbeddedMetadataReplacementReadbackError(
                filePath: replacement.path,
                fileSize: Int64(size ?? 0),
                detail: error.localizedDescription
            )
        }
    }

    private static func verifiedReadback<Adapter: EmbeddedMetadataWritebackAdapter>(
        adapter: Adapter, path: String, source: String,
        previousState: EmbeddedMetadataRemoteFileState, expectedSHA256: String,
        sleep: @Sendable (Duration) async throws -> Void
    ) async throws -> EmbeddedMetadataRemoteFileState {
        let delays = Adapter.metadataReadbackRetryDelays
        var attempt = 0
        while true {
            await adapter.invalidateMetadataWritebackCache(for: path)
            let state = try await run(source: source, stage: .readback) {
                try await adapter.metadataWritebackState(for: path)
            }
            let url = try await run(source: source, stage: .readback) {
                try await adapter.metadataReadbackURL(for: path)
            }
            let digest = try await run(source: source, stage: .readback) {
                try SHA256FileDigest.hexDigest(at: url)
            }
            await adapter.invalidateMetadataWritebackCache(for: path)
            if digest == expectedSHA256 { return state }
            if !delays.isEmpty {
                plog("Writeback digest mismatch source=\(source) read=\(attempt + 1) of \(delays.count + 1) before-to-read=\(previousState.mismatchSummary(against: state))")
            }
            guard attempt < delays.count else {
                throw EmbeddedMetadataCoordinatedWritebackError.remoteVerificationFailed(
                    source: source, readbackRetried: attempt > 0
                )
            }
            try await sleep(delays[attempt])
            attempt += 1
            try Task.checkCancellation()
        }
    }

    /// 读一遍文件现在的身份和标签。远端源要把这一首整个下下来读,读完就删。
    static func snapshot<Adapter: EmbeddedMetadataWritebackAdapter>(
        adapter: Adapter,
        path: String
    ) async throws -> EmbeddedMetadataFileSnapshot {
        let sourceName = displayName(for: Adapter.self)
        await adapter.invalidateMetadataWritebackCache(for: path)
        try await run(source: sourceName, stage: .download) {
            try await adapter.prepareForMetadataWriteback(at: path)
        }
        let state = try await run(source: sourceName, stage: .inspect) {
            try await adapter.metadataWritebackState(for: path)
        }
        let url = try await run(source: sourceName, stage: .download) {
            try await adapter.localURL(for: path)
        }
        let tags: EmbeddedMetadataVerification
        do {
            tags = try await run(source: sourceName, stage: .inspect) {
                try await Task.detached(priority: .userInitiated) {
                    try EmbeddedMetadataWriter.currentTags(at: url)
                }.value
            }
        } catch {
            await adapter.invalidateMetadataWritebackCache(for: path)
            throw error
        }
        await adapter.invalidateMetadataWritebackCache(for: path)
        return EmbeddedMetadataFileSnapshot(state: state, tags: tags)
    }

    private static func run<Value>(
        source: String,
        stage: EmbeddedMetadataWritebackStage,
        operation: () async throws -> Value
    ) async throws -> Value {
        do {
            return try await operation()
        } catch let error as EmbeddedMetadataReplacementReadbackError {
            throw error
        } catch let error as EmbeddedMetadataRecoveryError {
            throw error
        } catch let error as EmbeddedMetadataCoordinatedWritebackError {
            throw error
        } catch EmbeddedMetadataWritebackSourceError.conflict {
            throw EmbeddedMetadataCoordinatedWritebackError.conflict
        } catch {
            if let layout = EmbeddedTagLayoutUnsupportedError(error) { throw layout }
            if let reason = MetadataWriteFailurePolicy.denial(error) {
                throw EmbeddedMetadataCoordinatedWritebackError.accessDenied(
                    source: source, stage: stage, reason: reason
                )
            }
            if MetadataWriteFailurePolicy.stopsSourceWrites(error) { throw error }
            throw EmbeddedMetadataCoordinatedWritebackError.operationFailed(
                source: source,
                stage: stage,
                detail: error.localizedDescription,
                isTransient: MetadataWriteFailurePolicy.isTransient(error)
            )
        }
    }

    private static func displayName<Adapter>(for type: Adapter.Type) -> String {
        switch String(describing: type) {
        case "LocalFileSource": return MusicSourceType.local.displayName
        case "SynologySource": return MusicSourceType.synology.displayName
        case "QnapSource": return MusicSourceType.qnap.displayName
        case "WebDAVSource": return MusicSourceType.webdav.displayName
        case "SMBSource": return MusicSourceType.smb.displayName
        case "FTPSource": return MusicSourceType.ftp.displayName
        case "SFTPSource": return MusicSourceType.sftp.displayName
        case "NFSSource": return MusicSourceType.nfs.displayName
        case "S3Source": return MusicSourceType.s3.displayName
        case "BaiduPanSource": return MusicSourceType.baiduPan.displayName
        case "U115Source": return MusicSourceType.pan115.displayName
        case "Pan123Source": return MusicSourceType.pan123.displayName
        case "DrimeSource": return MusicSourceType.drime.displayName
        case "AliyunDriveSource": return MusicSourceType.aliyunDrive.displayName
        case "GoogleDriveSource": return MusicSourceType.googleDrive.displayName
        case "OneDriveSource": return MusicSourceType.oneDrive.displayName
        case "DropboxSource": return MusicSourceType.dropbox.displayName
        case "PCloudSource": return MusicSourceType.pcloud.displayName
        default:
            let name = String(describing: type)
            return name.hasSuffix("Source") ? String(name.dropLast("Source".count)) : name
        }
    }
}

/// 文件自己的标签结构写不了(例如 FLAC 前面还带着 ID3、M4A 是分片的):再写几次都一样,不进补写清单。
struct EmbeddedTagLayoutUnsupportedError: LocalizedError, Equatable {
    /// 没过的那一项检查(`OrderedTagContainer.Failure.unsupportedLayout`),只记日志。
    let check: String

    /// 认得出是标签结构写不了时为它,否则 nil。
    init?(_ error: any Error) {
        if let error = error as? EmbeddedTagLayoutUnsupportedError {
            self = error
        } else if let check = (error as? OrderedTagContainer.Failure)?.unsupportedLayoutCheck {
            self.check = check
        } else {
            return nil
        }
    }

    var errorDescription: String? { String(localized: "metadata_writeback_error_unsupported_tag_layout") }
}

enum SHA256FileDigest {
    static func hexDigest(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = SHA256()
        try handle.forEachChunk { digest.update(data: $0) }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
