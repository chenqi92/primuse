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
    case done(EmbeddedLyricsFieldEditor.Result, remainingOriginals: Bool)
    case notLocated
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
enum EmbeddedExtendedTagScope {
    private final class Storage: @unchecked Sendable {
        let lock = NSLock()
        var active: (id: UUID, edits: EmbeddedMetadataEdits.ExtendedTagEdits)?
    }
    private static let storage = Storage()
    static func stage(_ edits: EmbeddedMetadataEdits.ExtendedTagEdits) -> UUID {
        let id = UUID(); storage.lock.lock(); defer { storage.lock.unlock() }
        storage.active = (id, edits); return id
    }
    static func current() -> EmbeddedMetadataEdits.ExtendedTagEdits? {
        storage.lock.lock(); defer { storage.lock.unlock() }
        return storage.active?.edits
    }
    static func clear(_ id: UUID) {
        storage.lock.lock(); defer { storage.lock.unlock() }
        if storage.active?.id == id { storage.active = nil }
    }
}

struct EmbeddedMetadataEdits: Sendable, Equatable {
    struct Tags: Sendable, Equatable {
        let title: String; let artist: String?; let albumTitle: String?; let genre: String?
        let year: Int?; let trackNumber: Int?; let discNumber: Int?; var albumArtist: String? = nil
    }
    struct ExtendedTagEdits: Sendable, Equatable {
        enum Value<T: Sendable & Equatable>: Sendable, Equatable { case keep; case set(T?) }
        var comment: Value<String> = .keep; var mood: Value<String> = .keep
        var language: Value<String> = .keep; var composer: Value<String> = .keep; var bpm: Value<Int> = .keep
        var hasChanges: Bool { comment != .keep || mood != .keep || language != .keep || composer != .keep || bpm != .keep }
    }
    let tags: Tags?
    let coverData: Data?
    let lyrics: EmbeddedLyricsEdit
    var changedFields: Set<TagMetadataWritebackField>? = nil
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
}

enum EmbeddedMetadataWriterError: LocalizedError {
    case unsupportedFormat(String), verificationFailed(String), lyricsFieldNotLocated, lyricsNotPreferred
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
            hasExtendedParse: raw != nil
        )
    }

    static func writeAndVerify(
        _ edits: EmbeddedMetadataEdits,
        to fileURL: URL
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
                let report = try await EmbeddedLyricsFieldWriter.apply(
                    request.operation,
                    to: fileURL,
                    fileExtension: fileExtension
                )
                EmbeddedLyricsFieldReports.record(report, for: request.id)
            } catch EmbeddedMetadataWriterError.lyricsFieldNotLocated {
                EmbeddedLyricsFieldReports.record(.notLocated, for: request.id)
                throw EmbeddedMetadataWriterError.lyricsFieldNotLocated
            } catch EmbeddedMetadataWriterError.lyricsNotPreferred {
                EmbeddedLyricsFieldReports.record(.notPreferred, for: request.id)
                throw EmbeddedMetadataWriterError.lyricsNotPreferred
            }
            return try currentTags(at: fileURL)
        }

        let fileData = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        guard let format = AudioFormat.from(fileExtension: fileExtension) else {
            throw EmbeddedMetadataWriterError.unsupportedFormat(fileExtension)
        }
        if case .ordered(let entries) = edits.lyrics {
            guard edits.tags == nil, edits.comment == .keep, edits.coverData == nil,
                  edits.pictureEdits.isEmpty, !edits.extended.hasChanges else {
                throw EmbeddedMetadataWriterError.verificationFailed("lyrics")
            }
            let changed = try EmbeddedLyricsArchive.replacing(in: fileData, fileExtension: fileExtension, edits: entries)
            try changed.write(to: fileURL, options: .atomic)
            return try currentTags(at: fileURL)
        }
        if !edits.pictureEdits.isEmpty {
            guard edits.tags == nil, edits.comment == .keep, edits.lyrics == .keep,
                  edits.coverData == nil, !edits.extended.hasChanges else {
                throw EmbeddedMetadataWriterError.verificationFailed("cover artwork")
            }
            let changed = try EmbeddedPictureArchive.replacing(in: fileData, format: format, edits: edits.pictureEdits)
            try changed.write(to: fileURL, options: .atomic)
            return try currentTags(at: fileURL)
        }

        let original = try OrderedTagContainer.tagSnapshot(in: fileData, format: format)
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
            // SFBAudioEngine validates MP3 TDRC values through
            // NSISO8601DateFormatter and silently drops a year-only string.
            // A full ISO-8601 value preserves the editor's year in ID3; FLAC and
            // MP4 accept the intended year-only representation directly.
            if edits.writes(.year) {
                metadata.releaseDate = tags.year.map { year in
                    fileExtension == "mp3" ? String(format: "%04d-01-01T00:00:00Z", year) : String(year)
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

        var effectiveExtended = edits.extended.hasChanges ? edits.extended : (EmbeddedExtendedTagScope.current() ?? .init())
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
            if fileExtension == "m4a" { metadata.removeAllAttachedPictures() }
            else { metadata.removeAttachedPicturesOfType(.frontCover) }
            metadata.attachPicture(AttachedPicture(imageData: coverData, type: .frontCover))
        }

        try audioFile.writeMetadata()

        if let coverData = edits.coverData, existingCoverEdit == nil {
            switch fileExtension {
            case "mp3": try repairID3PictureMIME(at: fileURL, coverData: coverData)
            case "flac": try repairFLACPictureMIME(at: fileURL, coverData: coverData)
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

        if preservesPictureSet || edits.lyrics == .keep {
            let saved = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            var restored = saved
            if preservesPictureSet {
                restored = try EmbeddedPictureArchive.preserving(from: original, in: restored, format: format)
                if let existingCoverEdit {
                    restored = try EmbeddedPictureArchive.replacing(in: restored, format: format, edits: existingCoverEdit)
                }
            }
            if edits.lyrics == .keep, sourceHasOrderedTag {
                restored = try EmbeddedLyricsArchive.preserving(from: original, in: restored, fileExtension: fileExtension)
            }
            if restored != saved { try restored.write(to: fileURL, options: .atomic) }
        }

        if effectiveExtended.hasChanges {
            try applyExtendedContainerEdits(effectiveExtended, originalSnapshot: original, at: fileURL, fileExtension: fileExtension)
        }

        let verifiedFile = try AudioFile(readingPropertiesAndMetadataFrom: fileURL)
        let savedBytes = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        let parsedExtended = EmbeddedTagMetadataParser.parse(head: savedBytes, fileExtension: fileExtension)
        let verified = verification(from: verifiedFile.metadata, extended: parsedExtended, hasExtendedParse: true)
        if let tags = edits.tags {
            if edits.writes(.title) { try require(verified.title == tags.title, field: "title") }
            if edits.writes(.artist) { try require(normalized(verified.artist) == normalized(tags.artist), field: "artist") }
            if edits.writes(.albumArtist) { try require(normalized(verified.albumArtist) == normalized(tags.albumArtist), field: "album artist") }
            if edits.writes(.album) { try require(normalized(verified.albumTitle) == normalized(tags.albumTitle), field: "album") }
            if edits.writes(.genre) { try require(normalized(verified.genre) == normalized(tags.genre), field: "genre") }
            if edits.writes(.year) { try require(verified.year == tags.year, field: "year") }
            if edits.writes(.trackNumber) { try require(verified.trackNumber == tags.trackNumber, field: "track number") }
            if edits.writes(.discNumber) { try require(verified.discNumber == tags.discNumber, field: "disc number") }
        }
        if let coverData = edits.coverData, existingCoverEdit == nil {
            try require(verified.coverData == coverData, field: "cover artwork")
        }
        if case .set(let expected) = effectiveExtended.comment {
            try require(comparableLyrics(verified.comment) == comparableLyrics(expected), field: "comment")
        }
        if case .set(let expected) = effectiveExtended.mood { try require(normalized(verified.mood) == normalized(expected), field: "mood") }
        if case .set(let expected) = effectiveExtended.language { try require(normalized(verified.language) == normalized(expected), field: "language") }
        if case .set(let expected) = effectiveExtended.composer { try require(normalized(verified.composer) == normalized(expected), field: "composer") }
        if case .set(let expected) = effectiveExtended.bpm { try require(verified.bpm == expected.flatMap({ $0 > 0 ? $0 : nil }), field: "BPM") }

        if fileExtension == "m4a" {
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

    private static func restoreID3LyricsFrames(_ frames: [Data], at fileURL: URL) throws -> Bool {
        let saved = try Data(contentsOf: fileURL)
        guard ID3LyricsFramePreservation.lyricsFrameBodies(in: saved) != frames,
              let restored = ID3LyricsFramePreservation.replacingLyricsFrames(in: saved, with: frames) else { return false }
        try restored.write(to: fileURL, options: .atomic)
        return true
    }

    private static func comparableLyrics(_ value: String?) -> String? {
        guard let value else { return nil }
        let unified = value.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return unified.isEmpty ? nil : unified
    }

    /// Remove empty atoms and legacy `©ALB` boxes emitted by SFBAudioEngine, turning freed bytes into padding after `ilst`.
    private static func repairM4AItemList(at fileURL: URL, albumWasWritten: Bool) throws {
        let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        guard let rewrites = M4AMetadataAtomRepair.rewrites(in: data, albumWasWritten: albumWasWritten), !rewrites.isEmpty else { return }
        let handle = try FileHandle(forUpdating: fileURL)
        defer { try? handle.close() }
        for rewrite in rewrites {
            try handle.seek(toOffset: UInt64(rewrite.offset))
            try handle.write(contentsOf: rewrite.bytes)
        }
        try handle.synchronize()
    }

    /// SFBAudioEngine currently emits an empty APIC MIME field even though it
    /// preserves the image bytes. Fill it so external readers such as ffprobe
    /// can recognize and dimension the attached cover.
    private static func repairID3PictureMIME(at fileURL: URL, coverData: Data) throws {
        var data = try Data(contentsOf: fileURL)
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
                        try data.write(to: fileURL, options: .atomic)
                    }
                    return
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
    private static func repairFLACPictureMIME(at fileURL: URL, coverData: Data) throws {
        var data = try Data(contentsOf: fileURL)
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
                    try data.write(to: fileURL, options: .atomic)
                    return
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
        from metadata: AudioMetadata, extended: EmbeddedTagMetadata? = nil, hasExtendedParse: Bool = false
    ) -> EmbeddedMetadataVerification {
        let cover = metadata.attachedPictures(ofType: .frontCover).first?.imageData ?? metadata.attachedPictures.first?.imageData
        return EmbeddedMetadataVerification(
            title: normalized(metadata.title), artist: normalized(metadata.artist),
            albumTitle: normalized(metadata.albumTitle), genre: normalized(metadata.genre),
            year: metadata.releaseDate.flatMap { Int(String($0.prefix(4))) },
            trackNumber: metadata.trackNumber, discNumber: metadata.discNumber, coverData: cover,
            albumArtist: normalized(metadata.albumArtist),
            comment: hasExtendedParse ? extended?.comment : (extended?.comment ?? normalized(metadata.comment)),
            mood: extended?.mood, language: extended?.language,
            composer: hasExtendedParse ? extended?.composer : (extended?.composer ?? normalized(metadata.composer)),
            bpm: hasExtendedParse ? extended?.bpm : (extended?.bpm ?? metadata.bpm.flatMap { $0 > 0 ? $0 : nil })
        )
    }

    private static func applyExtendedContainerEdits(
        _ ext: EmbeddedMetadataEdits.ExtendedTagEdits, originalSnapshot: Data, at fileURL: URL, fileExtension: String
    ) throws {
        var data = try Data(contentsOf: fileURL)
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
                for item in origItems where (item.key == "COMM" || item.key == "COM") && isPrivateID3Comment(item.payload) {
                    appending.append(.init(ordinal: 0, key: "COMM", payload: item.payload))
                }
                if let s = normalized(v) {
                    let payload = version == 4
                        ? Data([0x03]) + Data("eng".utf8) + Data([0x00]) + Data(s.utf8)
                        : Data([0x01]) + Data("eng".utf8) + Data([0xFF, 0xFE, 0, 0, 0xFF, 0xFE]) + (s.data(using: .utf16LittleEndian) ?? Data())
                    appending.append(.init(ordinal: 0, key: "COMM", payload: payload))
                }
            }
            if case .set(let v) = ext.mood { dropFrames.insert("TMOO"); dropTXXX.insert("MOOD"); queueText("TMOO", v) }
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
                          let key = id3Descriptor(in: item.payload, skipLanguage: false)?.uppercased(), dropTXXX.contains(key) {
                    replacements[item.ordinal] = nil as Data?
                }
            }
            if !replacements.isEmpty || !appending.isEmpty {
                try OrderedTagContainer.replacing(in: data, format: .mp3, replacements: replacements, appending: appending)
                    .write(to: fileURL, options: .atomic)
            }
        case "flac":
            let items = try OrderedTagContainer.items(in: data, format: .flac)
            var removedKeys = Set<String>(), added: [Data] = []
            if case .set(let v) = ext.comment {
                removedKeys.formUnion(["COMMENT", "DESCRIPTION"])
                if let s = normalized(v) { added.append(Data("COMMENT=\(s)".utf8)) }
            }
            if case .set(let v) = ext.mood { removedKeys.insert("MOOD"); if let s = normalized(v) { added.append(Data("MOOD=\(s)".utf8)) } }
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
                try OrderedTagContainer.replacing(in: data, format: .flac, replacements: replacements, appending: appending)
                    .write(to: fileURL, options: .atomic)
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
                return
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
                try OrderedTagContainer.replacing(in: data, format: .m4a, replacements: replacements, appending: appending)
                    .write(to: fileURL, options: .atomic)
            }
        default: break
        }
    }

    private static func id3Descriptor(in payload: Data, skipLanguage: Bool) -> String? {
        let header = skipLanguage ? 4 : 1
        guard payload.count > header else { return nil }
        let enc = payload[0], body = payload.dropFirst(header)
        if enc == 1 || enc == 2 {
            var idx = body.startIndex
            while idx + 1 < body.endIndex {
                if body[idx] == 0, body[idx + 1] == 0 {
                    let slice = Data(body[body.startIndex..<idx])
                    return (String(data: slice, encoding: enc == 2 ? .utf16BigEndian : .utf16)
                        ?? String(data: slice, encoding: .utf16LittleEndian))?.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                idx += 2
            }
            return nil
        }
        guard let nul = body.firstIndex(of: 0) else { return nil }
        let slice = Data(body[body.startIndex..<nul])
        return (String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .isoLatin1))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isPrivateID3Comment(_ payload: Data) -> Bool {
        guard let desc = id3Descriptor(in: payload, skipLanguage: true)?.lowercased(), !desc.isEmpty else { return false }
        return desc.hasPrefix("itun") || desc.hasPrefix("accuraterip") || desc.hasPrefix("musicmatch")
            || desc.hasPrefix("songs-db") || desc == "cddb"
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

/// 按字段改写歌词。直接改用户的音频文件，所以：
/// - 定位只认规整后全文完全相同（`EmbeddedLyricsFieldEditor`），认不准就不动文件；
/// - 文件按自身格式只改可定位的歌词，替换后核对实际读出的各版本，删除后核对旧版本是否消失。
private enum EmbeddedLyricsFieldWriter {
    static func apply(
        _ operation: EmbeddedLyricsFieldEditor.Operation,
        to url: URL,
        fileExtension: String
    ) async throws -> EmbeddedLyricsFieldReport {
        let backup = url.deletingLastPathComponent()
            .appendingPathComponent(".primuse-lyrics-backup-\(UUID().uuidString)")
            .appendingPathExtension(fileExtension)
        try FileManager.default.copyItem(at: url, to: backup)
        defer { try? FileManager.default.removeItem(at: backup) }
        var modified = false
        do {
            let result: EmbeddedLyricsFieldEditor.Result
            switch fileExtension {
            case "flac":
                result = try rewriteFLAC(operation, at: url)
            case "mp3":
                result = try rewriteFields(operation, at: url, using: EmbeddedLyricsFieldEditor.editID3)
            case "m4a":
                result = try rewriteFields(operation, at: url, using: ISOBaseMediaLyricsParser.editingOriginals)
            default:
                throw EmbeddedMetadataWriterError.unsupportedFormat(fileExtension)
            }
            modified = true
            let reread = await readBack(url, fileExtension: fileExtension)
            let readTexts = reread.lyricsVariants.map(\.text) + [reread.lyricsText].compactMap { $0 }
            switch operation {
            case .replace(let text, _):
                let stored = readTexts + Array(reread.languageTaggedLyrics.values)
                guard stored.contains(where: { EmbeddedLyricsFieldEditor.sameLyrics($0, text) }) else {
                    plog("⚠️ Edited embedded lyrics field could not be read back; restored")
                    throw EmbeddedMetadataWriterError.lyricsNotPreferred
                }
                return .done(result, remainingOriginals: false)
            case .removeOne(let text):
                if let text, readTexts.contains(where: { EmbeddedLyricsFieldEditor.sameLyrics($0, text) }) {
                    throw EmbeddedMetadataWriterError.verificationFailed("lyrics")
                }
                return .done(result, remainingOriginals: false)
            case .removeAllOriginals:
                return .done(result, remainingOriginals: reread.lyricsText != nil)
            }
        } catch {
            if modified {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: backup)
            }
            throw error
        }
    }

    /// 用 Primuse 读标签的同一套办法读回来（映射整个文件，不整份读进内存）。
    private static func readBack(_ url: URL, fileExtension: String) async -> FileMetadataReader.Metadata {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return FileMetadataReader.Metadata()
        }
        return await FileMetadataReader.read(from: data, fileExtension: fileExtension)
    }

    // MARK: FLAC

    private static func rewriteFLAC(
        _ operation: EmbeddedLyricsFieldEditor.Operation,
        at url: URL
    ) throws -> EmbeddedLyricsFieldEditor.Result {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        guard let regionLength = try flacRegionLength(input) else {
            throw EmbeddedMetadataWriterError.lyricsFieldNotLocated
        }
        try input.seek(toOffset: 0)
        guard let region = try input.read(upToCount: regionLength), region.count == regionLength else {
            throw EmbeddedMetadataWriterError.verificationFailed("FLAC metadata")
        }
        guard let edit = EmbeddedLyricsFieldEditor.editFLAC(region: region, operation) else {
            throw EmbeddedMetadataWriterError.lyricsFieldNotLocated
        }
        if case .removedOriginals(0) = edit.result { return edit.result }
        guard EmbeddedLyricsFieldEditor.verifyFLAC(
            original: region,
            edited: edit.region,
            operation,
            result: edit.result
        ) else {
            throw EmbeddedMetadataWriterError.verificationFailed("FLAC metadata")
        }
        let audioLength = try input.seekToEnd() - UInt64(regionLength)
        let audioDigest = try digest(of: input, from: UInt64(regionLength))

        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".primuse-lyrics-edit-\(UUID().uuidString)")
            .appendingPathExtension("flac")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
            throw EmbeddedMetadataWriterError.verificationFailed("FLAC")
        }
        do {
            try writeEdited(region: edit.region, audioFrom: input, offset: UInt64(regionLength), to: temporary)
            try verifyAudio(in: temporary, regionLength: edit.region.count, length: audioLength, digest: audioDigest)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        return edit.result
    }

    private static func flacRegionLength(_ handle: FileHandle) throws -> Int? {
        try handle.seek(toOffset: 0)
        guard let magic = try handle.read(upToCount: 4), magic == Data("fLaC".utf8) else { return nil }
        var offset = 4
        for _ in 0..<4096 {
            try handle.seek(toOffset: UInt64(offset))
            guard let header = try handle.read(upToCount: 4), header.count == 4 else { return nil }
            let bytes = [UInt8](header)
            let length = Int(bytes[1]) << 16 | Int(bytes[2]) << 8 | Int(bytes[3])
            offset += 4 + length
            if bytes[0] & 0x80 != 0 { return offset }
        }
        return nil
    }

    private static func writeEdited(region: Data, audioFrom input: FileHandle, offset: UInt64, to url: URL) throws {
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        try output.write(contentsOf: region)
        try input.seek(toOffset: offset)
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
        }
        try output.synchronize()
    }

    private static func verifyAudio(in url: URL, regionLength: Int, length: UInt64, digest expected: [UInt8]) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let total = try handle.seekToEnd()
        guard total >= UInt64(regionLength),
              total - UInt64(regionLength) == length,
              try digest(of: handle, from: UInt64(regionLength)) == expected else {
            throw EmbeddedMetadataWriterError.verificationFailed("audio data")
        }
    }

    private static func digest(of handle: FileHandle, from offset: UInt64) throws -> [UInt8] {
        try handle.seek(toOffset: offset)
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return Array(hasher.finalize())
    }

    private static func rewriteFields(
        _ operation: EmbeddedLyricsFieldEditor.Operation,
        at url: URL,
        using edit: (Data, EmbeddedLyricsFieldEditor.Operation) -> EmbeddedLyricsFieldEditor.FileEdit?
    ) throws -> EmbeddedLyricsFieldEditor.Result {
        let original = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let change = edit(original, operation) else {
            throw EmbeddedMetadataWriterError.lyricsFieldNotLocated
        }
        if change.result != .removedOriginals(0) {
            try change.data.write(to: url, options: .atomic)
        }
        return change.result
    }
}
