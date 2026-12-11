import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 「自动归为环境音」的规则在 `SpokenWordStore` 里:保存、按整首歌判断、改成音乐时存明确的更正、触发重分类。
/// 测试实例(带 `storeURL`)不碰 UserDefaults 和 iCloud,规则只在内存里。
@MainActor
final class AmbientSoundRulesStoreTests: XCTestCase {
    private var directory: URL!
    private var store: SpokenWordStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = SpokenWordStore(storeURL: directory.appendingPathComponent("spoken.json"))
    }

    override func tearDownWithError() throws {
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

    func testNoRulesByDefault() {
        XCTAssertEqual(store.ambientRules, .empty)
        XCTAssertEqual(store.classificationSnapshot.ambientRules, .empty)
        XCTAssertEqual(store.kind(for: song("a", title: "Heavy Rain")), .music)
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
