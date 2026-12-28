import CryptoKit
import Foundation
import PrimuseKit

/// 按字段改写歌词。直接改用户的音频文件，所以：
/// - 定位只认规整后全文完全相同（`EmbeddedLyricsFieldEditor`），认不准就不动文件；
/// - 文件按自身格式只改可定位的歌词，替换后核对实际读出的各版本，删除后核对旧版本是否消失。
enum EmbeddedLyricsFieldWriter {
    /// Hard ceiling for total FLAC metadata chain bytes (aligned with `ISOBaseMediaRangeReader`).
    static let maximumFLACMetadataRegionBytes = 64 * 1024 * 1024
    private static let streamChunkBytes = 512 * 1024

    struct FLACMetadataLayout: Equatable, Sendable {
        let regionLength: Int
        let vorbisHeaderOffset: UInt64
        let vorbisIsLast: Bool
        let vorbisPayloadLength: Int
        var vorbisBlockEnd: UInt64 { vorbisHeaderOffset + 4 + UInt64(vorbisPayloadLength) }
    }

    static func apply(
        _ operation: EmbeddedLyricsFieldEditor.Operation,
        to url: URL,
        fileExtension: String
    ) async throws -> EmbeddedLyricsFieldReport {
        try await EmbeddedWriteBackup.protecting(url) {
            try await applyWithoutBackup(operation, to: url, fileExtension: fileExtension)
        }
    }

    /// Runs per-field rewrite & readback verification assuming the caller (`EmbeddedMetadataWriter.writeAndVerify`
    /// or `EmbeddedLyricsFieldWriter.apply`) already holds an `EmbeddedWriteBackup.protecting(url)` transaction.
    static func applyWithoutBackup(
        _ operation: EmbeddedLyricsFieldEditor.Operation,
        to url: URL,
        fileExtension: String
    ) async throws -> EmbeddedLyricsFieldReport {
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
        let reread = await readBack(url, fileExtension: fileExtension)
        let readTexts = reread.lyricsVariants.map(\.text) + [reread.lyricsText].compactMap { $0 }
        switch operation {
        case .replace(let text, _):
            let stored = readTexts + Array(reread.languageTaggedLyrics.values)
            guard stored.contains(where: { EmbeddedLyricsFieldEditor.sameLyrics($0, text) }) else {
                plog("⚠️ Edited embedded lyrics field could not be read back; restoring from backup")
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
        let fileSize = try input.seekToEnd()
        guard let layout = try flacMetadataLayout(input, fileSize: fileSize) else {
            throw EmbeddedMetadataWriterError.lyricsFieldNotLocated
        }

        // Only read the VORBIS_COMMENT block into memory; stream-copy large PICTURE blocks and audio frames.
        try input.seek(toOffset: layout.vorbisHeaderOffset + 4)
        let vorbisPayload = try input.read(upToCount: layout.vorbisPayloadLength) ?? Data()
        guard vorbisPayload.count == layout.vorbisPayloadLength else {
            throw EmbeddedMetadataWriterError.verificationFailed("FLAC metadata")
        }
        var syntheticHeader = Data("fLaC".utf8)
        syntheticHeader.append(contentsOf: [
            0x84,
            UInt8((layout.vorbisPayloadLength >> 16) & 0xFF),
            UInt8((layout.vorbisPayloadLength >> 8) & 0xFF),
            UInt8(layout.vorbisPayloadLength & 0xFF),
        ])
        syntheticHeader.append(vorbisPayload)

        guard let edit = EmbeddedLyricsFieldEditor.editFLAC(region: syntheticHeader, operation) else {
            throw EmbeddedMetadataWriterError.lyricsFieldNotLocated
        }
        if case .removedOriginals(0) = edit.result { return edit.result }
        guard EmbeddedLyricsFieldEditor.verifyFLAC(
            original: syntheticHeader,
            edited: edit.region,
            operation,
            result: edit.result
        ), edit.region.count >= 8 else {
            throw EmbeddedMetadataWriterError.verificationFailed("FLAC metadata")
        }

        var editedVorbisBlock = Data(edit.region.dropFirst(4))
        editedVorbisBlock[0] = (editedVorbisBlock[0] & 0x7F) | (layout.vorbisIsLast ? 0x80 : 0x00)
        let newRegionLength = layout.regionLength - (4 + layout.vorbisPayloadLength) + editedVorbisBlock.count
        guard newRegionLength >= 8, newRegionLength <= maximumFLACMetadataRegionBytes else {
            throw EmbeddedMetadataWriterError.verificationFailed("FLAC metadata")
        }

        let audioLength = fileSize - UInt64(layout.regionLength)
        let audioDigest = try digest(of: input, from: UInt64(layout.regionLength))

        let fm = FileManager.default
        let tempName = ".primuse-lyrics-edit-\(UUID().uuidString).flac"
        let candidates = [
            url.deletingLastPathComponent().appendingPathComponent(tempName),
            fm.temporaryDirectory.appendingPathComponent(tempName),
        ]
        guard let temporary = candidates.first(where: { fm.createFile(atPath: $0.path, contents: nil) }) else {
            throw EmbeddedMetadataWriterError.verificationFailed("FLAC")
        }
        var replaced = false
        defer {
            if !replaced { try? fm.removeItem(at: temporary) }
        }
        try writeEditedFLAC(
            layout: layout,
            editedVorbisBlock: editedVorbisBlock,
            fileSize: fileSize,
            from: input,
            to: temporary
        )
        try verifyAudio(in: temporary, regionLength: newRegionLength, length: audioLength, digest: audioDigest)
        do {
            _ = try fm.replaceItemAt(url, withItemAt: temporary)
            replaced = true
        } catch {
            try copyBytes(from: temporary, into: url)
        }
        return edit.result
    }

    static func flacMetadataLayout(
        _ handle: FileHandle,
        fileSize: UInt64? = nil,
        maximumRegionBytes: Int = maximumFLACMetadataRegionBytes
    ) throws -> FLACMetadataLayout? {
        let totalBytes: UInt64
        if let fileSize {
            totalBytes = fileSize
        } else {
            totalBytes = try handle.seekToEnd()
        }
        guard totalBytes >= 8 else { return nil }
        try handle.seek(toOffset: 0)
        guard let magic = try handle.read(upToCount: 4), magic == Data("fLaC".utf8) else { return nil }
        let cap = UInt64(max(8, maximumRegionBytes))
        var offset: UInt64 = 4
        var vorbis: (headerOffset: UInt64, isLast: Bool, payloadLength: Int)?
        for _ in 0..<4096 {
            guard offset + 4 <= totalBytes else { return nil }
            try handle.seek(toOffset: offset)
            guard let header = try handle.read(upToCount: 4), header.count == 4 else { return nil }
            let bytes = [UInt8](header)
            let isLast = (bytes[0] & 0x80) != 0
            let blockType = bytes[0] & 0x7F
            let length = Int(bytes[1]) << 16 | Int(bytes[2]) << 8 | Int(bytes[3])
            let (next, overflow) = offset.addingReportingOverflow(4 + UInt64(length))
            guard !overflow, next <= totalBytes, next <= cap else { return nil }
            if blockType == 4 {
                guard vorbis == nil else { return nil }
                vorbis = (offset, isLast, length)
            }
            offset = next
            if isLast {
                guard let vorbis, let regionLength = Int(exactly: offset) else { return nil }
                return FLACMetadataLayout(
                    regionLength: regionLength,
                    vorbisHeaderOffset: vorbis.headerOffset,
                    vorbisIsLast: vorbis.isLast,
                    vorbisPayloadLength: vorbis.payloadLength
                )
            }
        }
        return nil
    }

    private static func writeEditedFLAC(
        layout: FLACMetadataLayout,
        editedVorbisBlock: Data,
        fileSize: UInt64,
        from input: FileHandle,
        to url: URL
    ) throws {
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        try copyRange(from: input, to: output, start: 0, count: layout.vorbisHeaderOffset)
        try output.write(contentsOf: editedVorbisBlock)
        try copyRange(from: input, to: output, start: layout.vorbisBlockEnd, count: fileSize - layout.vorbisBlockEnd)
        try output.synchronize()
    }

    private static func copyRange(from input: FileHandle, to output: FileHandle, start: UInt64, count: UInt64) throws {
        guard count > 0 else { return }
        try input.seek(toOffset: start)
        var remaining = count
        while remaining > 0 {
            let step = Int(min(UInt64(streamChunkBytes), remaining))
            let written: Int = try autoreleasepool {
                guard let chunk = try input.read(upToCount: step), !chunk.isEmpty else {
                    throw EmbeddedMetadataWriterError.verificationFailed("FLAC")
                }
                try output.write(contentsOf: chunk)
                return chunk.count
            }
            remaining -= UInt64(written)
        }
    }

    private static func copyBytes(from source: URL, into destination: URL) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        try output.truncate(atOffset: 0)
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
