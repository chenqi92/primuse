import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

/// 「自动归为环境音」的规则在 `SpokenWordStore` 里:保存、按整首歌判断、改成音乐时存明确的更正、触发重分类。
/// 测试实例(带 `storeURL`)不碰 UserDefaults 和 iCloud,规则只在内存里。
@MainActor
final class AmbientSoundRulesStoreTests: XCTestCase {
    private var directory: URL!
    private var store: SpokenWordStore!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = SpokenWordStore(storeURL: directory.appendingPathComponent("spoken.json"))
    }

    override func tearDown() async throws {
        store = nil
        try FileManager.default.removeItem(at: directory)
    }

    private func song(_ id: String, title: String, genre: String? = nil) -> Song {
        Song(id: id, title: title, albumTitle: "Album", artistName: "Artist", duration: 600,
             fileFormat: .flac, filePath: "/Music/\(id).flac", sourceID: "nas", genre: genre)
    }

    private var rainRules: AmbientSoundRules {
        AmbientSoundRules(groups: [
            SmartPlaylistRuleGroup(rules: [
                SmartPlaylistRule(field: .title, op: .contains, value: "rain"),
                SmartPlaylistRule(field: .genre, op: .contains, value: ""),
            ]),
        ])
    }

    func testReusingGenreVerdictsRespectsCurrentRulesOverridesAndAmbientSwitch() {
        var cache = RecentListeningGenres()
        var inputs = SpokenWordClassificationInputs()
        let noise = song("n", title: "Ocean", genre: "White Noise")
        let rain = song("r", title: "Rain", genre: "Rock")
        XCTAssertEqual(cache.kind(of: noise, using: inputs), .ambient)
        inputs.separatesAmbient = false
        XCTAssertEqual(cache.kind(of: noise, using: inputs), .music)
        inputs.separatesAmbient = true
        XCTAssertEqual(cache.kind(of: noise, using: inputs), .ambient)
        XCTAssertEqual(cache.kind(of: rain, using: inputs), .music)
        inputs.ambientRules = rainRules
        XCTAssertEqual(cache.kind(of: rain, using: inputs), .ambient)
        inputs.overrides[rain.id] = .spokenWord
        XCTAssertEqual(cache.kind(of: rain, using: inputs), .spokenWord)
        XCTAssertEqual(cache.kind(of: song("b", title: "Sunny", genre: "Rock"), using: inputs), .music)
        XCTAssertEqual(cache.kind(of: song("b", title: "Sunny", genre: "Podcast"), using: inputs), .podcast)
    }

    func testRepeatedSceneFlushPreservesUnchangedFileAndRetriesFailedProgress() throws {
        let url = directory.appendingPathComponent("spoken.json")
        store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        store.rememberPosition(45, duration: 600, forSongID: "chapter")
        store.persistLocally()
        let saved = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber
        store.flush()
        let after = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber
        XCTAssertNotNil(saved)
        XCTAssertEqual(saved, after)
        XCTAssertEqual(SpokenWordStore(storeURL: url).positions["chapter"]?.position, 45)

        let subdirectory = directory.appendingPathComponent("unavailable")
        let pendingURL = subdirectory.appendingPathComponent("progress.json")
        let pending = SpokenWordStore(storeURL: pendingURL)
        pending.rememberPosition(60, duration: 600, forSongID: "chapter")
        pending.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: pendingURL.path))
        try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: false)
        pending.flush()
        XCTAssertEqual(SpokenWordStore(storeURL: pendingURL).positions["chapter"]?.position, 60)
    }

    func testNoRulesByDefault() {
        XCTAssertEqual(store.ambientRules, .empty)
        XCTAssertEqual(store.classificationSnapshot.ambientRules, .empty)
        XCTAssertEqual(store.kind(for: song("a", title: "Heavy Rain")), .music)
    }

    func testBackgroundProgressReturnsDuringSlowIOAndReopensAtTheNewestPosition() async throws {
        let writer = store.localWrites
        let started = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        writer.enqueue {
            started.withLock { $0 = true }
            if release.wait(timeout: .now() + 5) != .success { XCTFail("Scene waited for local storage") }
            return Data("{}".utf8)
        }
        for _ in 0..<200 where !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        let ready = started.withLock { $0 }
        XCTAssertTrue(ready)
        let stamp = Date(timeIntervalSinceNow: -100)
        for id in ["changed", "untouched"] {
            XCTAssertTrue(store.adoptServerProgress(songID: id, position: 50, duration: 600, isFinished: false, updatedAt: stamp))
        }
        let start = ProcessInfo.processInfo.systemUptime
        store.persistLocally(waitForWrite: false)
        store.rememberPosition(150, duration: 600, forSongID: "changed")
        store.flush(waitForWrites: false)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        release.signal()
        XCTAssertLessThan(elapsed, 1)
        await store.finishSceneWrites()
        let restored = SpokenWordStore(storeURL: writer.url)
        XCTAssertEqual(restored.positions["changed"]?.position, 150)
        XCTAssertNil(restored.remoteListeningChange(forSongID: "changed"))
        XCTAssertEqual(restored.remoteListeningChange(forSongID: "untouched"), stamp)
    }

    func testBackgroundMergeRejectsStaleLocalOrCloudInputsThenKeepsBothChanges() async throws {
        let remote = SpokenWordSyncState(positions: [
            "remote": .init(value: .init(position: 180, duration: 600), stamp: Date(timeIntervalSinceNow: -120))
        ])
        let data = try XCTUnwrap(SpokenWordSyncPolicy.encode(remote))
        store.rememberPosition(45, duration: 600, forSongID: "local")
        var reads = 0
        var uploaded: Data?
        let localChanged = await store.mergeBeforeBackgroundUpload(read: {
            reads += 1
            if reads == 2 { self.store.rememberPosition(90, duration: 600, forSongID: "local") }
            return data
        }, publish: { uploaded = $0 })
        XCTAssertFalse(localChanged)
        XCTAssertNil(uploaded)
        XCTAssertNil(store.positions["remote"])
        XCTAssertEqual(store.positions["local"]?.position, 90)

        reads = 0
        let cloudChanged = await store.mergeBeforeBackgroundUpload(read: {
            reads += 1
            return reads == 1 ? nil : data
        }, publish: { uploaded = $0 })
        XCTAssertFalse(cloudChanged)
        XCTAssertNil(uploaded)
        let applied = await store.mergeBeforeBackgroundUpload(read: { data }, publish: { uploaded = $0 })
        XCTAssertTrue(applied)
        let merged = try XCTUnwrap(SpokenWordSyncPolicy.decode(uploaded))
        XCTAssertEqual(merged.positions["local"]?.value?.position, 90)
        XCTAssertEqual(merged.positions["remote"]?.value?.position, 180)
        store.flush(waitForWrites: false)
        await store.finishSceneWrites()
        let reopened = SpokenWordStore(storeURL: store.localWrites.url)
        XCTAssertEqual(reopened.positions["local"]?.position, 90)
        XCTAssertEqual(reopened.positions["remote"]?.position, 180)
    }

    func testSavedRulesClassifyMatchingSongs() {
        store.setAmbientRules(rainRules)
        XCTAssertEqual(store.ambientRules.groups.first?.rules.count, 1, "draft rows are dropped on save")
        XCTAssertEqual(store.classificationSnapshot.ambientRules, store.ambientRules)
        XCTAssertTrue(store.isAmbient(song("a", title: "Heavy Rain")))
        XCTAssertFalse(store.isMusic(song("a", title: "Heavy Rain")))
        XCTAssertTrue(store.isMusic(song("b", title: "Sunny Day")))
        XCTAssertFalse(store.hasOverride(songID: "a"), "the rule is not stored per song")
    }

    func testMarkingAMatchingSongAsMusicStoresAnExplicitCorrection() {
        store.setAmbientRules(rainRules)
        let rain = song("a", title: "Heavy Rain")
        XCTAssertEqual(store.inferredKind(for: rain), .ambient)
        store.move([rain], to: .music)
        XCTAssertTrue(store.hasOverride(songID: "a"))
        XCTAssertEqual(store.kind(for: rain), .music)
        // 改回环境音:推断本来就是环境音,只清掉那条更正。
        store.move([rain], to: .ambient)
        XCTAssertFalse(store.hasOverride(songID: "a"))
        XCTAssertEqual(store.kind(for: rain), .ambient)
    }

    func testChangingRulesBumpsRevisionsAndAsksForReclassification() async {
        let revision = store.nonProgressRevision
        let reclassify = XCTNSNotificationExpectation(name: .primuseSpokenWordClassificationDidChange)
        store.setAmbientRules(rainRules)
        XCTAssertNotEqual(store.nonProgressRevision, revision)
        await fulfillment(of: [reclassify], timeout: 5)

        let afterSave = store.nonProgressRevision
        store.setAmbientRules(rainRules)
        XCTAssertEqual(store.nonProgressRevision, afterSave, "saving the same rules again changes nothing")
    }

    func testClearingRulesReturnsSongsToTheirKind() {
        store.setAmbientRules(rainRules)
        store.setAmbientRules(.empty)
        XCTAssertTrue(store.ambientRules.groups.isEmpty)
        XCTAssertEqual(store.kind(for: song("a", title: "Heavy Rain")), .music)
        XCTAssertEqual(store.kind(for: song("c", title: "Chapter Rain", genre: "Audiobook")), .spokenWord)
    }
}
