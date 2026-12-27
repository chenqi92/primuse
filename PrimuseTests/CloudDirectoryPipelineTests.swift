import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

final class CloudDirectoryPipelineTests: XCTestCase {
    func testEightSlotConnectorKeepsCloudDefaultAtFour() async throws {
        let ready = expectation(description: "Listings admitted")
        let recorder = PipelineCloudConnector(mode: .blockChildren, ready: ready)
        XCTAssertEqual(recorder.directoryListingConcurrency, 4)
        let connector = PipelineFileConnector(recorder: recorder, capacity: 8)
        let scanner = ConnectorScanner(connector: connector, sourceID: connector.sourceID)
        let task = Task { for try await _ in await scanner.scan(directories: ["/"]) {} }
        defer { task.cancel() }
        await fulfillment(of: [ready], timeout: 3)
        let deadline = Date().addingTimeInterval(3)
        while await recorder.peak < 6, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let peak = await recorder.peak
        XCTAssertEqual(peak, 6, "All six available children fit within the eight-slot connector budget")
        await recorder.release()
        try await task.value
    }

    func testChildListingsOverlapSlowCueReadAndRemainResumable() async throws {
        let childrenStarted = expectation(description: "Children listed while root CUE is still reading")
        let cueStarted = expectation(description: "CUE read started")
        let connector = SlowCuePipelineConnector(childrenStarted: childrenStarted, cueStarted: cueStarted)
        let scanner = ConnectorScanner(connector: connector, sourceID: connector.sourceID)
        let task = Task {
            var last: ConnectorScanner.ScanUpdate?
            for try await update in await scanner.scan(directories: ["/"]) { last = update }
            return last
        }
        defer { task.cancel() }
        await fulfillment(of: [cueStarted, childrenStarted], timeout: 3)
        await connector.releaseCue()
        let result = try await task.value
        XCTAssertEqual(result?.songs.count, 8)
        XCTAssertEqual(result?.resumeState?.pendingDirectories, [])
        let listed = await connector.listed
        XCTAssertEqual(listed.count, 9)
        XCTAssertEqual(Set(listed).count, 9)
        let peak = await connector.peak
        XCTAssertLessThanOrEqual(peak, 4)
    }

    func testNonOAuthConnectorUsesItsDirectoryCapacityThroughAdaptiveRouting() async throws {
        let ready = expectation(description: "HTTP file connector fills directory slots")
        let recorder = PipelineCloudConnector(mode: .slowFirst, ready: ready)
        let connector = PipelineFileConnector(recorder: recorder)
        let routing = SourceConnectionRouter(sourceID: connector.sourceID, candidates: [
            RoutedConnectorCandidate(kind: .localAddress, endpoint: .init(host: "localhost", port: 80, useSsl: false), connector: connector)
        ], routeDidChange: { _ in })
        XCTAssertEqual(routing.directoryListingConcurrency, 4)
        let scanner = ConnectorScanner(connector: connector, sourceID: connector.sourceID)
        let scan = Task {
            var last: ConnectorScanner.ScanUpdate?
            for try await update in await scanner.scan(directories: ["/"]) { last = update }
            return last
        }
        await fulfillment(of: [ready], timeout: 5)
        await recorder.release()
        let last = try await scan.value
        XCTAssertEqual(last?.resumeState?.pendingDirectories, [])
        let peak = await recorder.peak
        XCTAssertGreaterThan(peak, 1)
        XCTAssertLessThanOrEqual(peak, connector.directoryListingConcurrency)
        let listed = await recorder.listed
        XCTAssertEqual(Set(listed), Set(["/"] + (0..<6).map { "/\($0)" }))
    }

    func testLibraryScanReplenishesSlotsBeforeTheSlowDirectoryFinishes() async throws {
        let reachedLaterDirectory = expectation(description: "Later directory starts before slow listing ends")
        let connector = PipelineCloudConnector(mode: .slowFirst, ready: reachedLaterDirectory)
        let scanner = ConnectorScanner(connector: connector, sourceID: connector.sourceID)
        let scan = Task {
            var last: ConnectorScanner.ScanUpdate?
            for try await update in await scanner.scan(directories: ["/"]) { last = update }
            return last
        }
        await fulfillment(of: [reachedLaterDirectory], timeout: 5)
        await connector.release()
        let last = try await scan.value
        XCTAssertEqual(last?.resumeState?.pendingDirectories, [])
        let listed = await connector.listed
        XCTAssertEqual(listed.count, 7)
        XCTAssertEqual(Set(listed).count, 7)
        let peak = await connector.peak
        XCTAssertGreaterThan(peak, 1)
        XCTAssertLessThanOrEqual(peak, 4)
    }

    func testCancellingLibraryScanDrainsAllActiveListings() async throws {
        let ready = expectation(description: "Four cloud listings started")
        let stopped = expectation(description: "All cloud listings stopped")
        let connector = PipelineCloudConnector(mode: .blockChildren, ready: ready, stopped: stopped)
        let scanner = ConnectorScanner(connector: connector, sourceID: connector.sourceID)
        let scan = Task {
            for try await _ in await scanner.scan(directories: ["/"]) {}
        }
        await fulfillment(of: [ready], timeout: 5)
        scan.cancel()
        _ = await scan.result
        await fulfillment(of: [stopped], timeout: 5)
        let listed = await connector.listed
        XCTAssertEqual(listed.count, 5)
    }

    func testQuotaFailureKeepsUnconsumedListingsAndSongsForResume() async throws {
        let connector = PipelineCloudConnector(mode: .rateLimited)
        let scanner = ConnectorScanner(connector: connector, sourceID: connector.sourceID)
        let song = Song(id: "kept", title: "Kept", fileFormat: .flac,
                        filePath: "/5/kept.flac", sourceID: connector.sourceID)
        var last: ConnectorScanner.ScanUpdate?
        do {
            for try await update in await scanner.scan(directories: ["/"], existingSongs: [song]) {
                last = update
            }
            XCTFail("An exhausted shared quota must stop the directory pipeline")
        } catch let error as HTTPResponseFailure {
            XCTAssertEqual(error.statusCode, 429)
        }
        let checkpoint = try XCTUnwrap(last?.resumeState)
        XCTAssertEqual(Set(checkpoint.pendingDirectories), Set((0..<6).map { "/\($0)" }))
        XCTAssertEqual(last?.songs.map(\.id), [song.id])
        let countBeforeResume = await connector.listed.count
        XCTAssertEqual(countBeforeResume, 5)
        await connector.release()
        for try await update in await scanner.scan(
            directories: ["/"], existingSongs: [song], resumeState: checkpoint
        ) { last = update }
        XCTAssertEqual(last?.resumeState?.pendingDirectories, [])
        let listed = await connector.listed
        XCTAssertEqual(Set(listed.dropFirst(countBeforeResume)), Set((0..<6).map { "/\($0)" }))
    }

    func testOrdinaryDirectoryFailureDoesNotCancelOtherListings() async throws {
        let connector = PipelineCloudConnector(mode: .ordinaryFailure)
        let scanner = ConnectorScanner(connector: connector, sourceID: connector.sourceID)
        var last: ConnectorScanner.ScanUpdate?
        do {
            for try await update in await scanner.scan(directories: ["/"]) { last = update }
            XCTFail("The failed directory must be reported")
        } catch let error as HTTPResponseFailure { XCTAssertEqual(error.statusCode, 500) }
        XCTAssertEqual(last?.resumeState?.pendingDirectories, ["/2"])
        let listed = await connector.listed
        XCTAssertEqual(Set(listed), Set(["/"] + (0..<6).map { "/\($0)" }))
    }
}

private struct PipelineFileConnector: MusicSourceConnector {
    let recorder: PipelineCloudConnector
    var sourceID: String { recorder.sourceID }
    let directoryListingConcurrency: Int
    init(recorder: PipelineCloudConnector, capacity: Int = 4) {
        self.recorder = recorder
        directoryListingConcurrency = capacity
    }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { try await recorder.listFiles(at: path) }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

private actor PipelineCloudConnector: OAuthCloudSource {
    enum Mode { case normal, slowFirst, blockChildren, rateLimited, ordinaryFailure }
    nonisolated let sourceID = "pipeline-" + UUID().uuidString
    private var mode: Mode
    private let ready: XCTestExpectation?
    private let stopped: XCTestExpectation?
    private var isReleased = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var active = 0
    private var childStarts = 0
    private(set) var listed: [String] = []
    private(set) var peak = 0

    init(mode: Mode, ready: XCTestExpectation? = nil, stopped: XCTestExpectation? = nil) {
        self.mode = mode
        self.ready = ready
        self.stopped = stopped
    }

    func release() {
        mode = .normal
        isReleased = true
        let pending = Array(waiters.values)
        waiters.removeAll()
        for continuation in pending { continuation.resume() }
    }

    private func cancelWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }

    private func waitUntilReleased() async {
        guard !isReleased else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if isReleased || Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func connect() async throws {}
    func disconnect() async {}
    func accountIdentifier() async throws -> String { sourceID }
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        try Task.checkCancellation()
        listed.append(path)
        if path == "/" {
            return (0..<6).map {
                RemoteFileItem(name: "\($0)", path: "/\($0)", isDirectory: true, size: 0, modifiedDate: nil)
            }
        }
        active += 1
        childStarts += 1
        peak = max(peak, active)
        defer {
            active -= 1
            if active == 0, childStarts >= 4 { stopped?.fulfill() }
        }
        if mode == .slowFirst, path == "/4" { ready?.fulfill() }
        if mode == .blockChildren, childStarts == 4 { ready?.fulfill() }
        if mode == .rateLimited, childStarts == 4 { throw HTTPResponseFailure(statusCode: 429) }
        if mode == .ordinaryFailure, path == "/2" { throw HTTPResponseFailure(statusCode: 500) }
        if mode == .blockChildren || mode == .rateLimited || mode == .slowFirst && path == "/0" {
            await waitUntilReleased()
            try Task.checkCancellation()
        }
        return []
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

private actor SlowCuePipelineConnector: MusicSourceConnector {
    nonisolated let sourceID = "slow-cue-" + UUID().uuidString
    nonisolated let directoryListingConcurrency = 4
    let childrenStarted: XCTestExpectation
    let cueStarted: XCTestExpectation
    private var isCueReleased = false
    private var cueWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private(set) var listed: [String] = []
    private(set) var peak = 0
    private var active = 0
    private var children = 0
    init(childrenStarted: XCTestExpectation, cueStarted: XCTestExpectation) {
        self.childrenStarted = childrenStarted
        self.cueStarted = cueStarted
    }
    func connect() async throws {}
    func disconnect() async {}
    func releaseCue() {
        isCueReleased = true
        let pending = Array(cueWaiters.values)
        cueWaiters.removeAll()
        for continuation in pending { continuation.resume() }
    }
    private func cancelCueWaiter(_ id: UUID) {
        cueWaiters.removeValue(forKey: id)?.resume()
    }
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        listed.append(path)
        if path == "/" {
            return (0..<8).map { RemoteFileItem(name: "\($0)", path: "/\($0)", isDirectory: true, size: 0, modifiedDate: nil) }
                + [RemoteFileItem(name: "slow.cue", path: "/slow.cue", isDirectory: false, size: 10, modifiedDate: nil)]
        }
        active += 1
        peak = max(peak, active)
        children += 1
        if children == 4 { childrenStarted.fulfill() }
        defer { active -= 1 }
        try await Task.sleep(for: .milliseconds(30))
        return [RemoteFileItem(name: "song.flac", path: path + "/song.flac", isDirectory: false, size: 100, modifiedDate: nil)]
    }
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        cueStarted.fulfill()
        if !isCueReleased {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if isCueReleased || Task.isCancelled {
                        continuation.resume()
                    } else {
                        cueWaiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancelCueWaiter(id) }
            }
        }
        try Task.checkCancellation()
        return Data()
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}
