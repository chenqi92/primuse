import UniformTypeIdentifiers

nonisolated func plog(_ message: String) { SmokeLog.shared.append(message); print(message) }
enum FileLogger { static let isDiagnosticModeActive = true }

private final class SmokeLog: @unchecked Sendable {
    static let shared = SmokeLog()
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    func snapshot() -> [String] { lock.withLock { lines } }
}

// Library and artwork dependencies are fixtures; the service, planner and
// Core Spotlight writes/queries are production code and the real framework.
struct Song: Sendable {
    let id: String
    var title: String
    var albumID: String?
    var albumTitle: String? = "Smoke album"
    var coverArtFileName: String?
    var dateAdded = Date()
    var duration: TimeInterval = 0
    var isPlayable = true
    func displayArtistName(configuration: ArtistNameConfiguration) -> String? { "Smoke artist" }
}
struct Album: Sendable { let id: String; let title: String; var artistName: String? = "Smoke artist"; var coverArtPath: String?; var songCount = 0 }
struct Artist: Sendable { let id: String; let name: String }
struct Playlist: Sendable { let id: String; let name: String }
struct ArtistNameConfiguration: Sendable { let cacheSignature = "smoke" }

@MainActor
final class MusicLibrary {
    static let likedSongsPlaylistID = "liked"
    var isReady = true
    var isUsable: Bool { isReady }
    // crash-pattern: allow library-array-property bounded smoke test fixture (<= maxIndexedSongs + 1)
    var smokeSongs = [Song(id: "one", title: "Green spotlight smoke"), Song(id: "emoji", title: "🎵")] {
        didSet {
            let before = Dictionary(oldValue.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let after = Dictionary(smokeSongs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            changeFeed += Set(before.keys).union(after.keys).sorted().filter {
                before[$0]?.title != after[$0]?.title || before[$0]?.coverArtFileName != after[$0]?.coverArtFileName
            }
            contentRevision += 1
        }
    }
    var smokeAlbums = [Album(id: "one", title: "Smoke album")] { didSet { contentRevision += 1 } }
    var smokeArtists = [Artist(id: "one", name: "Smoke artist")] { didSet { contentRevision += 1 } }
    // crash-pattern: allow library-array-property bounded smoke test change feed
    private(set) var changeFeed: [String] = []
    private(set) var contentRevision = 0
    var playlists = [Playlist(id: "one", name: "Smoke playlist")]
    // crash-pattern: allow song-id-collection-property bounded smoke test priority IDs (<= 8 items)
    var recentPlaybackSongIDsForSync: [String] = []
    let artistNameConfiguration = ArtistNameConfiguration()
    func spotlightPlaylistsOffTheMain() async -> [Playlist]? { Task.isCancelled ? nil : playlists }
    func songCountsOffTheMain(forPlaylists ids: [String]) async -> [String: Int]? {
        guard !Task.isCancelled else { return nil }
        return ids.reduce(into: [:]) { $0[$1] = songCount(forPlaylist: $1) }
    }
    func songCount(forPlaylist id: String) -> Int { 1 }
    func songIDs(forPlaylist id: String) -> [String] { ["one"] }
    func catalogScopedSongs(_ scope: Any = (), limit: Int = .max) -> [Song] { Array(smokeSongs.prefix(limit)) }
    func catalogAlbums(limit: Int = .max) -> [Album] { Array(smokeAlbums.prefix(limit)) }
    func catalogArtists(limit: Int = .max) -> [Artist] { Array(smokeArtists.prefix(limit)) }
    func catalogReaderCaughtUp() async -> LibraryCatalogReader? { LibraryCatalogReader(library: self) }
    func onReady(_ work: @escaping @MainActor () -> Void) { work() }
    func onUsable(_ work: @escaping @MainActor () -> Void) { work() }
}

enum LibraryCatalogAccess {
    @MainActor static func reader(for library: MusicLibrary) -> LibraryCatalogReader? {
        LibraryCatalogReader(library: library)
    }
}

final class LibraryCatalogReader: @unchecked Sendable {
    let library: MusicLibrary
    init(library: MusicLibrary) { self.library = library }

    func spotlightSongSelection(prioritySongIDs: [String], limit: Int) async throws -> LibraryCatalogSpotlightSelection {
        await MainActor.run {
            let songs = library.smokeSongs
            let capped = min(songs.count, limit)
            var chosen: [Song] = []
            var chosenIDs = Set<String>()
            let byID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for id in prioritySongIDs where chosen.count < capped {
                if let song = byID[id], chosenIDs.insert(id).inserted { chosen.append(song) }
            }
            let priorityCount = chosen.count
            if chosen.count < capped {
                let newest = CarPlayListSelection.firstSorted(
                    songs.indices.lazy.filter { !chosenIDs.contains(songs[$0].id) },
                    limit: capped - chosen.count
                ) { lhs, rhs in
                    songs[lhs].dateAdded != songs[rhs].dateAdded
                        ? songs[lhs].dateAdded > songs[rhs].dateAdded
                        : songs[lhs].id < songs[rhs].id
                }
                chosen.append(contentsOf: newest.map { songs[$0] })
            }
            return LibraryCatalogSpotlightSelection(songs: chosen, priorityCount: priorityCount, visibleCount: songs.count)
        }
    }

    func spotlightContentKey() async -> (key: String, songCount: Int)? {
        await MainActor.run { ("smoke|\(library.contentRevision)", library.smokeSongs.count) }
    }

    func readCancellable<T: Sendable>(
        qos: DispatchQoS.QoSClass, _ body: @escaping @Sendable (LibraryCatalog, LibraryCatalogScanCancellation) throws -> T
    ) async throws -> T {
        try body(await MainActor.run { LibraryCatalog(library) }, LibraryCatalogScanCancellation())
    }

    func albumKeyList(visibleOnly: Bool = true) async throws -> LibraryCatalogKeyList {
        await MainActor.run { LibraryCatalogKeyList(keys: ContiguousArray(0..<Int32(library.smokeAlbums.count))) }
    }

    func artistKeyList(visibleOnly: Bool = true) async throws -> LibraryCatalogKeyList {
        await MainActor.run { LibraryCatalogKeyList(keys: ContiguousArray(0..<Int32(library.smokeArtists.count))) }
    }

    func albums(keys: [Int32], visibleCounts: Bool = true) async throws -> [Album] {
        await MainActor.run {
            keys.compactMap { library.smokeAlbums.indices.contains(Int($0)) ? library.smokeAlbums[Int($0)] : nil }
        }
    }

    func artists(keys: [Int32], visibleCounts: Bool = true) async throws -> [Artist] {
        await MainActor.run {
            keys.compactMap { library.smokeArtists.indices.contains(Int($0)) ? library.smokeArtists[Int($0)] : nil }
        }
    }
}

struct LibraryCatalogScanCancellation: Sendable { func check() throws { try Task.checkCancellation() } }
public struct LibraryCatalogChangeCursor: Codable, Equatable, Sendable { let seq: Int }
enum LibrarySongScope { case visible }
typealias LibraryCatalogSearchSong = Song
struct LibraryCatalogSearchSelection {
    // crash-pattern: allow library-array-property bounded Spotlight selection capped by maxIndexedSongs
    let songs: [Song]
    let priorityCount: Int
    let visibleCount: Int
}

/// What the changes pass reads from the catalog, over the fixture library's arrays.
struct LibraryCatalog: Sendable {
    // crash-pattern: allow library-array-property bounded smoke test fixture (<= maxIndexedSongs + 1)
    let songs: [Song]
    // crash-pattern: allow library-array-property bounded smoke test fixture
    let albums: [Album]
    // crash-pattern: allow library-array-property bounded smoke test fixture
    let artists: [Artist]
    // crash-pattern: allow library-array-property bounded smoke test change feed
    let changes: [String]

    @MainActor init(_ library: MusicLibrary) {
        songs = library.smokeSongs
        albums = library.smokeAlbums
        artists = library.smokeArtists
        changes = library.changeFeed
    }

    func changeCursor() throws -> LibraryCatalogChangeCursor? { LibraryCatalogChangeCursor(seq: changes.count) }
    func changedSongIDs(since cursor: LibraryCatalogChangeCursor, limit: Int) throws -> (songIDs: [String], cursor: LibraryCatalogChangeCursor)? {
        (Array(changes[cursor.seq...]), LibraryCatalogChangeCursor(seq: changes.count))
    }
    func searchSelection(prioritySongIDs: [String], limit: Int, check: () throws -> Void) throws -> LibraryCatalogSearchSelection {
        let byID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        let priority = prioritySongIDs.filter { byID[$0] != nil && seen.insert($0).inserted }.prefix(limit).compactMap { byID[$0] }
        let rest = songs.filter { !seen.contains($0.id) }.sorted { $0.dateAdded != $1.dateAdded ? $0.dateAdded > $1.dateAdded : $0.id < $1.id }
        return LibraryCatalogSearchSelection(songs: Array((priority + rest).prefix(limit)), priorityCount: priority.count, visibleCount: songs.count)
    }
    func songs(ids: [String], scope: LibrarySongScope) throws -> [Song] {
        let wanted = Set(ids)
        return songs.filter { wanted.contains($0.id) }
    }
    func readingOneVersion<T>(_ body: (LibraryCatalogVersionRead) throws -> T) throws -> (value: T, revision: Int64) {
        (try body(LibraryCatalogVersionRead(catalog: self)), 0)
    }
}

struct LibraryCatalogVersionRead {
    let catalog: LibraryCatalog
    func isRegrouping() throws -> Bool { false }
    func forEachVisibleAlbum(_ body: ((id: String, title: String, artistName: String, songCount: Int)) throws -> Void) throws {
        for album in catalog.albums { try body((album.id, album.title, album.artistName ?? "", album.songCount)) }
    }
    func visibleSongCount(of album: (id: String, title: String, artistName: String, songCount: Int)) throws -> Int { album.songCount }
    func forEachVisibleArtist(_ body: (_ id: String, _ name: String) throws -> Void) throws {
        for artist in catalog.artists { try body(artist.id, artist.name) }
    }
}

struct LibraryCatalogKeyList: Sendable {
    let keys: ContiguousArray<Int32>
}

struct LibraryCatalogSpotlightSelection: Sendable {
    // crash-pattern: allow library-array-property bounded Spotlight selection capped by maxIndexedSongs
    let songs: [Song]
    let priorityCount: Int
    let visibleCount: Int
}

enum LibraryPasses {
    static func restInBackground() async {}
}

enum MetadataAssetStore {
    static let shared = MetadataAssetStoreFixture()
}
struct MetadataAssetStoreFixture: Sendable {
    var artworkDirectoryURL: URL { SmokeStorage.root.appendingPathComponent("artwork") }
    func coverContentIdentifier(named: String) -> String? {
        guard FileManager.default.fileExists(atPath: artworkDirectoryURL.appendingPathComponent(named).path) else { return nil }
        return "fixture:\(named)"
    }
    func readCoverData(named: String) -> Data? { nil }
    func expectedCoverFileName(for key: String) -> String { "\(key).jpg" }
}
enum StoredArtworkOrigin {
    case selected
    static func resolve(_ reference: String?) -> StoredArtworkOrigin? { nil }
}
enum ArtworkImageCompatibility {
    static func hasRedundantJPEGSampling(_ data: Data) -> Bool { false }
}
enum SmokeStorage {
    static let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("fixture")
    static let defaultsName = "org.primuse.tests.spotlight-index-smoke.state"
    static let controlDomain = "org.primuse.tests.spotlight-index-smoke.control"
}
extension FileManager {
    func primuseDirectoryURL(for directory: SearchPathDirectory) -> URL { SmokeStorage.root }
}
enum LibraryMaintenanceDefaults {
    nonisolated(unsafe) static let store = UserDefaults(suiteName: SmokeStorage.defaultsName)!
    static func migrating(_ keys: [String]) -> UserDefaults { store }
}
@MainActor
final class AppServices {
    static let shared = AppServices()
    var spotlightIndex = SpotlightIndexService()
}
/// 「在 Primuse 中搜索」意图打开搜索页的路由;探针只编译它,不会走到。
@MainActor
final class SystemActivityRouter {
    static let shared = SystemActivityRouter()
    func showSearch(_ query: String, route: String) {}
}
typealias MacSystemActivityRouter = SystemActivityRouter
@MainActor
final class SmokeScanService {
    var backgroundPlaybackActive = true
    func setBackgroundPlaybackActive(_ value: Bool) { backgroundPlaybackActive = value }
}
@MainActor
func playbackPaused(musicLibrary: MusicLibrary, scanService: SmokeScanService) {
    /* PRODUCTION_PLAYBACK_PAUSE */
}

private struct SmokeFailure: Error, CustomStringConvertible {
    let description: String
}
private func require(_ value: Bool, _ message: String) throws {
    if !value { throw SmokeFailure(description: message) }
}

private actor QueryVisibilityFixture {
    private var replies: [[String: String]?]
    private(set) var reads = 0
    init(_ replies: [[String: String]?]) { self.replies = replies }
    func next() -> [String: String]? {
        reads += 1
        return replies.isEmpty ? nil : replies.removeFirst()
    }
}

private final class QueryRows: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [String: String] = [:]
    func append(_ items: [CSSearchableItem]) {
        lock.lock()
        defer { lock.unlock() }
        for item in items { rows[item.uniqueIdentifier] = item.attributeSet.title ?? "" }
    }
    func result() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return rows
    }
}

extension SpotlightIndexService {
    private nonisolated static func performSynchronization(
        snapshot: LibrarySnapshot,
        manifestURL: URL,
        thumbnailDirectoryURL: URL,
        status: SpotlightIndexStatus,
        missingFromIndex: Set<String> = [],
        recovery: SpotlightIndexRecoveryRequest? = nil,
        connection: SpotlightIndexConnection? = nil,
        querySignatures: @Sendable () async -> [String: String]? = { await indexedSignatures() }
    ) async -> Bool {
        guard let prepared = prepareSnapshot(snapshot) else { return false }
        return await performSynchronization(
            prepared: prepared,
            manifestURL: manifestURL,
            thumbnailDirectoryURL: thumbnailDirectoryURL,
            status: status,
            missingFromIndex: missingFromIndex,
            recovery: recovery,
            connection: connection,
            querySignatures: querySignatures
        )
    }

    private func makeSmokeSnapshot(library: MusicLibrary) -> LibrarySnapshot {
        self.library = library
        let playlistSummaries = library.playlists.map {
            PlaylistSummary(id: $0.id, name: $0.name, songCount: library.songCount(forPlaylist: $0.id))
        }
        let prioritySongIDs = library.recentPlaybackSongIDsForSync
            + library.songIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID)
        return LibrarySnapshot(
            songs: library.smokeSongs,
            prioritySongIDs: prioritySongIDs,
            albums: library.smokeAlbums,
            artists: library.smokeArtists,
            playlists: playlistSummaries,
            artistNameConfiguration: library.artistNameConfiguration,
            showsArtwork: Self.showsArtwork
        )
    }

    private static func indexedRows() async throws -> [String: String] {
        try await withCheckedThrowingContinuation { continuation in
            let context = CSSearchQueryContext()
            context.fetchAttributes = ["title"]
            let query = CSSearchQuery(queryString: "contentType == \"public.audio\" || contentType == \"public.text\"", queryContext: context)
            let rows = QueryRows()
            query.foundItemsHandler = { rows.append($0) }
            query.completionHandler = { error in
                _ = query
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: rows.result()) }
            }
            query.start()
        }
    }

    private static func expectRows(_ expected: [String: String], label: String) async throws {
        var actual: [String: String] = [:]
        for _ in 0..<30 {
            actual = try await indexedRows()
            if actual == expected {
                print("PASS: \(label)")
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw SmokeFailure(description: "\(label): expected \(expected), got \(actual)")
    }

    private func waitForCompletion(timeout: Duration = .milliseconds(7_500)) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if workPhase == .idle && !Self.isSynchronizationPending { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw SmokeFailure(description: "Pending synchronization did not finish")
    }

    static func runRegression() async throws {
        try require(Bundle.main.bundleIdentifier == "org.primuse.tests.spotlight-index-smoke", "Unexpected probe bundle")
        try require(CSSearchableIndex.isIndexingAvailable(), "Core Spotlight unavailable")
        try coverLookupPreservesLocalFallback()
        defaults.removePersistentDomain(forName: SmokeStorage.defaultsName)
        try await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: kSpotlightDomains + [SmokeStorage.controlDomain])
        let library = MusicLibrary()
        let service = SpotlightIndexService()
        AppServices.shared.spotlightIndex = service
        defer { service.suspendSynchronization() }
        try FileManager.default.createDirectory(at: service.manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        if let filter = ProcessInfo.processInfo.environment["SPOTLIGHT_SMOKE_FILTER"] {
            if filter == "search-diagnostics" {
                try await searchDiagnosticsCoverShortTitles(library: library, service: service)
            } else if filter == "system-reindex" {
                let complete = await performSynchronization(snapshot: service.makeSmokeSnapshot(library: library),
                    manifestURL: service.manifestURL, thumbnailDirectoryURL: service.thumbnailDirectoryURL,
                    status: SpotlightIndexStatus())
                try require(complete, "System recovery fixture did not index")
                try await systemReindexRequests(library: library, service: service)
            } else if filter == "single-song-albums" {
                try await singleSongAlbums(library: library, service: service)
            } else {
                throw SmokeFailure(description: "Unknown smoke filter: \(filter)")
            }
            return
        }

        let attributes = CSSearchableItemAttributeSet(contentType: .text)
        attributes.title = "Unrelated control"
        let control = CSSearchableItem(uniqueIdentifier: "control", domainIdentifier: SmokeStorage.controlDomain, attributeSet: attributes)
        let staleAttributes = CSSearchableItemAttributeSet(contentType: .audio)
        staleAttributes.title = "Stale library song"
        let stale = CSSearchableItem(uniqueIdentifier: "song:stale", domainIdentifier: kSongDomain, attributeSet: staleAttributes)
        try await CSSearchableIndex.default().indexSearchableItems([control, stale])
        try await expectRows(["control": "Unrelated control", "song:stale": "Stale library song"], label: "legacy fixture and unrelated control are searchable before rebuilding")
        // A v0 manifest forces the same recovery path even when validating an
        // older service source that has not yet received the migration fix.
        try saveManifest(SpotlightIndexManifest(schemaVersion: 0, signaturesByIdentifier: [:]), to: service.manifestURL)
        let succeeded = await performSynchronization(
            snapshot: service.makeSmokeSnapshot(library: library),
            manifestURL: service.manifestURL,
            thumbnailDirectoryURL: service.thumbnailDirectoryURL,
            status: SpotlightIndexStatus()
        )
        try require(succeeded, "Full rebuild failed")
        var expected = ["control": "Unrelated control", "song:one": "Green spotlight smoke", "song:emoji": "🎵",
                        "album:one": "Smoke album", "artist:one": "Smoke artist", "playlist:one": "Smoke playlist"]
        try await expectRows(expected, label: "full rebuild preserves all four content kinds and removes only stale library items")
        try require(await indexedSignatures()?["song:emoji"] != nil, "Enumeration omitted an emoji-only title")
        print("PASS: production enumeration includes emoji-only titles")

        // Recreate a clean v1 manifest whose system items were already erased.
        let prepared = prepareSnapshot(service.makeSmokeSnapshot(library: library))!
        let legacy = SpotlightIndexManifest(schemaVersion: 1,
            signaturesByIdentifier: Dictionary(uniqueKeysWithValues: prepared.records.map { ($0.identifier, $0.signature) }))
        try saveManifest(legacy, to: service.manifestURL)
        let index = CSSearchableIndex(name: kSpotlightIndexName)
        try await deleteDomains(kSpotlightDomains, from: index)
        try await applyBatch(to: index, deletingIdentifiers: [], searchableItems: [], clientState: clientState(for: legacy))
        defaults.set(false, forKey: synchronizationPendingKey)
        defaults.set(7, forKey: synchronizationGenerationKey)
        defaults.set(7, forKey: completedSynchronizationGenerationKey)
        defaults.removeObject(forKey: "primuse.spotlightIndex.completedSchemaVersion")
        let migrated = SpotlightIndexService()
        AppServices.shared.spotlightIndex = migrated
        defer { migrated.suspendSynchronization() }
        try require(migrated.needsSynchronization, "Legacy clean flag suppressed recovery")
        migrated.resumePendingSynchronization(library: library)
        try await migrated.waitForCompletion()
        try await expectRows(expected, label: "previously clean but empty v1 index repairs itself")
        try require(loadManifest(from: migrated.manifestURL)?.schemaVersion == schemaVersion, "Recovery schema not persisted")
        let relaunched = SpotlightIndexService()
        relaunched.synchronizeIfNeeded(library: library)
        try require(relaunched.workPhase == .idle, "Clean recovered index rebuilt again on launch")
        print("PASS: recovered index stays clean across launches")

        try await artworkChangesPreserveCoverage(library: library, service: migrated)
        try await committedWritesNeedVerification(library: library, service: migrated)
        try await staleRewriteHintsDoNotRepeatWrites(library: library, service: migrated)
        try await staleAndEmptyIndexRepair(library: library, service: migrated)
        try await systemReindexRequests(library: library, service: migrated)
        try await deletionNeedsVerification(library: library, service: migrated)

        library.smokeSongs[0].title = "Updated spotlight smoke"
        library.smokeAlbums = []
        expected["song:one"] = "Updated spotlight smoke"
        expected.removeValue(forKey: "album:one")
        persistLibraryChangePending()
        migrated.resumePendingSynchronization(library: library)
        migrated.suspendSynchronization()
        try require(isSynchronizationPending, "Cancellation lost pending changes")
        let scanService = SmokeScanService()
        playbackPaused(musicLibrary: library, scanService: scanService)
        try require(!migrated.isSynchronizationSuspended, "Background pause failed to resume Spotlight")
        try require(!scanService.backgroundPlaybackActive, "Background pause failed to clear scan playback state")
        try await migrated.waitForCompletion()
        try await expectRows(expected, label: "background pause resumes cancelled work and applies incremental edits/deletions")
        print("PASS: cancelled work remains pending until a successful commit")

        try await fewChangesAreWrittenAlone(library: library, service: migrated)
        try await interruptedRebuildResumes(library: library, service: migrated)
        try await searchDiagnosticsCoverShortTitles(library: library, service: migrated)
        try await singleSongAlbums(library: library, service: migrated)
    }

    /// Everyday edits: only the edited items are written, the manifest and the system's other items are not touched,
    /// and an interrupted write is finished by the next pass.
    private static func fewChangesAreWrittenAlone(library: MusicLibrary, service: SpotlightIndexService) async throws {
        func pass(_ expectedLog: String) async throws {
            let offset = SmokeLog.shared.snapshot().count
            persistLibraryChangePending()
            service.resumePendingSynchronization(library: library)
            try await service.waitForCompletion()
            let lines = SmokeLog.shared.snapshot().dropFirst(offset)
            try require(lines.contains { $0.contains(expectedLog) }, "Expected \"\(expectedLog)\", got \(Array(lines))")
            try require(!lines.contains { $0.contains("compares everything") || $0.contains("before sync") }, "A few changes compared everything")
        }
        func expectIndexed(_ label: String) async throws {
            let prepared = prepareSnapshot(service.makeSmokeSnapshot(library: library))!
            let wanted = Dictionary(uniqueKeysWithValues: prepared.records.map { ($0.identifier, $0.signature) })
            for attempt in 0..<30 {
                if await indexedSignatures() == wanted { break }
                if attempt == 29 { throw SmokeFailure(description: "\(label): the index differs from the library") }
                try await Task.sleep(for: .milliseconds(100))
            }
            let manifest = withLaterWrites(loadManifest(from: service.manifestURL)!, manifestURL: service.manifestURL,
                                           clientState: await fetchClientState(from: service.indexConnection.index).data)
            try require(manifest.signaturesByIdentifier == wanted, "\(label): the local record differs from the index")
            print("PASS: \(label)")
        }
        try await pass("nothing to write")
        let manifestBefore = try Data(contentsOf: service.manifestURL)
        library.smokeSongs.append(Song(id: "added", title: "Added later"))
        library.smokeSongs[0].title = "Renamed smoke"
        library.smokeSongs.removeAll { $0.id == "emoji" }
        library.smokeArtists.append(Artist(id: "two", name: "Second artist"))
        try await pass("changes written upsert=3 delete=1")
        try await expectIndexed("an added, a renamed and a deleted song are applied on their own")
        library.playlists = [Playlist(id: "one", name: "Renamed playlist")]
        try await pass("read=playlists")
        try await expectIndexed("a renamed playlist is applied without reading the library")
        try await pass("nothing to write read=playlists")
        try require(!isSynchronizationPending, "A finished pass is still pending")
        // A day later the library is read through again even though nothing in it changed.
        defaults.set(Date().timeIntervalSinceReferenceDate - 1, forKey: reviewDueKey)
        try require(isSynchronizationPending, "Nothing asks for the daily review")

        // Killed between recording the pending writes and sending them.
        var ledger = SpotlightIndexLedger.load(from: ledgerURL(besides: service.manifestURL))!
        ledger.beginWriting(settings: ledger.inputs!.settings)
        ledger.note(["song:added", "artist:two"], contents: ["song:added": "", "artist:two": ""])
        try ledger.save(to: ledgerURL(besides: service.manifestURL))
        try await service.indexConnection.index.deleteSearchableItems(withIdentifiers: ["song:added", "artist:two"])
        try await pass("changes written upsert=2 delete=0")
        try await expectIndexed("a write interrupted before it was confirmed is repeated by the next pass")
        try require(try Data(contentsOf: service.manifestURL) == manifestBefore, "A few changes rewrote the whole manifest")

        // Items the settings page found missing wait on disk, so a relaunch in between does not lose them.
        try await service.indexConnection.index.deleteSearchableItems(withIdentifiers: ["song:added"])
        try SpotlightIndexLosses.save(["song:added", "song:never-indexed"], to: lossesURL(besides: service.manifestURL))
        try await pass("changes written upsert=1 delete=0")
        try require(SpotlightIndexLosses.load(from: lossesURL(besides: service.manifestURL)).isEmpty, "Written losses are still queued")
        try await expectIndexed("a lost item is written again without comparing everything")

        // The system names a few items: one the library has, one it no longer has.
        let connection = service.indexConnection!
        let leftover = CSSearchableItemAttributeSet(contentType: .audio)
        leftover.title = "Left behind"
        try await connection.index.indexSearchableItems([CSSearchableItem(uniqueIdentifier: "song:left-behind", domainIdentifier: kSongDomain, attributeSet: leftover)])
        try await connection.index.deleteSearchableItems(withIdentifiers: ["song:one"])
        service.suspendSynchronization()
        connection.delegate.searchableIndex(connection.index, reindexSearchableItemsWithIdentifiers: ["song:one", "song:left-behind"], acknowledgementHandler: {})
        await Task.yield()
        try await pass("changes written upsert=1 delete=1")
        try require(service.recoveryJournal.request == nil, "A completed system request is still pending")
        try await expectIndexed("a system request for a few items touches only those")
        try require(service.status.coverage?.isComplete == true && service.status.coverage?.total == prepareSnapshot(service.makeSmokeSnapshot(library: library))?.records.count,
                    "The settings page does not show the written changes: \(String(describing: service.status.coverage))")

        library.smokeSongs[0].title = "Renamed again"
        service.synchronizeNow(library: library)
        try await service.waitForCompletion()
        service.endForegroundSynchronization()
        try await expectIndexed("a manual build starts from the later writes too")
        try await pass("nothing to write")
        try require(SpotlightIndexLedger.load(from: ledgerURL(besides: service.manifestURL))?.laterWrites.isEmpty == true,
                    "A whole build kept the earlier writes beside the manifest")
    }

    private static func singleSongAlbums(library: MusicLibrary, service: SpotlightIndexService) async throws {
        library.smokeSongs = [
            Song(id: "single", title: "路过人间", albumID: "single"),
            Song(id: "multi", title: "Same title", albumID: "multi"),
            Song(id: "different", title: "Song title", albumID: "different"),
            Song(id: "normalized", title: "Road", albumID: "normalized"),
            Song(id: "blank", title: " ", albumID: "blank"),
            Song(id: "unplayable", title: "Unavailable", albumID: "unplayable", isPlayable: false),
            Song(id: "ambiguous-a", title: "Versions", albumID: "ambiguous"),
            Song(id: "ambiguous-b", title: "Versions", albumID: "ambiguous"),
        ]
        library.smokeAlbums = [
            Album(id: "single", title: "路过人间", songCount: 2),
            Album(id: "multi", title: "Same title", songCount: 2),
            Album(id: "different", title: "Album title", songCount: 1),
            Album(id: "normalized", title: " ｒＯＡＤ\n", songCount: 1),
            Album(id: "orphan", title: "路过人间", songCount: 1),
            Album(id: "blank", title: " ", songCount: 1),
            Album(id: "unplayable", title: "Unavailable", songCount: 1),
            Album(id: "ambiguous", title: "Versions", songCount: 1),
        ]
        library.smokeArtists = []
        library.playlists = []
        library.recentPlaybackSongIDsForSync = []
        let prepared = prepareSnapshot(service.makeSmokeSnapshot(library: library))!
        let retained = Set(prepared.records.map(\.identifier).filter { $0.hasPrefix("album:") })
        try require(retained == Set(["album:single", "album:multi", "album:different", "album:orphan",
                                    "album:blank", "album:unplayable", "album:ambiguous"]),
                    "Album filtering removed a distinct, incomplete, ambiguous or unavailable song's album")
        print("PASS: only matching single-song albums are omitted, with whitespace/case/width normalization")

        let initial = await performSynchronization(snapshot: service.makeSmokeSnapshot(library: library),
            manifestURL: service.manifestURL, thumbnailDirectoryURL: service.thumbnailDirectoryURL,
            status: SpotlightIndexStatus())
        try require(initial, "Single-song album baseline did not index")
        let oldRows = try await indexedRows()
        try require(oldRows["album:single"] != nil && oldRows["song:single"] != nil,
                    "Baseline must contain both song and album")
        library.smokeAlbums[0].songCount = 1
        let plan = SpotlightIndexPlanner.makePlan(
            currentRecords: prepareSnapshot(service.makeSmokeSnapshot(library: library))!.records,
            previousManifest: loadManifest(from: service.manifestURL), schemaVersion: schemaVersion)
        try require(!plan.requiresFullRebuild && plan.identifiersToUpsert.isEmpty
                    && plan.identifiersToDelete == ["album:single"],
                    "Removing a redundant album should not rewrite any song")
        defaults.set(false, forKey: synchronizationPendingKey)
        defaults.set(synchronizationGeneration, forKey: completedSynchronizationGenerationKey)
        defaults.set(schemaVersion, forKey: completedSchemaVersionKey)
        defaults.removeObject(forKey: completedSelectionVersionKey)
        let upgraded = SpotlightIndexService()
        defer { upgraded.suspendSynchronization() }
        try require(upgraded.needsSynchronization, "A clean older installation skipped the new selection policy")
        upgraded.resumePendingSynchronization(library: library)
        try await upgraded.waitForCompletion(timeout: .seconds(25))
        var expected = oldRows
        expected.removeValue(forKey: "album:single")
        try await expectRows(expected, label: "upgrade removes the old duplicate album and preserves all song results")
        try require(defaults.integer(forKey: completedSelectionVersionKey) == selectionVersion,
                    "Verified selection policy was not persisted")
        let relaunched = SpotlightIndexService()
        relaunched.synchronizeIfNeeded(library: library)
        try require(relaunched.workPhase == .idle, "Selection migration repeated on the next launch")
        print("PASS: selection migration reconciles once without a full index rebuild")

        library.smokeAlbums[0].songCount = 2
        library.smokeSongs.append(Song(id: "second-track", title: "Another track", albumID: "single"))
        let expanded = await performSynchronization(snapshot: service.makeSmokeSnapshot(library: library),
            manifestURL: service.manifestURL, thumbnailDirectoryURL: service.thumbnailDirectoryURL,
            status: SpotlightIndexStatus())
        try require(expanded, "Expanded album did not synchronize")
        expected["album:single"] = "路过人间"
        expected["song:second-track"] = "Another track"
        try await expectRows(expected, label: "a single gains another track and its album result returns")

        library.smokeSongs = (0..<maxIndexedSongs).map { Song(id: "recent-\($0)", title: "Recent \($0)") }
        library.smokeSongs.append(Song(id: "outside-cap", title: "路过人间", albumID: "outside-cap", dateAdded: .distantPast))
        library.smokeAlbums = [Album(id: "outside-cap", title: "路过人间", songCount: 1)]
        let request = await service.changeRequest(library: library)!
        let bounded = try await readChanges(request, contents: [:], since: nil)
        let identifiers = Set(bounded.prepared.records.map(\.identifier))
        try require(!identifiers.contains("song:outside-cap") && identifiers.contains("album:outside-cap")
                    && bounded.prepared.exceedsSongLimit,
                    "The song cap removed both the song and its album entry")
        print("PASS: an album stays searchable when its only song falls outside the song index cap")
    }

    private static func coverLookupPreservesLocalFallback() throws {
        let root = MetadataAssetStore.shared.artworkDirectoryURL
        try FileManager.default.createDirectory(at: root.appendingPathComponent("album"), withIntermediateDirectories: true)
        let direct = root.appendingPathComponent("album/cover.jpg")
        let mirrored = root.appendingPathComponent("mirrored.jpg")
        try Data([1]).write(to: direct)
        try Data([2]).write(to: mirrored)
        defer {
            try? FileManager.default.removeItem(at: direct)
            try? FileManager.default.removeItem(at: mirrored)
        }
        let names = availableCoverFileNames()
        var identities: [String: String?] = [:]
        let album = coverSource(reference: "album/cover.jpg", songID: nil, availableFileNames: names, identities: &identities)
        let fallback = coverSource(reference: "server/path/cover.jpg", songID: "mirrored", availableFileNames: names, identities: &identities)
        let missing = coverSource(reference: "missing.jpg", songID: "uncached", availableFileNames: names, identities: &identities)
        try require(album?.fileName == "album/cover.jpg", "Nested local album cover was lost")
        try require(fallback?.fileName == "mirrored.jpg", "Server cover did not use the local song mirror")
        try require(missing == nil, "Uncached cover unexpectedly resolved")
        try require(identities["missing.jpg"] == nil && identities["uncached.jpg"] == nil, "Missing files reached the cover reader")
        print("PASS: cover inventory preserves nested artwork and server-song mirrors while skipping missing files")
    }

    /// A 30-second background window used to end a rebuild before its manifest
    /// was saved, so every window wiped the index and wrote the same first few
    /// hundred items again. The interrupted run must leave a checkpoint the
    /// next run continues from, with the recently played song already in.
    private static func interruptedRebuildResumes(
        library: MusicLibrary,
        service: SpotlightIndexService
    ) async throws {
        let total = 1200
        library.smokeSongs = (0..<total).map {
            Song(id: String(format: "bulk-%04d", $0), title: "Bulk smoke \($0)")
        }
        library.smokeAlbums = []
        library.smokeArtists = []
        library.playlists = []
        library.recentPlaybackSongIDsForSync = ["bulk-0007"]
        try saveManifest(SpotlightIndexManifest(schemaVersion: 0, signaturesByIdentifier: [:]), to: service.manifestURL)
        let snapshot = service.makeSmokeSnapshot(library: library)
        let manifestURL = service.manifestURL
        let thumbnailDirectoryURL = service.thumbnailDirectoryURL
        let interrupted = Task.detached {
            await performSynchronization(
                snapshot: snapshot,
                manifestURL: manifestURL,
                thumbnailDirectoryURL: thumbnailDirectoryURL,
                status: SpotlightIndexStatus()
            )
        }
        var sawFirstBatch = false
        for _ in 0..<200 {
            if try await indexedRows().keys.contains(where: { $0.hasPrefix("song:bulk-") }) {
                sawFirstBatch = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        interrupted.cancel()
        let interruptedResult = await interrupted.value
        try require(sawFirstBatch, "Rebuild never committed a batch")
        try require(!interruptedResult, "Interrupted rebuild reported success")

        guard let checkpoint = loadManifest(from: manifestURL) else {
            throw SmokeFailure(description: "Interrupted rebuild left no checkpoint")
        }
        let confirmed = checkpoint.signaturesByIdentifier.filter {
            $0.value != SpotlightIndexCheckpoint.unconfirmedSignature
        }
        try require(
            !confirmed.isEmpty && confirmed.count < total,
            "Checkpoint kept \(confirmed.count) of \(total) items"
        )
        try require(confirmed["song:bulk-0007"] != nil, "Recently played song was not written first")
        let state = await fetchClientState(from: CSSearchableIndex(name: kSpotlightIndexName))
        try require(state.data == clientState(for: checkpoint), "Checkpoint and client state disagree")
        let resumedPlan = SpotlightIndexPlanner.makePlan(
            currentRecords: prepareSnapshot(snapshot)!.records,
            previousManifest: checkpoint,
            schemaVersion: schemaVersion
        )
        try require(!resumedPlan.requiresFullRebuild, "Resume would wipe the index again")
        try require(
            resumedPlan.identifiersToUpsert.count == total - confirmed.count,
            "Resume plans \(resumedPlan.identifiersToUpsert.count) upserts after \(confirmed.count) were kept"
        )
        print("PASS: interrupted rebuild keeps \(confirmed.count) committed items and the recently played song")

        let finished = await performSynchronization(
            snapshot: snapshot,
            manifestURL: manifestURL,
            thumbnailDirectoryURL: thumbnailDirectoryURL,
            status: SpotlightIndexStatus()
        )
        try require(finished, "Resumed synchronization failed")
        var expected = ["control": "Unrelated control"]
        for song in library.smokeSongs { expected["song:\(song.id)"] = song.title }
        try await expectRows(expected, label: "resumed rebuild completes the library without starting over")

        try await missingItemsAreRewritten(library: library, service: service, expected: expected)
    }

    /// #346: the manifest said every song was in, yet some could not be found.
    /// Items the system index lost behind the manifest's back must show up as
    /// not indexed when the settings page measures, and be written again.
    private static func missingItemsAreRewritten(
        library: MusicLibrary,
        service: SpotlightIndexService,
        expected: [String: String]
    ) async throws {
        let lost = ["song:bulk-0003", "song:bulk-0500"]
        try await CSSearchableIndex(name: kSpotlightIndexName).deleteSearchableItems(withIdentifiers: lost)
        var trimmed = expected
        for identifier in lost { trimmed.removeValue(forKey: identifier) }
        try await expectRows(trimmed, label: "fixture drops two items from the system index only")

        service.refreshStatus(library: library)
        for _ in 0..<100 where service.status.activity != .idle {
            try await Task.sleep(for: .milliseconds(50))
        }
        try require(service.status.coverage?.remaining == lost.count,
                    "Status reports \(String(describing: service.status.coverage)) after losing \(lost.count) items")
        try require(SpotlightIndexLosses.load(from: lossesURL(besides: service.manifestURL)) == Set(lost), "Lost items were not queued for rewriting")
        print("PASS: settings measurement finds items missing from the system index")

        service.synchronizeIfNeeded(library: library, delay: .seconds(30))
        service.synchronizeIfNeeded(library: library, delay: .seconds(30))
        service.cancelPendingSynchronization()
        try require(SpotlightIndexLosses.load(from: lossesURL(besides: service.manifestURL)) == Set(lost), "Cancelling debounced work lost the rewrite queue")
        print("PASS: replacement and cancellation during debounce preserve missing identifiers")

        service.synchronizeNow(library: library)
        try await service.waitForCompletion()
        try await expectRows(expected, label: "next synchronization writes the lost items again")
        service.refreshStatus(library: library)
        for _ in 0..<100 where service.status.activity != .idle {
            try await Task.sleep(for: .milliseconds(50))
        }
        try require(service.status.coverage?.isComplete == true, "Coverage not complete after rewriting")
        try require(SpotlightIndexLosses.load(from: lossesURL(besides: service.manifestURL)).isEmpty, "Rewritten items still queued")
    }

    private static func artworkChangesPreserveCoverage(library: MusicLibrary, service: SpotlightIndexService) async throws {
        service.refreshStatus(library: library)
        for _ in 0..<100 where service.status.activity != .idle {
            try await Task.sleep(for: .milliseconds(50))
        }
        let artwork = MetadataAssetStore.shared.artworkDirectoryURL.appendingPathComponent("one.jpg")
        try Data([1]).write(to: artwork)
        defer { try? FileManager.default.removeItem(at: artwork) }
        library.smokeSongs[0].coverArtFileName = "one.jpg"
        service.suspendSynchronization()
        service.artworkPreferenceChanged(library: library)
        for _ in 0..<100 where service.status.activity != .idle {
            try await Task.sleep(for: .milliseconds(50))
        }
        try require(service.status.coverage?.remaining == 0, "Cover change was counted as missing from search")
        try require(service.status.coverage?.awaitingUpdate == 1, "Cover update was not reported immediately")
        try require(service.status.coverage?.isComplete == false, "Cover change retained stale completion status")
        library.smokeSongs[0].coverArtFileName = nil
        try FileManager.default.removeItem(at: artwork)
        service.synchronizeNow(library: library)
        try await service.waitForCompletion()
        print("PASS: cover change refreshes status immediately and keeps existing search coverage")
    }

    private static func staleAndEmptyIndexRepair(library: MusicLibrary, service: SpotlightIndexService) async throws {
        let index = CSSearchableIndex(name: kSpotlightIndexName)
        let baseline = loadManifest(from: service.manifestURL)!
        let stale = CSSearchableItemAttributeSet(contentType: .audio)
        stale.title = "Outdated fixture title"
        stale.setValue("old-version" as NSString, forCustomKey: spotlightContentVersionKey())
        try await index.indexSearchableItems([CSSearchableItem(uniqueIdentifier: "song:one", domainIdentifier: kSongDomain, attributeSet: stale)])
        for _ in 0..<30 {
            if await indexedSignatures()?["song:one"] == "old-version" { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(try await indexedRows()["song:one"] == "Outdated fixture title", "Stale fixture not visible")
        service.refreshStatus(library: library)
        for _ in 0..<100 where service.status.activity != .idle { try await Task.sleep(for: .milliseconds(50)) }
        try require(service.status.coverage?.awaitingUpdate == 1 && service.status.coverage?.isComplete == false,
                    "Stale content with the same identifier was marked current")
        service.synchronizeNow(library: library)
        try await service.waitForCompletion()
        try require(try await indexedRows()["song:one"] == library.smokeSongs[0].title, "Manual build left stale content")
        print("PASS: actual stored version detects and repairs stale content with an unchanged ID")

        // An older app's item has no version attribute. It is present but needs one upgrade write.
        stale.title = "Legacy fixture title"
        stale.setValue(nil, forCustomKey: spotlightContentVersionKey())
        try await index.indexSearchableItems([CSSearchableItem(uniqueIdentifier: "song:one", domainIdentifier: kSongDomain, attributeSet: stale)])
        for _ in 0..<30 {
            if await indexedSignatures()?["song:one"] == "" { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(await indexedSignatures()?["song:one"] == "", "Legacy item not found without its marker")
        service.synchronizeNow(library: library)
        try await service.waitForCompletion()
        try require(await indexedSignatures()?["song:one"] == baseline.signaturesByIdentifier["song:one"], "Legacy item not upgraded")
        print("PASS: legacy records without a version marker receive an incremental upgrade")

        try await index.deleteSearchableItems(withIdentifiers: Array(baseline.signaturesByIdentifier.keys))
        for _ in 0..<30 {
            if await indexedSignatures()?.isEmpty == true { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(await indexedSignatures()?.isEmpty == true, "Empty-index injection failed")
        let client = await fetchClientState(from: index)
        try require(client.data == clientState(for: baseline), "Deletion unexpectedly changed client state")
        service.synchronizeNow(library: library)
        try await service.waitForCompletion()
        try require(await indexedSignatures() == baseline.signaturesByIdentifier && service.status.coverage?.isComplete == true,
                    "Manual build failed to recover a fully empty index")
        print("PASS: a fully empty index repairs itself even when its client state matches the manifest")
    }

    private static func systemReindexRequests(library: MusicLibrary, service: SpotlightIndexService) async throws {
        service.suspendSynchronization()
        let connection = service.indexConnection!
        var acknowledged = false
        connection.delegate.searchableIndex(connection.index, reindexSearchableItemsWithIdentifiers: ["song:one", "song:removed"]) {
            acknowledged = service.recoveryJournal.request?.identifiers == ["song:one", "song:removed"]
        }
        try require(acknowledged, "System request was acknowledged before it was persisted")
        let relaunched = SpotlightIndexService()
        try require(relaunched.needsSynchronization && relaunched.recoveryJournal.request != nil, "Restart lost the system request")
        let removed = CSSearchableItemAttributeSet(contentType: .audio)
        removed.title = "Removed fixture"
        try await connection.index.indexSearchableItems([CSSearchableItem(uniqueIdentifier: "song:removed", domainIdentifier: kSongDomain, attributeSet: removed)])
        // Let the callback reach the main actor before starting the manual run.
        await Task.yield()
        service.synchronizeNow(library: library)
        try await service.waitForCompletion()
        try require(service.recoveryJournal.request == nil, "Completed recovery was not cleared")
        try require(await indexedSignatures()?["song:removed"] == nil, "Requested deleted item survived recovery")
        connection.delegate.searchableIndex(connection.index, reindexAllSearchableItemsWithAcknowledgementHandler: {})
        await Task.yield()
        service.synchronizeNow(library: library)
        try await service.waitForCompletion()
        try require(service.recoveryJournal.request == nil && service.status.coverage?.isComplete == true, "Full system recovery did not complete")
        print("PASS: system requests persist before acknowledgment, survive relaunch, and repair or delete requested items")
    }

    private static func deletionNeedsVerification(library: MusicLibrary, service: SpotlightIndexService) async throws {
        let recovery = try service.recoveryJournal.record(identifiers: ["song:removed"])
        var actual = await indexedSignatures()!
        actual["song:removed"] = "stale"
        let delayed = actual
        let deletionStatus = SpotlightIndexStatus()
        let succeeded = await performSynchronization(
            snapshot: service.makeSmokeSnapshot(library: library), manifestURL: service.manifestURL,
            thumbnailDirectoryURL: service.thumbnailDirectoryURL, status: deletionStatus,
            recovery: recovery, querySignatures: { delayed })
        try require(!succeeded && deletionStatus.coverage?.isComplete == false, "An acknowledged deletion was treated as query-confirmed")
        let saved = loadManifest(from: service.manifestURL)!
        try require(saved.signaturesByIdentifier["song:removed"] == "", "Unverified deletion was not retained for retry")
        let unavailable = await performSynchronization(
            snapshot: service.makeSmokeSnapshot(library: library), manifestURL: service.manifestURL,
            thumbnailDirectoryURL: service.thumbnailDirectoryURL, status: deletionStatus,
            querySignatures: { nil })
        try require(!unavailable && loadManifest(from: service.manifestURL)?.signaturesByIdentifier["song:removed"] == "",
                    "A query failure lost the unconfirmed deletion")
        service.synchronizeNow(library: library)
        try await service.waitForCompletion()
        try require(service.recoveryJournal.request == nil, "Retried deletion left recovery pending")
        print("PASS: deletions also wait for query visibility and survive interruption in the manifest")
    }

    private static func searchDiagnosticsCoverShortTitles(library: MusicLibrary, service: SpotlightIndexService) async throws {
        library.smokeSongs.append(Song(id: "aaa-diagnostic-control", title: "晴天"))
        library.smokeSongs.append(Song(id: "diagnostic-short", title: "绿光"))
        library.smokeSongs.append(Song(id: "diagnostic-long", title: "待你归来"))
        library.smokeSongs.append(Song(id: "diagnostic-stale", title: "旧的标题"))
        library.recentPlaybackSongIDsForSync = ["diagnostic-short", "diagnostic-short", "absent"]
        let selected = searchDiagnosticSamples(songs: library.smokeSongs, prioritySongIDs: library.recentPlaybackSongIDsForSync)
        try require(selected.first?.identifier == "song:diagnostic-short", "The recently replayed failing song was omitted")
        try require(selected.filter { $0.identifier == "song:diagnostic-short" }.count == 1, "Diagnostic samples were duplicated")
        try require(selected.contains { $0.identifier == "song:aaa-diagnostic-control" }, "Title-group control was lost")
        let snapshot = service.makeSmokeSnapshot(library: library)
        let complete = await performSynchronization(snapshot: snapshot, manifestURL: service.manifestURL,
            thumbnailDirectoryURL: service.thumbnailDirectoryURL, status: SpotlightIndexStatus())
        try require(complete, "Diagnostic sample indexing failed")
        let context = CSSearchQueryContext()
        context.fetchAttributes = []
        let query = CSSearchQuery(queryString: "title == \"绿光\"cd", queryContext: context)
        let match = await diagnosticMatch(query, identifier: "song:diagnostic-short")
        try require(match.hasPrefix("hit"), "Short Chinese title predicate failed: \(match)")
        let reports = await searchDiagnostics(for: [
            SearchDiagnosticSample(group: "target", identifier: "song:diagnostic-short", title: "绿光"),
            SearchDiagnosticSample(group: "stale", identifier: "song:diagnostic-stale", title: "绿光"),
        ])
        try require(reports.count == 2, "Targeted diagnostics did not complete")
        try require(reports[0].stored.items["song:diagnostic-short"]?.title == "绿光", "Stored title was not read back")
        try require(reports[0].stored.items["song:diagnostic-short"]?.keywords?.contains("绿光") == true, "Stored keywords were not read back")
        try require(reports[0].user.items["song:diagnostic-short"] != nil, "User query did not match the target")
        try require(reports[0].ranked.failure == nil, "Ranked query failed")
        try require(reports[1].stored.items["song:diagnostic-stale"]?.title == "旧的标题", "Stale metadata could not be distinguished from a missing item")
        try require(reports[1].title.count > 0 && reports[1].title.items["song:diagnostic-stale"] == nil,
                    "Another item's title match was mistaken for the requested song")
        let cancelled = await searchDiagnostics(for: selected, shouldContinue: { false })
        try require(cancelled.isEmpty, "Disabled diagnostics still ran queries")
        print("PASS: recent failing songs are sampled, actual fields are read back, and another item's matches cannot mask stale metadata")
        searchDiagnosticGate.resetForTesting()
        await logSearchDiagnostics(snapshot: snapshot, prepared: prepareSnapshot(snapshot)!, found: await indexedSignatures())
        let manifestBefore = try Data(contentsOf: service.manifestURL)
        let rowsBefore = try await indexedRows()
        let greenIndex = library.smokeSongs.firstIndex { $0.id == "diagnostic-short" }!
        library.smokeSongs[greenIndex].title = "绿光改名"
        let logOffset = SmokeLog.shared.snapshot().count
        await service.prepareDiagnosticsForExport(library: library)
        let exported = SmokeLog.shared.snapshot().dropFirst(logOffset)
        try require(exported.contains { $0.contains("search diagnostics finished") && $0.contains("trigger=export") },
                    "Explicit export skipped the probe after a recent status measurement or returned before completion")
        try require(exported.contains { $0.contains("group=priority1") && $0.contains("titleMatches=false") && $0.contains("versionMatches=false") },
                    "Export did not capture newly changed metadata")
        let rowsAfter = try await indexedRows()
        try require(rowsAfter == rowsBefore && (try Data(contentsOf: service.manifestURL)) == manifestBefore,
                    "Diagnostic export changed the index or manifest")
        library.smokeSongs[greenIndex].title = "绿光"
        print("PASS: explicit export captures fresh mismatches despite throttling, awaits completion, and does not repair the index")
        let timeout = await diagnosticMatch(SilentDiagnosticQuery(queryString: "title == \"never\"", queryContext: context), identifier: "none")
        try require(timeout == "timeout", "An unresponsive diagnostic query did not time out")
        print("PASS: short Chinese title matching is checked separately, and diagnostic queries have a bounded timeout")
    }

    private static func staleRewriteHintsDoNotRepeatWrites(library: MusicLibrary, service: SpotlightIndexService) async throws {
        let found = await indexedSignatures()!
        let queries = QueryVisibilityFixture([found, found])
        let succeeded = await performSynchronization(
            snapshot: service.makeSmokeSnapshot(library: library), manifestURL: service.manifestURL,
            thumbnailDirectoryURL: service.thumbnailDirectoryURL, status: SpotlightIndexStatus(),
            missingFromIndex: Set(found.keys), querySignatures: { await queries.next() })
        let reads = await queries.reads
        try require(succeeded && reads == 1, "Stale rewrite hints repeated acknowledged writes despite current query versions (query reads=\(reads))")
        let confirmed = loadManifest(from: service.manifestURL)!
        let interrupted = SpotlightIndexVerification.manifest(confirmed, markingUnconfirmed: Set(found.keys))
        try saveManifest(interrupted, to: service.manifestURL)
        try await applyBatch(to: CSSearchableIndex(name: kSpotlightIndexName), deletingIdentifiers: [],
            searchableItems: [], clientState: clientState(for: interrupted))
        let recovered = await performSynchronization(snapshot: service.makeSmokeSnapshot(library: library),
            manifestURL: service.manifestURL, thumbnailDirectoryURL: service.thumbnailDirectoryURL, status: SpotlightIndexStatus())
        try require(recovered && loadManifest(from: service.manifestURL) == confirmed, "Query-confirmed progress did not repair the durable checkpoint")
        print("PASS: current query versions discard obsolete rewrite hints and recover interrupted checkpoints without rewriting items")
    }

    private static func committedWritesNeedVerification(library: MusicLibrary, service: SpotlightIndexService) async throws {
        let realFound = await indexedSignatures()!
        let withheld = realFound.filter { $0.key != "song:emoji" }
        let status = SpotlightIndexStatus()
        let result = await performSynchronization(
            snapshot: service.makeSmokeSnapshot(library: library),
            manifestURL: service.manifestURL,
            thumbnailDirectoryURL: service.thumbnailDirectoryURL,
            status: status,
            querySignatures: { withheld }
        )
        try require(!result, "Batch acknowledgment was mistaken for query visibility")
        try require(status.coverage?.remaining == 1 && status.coverage?.isComplete == false, "Missing query result was shown as complete")
        let checkpoint = loadManifest(from: service.manifestURL)!
        try require(checkpoint.signaturesByIdentifier["song:emoji"] == "", "Unverified write was not persisted for retry")
        let client = await fetchClientState(from: CSSearchableIndex(name: kSpotlightIndexName))
        try require(client.data == clientState(for: checkpoint), "Verification checkpoint and client state differ")
        let repaired = await performSynchronization(
            snapshot: service.makeSmokeSnapshot(library: library),
            manifestURL: service.manifestURL,
            thumbnailDirectoryURL: service.thumbnailDirectoryURL,
            status: status
        )
        try require(repaired && status.coverage?.isComplete == true, "Persisted retry did not converge after query visibility recovered")
        let unavailable = await performSynchronization(
            snapshot: service.makeSmokeSnapshot(library: library),
            manifestURL: service.manifestURL,
            thumbnailDirectoryURL: service.thumbnailDirectoryURL,
            status: status,
            querySignatures: { nil }
        )
        try require(!unavailable && status.coverage?.isVerified == false && status.coverage?.isComplete == false,
                    "Unavailable query was shown as confirmed")
        let delayed = QueryVisibilityFixture([withheld, withheld, realFound])
        let converged = await performSynchronization(
            snapshot: service.makeSmokeSnapshot(library: library),
            manifestURL: service.manifestURL,
            thumbnailDirectoryURL: service.thumbnailDirectoryURL,
            status: status,
            missingFromIndex: ["song:emoji"],
            querySignatures: { await delayed.next() }
        )
        let queryCount = await delayed.reads
        try require(converged && status.coverage?.isComplete == true && queryCount == 3,
                    "Delayed visibility did not converge through verification retries")
        print("PASS: committed writes await query visibility, persist missing items, and recover without rebuilding")
    }
}

@main
struct SpotlightIndexSmoke {
    @MainActor
    static func main() async {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 90) {
            print("FAIL: Spotlight probe exceeded its 90-second budget")
            exit(2)
        }
        var failed = false
        do { try await SpotlightIndexService.runRegression() }
        catch { print("FAIL: \(error)"); failed = true }
        do {
            try await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: kSpotlightDomains + [SmokeStorage.controlDomain])
            LibraryMaintenanceDefaults.store.removePersistentDomain(forName: SmokeStorage.defaultsName)
            print("PASS: probe index and defaults cleaned")
        } catch {
            print("FAIL: probe cleanup: \(error)")
            failed = true
        }
        exit(failed ? 1 : 0)
    }
}

private final class SilentDiagnosticQuery: CSSearchQuery, @unchecked Sendable {
    override func start() {}
    override func cancel() {}
}

extension SpotlightSearchDiagnosticGate {
    func resetForTesting() { lock.withLock { lastStart = .distantPast } }
}
