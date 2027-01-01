import Foundation
import PrimuseKit
@testable import Primuse

/// 记下每次写入、删除和改名的假连接器:不碰网络,`files` 是它假装有的文件。
actor Wave4RecordingConnector: MusicSourceConnector, MediaServerWritebackConnector, PathFileRenameConnector {
    let sourceID: String
    nonisolated let supportsSidecarWriting = true
    nonisolated let preferredDeleteBatchSize: Int

    private let writeFileError: (any Error)?
    private let embeddedWriteError: (any Error)?
    private let deleteError: (any Error)?
    /// 这个源上有哪些文件;nil 表示连不上,一列就报错。
    private let files: [String]?

    private(set) var writeFileCount = 0
    private(set) var embeddedWriteCount = 0
    private(set) var lastEmbeddedPath: String?
    private(set) var deleteFileSingleCount = 0
    private(set) var deleteFilesBatchCount = 0
    private(set) var mediaServerWriteCount = 0
    private(set) var renameMoveCount = 0
    private(set) var directoryMutationCount = 0

    var totalMutationCalls: Int {
        writeFileCount + embeddedWriteCount + deleteFileSingleCount + deleteFilesBatchCount
            + mediaServerWriteCount + renameMoveCount + directoryMutationCount
    }

    init(
        sourceID: String,
        preferredDeleteBatchSize: Int = 1,
        writeFileError: (any Error)? = nil,
        embeddedWriteError: (any Error)? = nil,
        deleteError: (any Error)? = nil,
        files: [String]? = []
    ) {
        self.files = files
        self.sourceID = sourceID
        self.preferredDeleteBatchSize = preferredDeleteBatchSize
        self.writeFileError = writeFileError
        self.embeddedWriteError = embeddedWriteError
        self.deleteError = deleteError
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        guard let files else { throw SourceError.connectionFailed("offline") }
        let inside = files.filter { ($0 as NSString).deletingLastPathComponent == path }
        guard path == "/" || files.isEmpty || !inside.isEmpty else { throw SourceError.fileNotFound(path) }
        return inside.map {
            RemoteFileItem(name: ($0 as NSString).lastPathComponent, path: $0, isDirectory: false, size: 1, modifiedDate: nil)
        }
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }

    func writeFile(data: Data, to path: String) async throws {
        writeFileCount += 1
        if let writeFileError { throw writeFileError }
    }

    func verifySidecarWrite(data: Data, at path: String) async throws {}

    private static let stubVerification = EmbeddedMetadataVerification(
        title: nil, artist: nil, albumTitle: nil, genre: nil,
        year: nil, trackNumber: nil, discNumber: nil, coverData: nil
    )

    func writeEmbeddedMetadata(
        original: Song, updated: Song, coverData: Data?, lyrics: EmbeddedLyricsEdit, writesTextTags: Bool
    ) async throws -> EmbeddedMetadataWritebackResult {
        lastEmbeddedPath = original.filePath
        embeddedWriteCount += 1
        if let embeddedWriteError { throw embeddedWriteError }
        return EmbeddedMetadataWritebackResult(
            fileSize: updated.fileSize, modifiedDate: Date(), revision: "rev",
            fileSHA256: "", verification: Self.stubVerification, filePath: updated.filePath
        )
    }

    func writeEmbeddedComment(_ comment: EmbeddedLyricsEdit, for song: Song) async throws -> EmbeddedMetadataWritebackResult {
        lastEmbeddedPath = song.filePath
        embeddedWriteCount += 1
        if let embeddedWriteError { throw embeddedWriteError }
        return EmbeddedMetadataWritebackResult(
            fileSize: song.fileSize, modifiedDate: Date(), revision: "rev",
            fileSHA256: "", verification: Self.stubVerification, filePath: song.filePath
        )
    }

    func writeEmbeddedPictures(_ edits: [String: Data], for song: Song) async throws -> EmbeddedMetadataWritebackResult {
        embeddedWriteCount += 1
        if let embeddedWriteError { throw embeddedWriteError }
        return EmbeddedMetadataWritebackResult(
            fileSize: song.fileSize, modifiedDate: Date(), revision: "rev",
            fileSHA256: "", verification: Self.stubVerification, filePath: song.filePath
        )
    }

    func writeEmbeddedAssets(
        original: Song, coverData: Data?, lyrics: EmbeddedLyricsEdit, policy: EmbeddedAssetWritePolicy
    ) async throws -> EmbeddedMetadataWritebackResult {
        embeddedWriteCount += 1
        if let embeddedWriteError { throw embeddedWriteError }
        return EmbeddedMetadataWritebackResult(
            fileSize: original.fileSize, modifiedDate: Date(), revision: "rev",
            fileSHA256: "", verification: Self.stubVerification, filePath: original.filePath
        )
    }

    func deleteFile(at path: String) async throws {
        deleteFileSingleCount += 1
        if let deleteError { throw deleteError }
    }

    func deleteFiles(at paths: [String]) async throws {
        deleteFilesBatchCount += 1
        if let deleteError { throw deleteError }
    }

    func writeScrapedMetadata(
        original: Song, updated: Song, coverData: Data?, lyricsLines: [LyricLine]?, lyricsContent: String?
    ) async -> MediaServerWritebackResult {
        mediaServerWriteCount += 1
        return MediaServerWritebackResult()
    }

    func removeLyrics(for song: Song) async -> MediaServerWritebackResult {
        mediaServerWriteCount += 1
        return MediaServerWritebackResult()
    }

    func canMutateDirectories() async -> Bool { true }
    func renameDirectory(at path: String, to newPath: String) async throws { directoryMutationCount += 1 }
    func moveItem(at path: String, to newPath: String, isDirectory: Bool) async throws { directoryMutationCount += 1 }
    func deleteDirectory(at path: String) async throws { directoryMutationCount += 1 }

    // PathFileRenameConnector / EmbeddedMetadataWritebackAdapter
    func metadataWritebackState(for path: String) async throws -> EmbeddedMetadataRemoteFileState {
        EmbeddedMetadataRemoteFileState(fileSize: 100, modifiedDate: Date(), revision: "rev", replacementToken: "etag")
    }
    func downloadMetadataFile(at path: String, expected: EmbeddedMetadataRemoteFileState) async throws -> URL {
        throw SourceError.fileNotFound(path)
    }
    func replaceMetadataFile(at path: String, with localURL: URL, expected: EmbeddedMetadataRemoteFileState) async throws {}
    func invalidateMetadataWritebackCache(for path: String) async {}
    func moveFileWithoutReplacing(from: String, to: String, expected: EmbeddedMetadataRemoteFileState) async throws {
        renameMoveCount += 1
    }
}
