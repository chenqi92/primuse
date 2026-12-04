import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 一个读不了的子文件夹（SMB 空回执、换新会话又是空回执）、一个绕回上级的文件夹，都不能拖住整次扫描：跳过它、
/// 接着往下扫，扫描能扫完；读不了的那个下面已经在曲库里的照旧留着。选中的根本身读不了照旧算这次扫描失败。
final class ConnectorScannerUnreadableFolderTests: XCTestCase {
    private func scan(
        _ connector: UnreadableFolderConnector,
        existing: [Song] = []
    ) async throws -> (songs: [Song], pending: [String], skipped: Int) {
        let scanner = ConnectorScanner(connector: connector, sourceID: connector.sourceID)
        var songs: [Song] = []
        var pending: [String] = []
        for try await update in await scanner.scan(directories: ["/Music"], existingSongs: existing) {
            if update.carriesFullSnapshot { songs = update.songs }
            if let state = update.resumeState { pending = state.pendingDirectories }
        }
        return (songs, pending, await scanner.skippedUnreadableDirectoryCount)
    }

    func testUnreadableChildFolderIsSkippedAndTheScanFinishes() async throws {
        let connector = UnreadableFolderConnector(unreadable: ["/Music/B"])
        let kept = Song(id: "old-b", title: "B1", fileFormat: .flac, filePath: "/Music/B/B1.flac",
                        sourceID: connector.sourceID)
        let result = try await scan(connector, existing: [kept])
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(Set(result.songs.map(\.filePath)), ["/Music/A/A1.flac", "/Music/C/C1.flac", "/Music/B/B1.flac"])
        XCTAssertTrue(result.pending.isEmpty, "the skipped folder must not stay queued for an endless resume")
        let listed = await connector.listed
        XCTAssertEqual(listed.filter { $0 == "/Music/B" }.count, 1, "the unreadable folder is asked once per scan")
    }

    func testUnreadableSelectedRootStillFailsTheScan() async throws {
        let connector = UnreadableFolderConnector(unreadable: ["/Music"])
        do {
            _ = try await scan(connector)
            XCTFail("a selected root that cannot be read must fail the scan")
        } catch is RemoteLocationUnreadableError {
        }
    }

    func testAFolderThatLinksBackIntoTheTreeDoesNotRecurseForever() async throws {
        let connector = LoopingFolderConnector()
        let scanner = ConnectorScanner(connector: connector, sourceID: connector.sourceID)
        var songs: [Song] = []
        for try await update in await scanner.scan(directories: ["/Music"]) where update.carriesFullSnapshot {
            songs = update.songs
        }
        let listed = await connector.listed
        // 「link」指回 /Music：走到第三层重复就停下，扫描能扫完。
        XCTAssertLessThanOrEqual(listed.count, 4)
        XCTAssertFalse(listed.contains("/Music/link/link/link"))
        XCTAssertTrue(songs.contains { $0.filePath == "/Music/A.flac" })
    }
}

/// 「/Music/link」是指回 /Music 的链接：服务端把它当普通文件夹给出来，列出来的东西和 /Music 一样。
private actor LoopingFolderConnector: MusicSourceConnector {
    nonisolated let sourceID = "looping-folder-" + UUID().uuidString
    private(set) var listed: [String] = []
    func connect() async throws { }
    func disconnect() async { }
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        listed.append(path)
        guard listed.count < 50 else { throw SourceError.connectionFailed("runaway") }
        return [
            RemoteFileItem(name: "A.flac", path: "\(path)/A.flac", isDirectory: false, size: 1_000_000,
                           modifiedDate: Date(timeIntervalSince1970: 1_761_819_630), parentPath: path),
            RemoteFileItem(name: "link", path: "\(path)/link", isDirectory: true, size: 0, modifiedDate: nil),
        ]
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

private actor UnreadableFolderConnector: MusicSourceConnector {
    nonisolated let sourceID = "unreadable-folder-" + UUID().uuidString
    private let unreadable: Set<String>
    private(set) var listed: [String] = []
    init(unreadable: Set<String>) { self.unreadable = unreadable }
    func connect() async throws { }
    func disconnect() async { }
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        listed.append(path)
        if unreadable.contains(path) { throw RemoteLocationUnreadableError(path: path, operation: "list") }
        if path == "/Music" {
            return ["A", "B", "C"].map {
                RemoteFileItem(name: $0, path: "/Music/\($0)", isDirectory: true, size: 0, modifiedDate: nil)
            }
        }
        let name = (path as NSString).lastPathComponent
        return [RemoteFileItem(name: "\(name)1.flac", path: "\(path)/\(name)1.flac", isDirectory: false,
                               size: 1_000_000, modifiedDate: Date(timeIntervalSince1970: 1_761_819_630), parentPath: path)]
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}
