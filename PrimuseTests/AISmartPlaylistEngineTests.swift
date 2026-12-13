import Foundation
import PrimuseKit
import XCTest
import SwiftUI
import UIKit
@testable import Primuse

@MainActor
final class AISmartPlaylistEngineTests: XCTestCase {
    func testEditingPinnedSceneRefreshesItsTitleAndSongsWithoutMovingThePin() async throws {
        let suite = "ListeningSceneTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        library.addSongs([song(id: "one", title: "One", path: "/one.flac"), song(id: "two", title: "Two", path: "/two.flac")])
        for _ in 0..<100 where library.musicSongs.count != 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        var scene = SmartPlaylist(name: "Old scene", kind: .ai, aiConfiguration:
            AISmartPlaylistConfiguration().replacingScene(prompt: "sad", selections: [
                selection(songID: "one", title: "One", path: "/one.flac")
            ]))
        library.saveSmartPlaylist(scene)
        let service = ListeningIntentService(defaults: defaults)
        service.setAICurationEnabled(false)
        service.refresh(library: library)
        service.setSmartPlaylistPinned(true, playlistID: scene.id)
        service.setPinned(true, intentID: "builtin:pop")
        let pins = service.configuration.pinnedIDs
        let intentID = ListeningIntent.smartPlaylistIntentID(scene.id)
        XCTAssertEqual(service.smartPlaylistCounts[intentID], 1)
        scene.name = "New scene"
        scene.aiConfiguration = scene.aiConfiguration?.replacingScene(prompt: "sweet", selections: [
            selection(songID: "one", title: "One", path: "/one.flac"),
            selection(songID: "two", title: "Two", path: "/two.flac")
        ])
        library.saveSmartPlaylist(scene)
        service.refresh(library: library)
        service.setSmartPlaylistPinned(true, playlistID: scene.id)
        XCTAssertEqual(service.smartPlaylistCounts[intentID], 2)
        XCTAssertEqual(service.smartPlaylistNames[intentID], "New scene")
        XCTAssertEqual(service.configuration.pinnedIDs, pins)
    }

    func testSceneEditorRestoresSavedPrompt() async throws {
        let suite = "ListeningSceneEditorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory)
        let intelligence = MusicIntelligenceService(
            settingsStore: AISettingsStore(defaults: defaults, syncsThroughICloud: false),
            recommendationReuseDefaults: defaults
        )
        let prompt = "适合求婚的温柔情歌，排除分手和遗憾主题。"
        let playlist = SmartPlaylist(name: "求婚", kind: .ai, aiConfiguration:
            AISmartPlaylistConfiguration().replacingScene(prompt: prompt, selections: []))
        let host = UIHostingController(rootView: AIPlaylistEditorView(existing: playlist)
            .environment(library).environment(intelligence)
            .environment(\.locale, Locale(identifier: "zh-Hans")))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(500))
        func textViews(_ view: UIView) -> [UITextView] {
            (view as? UITextView).map { [$0] } ?? view.subviews.flatMap(textViews)
        }
        XCTAssertTrue(textViews(host.view).contains { $0.text == prompt })
        let image = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "listening-scene-editor"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testAIPlaylistResolvesPortableIdentitiesInGeneratedOrder() async throws {
        let storageDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseAISmartPlaylistTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: storageDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: storageDirectory) }

        let library = MusicLibrary(storageDirectory: storageDirectory)
        library.sourceIdentityResolver = { sourceID in
            sourceID == "local-source" ? "shared-account" : nil
        }
        let first = song(id: "local-one", title: "First", path: "/one.flac")
        let second = song(id: "local-two", title: "Second", path: "/two.flac")
        library.addSongs([first, second], affectedSourceIDs: ["local-source"])
        for _ in 0..<100 where library.visibleSongs.count != 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(library.visibleSongs.map(\.id), [first.id, second.id])

        let playlist = SmartPlaylist(
            name: "Generated",
            kind: .ai,
            aiConfiguration: AISmartPlaylistConfiguration(selections: [
                selection(
                    songID: "remote-two",
                    title: "Second",
                    path: "/two.flac",
                    accountID: "shared-account"
                ),
                selection(songID: first.id, title: first.title, path: first.filePath),
                selection(songID: "missing", title: "Missing", path: "/missing.flac"),
                selection(songID: first.id, title: first.title, path: first.filePath),
            ])
        )

        let matches = SmartPlaylistEngine.match(
            playlist,
            in: library,
            history: .shared
        )

        XCTAssertEqual(matches.map(\.id), [second.id, first.id])
    }

    /// 本机文件的 id 每台设备都不同:对方记下的是读标签前的标题、不知道时长,只有路径对得上;同一路径在别的源上的那首不算。
    func testAIPlaylistFindsADeviceLocalFileByPathAfterItsIDChanged() async throws {
        let storageDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseAISmartPlaylistTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storageDirectory) }

        let library = MusicLibrary(storageDirectory: storageDirectory)
        let elsewhere = Song(id: "nas-copy", title: "take", artistName: "Artist", duration: 180,
                             fileFormat: .flac, filePath: "/Imported/take.flac", sourceID: "nas-source")
        let local = Song(id: "local-take", title: "Tagged Take", artistName: "Artist", duration: 181,
                         fileFormat: .flac, filePath: "/Imported/take.flac", sourceID: "local-source")
        library.addSongs([elsewhere, local], affectedSourceIDs: ["nas-source", "local-source"])
        for _ in 0..<100 where library.visibleSongs.count != 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        library.deviceLocalSourceIDsProvider = { ["local-source"] }

        let playlist = SmartPlaylist(
            name: "Generated",
            kind: .ai,
            aiConfiguration: AISmartPlaylistConfiguration(selections: [
                AISmartPlaylistSelection(identity: SongIdentity(
                    songID: "sender-id", title: "take", artistName: nil, duration: 0,
                    cloudAccountID: nil, filePath: "/Imported/take.flac"
                )),
            ])
        )

        XCTAssertEqual(SmartPlaylistEngine.match(playlist, in: library, history: .shared).map(\.id), [local.id])
    }

    func testRecommendationPayloadCapsSongsAndFindsHistoryBeyondTheCap() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let history = PlayHistoryStore(storeURL: dir.appendingPathComponent("history.json"))
        var tail = song(id: "history", title: "Night Ferry", path: "/tail")
        history.record(song: tail, startedAt: Date().addingTimeInterval(-3600), listenedSec: 180)
        tail.artistName = "Updated artist"
        tail.genre = "Jazz"
        var laterCopy = tail
        laterCopy.genre = "Other"
        let initial = (0..<150).map { song(id: "track-\($0)", title: "Track \($0)", path: "/track/\($0)") }
        let rows = [song(id: "", title: "Empty", path: "/empty"), initial[0]] + initial + [tail, laterCopy]
        let request = try XCTUnwrap(AIRecommendationContextBuilder.request(
            scene: .automatic, candidates: rows, candidateLimit: 500_000, history: history
        ))
        XCTAssertEqual(request.candidates.map(\.songID), Array(initial.prefix(100).map(\.id)))
        XCTAssertEqual(request.preferences.first?.artist, tail.artistName)
        XCTAssertEqual(request.preferences.first?.genre, "Jazz")
        let album = AIRecommendationAlbumCandidate(albumKey: "a", title: "Harbour", artist: "North", trackCount: 4)
        let albumsOnly = AIRecommendationContextBuilder.request(
            scene: .automatic, candidates: [], candidateLimit: 0, unit: .albums, albumCandidates: [album], history: history
        )
        XCTAssertEqual(albumsOnly?.albumCandidates.map(\.albumKey), ["a"])
        XCTAssertNil(AIRecommendationContextBuilder.request(scene: .automatic, candidates: [], history: history))
    }

    func testThousandSongFillResumesShortBatchesWithoutRepeatingSelections() async {
        let rows = (0..<1030).map { song(id: String($0), title: "Test \($0)", path: "/\($0)") }
        var ids = Array(rows.prefix(6).map(\.id))
        var batches = 0
        let count = await AIPlaylistGeneration.fill(to: 1000, startingWith: ids, candidates: { excluded in
            XCTAssertEqual(excluded, Set(ids))
            return Array(rows.lazy.filter { !excluded.contains($0.id) }.prefix(110))
        }, request: { page, requested, appending in
            XCTAssertTrue(appending)
            XCTAssertLessThanOrEqual(page.count, 100)
            XCTAssertLessThanOrEqual(requested, 30)
            let additions = page.prefix(min(requested, batches.isMultiple(of: 2) ? 5 : 30)).map(\.id)
            ids.append(contentsOf: additions)
            batches += 1
            return .added(additions)
        })
        XCTAssertEqual(count, 1000)
        XCTAssertEqual(ids, rows.prefix(1000).map(\.id))
        XCTAssertGreaterThan(batches, 34)
    }

    func testCandidateRefillsCanSaveAThousandUniquePortableSongs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        library.sourceIdentityResolver = { _ in "shared-catalog" }
        let tracks = (0..<1002).map { song(id: String($0), title: "Track \($0)", path: "/\($0).flac") }
        var aliases = Array(tracks.prefix(110))
        for index in aliases.indices {
            aliases[index].id = "mirror-\(index)"
            aliases[index].sourceID = "mirror"
        }
        library.addSongs(tracks + aliases)
        await library.waitForPendingIndex()
        library.setDisliked(songID: "1001", isDisliked: true)
        let existing = library.portableSongIdentity(for: tracks[0])
        let finder = AIPlaylistCandidateFinder(queries: ["Track"], library: library, existing: [existing])
        var selected: [String] = []
        var requests = 0
        let count = await AIPlaylistGeneration.fill(to: 1000, startingWith: [], candidates: { excluded in
            await finder.next(excluding: excluded, selectedIDs: selected)
        }, request: { page, requested, _ in
            requests += 1
            let ids = page.prefix(requested).map(\.id)
            selected.append(contentsOf: ids)
            return .added(ids)
        })
        let selections = selected.compactMap { library.visibleSong(id: $0) }.map {
            AISmartPlaylistSelection(identity: library.portableSongIdentity(for: $0))
        }
        let saved = AISmartPlaylistConfiguration().appending(prompt: "Track", selections: selections)
        XCTAssertEqual(count, 1000)
        XCTAssertEqual(saved.selections.count, 1000)
        XCTAssertEqual(Set(saved.selections.map(\.identity.filePath)), Set((1...1000).map { "/\($0).flac" }))
        XCTAssertGreaterThanOrEqual(requests, 34)
    }

    func testPlaylistRefillRetriesShortLimitAndStopsOnRepeatedEmptyOrHardFailure() async {
        let rows = (0..<205).map { song(id: String($0), title: "Test \($0)", path: "/\($0)") }
        var requests: [[String]] = []
        var waits: [Double] = []
        let count = await AIPlaylistGeneration.fill(to: 101, startingWith: [], candidates: { excluded in
            Array(rows.lazy.filter { !excluded.contains($0.id) }.prefix(100))
        }, request: { page, _, appending in
            requests.append(page.map(\.id))
            switch requests.count {
            case 1: return .retry(after: 4.1)
            case 2:
                XCTAssertFalse(appending)
                return .added([page[0].id])
            case 3:
                XCTAssertTrue(appending)
                return .empty
            default: return .empty
            }
        }, wait: { waits.append($0) })
        XCTAssertEqual(count, 1)
        XCTAssertEqual(waits, [5])
        XCTAssertEqual(requests.count, 4)
        if requests.count == 4 {
            XCTAssertEqual(requests[0], requests[1])
            XCTAssertTrue(Set(requests[2]).isDisjoint(with: requests[3]))
        }

        var calls = 0
        let retained = await AIPlaylistGeneration.fill(to: 1000, startingWith: ["saved"], candidates: { _ in rows },
            request: { _, _, _ in calls += 1; return .stopped })
        XCTAssertEqual(retained, 1)
        XCTAssertEqual(calls, 1)
    }

    func testPlaylistRefillHandlesExhaustionAndCancellationWhileWaiting() async {
        let rows = [song(id: "only", title: "Only", path: "/one")]
        var calls = 0
        let exhausted = await AIPlaylistGeneration.fill(to: 1000, startingWith: [], candidates: { _ in rows },
            request: { page, count, _ in
                calls += 1
                XCTAssertEqual(count, 1)
                return .added(page.map(\.id))
            })
        XCTAssertEqual(exhausted, 1)
        XCTAssertEqual(calls, 1)

        var attempts = 0
        let task = Task { @MainActor in
            await AIPlaylistGeneration.fill(to: 100, startingWith: ["saved"], candidates: { _ in rows }, request: { _, _, _ in
                attempts += 1
                return .retry(after: 60)
            }, wait: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
            })
        }
        let retained = await task.value
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(retained, 1)
    }

    private func song(id: String, title: String, path: String) -> Song {
        Song(
            id: id,
            title: title,
            artistName: "Artist",
            duration: 180,
            fileFormat: .flac,
            filePath: path,
            sourceID: "local-source"
        )
    }

    private func selection(
        songID: String,
        title: String,
        path: String,
        accountID: String? = nil
    ) -> AISmartPlaylistSelection {
        AISmartPlaylistSelection(identity: SongIdentity(
            songID: songID,
            title: title,
            artistName: "Artist",
            duration: 180,
            cloudAccountID: accountID,
            filePath: path
        ))
    }
}

/// 规则歌单的匹配结果按输入版本缓存: 歌曲内容、规则、歌单成员任一变了, 下一次
/// 取到的就是新结果; 随机排序每次取用照旧重新洗牌、截断。
@MainActor
final class SmartPlaylistEngineCacheTests: XCTestCase {
    func testPersistentPlaybackRulesAndSortCrossCandidateBatches() async throws {
        let suite = "SmartPlaylistHistory-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        let history = PlayHistoryStore(storeURL: directory.appendingPathComponent("history.json"), temporaryLedger: true,
                                       defaults: defaults)
        let ledger = try await history.historyDatabase()
        let stored = [("id-0", 2, 100), ("id-256", 3, 500), ("id-514", 4, 300)]
        let plays = stored.flatMap { id, count, timestamp in
            (0..<count).map { offset in
                ListeningLedger.Play(songID: id, title: id, artist: "Solace", album: "Rainfall",
                                     playedAt: Date(timeIntervalSince1970: Double(timestamp + offset)),
                                     listenedSec: 42, sourceID: "local-source")
            }
        }
        _ = try await Task.detached { try ledger.insert(plays) }.value
        XCTAssertTrue(history.entries.isEmpty)
        let smart = SmartPlaylist(name: "Played", rules: [.init(field: .playCount, op: .greaterThan, value: "1")],
                                  sortField: .lastPlayedAt, sortDirection: .descending)
        let plan = SmartPlaylistEngine.makeEvaluationPlan(for: smart, in: library, history: history)
        let candidates = (0...514).map { song(id: "id-\($0)", title: "Track \($0)") }
        let result = try SmartPlaylistEngine.catalogMatch(plan: plan, excludedSourceID: nil) { consume in
            for song in candidates { try consume(song) }
        }
        XCTAssertEqual(result.ids, ["id-256", "id-514", "id-0"])
        let preview = SmartPlaylistEngine.evaluatePreview(songs: candidates, plan: plan)
        XCTAssertEqual(preview.previewCovers.map(\.id), result.ids)
    }

    func testCachedMatchFollowsSongsRulesAndMembership() async throws {
        let storageDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseSmartPlaylistCache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storageDirectory) }
        let library = MusicLibrary(storageDirectory: storageDirectory)
        var two = song(id: "two", title: "Hate Two")
        library.addSongs([song(id: "one", title: "Love One"), two, song(id: "three", title: "Love Three")])
        for _ in 0..<100 where library.visibleSongs.count != 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(library.visibleSongs.count, 3)

        let love = SmartPlaylist(name: "Love", rules: [.init(field: .title, op: .contains, value: "love")])
        func ids(_ smart: SmartPlaylist) -> Set<String> {
            Set(SmartPlaylistEngine.match(smart, in: library, history: .shared).map(\.id))
        }
        XCTAssertEqual(ids(love), ["one", "three"])
        XCTAssertEqual(ids(love), ["one", "three"])

        two.title = "Love Two"
        library.replaceSongs([two], maintenance: .immediate)
        XCTAssertEqual(ids(love), ["one", "two", "three"])

        var edited = love
        edited.rules = [.init(field: .title, op: .contains, value: "three")]
        XCTAssertEqual(ids(edited), ["three"])

        let playlist = library.createPlaylist(name: "Picked")
        let inPlaylist = SmartPlaylist(
            name: "In playlist",
            rules: [.init(field: .isInPlaylist, op: .equals, value: playlist.id)]
        )
        XCTAssertTrue(ids(inPlaylist).isEmpty)
        library.add(songIDs: ["one"], toPlaylist: playlist.id)
        XCTAssertEqual(ids(inPlaylist), ["one"])

        let random = SmartPlaylist(name: "Random", limit: 2, sortField: .random)
        for _ in 0..<6 {
            let picked = SmartPlaylistEngine.match(random, in: library, history: .shared)
            XCTAssertEqual(picked.count, 2)
            XCTAssertTrue(Set(picked.map(\.id)).isSubset(of: ["one", "two", "three"]))
        }
    }

    func testCompiledDateRulesPlayStatsSortAndOffMainPreviewWithoutCachePollution() async throws {
        let storageDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseSmartPlaylistCompiled-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storageDirectory) }

        let library = MusicLibrary(storageDirectory: storageDirectory)
        let history = PlayHistoryStore(storeURL: storageDirectory.appendingPathComponent("history.json"), temporaryLedger: true)
        let now = Date()
        let recentDate = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -2, to: now))
        let olderDate = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -20, to: now))
        let fixedDayStart = Calendar.current.startOfDay(for: try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -40, to: now)))
        let fixedDay = try XCTUnwrap(Calendar.current.date(byAdding: .hour, value: 9, to: fixedDayStart))
        let fixedDayLaterText = ISO8601DateFormatter().string(
            from: try XCTUnwrap(Calendar.current.date(byAdding: .hour, value: 14, to: fixedDayStart))
        )

        let recentSong = Song(
            id: "recent", title: "Recent", artistName: "Artist", duration: 120,
            fileFormat: .flac, filePath: "/recent.flac", sourceID: "source-a", dateAdded: recentDate
        )
        let olderSong = Song(
            id: "older", title: "Older", artistName: "Artist", duration: 240,
            fileFormat: .flac, filePath: "/older.flac", sourceID: "source-b", dateAdded: olderDate
        )
        let fixedSong = Song(
            id: "fixed", title: "Fixed", artistName: "Artist", duration: 180,
            fileFormat: .flac, filePath: "/fixed.flac", sourceID: "source-a", dateAdded: fixedDay
        )
        library.addSongs([recentSong, olderSong, fixedSong])
        for _ in 0..<100 where library.visibleSongs.count != 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(library.visibleSongs.count, 3)

        history.record(song: olderSong, startedAt: now.addingTimeInterval(-600), listenedSec: 200)
        history.record(song: olderSong, startedAt: now.addingTimeInterval(-300), listenedSec: 200)
        history.record(song: recentSong, startedAt: now.addingTimeInterval(-100), listenedSec: 120)

        let withinWeek = SmartPlaylist(
            name: "Within 7 days",
            rules: [.init(field: .dateAdded, op: .greaterThan, value: "days:7")]
        )
        XCTAssertEqual(SmartPlaylistEngine.match(withinWeek, in: library, history: history).map(\.id), ["recent"])

        let beforeWeek = SmartPlaylist(
            name: "Before 7 days",
            rules: [.init(field: .dateAdded, op: .lessThan, value: "days:7")]
        )
        XCTAssertEqual(Set(SmartPlaylistEngine.match(beforeWeek, in: library, history: history).map(\.id)), ["older", "fixed"])

        let sameDayPlainISO = SmartPlaylist(
            name: "Fixed day",
            rules: [.init(field: .dateAdded, op: .equals, value: fixedDayLaterText)]
        )
        XCTAssertEqual(SmartPlaylistEngine.match(sameDayPlainISO, in: library, history: history).map(\.id), ["fixed"])

        let invalidDate = SmartPlaylist(
            name: "Invalid date",
            rules: [.init(field: .dateAdded, op: .equals, value: "not-a-date")]
        )
        XCTAssertTrue(SmartPlaylistEngine.match(invalidDate, in: library, history: history).isEmpty)

        let byPlayCount = SmartPlaylist(name: "Most played", sortField: .playCount, sortDirection: .descending)
        XCTAssertEqual(
            SmartPlaylistEngine.match(byPlayCount, in: library, history: history).map(\.id),
            ["older", "recent", "fixed"]
        )

        let byLastPlayed = SmartPlaylist(name: "Last played", sortField: .lastPlayedAt, sortDirection: .descending)
        XCTAssertEqual(
            SmartPlaylistEngine.match(byLastPlayed, in: library, history: history).map(\.id),
            ["recent", "older", "fixed"]
        )

        library.smartPlaylistMatchCache.removeAll()
        let draft = SmartPlaylist(
            id: "draft-preview",
            name: "Draft",
            rules: [.init(field: .dateAdded, op: .lessThan, value: "days:7")],
            sortField: .playCount,
            sortDirection: .descending
        )
        let inputs = SmartPlaylistEngine.makePreviewInputs(for: draft, in: library, history: history)
        let summary = await Task.detached(priority: .userInitiated) {
            SmartPlaylistEngine.evaluatePreview(songs: inputs.songs, plan: inputs.plan)
        }.value
        XCTAssertEqual(summary.count, 2)
        XCTAssertEqual(summary.totalDuration, 420)
        XCTAssertEqual(summary.sourceCount, 2)
        XCTAssertEqual(summary.previewCovers.map(\.id), ["older", "fixed"])
        XCTAssertTrue(library.smartPlaylistMatchCache.isEmpty)
    }

    func testCoverFlowBackdropWithArtworkLayersStaysBoundedWithoutLayoutLoop() async throws {
        let side = 32
        let pixels = Data(repeating: 140, count: side * side)
        let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
        let cgImage = try XCTUnwrap(CGImage(
            width: side,
            height: side,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: side,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))

        let coverSong = Song(
            id: "coverflow-loop-\(UUID().uuidString)",
            title: "Cover Track",
            artistName: "Artist",
            duration: 180,
            fileFormat: .flac,
            filePath: "/coverflow.flac",
            sourceID: "local-source",
            coverArtFileName: "coverflow-test.jpg"
        )
        CoverFlowArtworkCache.shared.insert(
            cgImage,
            source: cgImage,
            forKey: CoverFlowArtwork.cacheKey(for: coverSong)
        )

        var reportedSizes: [CGSize] = []
        let probeView = VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "为你挑选").font(.title)
            Text(verbatim: "36 首歌曲")
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            CoverFlowBackdrop(palettes: [.fallback], songs: [coverSong], isAnimating: true)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
                    reportedSizes.append(newSize)
                }
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .frame(width: 360)
        .environment(AppServices.shared.sourceManager)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let originalWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: probeView)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            originalWindow?.makeKeyAndVisible()
        }

        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(reportedSizes.isEmpty)
        XCTAssertLessThanOrEqual(reportedSizes.count, 6)
        for measured in reportedSizes {
            XCTAssertTrue(measured.width.isFinite && measured.height.isFinite)
            XCTAssertLessThanOrEqual(measured.width, 361)
            XCTAssertLessThanOrEqual(measured.height, 220)
        }
    }

    func testPlaylistListViewWithMultiplePlaylistsSettlesCleanly() async throws {
        let suite = "PlaylistListSort-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults)
        _ = library.createPlaylist(name: "Beta")
        _ = library.createPlaylist(name: "Alpha")
        _ = library.createPlaylist(name: "Gamma")

        let services = AppServices.shared
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let originalWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(
            rootView: NavigationStack { PlaylistListView() }
                .environment(library)
                .environment(services.playerService)
                .environment(services.sourcesStore)
                .environment(services.scraperService)
                .environment(services.scraperSettingsStore)
                .environment(services.appleMusic)
                .environment(services.sourceManager)
                .environment(\.appNavigationMode, .standard)
                .defaultAppStorage(defaults)
        )
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            originalWindow?.makeKeyAndVisible()
        }

        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(library.playlists.filter { $0.id != MusicLibrary.likedSongsPlaylistID }.count, 3)
    }

    func testSwipingToDeleteAISmartPlaylistPresentsConfirmationAndDeletes() async throws {
        let suite = "PlaylistListAISwipeDelete-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var libraryRef: MusicLibrary? = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults)
        defer {
            libraryRef = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = try XCTUnwrap(libraryRef)
        await library.whenReady()
        let aiPlaylist = SmartPlaylist(
            name: "AI 夜航歌单",
            kind: .ai,
            aiConfiguration: AISmartPlaylistConfiguration(
                prompts: [AISmartPlaylistPrompt(text: "夜晚安静纯音乐")],
                selections: [AISmartPlaylistSelection(identity: SongIdentity(
                    songID: "one",
                    title: "One",
                    artistName: "Artist",
                    duration: 180,
                    cloudAccountID: nil,
                    filePath: "/one.flac"
                ))]
            )
        )
        let rulePlaylist = SmartPlaylist(
            name: "高频最爱",
            rules: [SmartPlaylistRule(field: .playCount, op: .greaterThan, value: "3")]
        )
        library.saveSmartPlaylist(aiPlaylist)
        library.saveSmartPlaylist(rulePlaylist)
        XCTAssertEqual(Set(library.smartPlaylists.map(\.id)), [aiPlaylist.id, rulePlaylist.id])

        let services = AppServices.shared
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let originalWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        var hostRef: UIViewController? = UIHostingController(
            rootView: NavigationStack { PlaylistListView() }
                .environment(library)
                .environment(services.playerService)
                .environment(services.sourcesStore)
                .environment(services.scraperService)
                .environment(services.scraperSettingsStore)
                .environment(services.appleMusic)
                .environment(services.sourceManager)
                .environment(\.appNavigationMode, .standard)
                .environment(\.locale, Locale(identifier: "zh-Hans"))
                .defaultAppStorage(defaults)
        )
        let host = try XCTUnwrap(hostRef)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            hostRef?.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            hostRef = nil
            originalWindow?.makeKeyAndVisible()
        }

        try await Task.sleep(for: .milliseconds(600))

        func findViews<T: UIView>(of type: T.Type, in root: UIView) -> [T] {
            var found: [T] = []
            if let match = root as? T { found.append(match) }
            for subview in root.subviews {
                found.append(contentsOf: findViews(of: type, in: subview))
            }
            return found
        }

        func invokeAlertAction(style: UIAlertAction.Style) async throws {
            let alert = try XCTUnwrap(host.presentedViewController as? UIAlertController, "Expected removal confirmation alert")
            let action = try XCTUnwrap(alert.actions.first { $0.style == style })
            let handlerBlock = action.value(forKey: "handler")
            host.dismiss(animated: false)
            if let handlerBlock {
                typealias AlertActionHandler = @convention(block) (UIAlertAction) -> Void
                let invoke = unsafeBitCast(handlerBlock as AnyObject, to: AlertActionHandler.self)
                invoke(action)
            }
            try await Task.sleep(for: .milliseconds(500))
        }

        let collectionView = try XCTUnwrap(findViews(of: UICollectionView.self, in: host.view).first)
        collectionView.layoutIfNeeded()
        XCTAssertEqual(collectionView.numberOfSections, 2)

        let swipeGesture = try XCTUnwrap((collectionView.gestureRecognizers ?? []).first {
            String(describing: type(of: $0)).contains("SwipeAction")
        })
        let swipeHandler = try XCTUnwrap(swipeGesture.delegate as? NSObject)
        let swipeController = try XCTUnwrap(swipeHandler.value(forKey: "swipeController") as? NSObject)
        let swipeHost = try XCTUnwrap(swipeController.value(forKey: "swipeActionHost") as? NSObject)
        let configSel = NSSelectorFromString("swipeActionController:trailingSwipeConfigurationForItemAtIndexPath:")
        let revealSel = NSSelectorFromString("revealTrailingSwipeActionsForIndexPath:")
        XCTAssertTrue(swipeHost.responds(to: configSel))
        XCTAssertTrue(swipeHost.responds(to: revealSel))

        func tapTrailingSwipeDeleteButton(at indexPath: IndexPath) async throws {
            for _ in 0..<20 {
                if (swipeHost.value(forKey: "hasActiveSwipe") as? Bool) == true {
                    try await Task.sleep(for: .milliseconds(50))
                } else {
                    break
                }
            }
            _ = swipeHost.perform(revealSel, with: indexPath)
            var revealedButton: UIButton?
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(50))
                if let button = findViews(of: UIButton.self, in: collectionView).first(where: {
                    String(describing: type(of: $0)).contains("SwipeAction")
                }) {
                    revealedButton = button
                    break
                }
            }
            let deleteButton = try XCTUnwrap(revealedButton, "Expected UISwipeAction button to be revealed")
            deleteButton.sendActions(for: .touchUpInside)
            try await Task.sleep(for: .milliseconds(400))
        }

        // 1. 校验 AI 智能歌单与规则智能歌单均禁用全滑直接删行，且不使用 destructive contextual style 提前销毁 cell。
        for section in 0..<2 {
            let indexPath = IndexPath(item: 0, section: section)
            let config = try XCTUnwrap(
                swipeHost.perform(configSel, with: swipeController, with: indexPath)?.takeUnretainedValue()
                    as? UISwipeActionsConfiguration
            )
            XCTAssertFalse(config.performsFirstActionWithFullSwipe)
            XCTAssertEqual(config.actions.count, 1)
            XCTAssertEqual(config.actions.first?.style, .normal)
        }

        // 2. 左滑 AI 智能歌单 → 点删除 → 点取消：歌单与列表行保持完好。
        let firstIndexPath = IndexPath(item: 0, section: 0)
        try await tapTrailingSwipeDeleteButton(at: firstIndexPath)

        XCTAssertNotNil(host.presentedViewController as? UIAlertController)
        XCTAssertEqual(Set(library.smartPlaylists.map(\.id)), [aiPlaylist.id, rulePlaylist.id])
        try await invokeAlertAction(style: .cancel)
        XCTAssertNotNil(collectionView.cellForItem(at: firstIndexPath))

        // 3. 再次左滑 AI 智能歌单并确认删除 → AI 智能歌单被移除且分区刷新无崩溃。
        try await tapTrailingSwipeDeleteButton(at: firstIndexPath)
        try await invokeAlertAction(style: .destructive)

        XCTAssertEqual(library.smartPlaylists.map(\.id), [rulePlaylist.id])
        collectionView.layoutIfNeeded()
        XCTAssertEqual(collectionView.numberOfSections, 1)

        // 4. 继续左滑删除剩余的规则智能歌单 → 列表平稳切回空状态，无崩溃。
        try await tapTrailingSwipeDeleteButton(at: firstIndexPath)
        try await invokeAlertAction(style: .destructive)

        XCTAssertTrue(library.smartPlaylists.isEmpty)
        XCTAssertTrue(findViews(of: UICollectionView.self, in: host.view).isEmpty)
    }

    private func song(id: String, title: String) -> Song {
        Song(id: id, title: title, artistName: "Artist", duration: 180,
             fileFormat: .flac, filePath: "/\(id).flac", sourceID: "local-source")
    }

    func testAppleMusicSmartPlaylistDefaultIsTrueAndRespectsExplicitFalse() {
        let suite = "AppleMusicSmartPlaylistPref-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(AppleMusicFeatureSettings.autoAddToSmartPlaylistsByDefault)
        XCTAssertTrue(AppleMusicFeatureSettings.autoAddToSmartPlaylistsEnabled(in: defaults))

        defaults.set(false, forKey: AppleMusicFeatureSettings.autoAddToSmartPlaylistsKey)
        XCTAssertFalse(AppleMusicFeatureSettings.autoAddToSmartPlaylistsEnabled(in: defaults))

        defaults.set(true, forKey: AppleMusicFeatureSettings.autoAddToSmartPlaylistsKey)
        XCTAssertTrue(AppleMusicFeatureSettings.autoAddToSmartPlaylistsEnabled(in: defaults))
    }

    func testSmartPlaylistDirectoryRuleMatchesNormalizedParentDirectories() async throws {
        let storageDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseSmartPlaylistDir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storageDirectory) }

        let library = MusicLibrary(storageDirectory: storageDirectory)
        let rock = Song(
            id: "rock", title: "Rock Song", artistName: "Artist", duration: 180,
            fileFormat: .flac, filePath: "/Music/Lossless/Rock/01.flac", sourceID: "nas"
        )
        let jazz = Song(
            id: "jazz", title: "Jazz Song", artistName: "Artist", duration: 180,
            fileFormat: .flac, filePath: "/Music/Lossless/Jazz/01.flac", sourceID: "nas"
        )
        library.addSongs([rock, jazz])
        for _ in 0..<100 where library.visibleSongs.count != 2 {
            try await Task.sleep(for: .milliseconds(10))
        }

        let exactRock = SmartPlaylist(
            name: "Rock Folder",
            rules: [.init(field: .directory, op: .equals, value: "music/lossless/rock/")]
        )
        XCTAssertEqual(SmartPlaylistEngine.match(exactRock, in: library, history: .shared).map(\.id), ["rock"])

        let containsLossless = SmartPlaylist(
            name: "Lossless",
            rules: [
                .init(field: .directory, op: .contains, value: "/Lossless/"),
                .init(field: .directory, op: .notContains, value: "jazz")
            ]
        )
        let catalogIDs = await SmartPlaylistEngine.matchedSongIDs(containsLossless, in: library, history: .shared)
        XCTAssertEqual(catalogIDs, ["rock"])
    }

    func testNestedRuleGroupsAndFavoriteInvalidationMatchCatalogAndMemory() async throws {
        let storageDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseSmartPlaylistNestedFav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storageDirectory) }

        let library = MusicLibrary(storageDirectory: storageDirectory)
        var rockFav = Song(
            id: "rock-fav", title: "Thunder", artistName: "Band", albumArtistName: "Band",
            discNumber: 1, duration: 200, fileFormat: .flac, filePath: "/rock1.flac",
            sourceID: "nas", sampleRate: 96_000, genre: "Rock"
        )
        rockFav.mood = "Energetic"
        rockFav.bpm = 132

        var metalSad = Song(
            id: "metal-sad", title: "Elegy", artistName: "Band", albumArtistName: "Band",
            discNumber: 1, duration: 240, fileFormat: .flac, filePath: "/metal1.flac",
            sourceID: "nas", sampleRate: 48_000, genre: "Metal"
        )
        metalSad.mood = "Sad"
        metalSad.bpm = 120

        var metalFast = Song(
            id: "metal-fast", title: "Blaze", artistName: "Band", albumArtistName: "Band",
            discNumber: 2, duration: 190, fileFormat: .flac, filePath: "/metal2.flac",
            sourceID: "nas", sampleRate: 48_000, genre: "Metal"
        )
        metalFast.mood = "Aggressive"
        metalFast.bpm = 160

        library.addSongs([rockFav, metalSad, metalFast])
        for _ in 0..<100 where library.visibleSongs.count != 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        library.setLiked(songID: "rock-fav", isLiked: true, propagatesServerMutation: false)

        let nested = SmartPlaylist(
            name: "Liked Workout Rock/Metal",
            ruleGroups: [
                SmartPlaylistRuleGroup(
                    rules: [SmartPlaylistRule(field: .isFavorite, op: .equals, value: "true")],
                    combinator: .all,
                    subgroups: [
                        SmartPlaylistRuleGroup(
                            rules: [
                                SmartPlaylistRule(field: .genre, op: .equals, value: "Rock"),
                                SmartPlaylistRule(field: .genre, op: .equals, value: "Metal"),
                            ],
                            combinator: .any
                        ),
                        SmartPlaylistRuleGroup(
                            rules: [
                                SmartPlaylistRule(field: .mood, op: .contains, value: "Sad"),
                                SmartPlaylistRule(field: .bpm, op: .lessThan, value: "90"),
                            ],
                            combinator: .any,
                            isExcluded: true
                        ),
                    ]
                )
            ],
            sortField: .title,
            sortDirection: .ascending
        )

        XCTAssertEqual(SmartPlaylistEngine.match(nested, in: library, history: .shared).map(\.id), ["rock-fav"])
        let initialCatalog = await SmartPlaylistEngine.matchedSongIDs(nested, in: library, history: .shared)
        XCTAssertEqual(initialCatalog, ["rock-fav"])

        // Liking metal-fast invalidates the cache even when rules are nested and immediately includes it
        library.setLiked(songID: "metal-fast", isLiked: true, propagatesServerMutation: false)
        XCTAssertEqual(SmartPlaylistEngine.match(nested, in: library, history: .shared).map(\.id), ["metal-fast", "rock-fav"])
        let updatedCatalog = await SmartPlaylistEngine.matchedSongIDs(nested, in: library, history: .shared)
        XCTAssertEqual(updatedCatalog, ["metal-fast", "rock-fav"])
    }
}
