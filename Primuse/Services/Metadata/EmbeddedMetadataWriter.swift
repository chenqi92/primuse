import AVFoundation
import CryptoKit
import Foundation
import PrimuseKit
import SFBAudioEngine

/// What a save does to the lyrics stored inside the audio file.
enum EmbeddedLyricsEdit: Sendable, Equatable {
    /// Leave whatever the file carries exactly as it is.
    case keep
    /// Store this text as the file's unsynchronised lyrics (LRC text included).
    case set(String)
    case remove
    /// 只改正在用的那一份所在的字段、只删掉一份、或者删掉全部原文字段（译文保留）。
    /// 只能单独做，不和改标签、换封面一起。做了什么记在 `EmbeddedLyricsFieldReports` 里。
    case field(EmbeddedLyricsFieldRequest)
    case ordered([String: String?])

    /// 按字段或按顺序改歌词的写入只能单独做，不和标签改动一起。
    var isFieldOrOrdered: Bool {
        switch self {
        case .field, .ordered: return true
        case .keep, .set, .remove: return false
        }
    }

    var logName: String {
        switch self {
        case .ordered: return "ordered"
        case .keep: return "keep"
        case .set: return "set"
        case .remove: return "remove"
        case .field(let request):
            switch request.operation {
            case .replace: return "field-replace"
            case .removeOne: return "field-remove-one"
            case .removeAllOriginals: return "field-remove-all"
            }
        }
    }
}

/// 一次按字段改写歌词的请求。`id` 用来在写完之后取回写入器的回报（写回协调器只回传文件身份）。
struct EmbeddedLyricsFieldRequest: Sendable, Equatable {
    let id: UUID
    let operation: EmbeddedLyricsFieldEditor.Operation
    init(_ operation: EmbeddedLyricsFieldEditor.Operation) { id = UUID(); self.operation = operation }
}

/// 写入器这次按字段改写实际做了什么。
enum EmbeddedLyricsFieldReport: Sendable, Equatable {
    /// 改好了。`remainingOriginals`：清空之后按 Primuse 读标签的办法读回来，文件里还读得到原文（删不掉的字段）。
    case done(EmbeddedLyricsFieldEditor.Result, remainingOriginals: Bool)
    /// 认不准是哪一个字段（或者这种标签结构不支持按字段改），文件没动。
    case notLocated
    /// 写进去之后读回来选中的还是别的那份，已经放回原样。
    case notPreferred
}

/// 按请求 id 存写入器的回报，调用方写完之后取走。
enum EmbeddedLyricsFieldReports {
    private final class Storage: @unchecked Sendable {
        let lock = NSLock()
        var reports: [UUID: EmbeddedLyricsFieldReport] = [:]
    }
    private static let storage = Storage()
    static func record(_ report: EmbeddedLyricsFieldReport, for id: UUID) {
        storage.lock.lock(); defer { storage.lock.unlock() }
        storage.reports[id] = report
    }
    static func take(_ id: UUID) -> EmbeddedLyricsFieldReport? {
        storage.lock.lock(); defer { storage.lock.unlock() }
        return storage.reports.removeValue(forKey: id)
    }
}

/// 在单曲保存链路中跨协调器传递扩展内嵌标签改动（Comment / Mood / Language / Composer / BPM）。
/// 值挂在发起这次写入的任务上（任务本地值），随这一次调用往下传，调用结束即消失：
/// 同时进行的另一次写入（批量编辑、刮削写回、另一首的保存）是别的任务，读到的是它自己的值或空，
/// 不会把这首歌的扩展标签写进别的文件。协调器在进入分离任务之前读走它，放进 `EmbeddedMetadataEdits.extended`。
enum EmbeddedExtendedTagScope {
    @TaskLocal static var current: EmbeddedMetadataEdits.ExtendedTagEdits?

    static func run<T>(
        _ edits: EmbeddedMetadataEdits.ExtendedTagEdits,
        isolation: isolated (any Actor)? = #isolation,
        operation: () async throws -> T
    ) async rethrows -> T {
        try await $current.withValue(edits.hasChanges ? edits : nil, operation: operation, isolation: isolation)
    }
}

struct EmbeddedMetadataEdits: Sendable, Equatable {
    struct Tags: Sendable, Equatable {
        let title: String; let artist: String?; let albumTitle: String?; let genre: String?
        let year: Int?; let trackNumber: Int?; let discNumber: Int?; var albumArtist: String? = nil
        var releaseDateTag: Int? = nil
    }
    struct ExtendedTagEdits: Sendable, Equatable {
        enum Value<T: Sendable & Equatable>: Sendable, Equatable { case keep; case set(T?) }
        var comment: Value<String> = .keep; var mood: Value<String> = .keep
        var language: Value<String> = .keep; var composer: Value<String> = .keep; var bpm: Value<Int> = .keep
        var hasChanges: Bool { comment != .keep || mood != .keep || language != .keep || composer != .keep || bpm != .keep }
    }
    /// `nil` leaves the file's text tags alone, for saves that only touch lyrics.
    let tags: Tags?
    let coverData: Data?
    let lyrics: EmbeddedLyricsEdit
    /// The text fields the caller actually changed. Only these are written;
    /// every other tag keeps what the file already holds. A library row can
    /// lag behind its file (tags not read yet, a reader that missed a field),
    /// and writing the row's value for an untouched field would replace the
    /// file's real tag with that gap. `nil` writes every field.
    var changedFields: Set<TagMetadataWritebackField>? = nil
    /// The comment tag, kept / set / removed like the lyrics; album intros
    /// are written into each track with it.
    var comment: EmbeddedLyricsEdit = .keep
    var pictureEdits: [String: Data] = [:]
    var extended: ExtendedTagEdits = .init()
    func writes(_ field: TagMetadataWritebackField) -> Bool { changedFields?.contains(field) ?? true }
}

struct EmbeddedMetadataVerification: Sendable, Equatable {
    let title: String?; let artist: String?; let albumTitle: String?; let genre: String?
    let year: Int?; let trackNumber: Int?; let discNumber: Int?; let coverData: Data?
    var albumArtist: String? = nil; var comment: String? = nil; var mood: String? = nil
    var language: String? = nil; var composer: String? = nil; var bpm: Int? = nil
    var releaseDateTag: Int? = nil
}

enum EmbeddedMetadataWriterError: LocalizedError {
    case unsupportedFormat(String), verificationFailed(String)
    /// 认不准文件里哪一个字段是要改的那一份，为免改错没有动文件。
    case lyricsFieldNotLocated
    /// 写进去之后，文件里另一份歌词仍会被优先读出，已经放回原样。
    case lyricsNotPreferred
    var errorDescription: String? {
        switch self {
        case .unsupportedFormat: return String(localized: "metadata_writeback_error_unsupported")
        case .verificationFailed(let field):
            return String(format: String(localized: "metadata_writeback_error_embedded_verification_format"), field)
        case .lyricsFieldNotLocated: return String(localized: "lyrics_version_embed_not_located")
        case .lyricsNotPreferred: return String(localized: "lyrics_version_embed_not_preferred")
        }
    }
}

enum EmbeddedMetadataWriter {
    private static let supportedExtensions: Set<String> = ["mp3", "flac", "m4a"]

    /// The text tags a file holds now, read the same way verification reads
    /// them.
    static func currentTags(at fileURL: URL) throws -> EmbeddedMetadataVerification {
        let raw = try? Data(contentsOf: fileURL, options: .mappedIfSafe)
        let ext = raw.flatMap { EmbeddedTagMetadataParser.parse(head: $0, fileExtension: fileURL.pathExtension.lowercased()) }
        return verification(
            from: try AudioFile(readingPropertiesAndMetadataFrom: fileURL).metadata,
            extended: ext,
            hasExtendedParse: raw != nil,
            id3: fileURL.pathExtension.lowercased() == "mp3" ? raw.flatMap(ID3TextMetadataParser.parse) : nil
        )
    }

    /// Writes the edits into `fileURL` and reads the result back. Either the
    /// file ends up carrying the edits and passing the read-back, or it keeps
    /// its original bytes: every failure, a failed verification included,
    /// restores the file from a backup taken beforehand.
    /// `beforeVerification` runs after the last byte is written and before the
    /// read-back; tests use it to inject a failed verification.
    static func writeAndVerify(
        _ edits: EmbeddedMetadataEdits,
        to fileURL: URL,
        beforeVerification: (@Sendable (URL) throws -> Void)? = nil
    ) async throws -> EmbeddedMetadataVerification {
        let fileExtension = fileURL.pathExtension.lowercased()
        guard supportedExtensions.contains(fileExtension) else {
            throw EmbeddedMetadataWriterError.unsupportedFormat(fileExtension)
        }
        return try await EmbeddedWriteBackup.protecting(fileURL) {
            try await writeInPlace(edits, to: fileURL, beforeVerification: beforeVerification)
        }
    }

    private static func writeInPlace(
        _ edits: EmbeddedMetadataEdits,
        to fileURL: URL,
        beforeVerification: (@Sendable (URL) throws -> Void)?
    ) async throws -> EmbeddedMetadataVerification {
        let fileExtension = fileURL.pathExtension.lowercased()
        guard supportedExtensions.contains(fileExtension) else {
            throw EmbeddedMetadataWriterError.unsupportedFormat(fileExtension)
        }

        if case .field(let request) = edits.lyrics {
            guard edits.tags == nil, edits.coverData == nil, edits.pictureEdits.isEmpty,
                  edits.comment == .keep, !edits.extended.hasChanges else {
                throw EmbeddedMetadataWriterError.verificationFailed("lyrics")
            }
            do {
                let report = try await EmbeddedLyricsFieldWriter.applyWithoutBackup(
                    request.operation,
                    to: fileURL,
                    fileExtension: fileExtension
                )
                try beforeVerification?(fileURL)
                let verified = try currentTags(at: fileURL)
                EmbeddedLyricsFieldReports.record(report, for: request.id)
                return verified
            } catch EmbeddedMetadataWriterError.lyricsFieldNotLocated {
                EmbeddedLyricsFieldReports.record(.notLocated, for: request.id)
                throw EmbeddedMetadataWriterError.lyricsFieldNotLocated
            } catch EmbeddedMetadataWriterError.lyricsNotPreferred {
                EmbeddedLyricsFieldReports.record(.notPreferred, for: request.id)
                throw EmbeddedMetadataWriterError.lyricsNotPreferred
            }
        }

        guard let format = AudioFormat.from(fileExtension: fileExtension) else {
            throw EmbeddedMetadataWriterError.unsupportedFormat(fileExtension)
        }
        if case .ordered(let entries) = edits.lyrics {
            guard edits.tags == nil, edits.comment == .keep, edits.coverData == nil,
                  edits.pictureEdits.isEmpty, !edits.extended.hasChanges else {
                throw EmbeddedMetadataWriterError.verificationFailed("lyrics")
            }
            try OrderedTagContainer.rewriteTags(at: fileURL, format: format) {
                try EmbeddedLyricsArchive.replacing(in: $0, fileExtension: fileExtension, edits: entries)
            }
            try beforeVerification?(fileURL)
            return try currentTags(at: fileURL)
        }
        if !edits.pictureEdits.isEmpty {
            guard edits.tags == nil, edits.comment == .keep, edits.lyrics == .keep,
                  edits.coverData == nil, !edits.extended.hasChanges else {
                throw EmbeddedMetadataWriterError.verificationFailed("cover artwork")
            }
            try OrderedTagContainer.rewriteTags(at: fileURL, format: format) {
                try EmbeddedPictureArchive.replacing(in: $0, format: format, edits: edits.pictureEdits)
            }
            try beforeVerification?(fileURL)
            return try currentTags(at: fileURL)
        }

        let original = try OrderedTagContainer.tagSnapshot(
            in: try Data(contentsOf: fileURL, options: .mappedIfSafe), format: format
        )
        try EmbeddedTagPreservation.requireRestorable(original, format: format)
        let trailing = try TrailingTagPreservation(readingFrom: fileURL, format: format)
        let audioFile = try AudioFile(readingPropertiesAndMetadataFrom: fileURL)
        let metadata = audioFile.metadata
        // Unsupported tag layouts must not pass through an unordered tag-library
        // rewrite if that would risk losing pictures.
        let sourceHasOrderedTag = !original.isEmpty
        if sourceHasOrderedTag { _ = try OrderedTagContainer.items(in: original, format: format) }
        let sourcePictures: [EmbeddedPictureArchive.Picture]
        do {
            sourcePictures = try EmbeddedPictureArchive.pictures(in: original, format: format)
        } catch {
            guard metadata.attachedPictures.isEmpty else { throw error }
            sourcePictures = []
        }
        let orderedCover = sourcePictures.first(where: { $0.role == 3 }) ?? sourcePictures.first
        let preservesPictureSet = !sourcePictures.isEmpty
        let existingCoverEdit = edits.coverData.flatMap { data in orderedCover.map { [$0.id: data] } }

        if let tags = edits.tags {
            if edits.writes(.title) { metadata.title = tags.title }
            if edits.writes(.artist) { metadata.artist = tags.artist }
            if edits.writes(.albumArtist) { metadata.albumArtist = tags.albumArtist }
            if edits.writes(.album) { metadata.albumTitle = tags.albumTitle }
            if edits.writes(.genre) { metadata.genre = tags.genre }
            if edits.writes(.year) {
                // ID3 先让标签库生成可写的容器，恢复原版本后再按用户输入的精度写入日期帧。
                if fileExtension == "mp3" {
                    metadata.releaseDate = tags.year.map { String(format: "%04d-01-01T00:00:00Z", $0) }
                } else {
                    metadata.releaseDate = ArtistReleaseDate.text(year: tags.year, detailTag: tags.releaseDateTag)
                }
            }
            if edits.writes(.trackNumber) { metadata.trackNumber = tags.trackNumber }
            if edits.writes(.discNumber) { metadata.discNumber = tags.discNumber }
        }

        // SFBAudioEngine 0.12.1 loaded the MP4 grouping item (`©grp`) into
        // `lyrics` and never into `grouping`, so saving that model replaced the
        // file's embedded lyrics with the grouping text and deleted the
        // grouping. Both are still taken from the file's own atoms first.
        var verifiesStoredM4ALyrics = edits.lyrics != .keep
        var expectedM4ALyrics: String?
        if fileExtension == "m4a" {
            let fileData = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            // The library rewrites the ReplayGain items it read and deletes
            // the ones it could not parse; give it every value found here.
            if let replayGain = ISOBaseMediaLyricsParser.replayGainTags(in: fileData) {
                metadata.replayGainTrackGain = metadata.replayGainTrackGain ?? replayGain.trackGain
                metadata.replayGainTrackPeak = metadata.replayGainTrackPeak ?? replayGain.trackPeak
                metadata.replayGainAlbumGain = metadata.replayGainAlbumGain ?? replayGain.albumGain
                metadata.replayGainAlbumPeak = metadata.replayGainAlbumPeak ?? replayGain.albumPeak
            }
            let stored = ISOBaseMediaLyricsParser.storedITunesTextItems(in: fileData)
            if let grouping = stored.grouping {
                // Lyrics that cannot be read back cannot be restored either;
                // leave the file untouched rather than overwrite them.
                try require(
                    edits.lyrics != .keep || !stored.hasUndecodableLyrics,
                    field: "lyrics"
                )
                metadata.lyrics = stored.lyrics
                metadata.grouping = grouping
                expectedM4ALyrics = stored.lyrics
                verifiesStoredM4ALyrics = true
            }
        }

        // The library rebuilds ID3 lyrics from the first `USLT` frame alone and
        // drops its language and descriptor. When this save is not about
        // lyrics, the frames are put back afterwards exactly as they were.
        var preservedID3LyricsFrames: [Data]?
        if fileExtension == "mp3", edits.lyrics == .keep,
           let frames = ID3LyricsFramePreservation.lyricsFrameBodies(
               in: try Data(contentsOf: fileURL, options: .mappedIfSafe)
           ), !frames.isEmpty {
            preservedID3LyricsFrames = frames
        }

        switch edits.lyrics {
        case .ordered, .field: throw EmbeddedMetadataWriterError.verificationFailed("lyrics")
        case .keep:
            break
        case .set(let text):
            metadata.lyrics = text
            expectedM4ALyrics = text
        case .remove:
            metadata.lyrics = nil
            expectedM4ALyrics = nil
        }

        var effectiveExtended = edits.extended
        switch edits.comment {
        case .ordered, .field: throw EmbeddedMetadataWriterError.verificationFailed("comment")
        case .keep: break
        case .set(let text):
            metadata.comment = text
            if effectiveExtended.comment == .keep { effectiveExtended.comment = .set(normalized(text)) }
        case .remove:
            metadata.comment = nil
            if effectiveExtended.comment == .keep { effectiveExtended.comment = .set(nil) }
        }
        if case .set(let commentVal) = effectiveExtended.comment { metadata.comment = normalized(commentVal) }
        if case .set(let composerVal) = effectiveExtended.composer { metadata.composer = normalized(composerVal) }
        if case .set(let bpmVal) = effectiveExtended.bpm { metadata.bpm = bpmVal.flatMap { $0 > 0 ? $0 : nil } }

        if let coverData = edits.coverData, existingCoverEdit == nil {
            if fileExtension == "m4a" {
                // MP4 `covr` entries do not retain ID3/FLAC picture roles.
                metadata.removeAllAttachedPictures()
            } else {
                metadata.removeAttachedPicturesOfType(.frontCover)
            }
            metadata.attachPicture(AttachedPicture(imageData: coverData, type: .frontCover))
        }

        try audioFile.writeMetadata()

        if let coverData = edits.coverData, existingCoverEdit == nil {
            switch fileExtension {
            case "mp3":
                try OrderedTagContainer.rewriteTags(at: fileURL, format: format) { try repairingID3PictureMIME(in: $0, coverData: coverData) }
            case "flac":
                try OrderedTagContainer.rewriteTags(at: fileURL, format: format) { try repairingFLACPictureMIME(in: $0, coverData: coverData) }
            default: break
            }
        }

        var restoredID3LyricsFrames = false
        if let preservedID3LyricsFrames {
            restoredID3LyricsFrames = try restoreID3LyricsFrames(preservedID3LyricsFrames, at: fileURL)
        }

        if fileExtension == "m4a" {
            try repairM4AItemList(at: fileURL, albumWasWritten: edits.tags != nil && edits.writes(.album))
        }

        // The library rewrites every field it knows, so the rest of the tag is put
        // back afterwards: whatever this save did not ask to change keeps its bytes.
        let changing = edits.changedTagFields(extended: effectiveExtended)
        try OrderedTagContainer.rewriteTags(at: fileURL, format: format) { saved in
            var restored = saved
            var source = original
            var fields = changing
            if try EmbeddedTagPreservation.upgradesVersion(of: original, in: saved, format: format) {
                // Frames of two ID3 versions cannot share a tag. The original tag is
                // rebuilt as a whole below, so a picture is replaced in there.
                if let existingCoverEdit {
                    source = try EmbeddedPictureArchive.replacing(in: original, format: format, edits: existingCoverEdit)
                }
                if preservesPictureSet { fields.remove(.cover) }
            } else {
                if preservesPictureSet {
                    restored = try EmbeddedPictureArchive.preserving(from: original, in: restored, format: format)
                    if let existingCoverEdit {
                        restored = try EmbeddedPictureArchive.replacing(in: restored, format: format, edits: existingCoverEdit)
                    }
                }
                if edits.lyrics == .keep, sourceHasOrderedTag {
                    restored = try EmbeddedLyricsArchive.preserving(from: original, in: restored, fileExtension: fileExtension)
                }
            }
            if effectiveExtended.hasChanges {
                restored = try applyingExtendedEdits(effectiveExtended, originalSnapshot: original, to: restored, fileExtension: fileExtension) ?? restored
            }
            restored = try EmbeddedTagPreservation.restoring(from: source, in: restored, format: format, changing: fields)
            if format == .mp3, fields.contains(.year), let tags = edits.tags,
               let date = ArtistReleaseDate(tag: tags.releaseDateTag ?? tags.year) {
                return try EmbeddedTagPreservation.settingID3Date(date, in: restored)
            }
            return restored
        }
        try trailing.restore(at: fileURL, format: format, changing: changing, values: edits.trailingTagValues(extended: effectiveExtended))

        try beforeVerification?(fileURL)
        let verifiedFile = try AudioFile(readingPropertiesAndMetadataFrom: fileURL)
        let savedBytes = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        let parsedExtended = EmbeddedTagMetadataParser.parse(head: savedBytes, fileExtension: fileExtension)
        let verified = verification(from: verifiedFile.metadata, extended: parsedExtended, hasExtendedParse: true,
                                    id3: format == .mp3 ? ID3TextMetadataParser.parse(savedBytes) : nil)
        if let tags = edits.tags {
            if edits.writes(.title) { try require(verified.title == tags.title, field: "title") }
            if edits.writes(.artist) { try require(normalized(verified.artist) == normalized(tags.artist), field: "artist") }
            if edits.writes(.albumArtist) { try require(normalized(verified.albumArtist) == normalized(tags.albumArtist), field: "album artist") }
            if edits.writes(.album) { try require(normalized(verified.albumTitle) == normalized(tags.albumTitle), field: "album") }
            if edits.writes(.genre) { try require(normalized(verified.genre) == normalized(tags.genre), field: "genre") }
            if edits.writes(.year) {
                try require(verified.year == tags.year && verified.releaseDateTag == tags.releaseDateTag, field: "year")
            }
            if edits.writes(.trackNumber) { try require(verified.trackNumber == tags.trackNumber, field: "track number") }
            if edits.writes(.discNumber) { try require(verified.discNumber == tags.discNumber, field: "disc number") }
        }
        if let coverData = edits.coverData {
            if existingCoverEdit != nil {
                let savedTag = try OrderedTagContainer.tagSnapshot(in: savedBytes, format: format)
                let savedPictures = try EmbeddedPictureArchive.pictures(in: savedTag, format: format)
                let savedCover = savedPictures.first(where: { $0.role == 3 }) ?? savedPictures.first
                try require(savedCover?.data == coverData, field: "cover artwork")
            } else {
                try require(verified.coverData == coverData, field: "cover artwork")
            }
        }
        if case .set(let expected) = effectiveExtended.comment {
            try require(comparableLyrics(verified.comment) == comparableLyrics(expected), field: "comment")
        }
        if case .set(let expected) = effectiveExtended.mood { try require(normalized(verified.mood) == normalized(expected), field: "mood") }
        if case .set(let expected) = effectiveExtended.language { try require(normalized(verified.language) == normalized(expected), field: "language") }
        if case .set(let expected) = effectiveExtended.composer { try require(normalized(verified.composer) == normalized(expected), field: "composer") }
        if case .set(let expected) = effectiveExtended.bpm { try require(verified.bpm == expected.flatMap({ $0 > 0 ? $0 : nil }), field: "BPM") }

        if fileExtension == "m4a" {
            // The library's own reading of MP4 lyrics is the faulty one, so the
            // result is checked against the atoms in the file.
            if verifiesStoredM4ALyrics {
                let written = ISOBaseMediaLyricsParser.storedITunesTextItems(in: try Data(contentsOf: fileURL, options: .mappedIfSafe))
                try require(comparableLyrics(written.lyrics) == comparableLyrics(expectedM4ALyrics), field: "lyrics")
            }
        } else {
            switch edits.lyrics {
            case .ordered, .field: throw EmbeddedMetadataWriterError.verificationFailed("lyrics")
            case .keep:
                if restoredID3LyricsFrames {
                    let written = ID3LyricsFramePreservation.lyricsFrameBodies(in: try Data(contentsOf: fileURL, options: .mappedIfSafe))
                    try require(written == preservedID3LyricsFrames, field: "lyrics")
                }
            case .set(let text): try require(comparableLyrics(verifiedFile.metadata.lyrics) == comparableLyrics(text), field: "lyrics")
            case .remove: try require(comparableLyrics(verifiedFile.metadata.lyrics) == nil, field: "lyrics")
            }
        }
        return verified
    }

    /// Returns whether the file was rewritten. A saved tag in a shape this code
    /// does not restructure is left as the library wrote it.
    private static func restoreID3LyricsFrames(_ frames: [Data], at fileURL: URL) throws -> Bool {
        try OrderedTagContainer.rewriteTags(at: fileURL, format: .mp3) { saved in
            guard ID3LyricsFramePreservation.lyricsFrameBodies(in: saved) != frames else { return nil }
            return ID3LyricsFramePreservation.replacingLyricsFrames(in: saved, with: frames)
        }
    }

    /// Line endings and outer whitespace are not part of what was asked for.
    private static func comparableLyrics(_ value: String?) -> String? {
        guard let value else { return nil }
        let unified = value.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return unified.isEmpty ? nil : unified
    }

    /// SFBAudioEngine writes empty items for unset fields, including an empty
    /// `covr` box, and 0.12.1 wrote the MP4 album as `©ALB` (leaving any old
    /// `©alb` behind); files saved then still carry it. AVFoundation stops
    /// reading the item list at an empty or `free` box, so system and
    /// third-party readers saw no tags at all. The item list is fixed in place
    /// and the freed bytes become padding right after it, so the file keeps
    /// its length and layout. This replaces an AVFoundation passthrough export
    /// that rebuilt the file from what AVFoundation could read — after such a
    /// write that was nothing, and every other edited tag was lost (the edit
    /// then failed verification).
    private static func repairM4AItemList(at fileURL: URL, albumWasWritten: Bool) throws {
        try M4AMetadataAtomRepair.repairFile(at: fileURL, albumWasWritten: albumWasWritten)
    }

    /// SFBAudioEngine currently emits an empty APIC MIME field even though it
    /// preserves the image bytes. Fill it so external readers such as ffprobe
    /// can recognize and dimension the attached cover.
    private static func repairingID3PictureMIME(in saved: Data, coverData: Data) throws -> Data? {
        var data = saved
        guard data.count >= 10,
              data.prefix(3) == Data("ID3".utf8),
              data[3] == 3 || data[3] == 4 else {
            throw EmbeddedMetadataWriterError.verificationFailed("ID3 cover container")
        }
        let version = data[3]
        let oldTagSize = synchsafeInteger(data, at: 6)
        let tagEnd = 10 + oldTagSize
        guard tagEnd <= data.count else {
            throw EmbeddedMetadataWriterError.verificationFailed("ID3 size")
        }

        var offset = 10
        while offset + 10 <= tagEnd {
            let identifier = String(data: data[offset..<(offset + 4)], encoding: .isoLatin1) ?? ""
            if identifier.trimmingCharacters(in: CharacterSet(charactersIn: "\0")).isEmpty {
                break
            }
            let frameSize = version == 4
                ? synchsafeInteger(data, at: offset + 4)
                : bigEndianUInt32(data, at: offset + 4)
            let payloadStart = offset + 10
            let payloadEnd = payloadStart + frameSize
            guard frameSize >= 0, payloadEnd <= tagEnd else {
                throw EmbeddedMetadataWriterError.verificationFailed("ID3 frame size")
            }
            if identifier == "APIC" {
                let encoding = data[payloadStart]
                guard let mimeTerminator = data[(payloadStart + 1)..<payloadEnd]
                    .firstIndex(of: 0), mimeTerminator + 1 < payloadEnd else {
                    throw EmbeddedMetadataWriterError.verificationFailed("ID3 cover MIME")
                }
                let pictureTypeOffset = mimeTerminator + 1
                if data[pictureTypeOffset] == 0x03 { // ID3/FLAC front cover
                    let mimeData = Data(imageMIMEType(for: coverData).utf8)
                    let oldMimeRange = (payloadStart + 1)..<mimeTerminator
                    let delta = mimeData.count - oldMimeRange.count
                    if delta != 0 || data[oldMimeRange] != mimeData {
                        data.replaceSubrange(oldMimeRange, with: mimeData)
                        writeFrameSize(frameSize + delta, version: version, to: &data, at: offset + 4)
                        writeSynchsafeInteger(oldTagSize + delta, to: &data, at: 6)
                    }
                    return data
                }
                _ = encoding // Description encoding does not affect the MIME field.
            }
            offset = payloadEnd
        }
        throw EmbeddedMetadataWriterError.verificationFailed("ID3 front cover")
    }

    /// FLAC PICTURE blocks use a length-prefixed MIME string. Repair the front
    /// cover block emitted with an empty value while leaving audio frames and
    /// all unrelated metadata blocks byte-for-byte intact.
    private static func repairingFLACPictureMIME(in saved: Data, coverData: Data) throws -> Data? {
        var data = saved
        guard data.count >= 8, data.prefix(4) == Data("fLaC".utf8) else {
            throw EmbeddedMetadataWriterError.verificationFailed("FLAC cover container")
        }
        var offset = 4
        while offset + 4 <= data.count {
            let header = data[offset]
            let isLast = (header & 0x80) != 0
            let blockType = header & 0x7f
            let blockLength = Int(data[offset + 1]) << 16
                | Int(data[offset + 2]) << 8
                | Int(data[offset + 3])
            let payloadStart = offset + 4
            let payloadEnd = payloadStart + blockLength
            guard payloadEnd <= data.count else {
                throw EmbeddedMetadataWriterError.verificationFailed("FLAC block size")
            }
            if blockType == 6, blockLength >= 32 {
                let pictureType = bigEndianUInt32(data, at: payloadStart)
                let mimeLength = bigEndianUInt32(data, at: payloadStart + 4)
                let mimeStart = payloadStart + 8
                let mimeEnd = mimeStart + mimeLength
                guard mimeEnd + 4 <= payloadEnd else {
                    throw EmbeddedMetadataWriterError.verificationFailed("FLAC cover MIME")
                }
                let descriptionLength = bigEndianUInt32(data, at: mimeEnd)
                let fieldsStart = mimeEnd + 4 + descriptionLength
                guard fieldsStart + 20 <= payloadEnd else {
                    throw EmbeddedMetadataWriterError.verificationFailed("FLAC picture fields")
                }
                let imageLength = bigEndianUInt32(data, at: fieldsStart + 16)
                let imageStart = fieldsStart + 20
                guard imageStart + imageLength <= payloadEnd else {
                    throw EmbeddedMetadataWriterError.verificationFailed("FLAC picture data")
                }
                if pictureType == 0x03,
                   data[imageStart..<(imageStart + imageLength)] == coverData {
                    let mimeData = Data(imageMIMEType(for: coverData).utf8)
                    let delta = mimeData.count - mimeLength
                    data.replaceSubrange(mimeStart..<mimeEnd, with: mimeData)
                    writeBigEndianUInt32(mimeData.count, to: &data, at: payloadStart + 4)
                    let newBlockLength = blockLength + delta
                    guard newBlockLength <= 0x00ff_ffff else {
                        throw EmbeddedMetadataWriterError.verificationFailed("FLAC picture size")
                    }
                    data[offset + 1] = UInt8((newBlockLength >> 16) & 0xff)
                    data[offset + 2] = UInt8((newBlockLength >> 8) & 0xff)
                    data[offset + 3] = UInt8(newBlockLength & 0xff)
                    return data
                }
            }
            if isLast { break }
            offset = payloadEnd
        }
        throw EmbeddedMetadataWriterError.verificationFailed("FLAC front cover")
    }

    private static func imageMIMEType(for data: Data) -> String {
        if data.count >= 3, data[0] == 0xff, data[1] == 0xd8, data[2] == 0xff { return "image/jpeg" }
        if data.count >= 8, data.prefix(8) == Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) { return "image/png" }
        if data.count >= 6, String(data: data.prefix(6), encoding: .ascii)?.hasPrefix("GIF") == true { return "image/gif" }
        return "application/octet-stream"
    }

    private static func synchsafeInteger(_ data: Data, at offset: Int) -> Int {
        (Int(data[offset]) << 21) | (Int(data[offset + 1]) << 14) | (Int(data[offset + 2]) << 7) | Int(data[offset + 3])
    }

    private static func writeSynchsafeInteger(_ value: Int, to data: inout Data, at offset: Int) {
        data[offset] = UInt8((value >> 21) & 0x7f); data[offset + 1] = UInt8((value >> 14) & 0x7f)
        data[offset + 2] = UInt8((value >> 7) & 0x7f); data[offset + 3] = UInt8(value & 0x7f)
    }

    private static func bigEndianUInt32(_ data: Data, at offset: Int) -> Int {
        (Int(data[offset]) << 24) | (Int(data[offset + 1]) << 16) | (Int(data[offset + 2]) << 8) | Int(data[offset + 3])
    }

    private static func writeBigEndianUInt32(_ value: Int, to data: inout Data, at offset: Int) {
        data[offset] = UInt8((value >> 24) & 0xff); data[offset + 1] = UInt8((value >> 16) & 0xff)
        data[offset + 2] = UInt8((value >> 8) & 0xff); data[offset + 3] = UInt8(value & 0xff)
    }

    private static func writeFrameSize(_ value: Int, version: UInt8, to data: inout Data, at offset: Int) {
        if version == 4 { writeSynchsafeInteger(value, to: &data, at: offset) }
        else { writeBigEndianUInt32(value, to: &data, at: offset) }
    }

    static func verification(
        from metadata: AudioMetadata, extended: EmbeddedTagMetadata? = nil, hasExtendedParse: Bool = false,
        id3: ID3TextMetadata? = nil
    ) -> EmbeddedMetadataVerification {
        let cover = metadata.attachedPictures(ofType: .frontCover).first?.imageData ?? metadata.attachedPictures.first?.imageData
        return EmbeddedMetadataVerification(
            title: normalized(metadata.title), artist: normalized(metadata.artist),
            albumTitle: normalized(metadata.albumTitle), genre: normalized(metadata.genre),
            year: id3?.year ?? metadata.releaseDate.flatMap { Int(String($0.prefix(4))) },
            trackNumber: metadata.trackNumber, discNumber: metadata.discNumber, coverData: cover,
            albumArtist: normalized(metadata.albumArtist),
            comment: hasExtendedParse ? extended?.comment : (extended?.comment ?? normalized(metadata.comment)),
            mood: extended?.mood, language: extended?.language,
            composer: hasExtendedParse ? extended?.composer : (extended?.composer ?? normalized(metadata.composer)),
            bpm: hasExtendedParse ? extended?.bpm : (extended?.bpm ?? metadata.bpm.flatMap { $0 > 0 ? $0 : nil }),
            releaseDateTag: id3 == nil ? ArtistReleaseDate.detailTag(from: metadata.releaseDate) : id3?.releaseDateTag
        )
    }

    /// 没有要改的时返回 nil。
    static func applyingExtendedEdits(
        _ ext: EmbeddedMetadataEdits.ExtendedTagEdits, originalSnapshot: Data, to saved: Data, fileExtension: String
    ) throws -> Data? {
        var data = saved
        switch fileExtension {
        case "mp3":
            if !data.starts(with: "ID3".utf8) { data = Data([0x49, 0x44, 0x33, 0x04, 0, 0, 0, 0, 0, 0]) + data }
            let version = data.count > 3 && data[3] == 3 ? 3 : 4
            let items = try OrderedTagContainer.items(in: data, format: .mp3)
            let origItems = (try? OrderedTagContainer.items(in: originalSnapshot, format: .mp3)) ?? []
            var replacements: [Int: Data?] = [:], appending: [OrderedTagContainer.Item] = []
            var dropFrames = Set<String>(), dropTXXX = Set<String>()
            func queueText(_ key: String, _ val: String?) {
                guard let s = normalized(val) else { return }
                let payload = version == 4
                    ? Data([0x03]) + Data(s.utf8)
                    : Data([0x01, 0xFF, 0xFE]) + (s.data(using: .utf16LittleEndian) ?? Data())
                appending.append(.init(ordinal: 0, key: key, payload: payload))
            }
            switch ext.comment {
            case .keep:
                if origItems.first?.majorVersion == version {
                    for item in items where item.key == "COMM" || item.key == "COM" { replacements[item.ordinal] = nil as Data? }
                    for item in origItems where item.key == "COMM" {
                        appending.append(.init(ordinal: 0, key: "COMM", payload: item.payload, flags: item.flags))
                    }
                }
            case .set(let v):
                dropTXXX.formUnion(["COMMENT", "DESCRIPTION"])
                for item in items where item.key == "COMM" || item.key == "COM" { replacements[item.ordinal] = nil as Data? }
                for item in origItems where (item.key == "COMM" || item.key == "COM") && EmbeddedTagPreservation.isToolComment(item.payload) {
                    appending.append(.init(ordinal: 0, key: "COMM", payload: item.payload))
                }
                if let s = normalized(v) {
                    let payload = version == 4
                        ? Data([0x03]) + Data("eng".utf8) + Data([0x00]) + Data(s.utf8)
                        : Data([0x01]) + Data("eng".utf8) + Data([0xFF, 0xFE, 0, 0, 0xFF, 0xFE]) + (s.data(using: .utf16LittleEndian) ?? Data())
                    appending.append(.init(ordinal: 0, key: "COMM", payload: payload))
                }
            }
            if case .set(let v) = ext.mood {
                dropFrames.insert("TMOO"); dropTXXX.insert("MOOD")
                if version == 4 {
                    queueText("TMOO", v)
                } else if let s = normalized(v) {
                    let isASCII = s.utf8.allSatisfy { $0 < 128 }
                    let payload: Data
                    if isASCII {
                        payload = Data([0x00]) + Data("MOOD".utf8) + Data([0x00]) + Data(s.utf8)
                    } else {
                        payload = Data([0x01, 0xFF, 0xFE])
                            + ("MOOD".data(using: .utf16LittleEndian) ?? Data())
                            + Data([0x00, 0x00, 0xFF, 0xFE])
                            + (s.data(using: .utf16LittleEndian) ?? Data())
                    }
                    appending.append(.init(ordinal: 0, key: "TXXX", payload: payload))
                }
            }
            if case .set(let v) = ext.language { dropFrames.formUnion(["TLAN", "TLA"]); dropTXXX.insert("LANGUAGE"); queueText("TLAN", v) }
            if case .set(let v) = ext.composer { dropFrames.formUnion(["TCOM", "TCM"]); dropTXXX.insert("COMPOSER"); queueText("TCOM", v) }
            if case .set(let v) = ext.bpm {
                dropFrames.formUnion(["TBPM", "TBP"]); dropTXXX.formUnion(["BPM", "TEMPO"])
                if let b = v, b > 0 { queueText("TBPM", String(b)) }
            }
            for item in items {
                if dropFrames.contains(item.key) {
                    replacements[item.ordinal] = nil as Data?
                } else if (item.key == "TXXX" || item.key == "TXX"),
                          let key = EmbeddedTagPreservation.id3Description(in: item.payload, skippingLanguage: false)?.uppercased(), dropTXXX.contains(key) {
                    replacements[item.ordinal] = nil as Data?
                }
            }
            if !replacements.isEmpty || !appending.isEmpty {
                return try OrderedTagContainer.replacing(in: data, format: .mp3, replacements: replacements, appending: appending)
            }
        case "flac":
            let items = try OrderedTagContainer.items(in: data, format: .flac)
            var removedKeys = Set<String>(), added: [Data] = []
            if case .set(let v) = ext.comment {
                removedKeys.formUnion(["COMMENT", "DESCRIPTION"])
                if let s = normalized(v) { added.append(Data("COMMENT=\(s)".utf8)) }
            }
            if case .set(let value) = ext.mood {
                removedKeys.formUnion(["MOOD", "MOODS", "WM/MOOD"])
                if let text = normalized(value) { added.append(Data("MOOD=\(text)".utf8)) }
            }
            if case .set(let v) = ext.language { removedKeys.insert("LANGUAGE"); if let s = normalized(v) { added.append(Data("LANGUAGE=\(s)".utf8)) } }
            if case .set(let v) = ext.composer { removedKeys.insert("COMPOSER"); if let s = normalized(v) { added.append(Data("COMPOSER=\(s)".utf8)) } }
            if case .set(let v) = ext.bpm {
                removedKeys.formUnion(["BPM", "TEMPO"])
                if let b = v, b > 0 { added.append(Data("BPM=\(b)".utf8)) }
            }
            var replacements: [Int: Data?] = [:], appending: [OrderedTagContainer.Item] = [], inserted = false
            for item in items where item.key == "4" {
                let parsed = try decodeVorbisPayload(item.payload)
                var kept = parsed.comments.filter { raw in
                    guard let field = EmbeddedTagMetadataParser.vorbisCommentField(raw) else { return true }
                    return !removedKeys.contains(field.key.uppercased())
                }
                if !inserted { kept += added; inserted = true }
                replacements[item.ordinal] = try encodeVorbisPayload(vendor: parsed.vendor, comments: kept, tail: parsed.tail)
            }
            if !inserted, !added.isEmpty {
                let payload = try encodeVorbisPayload(vendor: Data("Primuse".utf8), comments: added, tail: Data())
                appending.append(.init(ordinal: items.count, key: "4", payload: payload))
            }
            if !replacements.isEmpty || !appending.isEmpty {
                return try OrderedTagContainer.replacing(in: data, format: .flac, replacements: replacements, appending: appending)
            }
        case "m4a":
            var dropFreeform = Set<String>(), dropAtoms = Set<String>(), addedFreeform: [(String, String)] = []
            if case .set = ext.comment { dropFreeform.formUnion(["COMMENT", "DESCRIPTION"]) }
            if case .set(let v) = ext.mood { dropFreeform.insert("MOOD"); if let s = normalized(v) { addedFreeform.append(("MOOD", s)) } }
            if case .set(let v) = ext.language {
                dropFreeform.insert("LANGUAGE"); dropAtoms.formUnion(["\u{00A9}lan", "elng"])
                if let s = normalized(v) { addedFreeform.append(("LANGUAGE", s)) }
            }
            if case .set = ext.composer { dropFreeform.insert("COMPOSER") }
            if case .set(let v) = ext.bpm { dropFreeform.formUnion(["BPM", "TEMPO"]); if (v ?? 0) <= 0 { dropAtoms.insert("tmpo") } }
            guard let items = try? OrderedTagContainer.items(in: data, format: .m4a) else {
                if !addedFreeform.isEmpty { throw EmbeddedMetadataWriterError.verificationFailed("MP4 tags") }
                return nil
            }
            var replacements: [Int: Data?] = [:]
            for item in items where item.metadataKey == nil {
                if dropAtoms.contains(item.key) {
                    replacements[item.ordinal] = nil as Data?
                } else if item.key == "----", let name = mp4FreeformName(item.payload)?.uppercased(), dropFreeform.contains(name) {
                    replacements[item.ordinal] = nil as Data?
                }
            }
            let appending = addedFreeform.map { OrderedTagContainer.Item(ordinal: 0, key: "----", payload: mp4FreeformPayload(name: $0.0, value: $0.1)) }
            if !replacements.isEmpty || !appending.isEmpty {
                return try OrderedTagContainer.replacing(in: data, format: .m4a, replacements: replacements, appending: appending)
            }
        default: break
        }
        return nil
    }

    private static func decodeVorbisPayload(_ data: Data) throws -> (vendor: Data, comments: [Data], tail: Data) {
        var cursor = 0
        func readLen() throws -> Int {
            guard cursor + 4 <= data.count else { throw EmbeddedMetadataWriterError.verificationFailed("FLAC comment") }
            defer { cursor += 4 }
            return Int(data[cursor]) | (Int(data[cursor + 1]) << 8) | (Int(data[cursor + 2]) << 16) | (Int(data[cursor + 3]) << 24)
        }
        func readField() throws -> Data {
            let len = try readLen()
            guard len >= 0, cursor + len <= data.count else { throw EmbeddedMetadataWriterError.verificationFailed("FLAC comment") }
            defer { cursor += len }
            return data.subdata(in: cursor..<(cursor + len))
        }
        let vendor = try readField(), count = try readLen()
        guard count >= 0, count <= (data.count - cursor) / 4 else { throw EmbeddedMetadataWriterError.verificationFailed("FLAC comment") }
        var comments: [Data] = []
        for _ in 0..<count { comments.append(try readField()) }
        return (vendor, comments, Data(data.suffix(from: cursor)))
    }

    private static func encodeVorbisPayload(vendor: Data, comments: [Data], tail: Data) throws -> Data {
        func le32(_ value: Int) throws -> Data {
            guard let u = UInt32(exactly: value) else { throw EmbeddedMetadataWriterError.verificationFailed("FLAC comment") }
            var le = u.littleEndian; return withUnsafeBytes(of: &le) { Data($0) }
        }
        var out = try le32(vendor.count) + vendor + le32(comments.count)
        for c in comments { out += try le32(c.count) + c }
        return out + tail
    }

    private static func mp4FreeformName(_ payload: Data) -> String? {
        var cursor = 0
        while cursor + 8 <= payload.count {
            let len = bigEndianUInt32(payload, at: cursor)
            guard len >= 8, cursor + len <= payload.count else { return nil }
            if String(data: payload[(cursor + 4)..<(cursor + 8)], encoding: .isoLatin1) == "name", len > 12 {
                let slice = payload.subdata(in: (cursor + 12)..<(cursor + len))
                return (String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .isoLatin1))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            cursor += len
        }
        return nil
    }

    private static func mp4FreeformPayload(name: String, value: String) -> Data {
        func sub(_ type: String, _ body: Data) -> Data {
            var be = UInt32(body.count + 8).bigEndian
            return withUnsafeBytes(of: &be) { Data($0) } + Data(type.utf8) + body
        }
        let z4 = Data(count: 4)
        return sub("mean", z4 + Data("com.apple.iTunes".utf8))
            + sub("name", z4 + Data(name.utf8))
            + sub("data", Data([0, 0, 0, 1, 0, 0, 0, 0]) + Data(value.utf8))
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func require(_ condition: @autoclosure () -> Bool, field: String) throws {
        guard condition() else {
            throw EmbeddedMetadataWriterError.verificationFailed(field)
        }
    }
}
