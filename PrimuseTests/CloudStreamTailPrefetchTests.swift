import AVFoundation
import Foundation
import PrimuseKit
import SFBAudioEngine
import XCTest
@testable import Primuse

/// 解码器打开 mp3 时要读文件尾(ID3v1):数据源一建好就并行拉最后一块,不等文件头读完再串行去拉。
/// 播客 CDN 上头尾各要好几秒,串着就是起播十秒多(PM-6DZ78X:头 4.74 秒、尾 5.94 秒)。
final class CloudStreamTailPrefetchTests: XCTestCase {
    func testMP3StreamFetchesOnlyItsLastChunkAsSoonAsTheSourceIsCreated() async throws {
        let (connector, tailStart, _) = try makeStream(format: .mp3, fileExtension: "mp3")
        let deadline = Date().addingTimeInterval(3)
        var offsets = connector.offsets()
        while !offsets.contains(tailStart), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
            offsets = connector.offsets()
        }
        XCTAssertEqual(offsets, [tailStart], "the last chunk is requested before anything reads the head")
    }

    func testFLACStreamDoesNotFetchItsTailUpFront() async throws {
        let (connector, _, _) = try makeStream(format: .flac, fileExtension: "flac")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(connector.offsets(), [], "formats that do not read the tail on open fetch nothing until read")
    }

    func testExternalBridgeMP3StreamSkipsTailPrefetch() async throws {
        let (connector, _, _) = try makeStream(
            format: .mp3,
            fileExtension: "mp3",
            songID: "subsonic:tr_1BGPAFjhIWzIKti7PSQb3L",
            filePath: "tr_1BGPAFjhIWzIKti7PSQb3L.mp3",
            isExternal: true
        )
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(connector.offsets(), [], "external single-stream transcode sources must not open a tail Range probe")
    }

    func testCancelledSessionRejectsRepeatedDecoderAndRandomReadsWithoutFetching() throws {
        let (connector, _, input) = try makeStream(format: .ogg, fileExtension: "ogg")
        try input.open()
        defer { try? input.close() }
        CloudPlaybackSource.cancelSessions(sourceID: connector.sourceID)
        XCTAssertThrowsError(try input.readData(atOffset: 0, length: 1))
        let cancelled = try XCTUnwrap(input.lastReadError) as NSError
        XCTAssertEqual(cancelled.domain, NSPOSIXErrorDomain)
        XCTAssertEqual(cancelled.code, Int(ECANCELED))
        var byte: UInt8 = 0
        for _ in 0..<32 {
            XCTAssertThrowsError(try input.read(&byte, length: 1)) { error in
                XCTAssertTrue(error as NSError === cancelled)
            }
        }
        XCTAssertTrue(connector.offsets().isEmpty)
    }

    func testVorbisOpenStopsOnFirstFailedTailRead() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).ogg")
        defer { try? FileManager.default.removeItem(at: url) }
        let encoder = try SFBAudioEngine.AudioEncoder(url: url, encoderName: .oggVorbis)
        try encoder.setSourceFormat(XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)))
        try encoder.openReturningError()
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: encoder.processingFormat, frameCapacity: 4096))
        buffer.frameLength = buffer.frameCapacity
        try XCTUnwrap(buffer.floatChannelData)[0].update(repeating: 0, count: Int(buffer.frameLength))
        try encoder.encode(from: buffer)
        try encoder.finish()
        try encoder.close()
        let bytes = try Data(contentsOf: url)

        let cancelled = NSError(domain: NSPOSIXErrorDomain, code: Int(ECANCELED))
        for failure in [cancelled, URLError(.timedOut) as NSError, nil] {
            var readHead = false
            var failures = 0
            let input = CloudInputSourceObjC(url: url, totalLength: Int64(bytes.count)) { offset, length, error in
                // A small file's backwards page search starts at zero again.
                // Restore real bytes after four failures so a regression cannot spin forever.
                if let failure, offset == 0, readHead, failures < 4 {
                    failures += 1
                    error?.pointee = failure
                    return nil
                }
                readHead = true
                return bytes.subdata(in: Int(offset)..<Int(offset + length))
            }
            let decoder = try SFBAudioEngine.AudioDecoder(inputSource: input, decoderName: .oggVorbis)
            defer { try? decoder.close() }
            if let failure {
                XCTAssertThrowsError(try decoder.open())
                XCTAssertEqual(failures, 1)
                XCTAssertTrue(input.lastReadError as NSError? === failure)
            } else {
                try decoder.open()
                XCTAssertEqual(decoder.length, AVAudioFramePosition(buffer.frameLength))
                XCTAssertNil(input.lastReadError)
            }
        }
    }

    private func makeStream(
        format: AudioFormat,
        fileExtension: String,
        songID: String? = nil,
        filePath: String? = nil,
        isExternal: Bool = false
    ) throws -> (TailRecordingConnector, Int64, CloudInputSourceObjC) {
        let sourceID = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tail-\(sourceID)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let chunk: Int64 = 256 * 1024
        let total = chunk * 5 + 777
        let connector = TailRecordingConnector(sourceID: sourceID)
        addTeardownBlock {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: directory)
        }
        var song = Song(id: songID ?? sourceID, title: "Tail", fileFormat: format,
                        filePath: filePath ?? "/episode.\(fileExtension)", sourceID: sourceID, fileSize: total)
        song.isExternal = isExternal
        let input = CloudPlaybackSource.makeInputSource(
            song: song, totalLength: total, connector: connector,
            cacheURL: directory.appendingPathComponent("episode.\(fileExtension)"),
            streamEpoch: CloudPlaybackSource.streamEpochTicket(sourceID: sourceID),
            chunkBytes: chunk
        )
        return (connector, (total - 1) / chunk * chunk, try XCTUnwrap(input as? CloudInputSourceObjC))
    }
}

private final class TailRecordingConnector: MusicSourceConnector, @unchecked Sendable {
    let sourceID: String
    private let lock = NSLock()
    private var requested: [Int64] = []

    init(sourceID: String) {
        self.sourceID = sourceID
    }

    func offsets() -> [Int64] {
        lock.withLock { requested }
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func fetchRange(path: String, offset: Int64, length: Int64, priority: RangeFetchPriority) async throws -> Data {
        lock.withLock { requested.append(offset) }
        return Data(count: Int(max(0, length)))
    }
}
