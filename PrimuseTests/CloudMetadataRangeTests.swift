import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

final class CloudMetadataRangeTests: XCTestCase {
    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int] = []
        func append(_ count: Int) { lock.withLock { values.append(count) } }
        var reports: [Int] { lock.withLock { values } }
    }

    func testSessionInvalidationBeforeReaderRegistrationCompletesBothReaders() async throws {
        let session = URLSession(configuration: .ephemeral)
        let request = URLRequest(url: URL(string: "https://media.invalid/")!)
        let dataTask = session.dataTask(with: request)
        let fileTask = session.dataTask(with: request)
        let data = BoundedDataTaskDelegate(maxBytes: 4, policy: .complete, progress: nil)
        let file = BoundedDownloadTaskDelegate(
            handle: .nullDevice, maximumRangedBodyBytes: 4, wholeResponsePrefixLimit: nil, progress: nil
        )
        dataTask.delegate = data
        session.invalidateAndCancel()
        for _ in 0..<200 where dataTask.state != .completed || fileTask.state != .completed {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(dataTask.state, .completed)
        XCTAssertEqual(fileTask.state, .completed)

        let completed = expectation(description: "Both readers observe cancellation")
        completed.expectedFulfillmentCount = 2
        Task {
            defer { completed.fulfill() }
            do {
                _ = try await withCheckedThrowingContinuation { data.start(task: dataTask, continuation: $0) }
                XCTFail("Cancelled task returned data")
            } catch { XCTAssertTrue(error is CancellationError) }
        }
        Task {
            defer { completed.fulfill() }
            do {
                _ = try await withCheckedThrowingContinuation { file.start(task: fileTask, continuation: $0) }
                XCTFail("Cancelled task returned a file")
            } catch { XCTAssertTrue(error is CancellationError) }
        }
        await fulfillment(of: [completed], timeout: 2)
    }

    func testOverlongPartialResponseOnlyReportsAndReturnsTheRequestedPrefix() async throws {
        let payload = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0) })
        let server = try LocalCloudServer(response: .init(status: 206, body: payload))
        let url = try await server.start()
        defer { server.stop() }
        let progress = Progress()
        let data = try await TrustedHTTPTransport.DownloadProgress.$observer.withValue({ progress.append($0) }) {
            try await CloudDriveHelper(sourceID: UUID().uuidString).rangeRequest(url: url, offset: 500, length: 32_775)
        }
        XCTAssertEqual(data, payload.prefix(32_775))
        XCTAssertEqual(progress.reports, [0, 16_384, 16_384, 7])
        XCTAssertTrue(server.requestHeaders.lowercased().contains("range: bytes=500-33274"))
    }

    func testCompleteBodyLimitStillRejectsOversizeAndCloudAcceptsShortReads() async throws {
        let payload = Data(1...8)
        let server = try LocalCloudServer(response: .init(status: 206, body: payload))
        let url = try await server.start()
        defer { server.stop() }
        let bytes = try await CloudDriveHelper(sourceID: UUID().uuidString).rangeRequest(url: url, offset: -12, length: 12)
        XCTAssertEqual(bytes, payload)
        XCTAssertTrue(server.requestHeaders.lowercased().contains("range: bytes=-12"))
        do {
            _ = try await TrustedHTTPTransport.boundedSessionData(for: URLRequest(url: url), session: .shared, maxBytes: 4)
            XCTFail("Truncated JSON or metadata must never be returned as a complete response")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .dataLengthExceedsMaximum)
        }
    }

    func testIgnoredRangeAndExpiredTokenDoNotWaitForTheRestOfTheBody() async throws {
        for status in [200, 401] {
            // Without a MIME type URLSession can buffer the entire small body to identify its format.
            let server = try LocalCloudServer(response: .init(
                status: status, headers: ["Content-Type": "application/octet-stream"], body: Data(count: 200)
            ), bodyChunkDelay: 0.1)
            let url = try await server.start()
            defer { server.stop() }
            do {
                _ = try await CloudDriveHelper(sourceID: UUID().uuidString).rangeRequest(
                    url: url, offset: 500, length: 1, timeoutSeconds: 2, resourceTimeoutSeconds: 5
                )
                XCTFail("Only a partial response can satisfy the read")
            } catch CloudDriveError.apiError(let code, _) {
                XCTAssertEqual(code, status)
            }
            XCTAssertEqual(server.requestCount, 1)
        }
    }

    func testCancellingAnIncompleteBodyNeverReturnsPartialSuccess() async throws {
        let server = try LocalCloudServer(response: .init(
            status: 206, headers: ["Content-Type": "application/octet-stream"], body: Data(count: 200)
        ), bodyChunkDelay: 0.1)
        let url = try await server.start()
        defer { server.stop() }
        let progress = Progress()
        let task = Task {
            try await TrustedHTTPTransport.DownloadProgress.$observer.withValue({ progress.append($0) }) {
                try await CloudDriveHelper(sourceID: UUID().uuidString).rangeRequest(url: url, offset: 0, length: 200)
            }
        }
        for _ in 0..<500 where progress.reports.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancellation must not return a partial body")
        } catch is CancellationError {
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cancelled)
        }
        XCTAssertEqual(progress.reports, [0])
    }

    func testOptionalDeadlineIsSharedAndDoesNotReplaceTheRequiredReadBudget() async throws {
        let expired = ContinuousClock.now.advanced(by: .seconds(-41))
        for (local, manual, optional) in [(false, false, false), (true, false, true), (false, true, true)] {
            let budget = MetadataBackfillService.OptionalRangeDeadline(
                directFile: local, explicitReread: manual, songTimeout: 45, start: expired
            )
            let result = try await budget.fetch(optional: optional) { Data([9]) }
            XCTAssertEqual(result, Data([9]))
        }
        let budget = MetadataBackfillService.OptionalRangeDeadline(
            directFile: false, explicitReread: false, songTimeout: 45, start: .now.advanced(by: .milliseconds(-39_700))
        )
        let reads = CloudTestCounter()
        for _ in 0..<2 {
            do {
                _ = try await budget.fetch(optional: true) {
                    reads.increment()
                    try await Task.sleep(for: .seconds(3))
                    return Data([8])
                }
                XCTFail("Optional reads must finish before the song deadline")
            } catch is MetadataBackfillService.OptionalRangeTimedOut {}
        }
        XCTAssertEqual(reads.value, 1)
    }

    func testOptionalDeadlinePreservesProviderFailures() async throws {
        let budget = MetadataBackfillService.OptionalRangeDeadline(directFile: false, explicitReread: false, songTimeout: 45)
        do {
            _ = try await budget.fetch(optional: true) { throw CloudDriveError.rateLimited }
            XCTFail("A provider cooldown is not a probe timeout")
        } catch CloudDriveError.rateLimited {}
    }

    @MainActor
    func testAutomaticBackfillKeepsCompleteTagsWhenOnlyTheFLACPictureTimesOut() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = MusicSource(id: UUID().uuidString, name: "Archive", type: .drime)
        let connector = SlowArtworkConnector(sourceID: source.id)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        let song = Song(id: UUID().uuidString, title: "Track 01", duration: 0, fileFormat: .flac, filePath: "42",
                        sourceID: source.id, fileSize: 2_000_000)
        library.addSongs([song], affectedSourceIDs: [source.id])
        await library.waitForPendingIndex()
        let defaults = UserDefaults.standard
        let key = MetadataBackfillExecutionPolicy.readingModeDefaultsKey
        let previousMode = defaults.object(forKey: key)
        defaults.set(MetadataReadingMode.automatic.rawValue, forKey: key)
        defer { defaults.set(previousMode, forKey: key) }
        let worker = MetadataBackfillService(
            library: library, sourceManager: manager, backfillableSourceIDs: { [source.id] },
            offlineReadableSourceIDs: { [source.id] }, storageDirectory: directory.appendingPathComponent("backfill")
        )
        worker.refreshStatusSnapshot()
        worker.start()
        await worker.waitUntilIdle()
        await library.waitForPendingIndex()
        let stored = library.song(id: song.id)
        worker.refreshStatusSnapshot()
        XCTAssertEqual(worker.remainingCount(forSource: source.id), 0)
        XCTAssertTrue(worker.needsPlaybackTagRead(songID: song.id, expectedSourceID: source.id))
        worker.stop()
        await worker.maintenance.flushNow()
        await library.waitForCatalogMirror()
        await library.stopCatalogMirror()
        library.catalogHost?.mirror.caughtUpCatalog?.close()
        let result = try XCTUnwrap(stored)
        XCTAssertEqual(result.title, "Glass pier")
        XCTAssertEqual(result.artistName, "Paper Lanterns")
        XCTAssertEqual(result.duration, 10, accuracy: 0.01)
        XCTAssertNil(result.coverArtFileName)
        let requests = await connector.requests
        XCTAssertEqual(requests, [0, Int64(RemoteMetadataReadPolicy.initialHeadByteCount)])
    }
}

private actor SlowArtworkConnector: MusicSourceConnector {
    let sourceID: String
    private(set) var requests: [Int64] = []

    init(sourceID: String) { self.sourceID = sourceID }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw URLError(.unsupportedURL) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { throw URLError(.unsupportedURL) }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        requests.append(offset)
        guard offset == 0 else { throw URLError(.timedOut) }
        // 44.1 kHz, stereo, 16 bit, ten seconds. A final 512 KiB picture extends beyond the prefix.
        var head = Data("fLaC".utf8) + Data([0, 0, 0, 34, 16, 0, 16, 0]) + Data(count: 6)
        head += Data([0x0a, 0xc4, 0x42, 0xf0, 0, 6, 0xba, 0xa8]) + Data(count: 16)
        let fields = ["TITLE=Glass pier", "ARTIST=Paper Lanterns", "ALBUM=Harbor", "ALBUMARTIST=Paper Lanterns"]
        var tags = Data([0, 0, 0, 0, UInt8(fields.count), 0, 0, 0])
        for field in fields { tags += Data([UInt8(field.utf8.count), 0, 0, 0]) + Data(field.utf8) }
        head += Data([4, 0, 0, UInt8(tags.count)]) + tags + Data([0x86, 8, 0, 0, 0, 0, 0, 3])
        return head + Data(count: Int(length) - head.count)
    }
}

final class DrimeEntryLookupTests: XCTestCase {
    private let song = #"{"id":42,"name":"Sky.flac","parent_id":82,"type":"file"}"#

    private func parent(_ request: URLRequest) -> String? {
        URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "parentIds" }?.value
    }

    func testLooksUpOnlyIndexedParentAndStopsOnMatchingPage() async throws {
        let item = SourceSyncIndexedItem(stableKey: "42", path: "42", parentPath: "82", isDirectory: false,
                                         size: 200, modifiedDate: nil, revision: nil)
        let index = SourceSyncIndex(["42": item])
        let fixture = CloudHTTPFixture(responses: [
            .init(status: 200, body: Data(#"{"data":[\#(song)],"current_page":1,"last_page":20}"#.utf8))
        ])
        let session = fixture.session()
        defer { session.invalidateAndCancel(); fixture.remove() }
        let source = DrimeSource(sourceID: "music", session: session, parentLookup: { sourceID, id in
            XCTAssertEqual(sourceID, "music")
            return DrimeSource.indexedParent(of: id, in: index)
        }, tokenProvider: { "fixture" })
        for _ in 0..<2 {
            let name = try await source.displayName(for: "42")
            XCTAssertEqual(name, "Sky.flac")
        }
        XCTAssertEqual(fixture.requests.map(parent), ["82"])
    }

    func testStaleParentsFallBackToListingsAndFindMovedSong() async throws {
        for status in [200, 404] {
            let fixture = CloudHTTPFixture(responses: [
                .init(status: status, body: Data(#"{"data":[]}"#.utf8)),
                .init(status: 200, body: Data(#"{"data":[{"id":82,"name":"Moved","type":"folder"}]}"#.utf8)),
                .init(status: 200, body: Data(#"{"data":[\#(song)]}"#.utf8))
            ])
            let session = fixture.session()
            defer { session.invalidateAndCancel(); fixture.remove() }
            let source = DrimeSource(sourceID: UUID().uuidString, session: session, parentLookup: { _, _ in "91" },
                                     tokenProvider: { "fixture" })
            let name = try await source.displayName(for: "42")
            XCTAssertEqual(name, "Sky.flac")
            XCTAssertEqual(fixture.requests.map(parent), ["91", nil, "82"])
            XCTAssertTrue(fixture.requests.allSatisfy { $0.url?.path.hasSuffix("/drive/file-entries") == true })
        }
    }

    func testPermissionDenialDoesNotTriggerAFullWalk() async throws {
        let fixture = CloudHTTPFixture(responses: [.init(status: 403)])
        let session = fixture.session()
        defer { session.invalidateAndCancel(); fixture.remove() }
        let source = DrimeSource(sourceID: UUID().uuidString, session: session, parentLookup: { _, _ in "91" },
                                 tokenProvider: { "fixture" })
        do {
            _ = try await source.displayName(for: "42")
            XCTFail("Permission failure should propagate")
        } catch CloudDriveError.permissionDenied {}
        XCTAssertEqual(fixture.requests.map(parent), ["91"])
    }

    func testDirectoryCacheEvictsEarlierPagesAndRefetchesFromIndex() async throws {
        let last = DrimeEntryCache.capacity + 42
        let items = (42...last).map { #"{"id":\#($0),"name":"\#($0).flac"}"# }.joined(separator: ",")
        let fixture = CloudHTTPFixture(responses: [
            .init(status: 200, body: Data(#"{"data":[\#(items)]}"#.utf8)),
            .init(status: 200, body: Data(#"{"data":[\#(song)]}"#.utf8))
        ])
        let session = fixture.session()
        defer { session.invalidateAndCancel(); fixture.remove() }
        let source = DrimeSource(sourceID: UUID().uuidString, session: session, parentLookup: { _, _ in "82" },
                                 tokenProvider: { "fixture" })
        _ = try await source.listFiles(at: "82")
        let cached = try await source.displayName(for: String(last))
        XCTAssertEqual(cached, "\(last).flac")
        let reread = try await source.displayName(for: "42")
        XCTAssertEqual(reread, "Sky.flac")
        XCTAssertEqual(fixture.requests.map(parent), ["82", "82"])
    }
}
