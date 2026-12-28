import Foundation
import XCTest
import PrimuseKit
@testable import Primuse

final class Wave1CloudWebDAVIncrementalScanTests: XCTestCase {
    func testGoogleDriveChangesHandlesNewAlbumFolderAndSharedDriveAncestryWithoutDeepScan() async throws {
        let changesBody = Data(#"""
        {
          "newStartPageToken": "cursor-2",
          "changes": [
            {
              "fileId": "album-new",
              "removed": false,
              "file": {
                "id": "album-new",
                "name": "New Album",
                "mimeType": "application/vnd.google-apps.folder",
                "parents": ["artist-mid"]
              }
            },
            {
              "fileId": "track-new",
              "removed": false,
              "file": {
                "id": "track-new",
                "name": "01.flac",
                "mimeType": "audio/flac",
                "size": "1024",
                "parents": ["album-new"]
              }
            }
          ]
        }
        """#.utf8)
        let midFolderBody = Data(#"{"id":"artist-mid","parents":["shared-root"],"trashed":false}"#.utf8)

        let fixture = CloudHTTPFixture(responses: [
            .init(status: 200, body: changesBody),
            .init(status: 200, body: midFolderBody),
        ])
        let session = fixture.session()
        defer { session.invalidateAndCancel(); fixture.remove() }

        let source = GoogleDriveSource(
            sourceID: fixture.id,
            session: session,
            tokenProvider: { "fixture" },
            requests: CloudRequestScheduler(),
            storedAccessMode: .personalClient,
            tokenExtraProvider: { [GoogleDrivePickerPolicy.oauthScopeExtraKey: GoogleDrivePickerPolicy.legacyReadOnlyDriveScope] }
        )

        let changes = try await source.changes(
            since: ["account": "cursor-1"],
            roots: ["shared-root"],
            index: SourceSyncIndex()
        )
        XCTAssertFalse(changes.requiresDeepScan)
        XCTAssertEqual(changes.cursors["account"], "cursor-2")
        XCTAssertEqual(changes.changedSubtreeRoots, ["album-new"])
        XCTAssertTrue(changes.changedParentPaths.contains("artist-mid"))
        // Verify Shared Drive ancestry query includes supportsAllDrives=true
        let ancestryURL = try XCTUnwrap(fixture.requests.last?.url)
        let queryItems = URLComponents(url: ancestryURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertTrue(queryItems.contains { $0.name == "supportsAllDrives" && $0.value == "true" })
    }

    func testOneDriveChangesIgnoresAncestorFolderNoiseAndWalksOnlyNewAlbumSubtree() async throws {
        let deltaBody = Data(#"""
        {
          "@odata.deltaLink": "https://graph.microsoft.com/v1.0/me/drive/items/music-root/delta?token=next",
          "value": [
            { "id": "music-root", "name": "Music", "folder": { "childCount": 2 } },
            { "id": "artist-1", "name": "Artist", "folder": { "childCount": 2 }, "parentReference": { "id": "music-root" } },
            { "id": "album-new", "name": "New Album", "folder": { "childCount": 1 }, "parentReference": { "id": "artist-1" } },
            { "id": "song-1", "name": "01.flac", "file": {}, "size": 100, "parentReference": { "id": "album-1" } }
          ]
        }
        """#.utf8)
        let fixture = CloudHTTPFixture(responses: [.init(status: 200, body: deltaBody)])
        let session = fixture.session()
        defer { session.invalidateAndCancel(); fixture.remove() }

        let source = OneDriveSource(
            sourceID: fixture.id,
            session: session,
            tokenProvider: { "fixture" },
            requests: CloudRequestScheduler()
        )

        var index = SourceSyncIndex()
        index["artist-1"] = SourceSyncIndexedItem(
            stableKey: "artist-1", path: "artist-1", displayName: "Artist",
            parentPath: "music-root", isDirectory: true, songIDs: [], size: 0, modifiedDate: nil, revision: nil
        )
        let changes = try await source.changes(
            since: ["music-root": "https://graph.microsoft.com/v1.0/me/drive/items/music-root/delta?token=prev"],
            roots: ["music-root"],
            index: index
        )
        XCTAssertFalse(changes.requiresDeepScan)
        XCTAssertEqual(changes.changedSubtreeRoots, ["album-new"])
        XCTAssertEqual(changes.changedParentPaths, ["artist-1", "album-1"])
        XCTAssertEqual(fixture.requests.first?.value(forHTTPHeaderField: "Prefer"), "deltaExcludeParent")
    }

    func testDropboxChangesHandlesNewFolderAndDeletionsWithoutDeepScan() async throws {
        let continueBody = Data(#"""
        {
          "cursor": "cur-2",
          "has_more": false,
          "entries": [
            { ".tag": "folder", "id": "id:new-album", "path_display": "/Music/NewAlbum", "path_lower": "/music/newalbum" },
            { ".tag": "deleted", "path_display": "/Music/OldAlbum/01.flac", "path_lower": "/music/oldalbum/01.flac" }
          ]
        }
        """#.utf8)
        let fixture = CloudHTTPFixture(responses: [.init(status: 200, body: continueBody)])
        let session = fixture.session()
        defer { session.invalidateAndCancel(); fixture.remove() }

        let source = DropboxSource(
            sourceID: fixture.id,
            session: session,
            tokenProvider: { "fixture" },
            requests: CloudRequestScheduler()
        )
        var index = SourceSyncIndex()
        index["id:old-song"] = SourceSyncIndexedItem(
            stableKey: "id:old-song", path: "/Music/OldAlbum/01.flac", displayName: "01.flac",
            parentPath: "/Music/OldAlbum", isDirectory: false, songIDs: ["song-1"], size: 64, modifiedDate: nil, revision: "r1"
        )
        let changes = try await source.changes(
            since: ["/Music": "cur-1"],
            roots: ["/Music"],
            index: index
        )
        XCTAssertFalse(changes.requiresDeepScan)
        XCTAssertEqual(changes.cursors["/Music"], "cur-2")
        XCTAssertEqual(changes.changedSubtreeRoots, ["/Music/NewAlbum"])
        XCTAssertEqual(changes.deletedStableKeys, ["id:old-song"])
    }

    func testWebDAVSyncCollectionIncrementalSyncAndFailClosedFallback() async throws {
        let host = UUID().uuidString + ".invalid"
        let rootPropfind = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response><D:href>/dav/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        </D:multistatus>
        """.utf8)
        let probeXML = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>/dav/Music/</D:href>
            <D:propstat>
              <D:prop>
                <D:supported-report-set><D:supported-report><D:report><D:sync-collection/></D:report></D:supported-report></D:supported-report-set>
                <D:sync-token>tok-1</D:sync-token>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
          </D:response>
        </D:multistatus>
        """.utf8)
        let reportXML = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>/dav/Music/NewAlbum/</D:href>
            <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
          </D:response>
          <D:sync-token>tok-2</D:sync-token>
        </D:multistatus>
        """.utf8)

        let optionsURLs = LockBox<[String]>([])
        let fixture = Wave1WebDAVStubFixture { request in
            switch request.httpMethod {
            case "OPTIONS":
                optionsURLs.withValue { $0.append(request.url?.absoluteString ?? "") }
                return (200, ["DAV": "1, 2, sync-collection"], Data())
            case "PROPFIND":
                if request.url?.path == "/dav/Music" { return (207, [:], probeXML) }
                return (207, [:], rootPropfind)
            case "REPORT":
                return (207, [:], reportXML)
            default:
                return (405, [:], Data())
            }
        }
        defer { fixture.close() }

        let source = WebDAVSource(
            sourceID: "webdav-sync-" + UUID().uuidString,
            host: host,
            useSsl: true,
            basePath: "/dav",
            username: "u",
            password: "p",
            sessionConfiguration: { fixture.configuration() },
            quotaRegistry: RequestQuotaRegistry()
        )
        defer { Task { await source.disconnect() } }

        let cursors = try await source.initialChangeCursors(for: ["/Music"])
        XCTAssertTrue(optionsURLs.value.first?.hasSuffix("/dav/") == true)
        XCTAssertTrue(source.hasUsableChangeCursors(cursors, roots: ["/Music"]))

        let changes = try await source.changes(since: cursors, roots: ["/Music"], index: SourceSyncIndex())
        XCTAssertFalse(changes.requiresDeepScan)
        XCTAssertEqual(changes.changedSubtreeRoots, ["/Music/NewAlbum"])
        XCTAssertEqual(changes.changedParentPaths, ["/Music"])
        XCTAssertEqual(changes.cursors[WebDAVSyncCollectionPolicy.cursorKey(forRoot: "/Music")], "tok-2")

        // Server without sync-collection fails closed to empty cursors (ordinary walk).
        let plainFixture = Wave1WebDAVStubFixture { request in
            if request.httpMethod == "OPTIONS" { return (200, ["DAV": "1, 2"], Data()) }
            if request.httpMethod == "REPORT" { return (403, [:], Data()) }
            return (207, [:], rootPropfind)
        }
        defer { plainFixture.close() }
        let plainSource = WebDAVSource(
            sourceID: "webdav-plain-" + UUID().uuidString,
            host: UUID().uuidString + ".invalid",
            useSsl: true,
            basePath: "/dav",
            username: "u",
            password: "p",
            sessionConfiguration: { plainFixture.configuration() },
            quotaRegistry: RequestQuotaRegistry()
        )
        defer { Task { await plainSource.disconnect() } }
        let emptyCursors = try await plainSource.initialChangeCursors(for: ["/Music"])
        XCTAssertTrue(emptyCursors.isEmpty)
        XCTAssertFalse(plainSource.hasUsableChangeCursors(emptyCursors, roots: ["/Music"]))
        let expiredFallback = try await plainSource.changes(since: cursors, roots: ["/Music"], index: SourceSyncIndex())
        XCTAssertTrue(expiredFallback.requiresDeepScan)

        // OPTIONS / PROPFIND sync probes route through quotaRegistry and record host 429 cooldowns.
        let rateLimitedHost = UUID().uuidString + ".invalid"
        let quotaRegistry = RequestQuotaRegistry()
        let limitedFixture = Wave1WebDAVStubFixture { request in
            if request.httpMethod == "OPTIONS" {
                return (429, ["Retry-After": "3600"], Data())
            }
            return (207, [:], rootPropfind)
        }
        defer { limitedFixture.close() }
        let limitedSource = WebDAVSource(
            sourceID: "webdav-429-" + UUID().uuidString,
            host: rateLimitedHost,
            useSsl: true,
            basePath: "/dav",
            username: "u",
            password: "p",
            sessionConfiguration: { limitedFixture.configuration() },
            quotaRegistry: quotaRegistry,
            directoryTiming: .init(sleep: { _ in })
        )
        defer { Task { await limitedSource.disconnect() } }
        do {
            _ = try await limitedSource.initialChangeCursors(for: ["/Music"])
            XCTFail("HTTP 429 during OPTIONS sync probe must propagate rate-limit failure through quotaRegistry")
        } catch let failure as HTTPResponseFailure {
            XCTAssertTrue(failure.isRateLimitFailure)
        }
    }

    func testCloudListingSnapshotReusesUnchangedAlbumFolderContainingCoverImage() async throws {
        let sourceID = "snapshot-cover-" + UUID().uuidString
        let connector = ParallelCountingConnector(sourceID: sourceID, concurrency: 4, directories: [:])
        let scanner = ConnectorScanner(connector: connector, sourceID: sourceID)

        let audio = RemoteFileItem(
            name: "01.flac", path: "file-1", isDirectory: false,
            size: 4096, modifiedDate: Date(timeIntervalSince1970: 1_700_000_000),
            revision: "md5-1", providerID: "file-1", parentPath: "album-1"
        )
        let cover = RemoteFileItem(
            name: "cover.jpg", path: "cover-1", isDirectory: false,
            size: 1024, modifiedDate: Date(timeIntervalSince1970: 1_700_000_000),
            revision: "md5-c", providerID: "cover-1", parentPath: "album-1"
        )
        let siblings = [audio, cover]
        let sidecars = SidecarHintResolver.DirectoryIndex(siblings)
        let decorated = try XCTUnwrap(SidecarHintResolver.scannableItem(audio, index: sidecars))

        var firstSnapshot = try XCTUnwrap(CloudListingSnapshot(source: .aliyunDrive, baseline: nil, deep: false))
        _ = firstSnapshot.unchanged("album-1", files: siblings.map {
            .init(id: $0.providerID, path: $0.path, name: $0.name, parent: $0.parentPath,
                  size: $0.size, modified: $0.modifiedDate, revision: $0.revision)
        })

        var index = SourceSyncIndex()
        index["file-1"] = SourceSyncIndexedItem(
            stableKey: "file-1", path: "file-1", displayName: "01.flac", parentPath: "album-1",
            isDirectory: false, songIDs: ["song-1"], size: 4096,
            modifiedDate: audio.modifiedDate, revision: "md5-1",
            sidecarFingerprint: decorated.sidecarHints?.snapshotFingerprint, seenEpoch: 1
        )
        index["cover-1"] = SourceSyncIndexedItem(
            stableKey: "cover-1", path: "cover-1", displayName: "cover.jpg", parentPath: "album-1",
            isDirectory: false, songIDs: [], size: 1024,
            modifiedDate: cover.modifiedDate, revision: "md5-c", seenEpoch: 1
        )
        let baselineState = SourceSyncState(
            sourceID: sourceID, scopeFingerprint: "scope",
            cursors: firstSnapshot.current, index: index, scanEpoch: 1
        )

        await scanner.configureCloudListings(.aliyunDrive, baseline: baselineState, deep: false)
        var walk = SourceScanWalkLog()
        var claimed = Set<String>()
        let overlay = SourceSyncIndexOverlay(lower: index, upper: walk)
        let remaining = await scanner.filesNeedingScan(
            siblings, directory: "album-1", sidecars: sidecars,
            baseline: overlay, epoch: 2, walk: &walk, claimed: &claimed,
            exists: { $0 == "song-1" }
        )
        XCTAssertTrue(remaining.isEmpty, "Album folder with cover.jpg should hit CloudListingSnapshot reuse")
        XCTAssertTrue(claimed.contains("file-1"))
        XCTAssertTrue(claimed.contains("cover-1"))
    }

    func testReconcileChangedDirectoriesListsConcurrentlyUpToConnectorConcurrency() async throws {
        let dirs = Dictionary(uniqueKeysWithValues: (1...6).map { i in
            ("/dir-\(i)", [
                RemoteFileItem(
                    name: "track-\(i).flac",
                    path: "/dir-\(i)/track-\(i).flac",
                    isDirectory: false,
                    size: 1000,
                    modifiedDate: Date(timeIntervalSince1970: 1_700_000_000),
                    revision: "r\(i)"
                )
            ])
        })
        let connector = ParallelCountingConnector(sourceID: "par-" + UUID().uuidString, concurrency: 4, directories: dirs, delayNanoseconds: 40_000_000)
        let scanner = ConnectorScanner(connector: connector, sourceID: connector.sourceID)

        let result = try await scanner.reconcileChangedDirectories(
            Set(dirs.keys),
            deletedStableKeys: [],
            existingSongs: [],
            existingIndex: SourceSyncIndex(),
            scanEpoch: 1
        )
        XCTAssertEqual(result.upserts.count, 6)
        let peak = await connector.peakConcurrency
        XCTAssertGreaterThan(peak, 1)
        XCTAssertLessThanOrEqual(peak, 4)
    }

    func testRoutedConnectorOnlyRequestsConfirmationWhenUnderlyingConnectorNeedsIt() {
        let plainConnector = ParallelCountingConnector(sourceID: "plain-routed", concurrency: 4, directories: [:])
        let plainRouter = SourceConnectionRouter(
            sourceID: "plain-routed",
            candidates: [.init(kind: .localAddress, endpoint: nil, connector: plainConnector)],
            routeDidChange: { _ in }
        )
        let plainRouted = RoutedMusicSourceConnector(
            sourceID: "plain-routed",
            routing: plainRouter,
            routedSupportsSidecarWriting: false,
            routedPreferredDeleteBatchSize: 1
        )
        XCTAssertFalse(plainRouted.requiresDestructiveDirectoryListingConfirmation)

        let webdav = WebDAVSource(
            sourceID: "dav-routed",
            host: "dav.example.invalid",
            useSsl: true,
            basePath: "/dav",
            username: "u",
            password: "p"
        )
        let davRouter = SourceConnectionRouter(
            sourceID: "dav-routed",
            candidates: [.init(kind: .localAddress, endpoint: nil, connector: webdav)],
            routeDidChange: { _ in }
        )
        let davRouted = RoutedMusicSourceConnector(
            sourceID: "dav-routed",
            routing: davRouter,
            routedSupportsSidecarWriting: true,
            routedPreferredDeleteBatchSize: 1
        )
        XCTAssertTrue(davRouted.requiresDestructiveDirectoryListingConfirmation)
    }

    @MainActor
    func testQuickSyncWalksNestedSubtreeWhenRootAlsoAppearsInChangedParents() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = MusicSource(id: UUID().uuidString, name: "GDrive", type: .googleDrive, extraConfig: "[\"music-root\"]")
        let cache = CueSheetScanCache.directory(sourceID: source.id).deletingLastPathComponent()
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("Library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("Sources"))
        let manager = SourceManager(sourcesProvider: { [] })
        addTeardownBlock { @MainActor in
            await withCheckedContinuation { continuation in
                SourceCacheReclamationQueue.enqueue { continuation.resume() }
            }
            await library.waitForCatalogMirror()
            let catalog = library.catalogHost?.mirror.caughtUpCatalog
            await library.stopCatalogMirror()
            catalog?.close()
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: cache)
        }

        let connector = QuickSyncSubtreeConnector(sourceID: source.id)
        await connector.setTree([
            "music-root": [
                RemoteFileItem(
                    name: "00.flac", path: "file-0", isDirectory: false,
                    size: 512, modifiedDate: Date(timeIntervalSince1970: 1_700_000_000),
                    revision: "r0", providerID: "file-0", parentPath: "music-root"
                ),
            ],
        ])
        let service = ScanService(
            fileManager: Wave1TestFileManager(root: root),
            connectorProvider: { _ in connector },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) },
            reclaimDiscardedStages: { _, store in store.reclaimDiskLoggingSizes() }
        )
        store.add(source)

        XCTAssertTrue(service.scanSource(source, mode: .automatic, sourceManager: manager, library: library, sourceStore: store))
        await service.waitForActiveScansToComplete()
        XCTAssertEqual(library.songs.count, 1)

        // Add album-new with both a direct track and a nested disc-1 subfolder, and emit
        // album-new in BOTH changedParentPaths and changedSubtreeRoots (as happens when
        // both the new folder and a direct child file appear in one change batch).
        await connector.setTree([
            "music-root": [
                RemoteFileItem(
                    name: "00.flac", path: "file-0", isDirectory: false,
                    size: 512, modifiedDate: Date(timeIntervalSince1970: 1_700_000_000),
                    revision: "r0", providerID: "file-0", parentPath: "music-root"
                ),
                RemoteFileItem(
                    name: "New Album", path: "album-new", isDirectory: true,
                    size: 0, modifiedDate: nil, revision: nil, providerID: "album-new", parentPath: "music-root"
                ),
            ],
            "album-new": [
                RemoteFileItem(
                    name: "01.flac", path: "file-1", isDirectory: false,
                    size: 1024, modifiedDate: Date(timeIntervalSince1970: 1_700_000_100),
                    revision: "r1", providerID: "file-1", parentPath: "album-new"
                ),
                RemoteFileItem(
                    name: "Disc 1", path: "disc-1", isDirectory: true,
                    size: 0, modifiedDate: nil, revision: nil, providerID: "disc-1", parentPath: "album-new"
                ),
            ],
            "disc-1": [
                RemoteFileItem(
                    name: "02.flac", path: "file-2", isDirectory: false,
                    size: 2048, modifiedDate: Date(timeIntervalSince1970: 1_700_000_200),
                    revision: "r2", providerID: "file-2", parentPath: "disc-1"
                ),
            ],
        ])
        await connector.setNextChanges(IncrementalSourceChanges(
            cursors: ["account": "cursor-2"],
            changedParentPaths: ["music-root", "album-new"],
            changedSubtreeRoots: ["album-new"],
            deletedStableKeys: [],
            requiresDeepScan: false
        ))

        XCTAssertTrue(service.scanSource(source, mode: .automatic, sourceManager: manager, library: library, sourceStore: store))
        await service.waitForActiveScansToComplete()
        XCTAssertNil(service.scanStates[source.id]?.failureMessage)
        XCTAssertEqual(Set(library.songs.map(\.filePath)), ["file-0", "file-1", "file-2"])
    }

    func testQuickSyncUpsertSortingSatisfiesStrictWeakOrderingWithMixedExistingAndNewSongs() {
        let songA = Song(id: "A", title: "A", duration: 100, fileFormat: .flac, filePath: "/a.flac", sourceID: "s")
        let songB = Song(id: "B", title: "B", duration: 100, fileFormat: .flac, filePath: "/c.flac", sourceID: "s")
        let songC = Song(id: "C", title: "C", duration: 100, fileFormat: .flac, filePath: "/b.flac", sourceID: "s")
        let songD = Song(id: "D", title: "D", duration: 100, fileFormat: .flac, filePath: "/a.flac", sourceID: "s")
        let positions: [String: Int] = ["B": 5, "A": 10]
        let permutations: [[Song]] = [
            [songA, songB, songC, songD],
            [songC, songD, songA, songB],
            [songD, songB, songC, songA],
            [songB, songC, songA, songD],
        ]
        for input in permutations {
            let sorted = ScanService.sortedQuickSyncUpserts(input) { positions[$0] }
            XCTAssertEqual(sorted.map(\.id), ["B", "A", "D", "C"])
        }
    }

    func testGoogleDriveTransientAncestryFailureThrowsInsteadOfDeletingExistingSongs() async throws {
        let changesBody = Data(#"""
        {
          "newStartPageToken": "cursor-2",
          "changes": [
            {
              "fileId": "track-1",
              "removed": false,
              "file": {
                "id": "track-1",
                "name": "01.flac",
                "mimeType": "audio/flac",
                "size": "1024",
                "parents": ["unknown-parent"]
              }
            }
          ]
        }
        """#.utf8)
        var index = SourceSyncIndex()
        index["track-1"] = SourceSyncIndexedItem(
            stableKey: "track-1", path: "track-1", displayName: "01.flac",
            parentPath: "album-1", isDirectory: false, songIDs: ["song-1"],
            size: 1024, modifiedDate: nil, revision: "r1"
        )

        for statusCode in [503, 429] {
            let headers = statusCode == 429 ? ["Retry-After": "3600"] : [:]
            let fixture = CloudHTTPFixture(responses: [], responder: { _, attempt in
                if attempt == 0 { return .init(status: 200, body: changesBody) }
                return .init(status: statusCode, headers: headers, body: Data("{\"error\":{\"message\":\"busy\"}}".utf8))
            })
            let session = fixture.session()
            defer { session.invalidateAndCancel(); fixture.remove() }

            let source = GoogleDriveSource(
                sourceID: fixture.id,
                session: session,
                tokenProvider: { "fixture" },
                requests: CloudRequestScheduler(timing: .init(sleep: { _ in }), jitter: { _ in 0 }),
                storedAccessMode: .personalClient,
                tokenExtraProvider: { [GoogleDrivePickerPolicy.oauthScopeExtraKey: GoogleDrivePickerPolicy.legacyReadOnlyDriveScope] }
            )

            do {
                _ = try await source.changes(
                    since: ["account": "cursor-1"],
                    roots: ["music-root"],
                    index: index
                )
                XCTFail("Transient HTTP \(statusCode) during ancestry lookup must fail closed instead of pruning")
            } catch {
                // Expected: fail closed without advancing cursor or returning deletedStableKeys.
            }
        }
    }

    func testReconcileChangedDirectoriesConfirmsTruncatedWebDAVListingAndAbortsOnMismatch() async throws {
        let host = UUID().uuidString + ".invalid"
        let rootPropfind = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response><D:href>/dav/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        </D:multistatus>
        """.utf8)
        let truncatedAlbumXML = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response><D:href>/dav/Music/Album/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
          <D:response><D:href>/dav/Music/Album/01.flac</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>1024</D:getcontentlength><D:getetag>"e1"</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        </D:multistatus>
        """.utf8)
        let fullAlbumXML = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response><D:href>/dav/Music/Album/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
          <D:response><D:href>/dav/Music/Album/01.flac</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>1024</D:getcontentlength><D:getetag>"e1"</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
          <D:response><D:href>/dav/Music/Album/02.flac</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>2048</D:getcontentlength><D:getetag>"e2"</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        </D:multistatus>
        """.utf8)

        let truncatedAlbumOnly02XML = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response><D:href>/dav/Music/Album/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
          <D:response><D:href>/dav/Music/Album/02.flac</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>2048</D:getcontentlength><D:getetag>"e2"</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        </D:multistatus>
        """.utf8)

        let albumCalls = LockBox<Int>(0)
        let mismatchMode = LockBox<Bool>(false)
        let fixture = Wave1WebDAVStubFixture { request in
            if request.url?.path == "/dav/Music/Album" {
                let call = albumCalls.withValue { count -> Int in
                    count += 1
                    return count
                }
                if mismatchMode.value {
                    return (207, [:], call == 1 ? truncatedAlbumXML : truncatedAlbumOnly02XML)
                }
                return (207, [:], call == 1 ? truncatedAlbumXML : fullAlbumXML)
            }
            return (207, [:], rootPropfind)
        }
        defer { fixture.close() }

        let sourceID = "webdav-trunc-" + UUID().uuidString
        let source = WebDAVSource(
            sourceID: sourceID,
            host: host,
            useSsl: true,
            basePath: "/dav",
            username: "u",
            password: "p",
            sessionConfiguration: { fixture.configuration() },
            quotaRegistry: RequestQuotaRegistry()
        )
        defer { Task { await source.disconnect() } }

        let existingSongs = [
            Song(id: "song-1", title: "01", duration: 100, fileFormat: .flac, filePath: "/Music/Album/01.flac", sourceID: sourceID, fileSize: 1024),
            Song(id: "song-2", title: "02", duration: 100, fileFormat: .flac, filePath: "/Music/Album/02.flac", sourceID: sourceID, fileSize: 2048),
        ]
        var index = SourceSyncIndex()
        index["path:/music/album/01.flac"] = SourceSyncIndexedItem(
            stableKey: "path:/music/album/01.flac", path: "/Music/Album/01.flac", displayName: "01.flac",
            parentPath: "/Music/Album", isDirectory: false, songIDs: ["song-1"],
            size: 1024, modifiedDate: nil, revision: "\"e1\""
        )
        index["path:/music/album/02.flac"] = SourceSyncIndexedItem(
            stableKey: "path:/music/album/02.flac", path: "/Music/Album/02.flac", displayName: "02.flac",
            parentPath: "/Music/Album", isDirectory: false, songIDs: ["song-2"],
            size: 2048, modifiedDate: nil, revision: "\"e2\""
        )

        let scanner = ConnectorScanner(connector: source, sourceID: sourceID, sourceType: .webdav, requestPauses: [])
        // Case 1: first PROPFIND omits 02.flac; independent confirmation returns both -> recovers and retains 02.flac.
        let recovered = try await scanner.reconcileChangedDirectories(
            ["/Music/Album"],
            deletedStableKeys: [],
            existingSongs: existingSongs,
            existingIndex: index,
            scanEpoch: 2
        )
        XCTAssertEqual(albumCalls.value, 2, "Expected initial PROPFIND plus independent confirmation PROPFIND")
        XCTAssertTrue(recovered.removedSongIDs.isEmpty)
        XCTAssertNotNil(recovered.index["path:/music/album/02.flac"])

        // Case 2: first omits 02.flac, independent confirmation omits 01.flac -> aborts fail-closed without pruning.
        albumCalls.withValue { $0 = 0 }
        mismatchMode.withValue { $0 = true }
        do {
            _ = try await scanner.reconcileChangedDirectories(
                ["/Music/Album"],
                deletedStableKeys: [],
                existingSongs: existingSongs,
                existingIndex: index,
                scanEpoch: 3
            )
            XCTFail("Mismatching WebDAV confirmation PROPFIND must abort fail-closed")
        } catch let error as SourceError {
            guard case .connectionFailed = error else {
                XCTFail("Unexpected SourceError: \(error)")
                return
            }
        }
        XCTAssertEqual(albumCalls.value, 2)
    }
}

private final class LockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ initial: Value) { self.storage = initial }
    var value: Value { lock.withLock { storage } }
    @discardableResult
    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.withLock { body(&storage) }
    }
}

private final class Wave1TestFileManager: FileManager, @unchecked Sendable {
    let root: URL
    init(root: URL) { self.root = root; super.init() }
    override func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] {
        [root]
    }
}

private actor QuickSyncSubtreeConnector: IncrementalMusicSourceConnector, StableProviderSongIdentityConnector {
    let sourceID: String
    nonisolated let directoryListingConcurrency = 4
    private var tree: [String: [RemoteFileItem]] = [:]
    private var nextChanges: IncrementalSourceChanges?

    init(sourceID: String) { self.sourceID = sourceID }
    func setTree(_ tree: [String: [RemoteFileItem]]) { self.tree = tree }
    func setNextChanges(_ changes: IncrementalSourceChanges) { self.nextChanges = changes }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { tree[path] ?? [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { throw SourceError.fileNotFound(path) }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { throw SourceError.fileNotFound(path) }
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data { throw SourceError.fileNotFound(path) }
    func initialChangeCursors(for roots: [String]) async throws -> [String: String] { ["account": "cursor-1"] }
    func changes(since cursors: [String: String], roots: [String], index: SourceSyncIndex) async throws -> IncrementalSourceChanges {
        nextChanges ?? IncrementalSourceChanges(cursors: cursors, requiresDeepScan: false)
    }
}

private actor ParallelCountingConnector: MusicSourceConnector {
    let sourceID: String
    nonisolated let directoryListingConcurrency: Int
    private let directories: [String: [RemoteFileItem]]
    private let delayNanoseconds: UInt64
    private var active = 0
    private(set) var peakConcurrency = 0

    init(sourceID: String, concurrency: Int, directories: [String: [RemoteFileItem]], delayNanoseconds: UInt64 = 0) {
        self.sourceID = sourceID
        self.directoryListingConcurrency = concurrency
        self.directories = directories
        self.delayNanoseconds = delayNanoseconds
    }

    func connect() async throws {}
    func disconnect() async {}

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        active += 1
        peakConcurrency = max(peakConcurrency, active)
        defer { active -= 1 }
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        return directories[path] ?? []
    }

    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { throw SourceError.fileNotFound(path) }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { throw SourceError.fileNotFound(path) }
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data { throw SourceError.fileNotFound(path) }
}

private final class Wave1WebDAVStubFixture: @unchecked Sendable {
    private let id = UUID().uuidString
    private let handler: @Sendable (URLRequest) -> (Int, [String: String], Data)

    init(handler: @escaping @Sendable (URLRequest) -> (Int, [String: String], Data)) {
        self.handler = handler
        Wave1WebDAVStubProtocol.register(id: id, handler: handler)
    }

    func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Wave1WebDAVStubProtocol.self]
        config.httpAdditionalHeaders = ["X-Wave1-Stub-ID": id]
        return config
    }

    func close() {
        Wave1WebDAVStubProtocol.unregister(id: id)
    }
}

private final class Wave1WebDAVStubStore: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [String: @Sendable (URLRequest) -> (Int, [String: String], Data)] = [:]

    func register(id: String, handler: @escaping @Sendable (URLRequest) -> (Int, [String: String], Data)) {
        lock.withLock { handlers[id] = handler }
    }

    func unregister(id: String) {
        _ = lock.withLock { handlers.removeValue(forKey: id) }
    }

    func handler(for id: String) -> (@Sendable (URLRequest) -> (Int, [String: String], Data))? {
        lock.withLock { handlers[id] }
    }
}

private final class Wave1WebDAVStubProtocol: URLProtocol, @unchecked Sendable {
    private static let store = Wave1WebDAVStubStore()

    static func register(id: String, handler: @escaping @Sendable (URLRequest) -> (Int, [String: String], Data)) {
        store.register(id: id, handler: handler)
    }

    static func unregister(id: String) {
        store.unregister(id: id)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: "X-Wave1-Stub-ID") != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: "X-Wave1-Stub-ID"),
              let handler = Self.store.handler(for: id),
              let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, headers, body) = handler(request)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
