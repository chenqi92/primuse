import CryptoKit
import Foundation
import PrimuseKit

/// 按字段改写歌词。直接改用户的音频文件，所以：
/// - 定位只认规整后全文完全相同（`EmbeddedLyricsFieldEditor`），认不准就不动文件；
/// - 文件按自身格式只改可定位的歌词，替换后核对实际读出的各版本，删除后核对旧版本是否消失。
enum EmbeddedLyricsFieldWriter {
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
                result = try rewriteFields(operation, at: url, format: .mp3, using: EmbeddedLyricsFieldEditor.editID3)
            case "m4a":
                result = try rewriteFields(operation, at: url, format: .m4a, using: ISOBaseMediaLyricsParser.editingOriginals)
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
        try input.forEachChunk { try output.write(contentsOf: $0) }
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
        try handle.forEachChunk { hasher.update(data: $0) }
        return Array(hasher.finalize())
    }

    private static func rewriteFields(
        _ operation: EmbeddedLyricsFieldEditor.Operation,
        at url: URL,
        format: AudioFormat,
        using edit: (Data, EmbeddedLyricsFieldEditor.Operation) -> EmbeddedLyricsFieldEditor.FileEdit?
    ) throws -> EmbeddedLyricsFieldEditor.Result {
        var result: EmbeddedLyricsFieldEditor.Result?
        try OrderedTagContainer.rewriteTags(at: url, format: format) { original in
            guard let change = edit(original, operation) else {
                throw EmbeddedMetadataWriterError.lyricsFieldNotLocated
            }
            result = change.result
            return change.result == .removedOriginals(0) ? nil : change.data
        }
        guard let result else { throw EmbeddedMetadataWriterError.lyricsFieldNotLocated }
        return result
    }
}
