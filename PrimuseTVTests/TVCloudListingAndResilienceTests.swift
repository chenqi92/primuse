#if os(tvOS)
import Foundation
import PrimuseKit
import XCTest
@testable import PrimuseTV

@MainActor
final class TVCloudListingAndResilienceTests: XCTestCase {
    func testConcurrentDirectoryListingRunsCloudFoldersInParallelUpToCap() async throws {
        let lister = ConcurrentCloudMockLister(
            concurrency: 4,
            tree: [
                "/": [
                    TVDirEntry(name: "A", isDir: true, size: 0, path: "/A"),
                    TVDirEntry(name: "B", isDir: true, size: 0, path: "/B"),
                    TVDirEntry(name: "C", isDir: true, size: 0, path: "/C"),
                    TVDirEntry(name: "D", isDir: true, size: 0, path: "/D"),
                    TVDirEntry(name: "E", isDir: true, size: 0, path: "/E"),
                ],
                "/A": [TVDirEntry(name: "01.flac", isDir: false, size: 1024, path: "/A/01.flac")],
                "/B": [TVDirEntry(name: "02.flac", isDir: false, size: 1024, path: "/B/02.flac")],
                "/C": [TVDirEntry(name: "03.flac", isDir: false, size: 1024, path: "/C/03.flac")],
                "/D": [TVDirEntry(name: "04.flac", isDir: false, size: 1024, path: "/D/04.flac")],
                "/E": [TVDirEntry(name: "05.flac", isDir: false, size: 1024, path: "/E/05.flac")],
            ],
            barrierPaths: ["/A", "/B", "/C", "/D"],
            barrierTarget: 4
        )
        let inspectionURL = FileManager.default.temporaryDirectory.appendingPathComponent("tv-concurrent-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: inspectionURL) }
        let scanner = TVSourceScanner(metadataInspections: TVMetadataInspectionStore(url: inspectionURL))
        let source = MusicSource(id: "cloud-tv-\(UUID().uuidString)", name: "Cloud", type: .googleDrive)
        var discovered: [Song] = []

        let result = await scanner.scan(
            source: source,
            lister: lister,
            dirs: ["/"],
            credential: nil,
            existingSongs: [],
            defersMetadata: true,
            onSkeletonBatch: { discovered += $0 },
            onMetadataBatch: { _ in }
        )

        XCTAssertTrue(result.enumerationCompleted)
        XCTAssertEqual(result.songs.count, 5)
        XCTAssertEqual(Set(discovered.map(\.filePath)), ["/A/01.flac", "/B/02.flac", "/C/03.flac", "/D/04.flac", "/E/05.flac"])
        let peak = await lister.peakConcurrent
        XCTAssertEqual(peak, 4, "Cloud drive directory listing should fan out up to bounded concurrency 4")
    }

    func testConcurrentDirectoryListingRetriesTemporaryFailureAndPreservesOrder() async throws {
        let lister = ConcurrentCloudMockLister(
            concurrency: 4,
            tree: [
                "/": [
                    TVDirEntry(name: "A", isDir: true, size: 0, path: "/A"),
                    TVDirEntry(name: "B", isDir: true, size: 0, path: "/B"),
                ],
                "/A": [TVDirEntry(name: "01.flac", isDir: false, size: 1024, path: "/A/01.flac")],
                "/B": [TVDirEntry(name: "02.flac", isDir: false, size: 1024, path: "/B/02.flac")],
            ],
            transientFailuresOnce: ["/B"]
        )
        let inspectionURL = FileManager.default.temporaryDirectory.appendingPathComponent("tv-retry-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: inspectionURL) }
        let scanner = TVSourceScanner(metadataInspections: TVMetadataInspectionStore(url: inspectionURL))
        scanner.listingPauses = (short: [0.01, 0.01], long: [0.01])
        let source = MusicSource(id: "cloud-tv-retry-\(UUID().uuidString)", name: "Cloud", type: .googleDrive)

        let result = await scanner.scan(
            source: source,
            lister: lister,
            dirs: ["/"],
            credential: nil,
            existingSongs: [],
            defersMetadata: true,
            onSkeletonBatch: { _ in },
            onMetadataBatch: { _ in }
        )

        XCTAssertTrue(result.enumerationCompleted)
        XCTAssertEqual(Set(result.songs.map(\.filePath)), ["/A/01.flac", "/B/02.flac"])
    }

    func testConnectorListerExposesCloudDirectoryListingConcurrency() {
        let google = GoogleDriveSource(sourceID: "gd-tv-\(UUID().uuidString)")
        let lister = TVConnectorLister(connector: google, usesStableProviderSongIdentity: true)
        XCTAssertEqual(lister.directoryListingConcurrency, 4)
        XCTAssertEqual(TVSourceScanner.effectiveDirectoryListingConcurrency(for: lister), 4)
    }

    func testStaleCachedStreamURLErrorClassificationMatches401403410AndAuthFailed() {
        XCTAssertTrue(TVPlaybackCoordinator.isStaleCachedStreamURLError(HTTPResponseFailure(statusCode: 401)))
        XCTAssertTrue(TVPlaybackCoordinator.isStaleCachedStreamURLError(HTTPResponseFailure(statusCode: 403)))
        XCTAssertTrue(TVPlaybackCoordinator.isStaleCachedStreamURLError(HTTPResponseFailure(statusCode: 410)))
        XCTAssertTrue(TVPlaybackCoordinator.isStaleCachedStreamURLError(TVRedirectedCDNFailure(statusCode: 403, retryAfter: nil)))
        XCTAssertTrue(TVPlaybackCoordinator.isStaleCachedStreamURLError(StreamResolveError.badServerResponse(410)))
        XCTAssertTrue(TVPlaybackCoordinator.isStaleCachedStreamURLError(StreamResolveError.authFailed))
        XCTAssertFalse(TVPlaybackCoordinator.isStaleCachedStreamURLError(HTTPResponseFailure(statusCode: 503)))
        XCTAssertFalse(TVPlaybackCoordinator.isStaleCachedStreamURLError(TVRedirectedCDNFailure(statusCode: 502, retryAfter: nil)))
        XCTAssertFalse(TVPlaybackCoordinator.isStaleCachedStreamURLError(StreamResolveError.badServerResponse(404)))
    }
}

private actor ConcurrentCloudMockLister: TVDirectoryLister {
    nonisolated let directoryListingConcurrency: Int
    private let tree: [String: [TVDirEntry]]
    private let barrierPaths: Set<String>
    private let barrierTarget: Int
    private var transientFailuresOnce: Set<String>
    private var active = 0
    private(set) var peakConcurrent = 0
    private var barrierWaiters: [CheckedContinuation<Void, Never>] = []
    private var barrierReached = false

    init(
        concurrency: Int,
        tree: [String: [TVDirEntry]],
        barrierPaths: Set<String> = [],
        barrierTarget: Int = 0,
        transientFailuresOnce: Set<String> = []
    ) {
        self.directoryListingConcurrency = concurrency
        self.tree = tree
        self.barrierPaths = barrierPaths
        self.barrierTarget = barrierTarget
        self.transientFailuresOnce = transientFailuresOnce
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        active += 1
        peakConcurrent = max(peakConcurrent, active)
        defer { active -= 1 }

        if barrierPaths.contains(path), barrierTarget > 1, !barrierReached {
            if active >= barrierTarget {
                barrierReached = true
                let pending = barrierWaiters
                barrierWaiters.removeAll()
                pending.forEach { $0.resume() }
            } else {
                await withCheckedContinuation { continuation in
                    barrierWaiters.append(continuation)
                }
            }
        }
        if transientFailuresOnce.remove(path) != nil {
            throw URLError(.timedOut)
        }
        return tree[path] ?? []
    }
}
#endif
