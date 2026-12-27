import Foundation
import PrimuseKit

/// Reads only the parts of a local file that can hold tags, via throwing `FileHandle` calls.
/// Mapping the file (`.mappedIfSafe`) is not an option on removable disks: unplugging one turns the
/// next access into an uncatchable `SIGBUS`, while a read merely fails. Which parts to read follows the
/// same rules as for remote files (`EmbeddedTagMetadataParser`, `ISOBaseMediaRangeReader`), so a `moov`
/// at the end, long Ogg comments, or an ID3 chunk behind the audio are found as well.
enum BoundedLocalTagSliceReader {
    static let initialHeadBytes = RemoteMetadataReadPolicy.initialHeadByteCount
    static let initialTailBytes = RemoteMetadataReadPolicy.initialContainerTailByteCount
    /// Tags with large embedded pictures; anything beyond this is not read.
    static let maximumTagBytes = 32 * 1_024 * 1_024

    struct Slices: Sendable, Equatable {
        let head: Data
        let tail: Data?
        let fileSize: Int64
    }

    /// nil when the file cannot be read (missing, disk unplugged) or is empty.
    static func readSlices(from url: URL, fileExtension: String) async -> Slices? {
        guard url.isFileURL, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd(), end > 0 else { return nil }
        let fileSize = Int64(clamping: end)
        let fetch: @Sendable (Int64, Int64) async throws -> Data = { offset, length in
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: Int(min(length, fileSize - offset))) ?? Data()
        }
        return try? await slices(fileSize: fileSize, fileExtension: fileExtension.lowercased(), fetch: fetch)
    }

    private static func slices(
        fileSize: Int64, fileExtension ext: String, fetch: @Sendable (Int64, Int64) async throws -> Data
    ) async throws -> Slices? {
        var head = try await fetch(0, min(fileSize, Int64(initialHeadBytes)))
        guard !head.isEmpty else { return nil }
        let strategy = RemoteMetadataInspectionPolicy.tailStrategy(fileExtension: ext, isExplicitReread: true)
        if strategy == .isoBaseMedia,
           let tags = try await ISOBaseMediaRangeReader.read(head: head, fileSize: fileSize, fetch: fetch) {
            return Slices(head: tags, tail: nil, fileSize: fileSize)
        }

        if let declared = EmbeddedTagMetadataParser.id3TagByteCount(in: head),
           declared > head.count, declared <= maximumTagBytes {
            head = try await extending(head, to: Int(min(fileSize, Int64(declared))), fetch: fetch)
        }
        while let wanted = EmbeddedTagMetadataParser.expandedHeadReadSize(
            fileSize: fileSize, currentData: head, fileExtension: ext
        ), wanted <= maximumTagBytes {
            let expanded = try await extending(head, to: wanted, fetch: fetch)
            guard expanded.count > head.count else { break }
            head = expanded
        }
        guard Int64(head.count) < fileSize else { return Slices(head: head, tail: nil, fileSize: fileSize) }

        if strategy == .dsfOffset, let offset = EmbeddedTagMetadataParser.dsfMetadataOffset(in: head),
           offset <= fileSize - 10 {
            let header = try await fetch(offset, 10)
            if let length = EmbeddedTagMetadataParser.id3TagByteCount(in: header), length <= maximumTagBytes {
                return Slices(head: head, tail: try await fetch(offset, Int64(length)), fileSize: fileSize)
            }
        }
        // WAV、AIFF、DFF 的标签块常在音频数据后面,前后都可能还有别的块:顺着块头找,只把标签块取回来。
        if let chunks = try await EmbeddedTagMetadataParser.waveMetadataFile(head: head, fileSize: fileSize, fetch: fetch) {
            return Slices(head: head, tail: chunks, fileSize: fileSize)
        }
        var tail = try await suffix(initialTailBytes, fileSize: fileSize, fetch: fetch)
        while let wanted = EmbeddedTagMetadataParser.expandedTailReadSize(
            fileSize: fileSize, currentData: tail, fileExtension: ext
        ), wanted <= maximumTagBytes {
            let expanded = try await suffix(wanted, fileSize: fileSize, fetch: fetch)
            guard expanded.count > tail.count else { break }
            tail = expanded
        }
        return Slices(head: head, tail: tail.isEmpty ? nil : tail, fileSize: fileSize)
    }

    private static func extending(
        _ head: Data, to byteCount: Int, fetch: (Int64, Int64) async throws -> Data
    ) async throws -> Data {
        try await RemoteMetadataReadPolicy.extendingHead(head, to: byteCount, fetch: fetch)
    }

    private static func suffix(
        _ byteCount: Int, fileSize: Int64, fetch: (Int64, Int64) async throws -> Data
    ) async throws -> Data {
        let length = min(fileSize, Int64(byteCount))
        return try await fetch(fileSize - length, length)
    }
}
