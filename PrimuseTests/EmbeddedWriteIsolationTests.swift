import AVFoundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 写标签进用户音频文件的两条底线：一首歌的扩展标签（备注、心情等）只进它自己的文件，
/// 同时进行的别的写入读不到；写入或核对失败时文件还是原来的字节。
final class EmbeddedWriteIsolationTests: XCTestCase {
    private struct Reference: Encodable {
        let virtualPathComponent: String
        let bookmarkData: Data
        let isDirectory: Bool
    }

    private struct InjectedFailure: Error {}

    private var directory: URL!
    private var sourceIDs: [String] = []

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmbeddedWriteIsolation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for id in sourceIDs { LocalBookmarkStore.remove(sourceID: id) }
        try? FileManager.default.removeItem(at: directory)
    }

    // 静态帮手：主线程上的测试调用它们时不必把测试对象本身送过去。
    private static func makeTaggedM4A(in directory: URL, named name: String, title: String) async throws -> URL {
        let url = directory.appendingPathComponent(name)
        // 文件要在这个块结束时关掉，moov 才写完整，后面的写入器才读得了。
        do {
            let file = try AVAudioFile(
                forWriting: url,
                settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44_100.0,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 128_000,
                ],
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            let frames: AVAudioFrameCount = 22_050
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
            buffer.frameLength = frames
            try file.write(from: buffer)
        }
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            EmbeddedMetadataEdits(
                tags: .init(title: title, artist: "Artist", albumTitle: "Album",
                            genre: "Pop", year: 2001, trackNumber: 1, discNumber: nil),
                coverData: nil,
                lyrics: .keep
            ),
            to: url
        )
        return url
    }

    /// 只选了这个文件的本机音乐源，写回走和标签编辑器一样的整文件事务。
    private func makeSource(for file: URL) throws -> (source: LocalFileSource, sourceID: String) {
        let sourceID = UUID().uuidString
        sourceIDs.append(sourceID)
        let reference = Reference(
            virtualPathComponent: file.lastPathComponent,
            bookmarkData: try file.bookmarkData(options: .minimalBookmark),
            isDirectory: false
        )
        UserDefaults.standard.set(
            try JSONEncoder().encode([reference]), forKey: "primuse.localBookmarks.v1." + sourceID
        )
        return (LocalFileSource(sourceID: sourceID, basePath: file), sourceID)
    }

    private static func songRow(
        _ source: LocalFileSource, sourceID: String, file: URL, title: String
    ) async throws -> Song {
        let path = "/" + file.lastPathComponent
        let state = try await source.metadataWritebackState(for: path)
        var song = Song(id: UUID().uuidString, title: title, fileFormat: .m4a, filePath: path, sourceID: sourceID)
        song.artistName = "Artist"
        song.albumTitle = "Album"
        song.genre = "Pop"
        song.year = 2001
        song.trackNumber = 1
        song.fileSize = state.fileSize
        song.lastModified = state.modifiedDate
        song.revision = state.revision
        return song
    }

    /// 一次保存：和标签编辑器一样先把扩展标签放进这次调用，再写回。
    private static func save(
        _ source: LocalFileSource, original: Song, newTitle: String,
        extended: EmbeddedMetadataEdits.ExtendedTagEdits?
    ) async -> TagMetadataWritebackReport {
        var edited = original
        edited.title = newTitle
        guard let extended else {
            return await TagMetadataWritebackCoordinator.write(
                mode: .embedded, connector: source, original: original, updated: edited, coverData: nil
            )
        }
        return await EmbeddedExtendedTagScope.run(extended) {
            await TagMetadataWritebackCoordinator.write(
                mode: .embedded, connector: source, original: original, updated: edited, coverData: nil
            )
        }
    }

    func testConcurrentSavesKeepEachSongsExtendedTagsInItsOwnFile() async throws {
        let fileA = try await Self.makeTaggedM4A(in: directory, named: "A.m4a", title: "A")
        let fileB = try await Self.makeTaggedM4A(in: directory, named: "B.m4a", title: "B")
        let fileC = try await Self.makeTaggedM4A(in: directory, named: "C.m4a", title: "C")
        let (sourceA, idA) = try makeSource(for: fileA)
        let (sourceB, idB) = try makeSource(for: fileB)
        let (sourceC, idC) = try makeSource(for: fileC)
        let songA = try await Self.songRow(sourceA, sourceID: idA, file: fileA, title: "A")
        let songB = try await Self.songRow(sourceB, sourceID: idB, file: fileB, title: "B")
        let songC = try await Self.songRow(sourceC, sourceID: idC, file: fileC, title: "C")

        var extA = EmbeddedMetadataEdits.ExtendedTagEdits()
        extA.mood = .set("Calm"); extA.composer = .set("Composer A")
        var extB = EmbeddedMetadataEdits.ExtendedTagEdits()
        extB.mood = .set("Angry"); extB.composer = .set("Composer B")

        // C 是没有扩展标签的写入（批量编辑、刮削写回就是这样），和 A、B 同时进行。
        async let reportA = Self.save(sourceA, original: songA, newTitle: "A2", extended: extA)
        async let reportB = Self.save(sourceB, original: songB, newTitle: "B2", extended: extB)
        async let reportC = Self.save(sourceC, original: songC, newTitle: "C2", extended: nil)
        let reports = await [reportA, reportB, reportC]
        for report in reports { XCTAssertTrue(report.remoteMutationOccurred, report.issueMessage ?? "") }

        let tagsA = try EmbeddedMetadataWriter.currentTags(at: fileA)
        let tagsB = try EmbeddedMetadataWriter.currentTags(at: fileB)
        let tagsC = try EmbeddedMetadataWriter.currentTags(at: fileC)
        XCTAssertEqual(tagsA.title, "A2")
        XCTAssertEqual(tagsA.mood, "Calm")
        XCTAssertEqual(tagsA.composer, "Composer A")
        XCTAssertEqual(tagsB.title, "B2")
        XCTAssertEqual(tagsB.mood, "Angry")
        XCTAssertEqual(tagsB.composer, "Composer B")
        XCTAssertEqual(tagsC.title, "C2")
        XCTAssertNil(tagsC.mood, "A write that staged nothing must not pick up another song's tags")
        XCTAssertNil(tagsC.composer)
    }

    func testExtendedScopeBelongsToTheCallThatSetIt() async throws {
        XCTAssertNil(EmbeddedExtendedTagScope.current)
        let extA = EmbeddedMetadataEdits.ExtendedTagEdits(mood: .set("A"))
        let extB = EmbeddedMetadataEdits.ExtendedTagEdits(mood: .set("B"))
        let seen = await withTaskGroup(of: [EmbeddedMetadataEdits.ExtendedTagEdits?].self) { group in
            group.addTask {
                await EmbeddedExtendedTagScope.run(extA) {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    return [EmbeddedExtendedTagScope.current]
                }
            }
            group.addTask {
                await EmbeddedExtendedTagScope.run(extB) { [EmbeddedExtendedTagScope.current] }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 10_000_000)
                return [EmbeddedExtendedTagScope.current]
            }
            var all: [[EmbeddedMetadataEdits.ExtendedTagEdits?]] = []
            for await value in group { all.append(value) }
            return all.flatMap { $0 }
        }
        XCTAssertEqual(seen.filter { $0 == extA }.count, 1)
        XCTAssertEqual(seen.filter { $0 == extB }.count, 1)
        XCTAssertEqual(seen.filter { $0 == nil }.count, 1, "A task that set nothing sees nothing")
        XCTAssertNil(EmbeddedExtendedTagScope.current, "The value is gone once the call has returned")
        let empty = await EmbeddedExtendedTagScope.run(.init()) { EmbeddedExtendedTagScope.current }
        XCTAssertNil(empty, "An edit with no changes stages nothing")
    }

    private func backupLeftovers() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.contains("backup") }
    }

    func testFailedVerificationLeavesTheOriginalBytes() async throws {
        let file = try await Self.makeTaggedM4A(in: directory, named: "Song.m4a", title: "Song")
        let before = try Data(contentsOf: file)
        var ext = EmbeddedMetadataEdits.ExtendedTagEdits()
        ext.mood = .set("Calm")
        let edits = EmbeddedMetadataEdits(
            tags: .init(title: "Edited", artist: "Other", albumTitle: "Album",
                        genre: "Jazz", year: 2010, trackNumber: 2, discNumber: nil),
            coverData: nil,
            lyrics: .set("[00:01.00]Words"),
            extended: ext
        )
        do {
            _ = try await EmbeddedMetadataWriter.writeAndVerify(edits, to: file) { url in
                // 此刻文件已经按新标签改写完；核对失败时必须整份放回。
                XCTAssertNotEqual(try Data(contentsOf: url), before)
                throw InjectedFailure()
            }
            XCTFail("The injected failure must surface")
        } catch is InjectedFailure {
        }
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(try EmbeddedMetadataWriter.currentTags(at: file).title, "Song")
        XCTAssertEqual(try backupLeftovers(), [], "The backup is removed once the file is back")
    }

    func testFailedWriteBeforeAnythingChangedLeavesTheFileAlone() async throws {
        let file = try await Self.makeTaggedM4A(in: directory, named: "Song.m4a", title: "Song")
        let before = try Data(contentsOf: file)
        let identity = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int
        // 图片集改动不能和标签改动一起：写入器在动文件之前就拒绝。
        let edits = EmbeddedMetadataEdits(
            tags: .init(title: "Edited", artist: nil, albumTitle: nil, genre: nil,
                        year: nil, trackNumber: nil, discNumber: nil),
            coverData: nil, lyrics: .keep, pictureEdits: ["x": Data([1])]
        )
        do {
            _ = try await EmbeddedMetadataWriter.writeAndVerify(edits, to: file)
            XCTFail("Mixed edits must be refused")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int, identity,
                       "A file nothing touched is not replaced by its backup")
        XCTAssertEqual(try backupLeftovers(), [])
    }

    func testSuccessfulWriteKeepsTheEditsAndLeavesNoBackup() async throws {
        let file = try await Self.makeTaggedM4A(in: directory, named: "Song.m4a", title: "Song")
        var ext = EmbeddedMetadataEdits.ExtendedTagEdits()
        ext.mood = .set("Calm")
        _ = try await EmbeddedMetadataWriter.writeAndVerify(
            EmbeddedMetadataEdits(
                tags: .init(title: "Edited", artist: "Artist", albumTitle: "Album",
                            genre: "Pop", year: 2001, trackNumber: 1, discNumber: nil),
                coverData: nil, lyrics: .keep, extended: ext
            ),
            to: file
        )
        let tags = try EmbeddedMetadataWriter.currentTags(at: file)
        XCTAssertEqual(tags.title, "Edited")
        XCTAssertEqual(tags.mood, "Calm")
        XCTAssertEqual(try backupLeftovers(), [])
    }

    /// 文件的标签结构写不了(REQ-228):修改只存在 Primuse,标成不重试,不进补写清单,说明只说一次。
    func testUnsupportedTagLayoutIsKeptLocallyWithoutRetrying() async {
        let original = Song(id: UUID().uuidString, title: "Original", fileFormat: .flac,
                            filePath: "/Music/song.flac", sourceID: "layout-fixture")
        var edited = original
        edited.title = "Edited"
        edited.artistName = "Someone"
        let failures: [any Error] = [
            OrderedTagContainer.Failure.unsupportedLayout(check: "flac.signature"),
            EmbeddedTagLayoutUnsupportedError(OrderedTagContainer.Failure.unsupportedLayout(check: "mp4.fragmented"))!,
        ]
        for error in failures {
            let report = await TagMetadataWritebackCoordinator.write(
                mode: .embedded, connector: LayoutRejectingConnector(error: error),
                original: original, updated: edited, coverData: nil
            )
            XCTAssertFalse(report.embeddedWriteFailed, "\(error)")
            XCTAssertFalse(report.remoteMutationOccurred)
            XCTAssertEqual(report.updatedSong.title, "Edited")
            XCTAssertTrue(report.keepOutcome.isLocalOnly)
            XCTAssertFalse(report.keepOutcome.canRetry, "A structural failure fails the same way every time")
            XCTAssertEqual(report.issueMessage, String(localized: "metadata_writeback_error_unsupported_tag_layout"))
            XCTAssertFalse(BatchTagEditService.written(from: report).canRetry)
        }
        XCTAssertEqual(EmbeddedTagLayoutUnsupportedError(OrderedTagContainer.Failure.unsupportedLayout(check: "id3.padding"))?.check,
                       "id3.padding")
        XCTAssertNil(EmbeddedTagLayoutUnsupportedError(OrderedTagContainer.Failure.invalidEntry))
        XCTAssertNil(EmbeddedTagLayoutUnsupportedError(URLError(.timedOut)))
    }
}

/// 写嵌入标签时抛出给定的错误。
private actor LayoutRejectingConnector: MusicSourceConnector {
    nonisolated let sourceID = "layout-fixture"
    let error: any Error
    init(error: any Error) { self.error = error }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    func writeEmbeddedMetadata(original: Song, updated: Song, coverData: Data?, lyrics: EmbeddedLyricsEdit,
                               writesTextTags: Bool) async throws -> EmbeddedMetadataWritebackResult {
        throw error
    }
}
