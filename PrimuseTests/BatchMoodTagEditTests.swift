import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 批量编辑「情绪」(#616)：提案落到歌上、扩展标签随写入走，音乐源不收时只存在 Primuse。
final class BatchMoodTagEditTests: XCTestCase {
    func testMoodProposalBecomesTheUpdatedRowAndAnExtendedEdit() {
        var original = Song(id: "m1", title: "Paper Lantern", fileFormat: .flac, filePath: "/Music/m1.flac", sourceID: "nas")
        original.mood = "Calm"
        let proposal = TagCleanupProposal(
            songID: "m1", field: .mood, oldValue: "Calm",
            newValue: MoodTagEdit.add.applied("Rainy Night", to: original.mood), reason: .assistant
        )
        let updated = BatchTagEditService.song(original, applying: [proposal])
        XCTAssertEqual(updated.mood, "Calm; Rainy Night")
        XCTAssertEqual(updated.title, original.title)
        XCTAssertEqual(BatchTagEditService.cleanupSong(updated).value(of: .mood), "Calm; Rainy Night")

        let edits = BatchTagEditService.extendedTagEdits(from: original, to: updated)
        XCTAssertEqual(edits.mood, .set("Calm; Rainy Night"))
        XCTAssertTrue(edits.hasChanges)
        XCTAssertFalse(BatchTagEditService.extendedTagEdits(from: original, to: original).hasChanges)
        // 撤销写回改前那一行的情绪。
        XCTAssertEqual(BatchTagEditService.undoTarget(original: original, updated: updated, fileBefore: nil).mood, "Calm")
    }

    /// 只读音乐源只改情绪：不连音乐源，存在 Primuse，不排补写，资料库那一行带上新的值。
    @MainActor
    func testMoodOnlyEditOnAReadOnlySourceStaysInPrimuse() async throws {
        try await verifyTagEdit(on: MusicSource(id: AppleMusicLibraryIdentity.sourceID, name: "Apple Music", type: .appleMusic))
    }

    @MainActor
    func testNavidromeTagEditCanSyncWithoutServerWriteback() async throws {
        try await verifyTagEdit(on: MusicSource(id: "navidrome", name: "Navidrome", type: .navidrome))
    }

    @MainActor
    private func verifyTagEdit(on source: MusicSource) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("BatchMood-\(UUID())")
        let suite = "BatchMood-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        addTeardownBlock { @MainActor in
            await library.waitForCatalogMirror()
            let catalog = library.catalogHost?.mirror.caughtUpCatalog
            await library.stopCatalogMirror()
            catalog?.close()
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let player = AudioPlayerService(library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Editing tags must not start playback") })
        var original = Song(id: UUID().uuidString, title: "Harbor Lights", fileFormat: .aac,
                            filePath: "i.fixture", sourceID: source.id, genre: "Jazz")
        original.mood = "Calm"
        library.addSongs([original])
        let sync = SongTagEditStore(fileURL: directory.appendingPathComponent("edits.json"))
        sync.attach(library: library)
        _ = await sync.launchPass?.value
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in
            UnsupportedSourceConnector(sourceID: source.id, sourceType: source.type)
        })
        var updated = original
        updated.mood = MoodTagEdit.add.applied("Energetic", to: original.mood)

        let outcome = await BatchTagEditService.apply([(original, updated)], coverData: nil,
            sourceManager: manager, library: library, player: player) { _, _ in }
        defer { PendingTagWritebackStore.shared.remove(songIDs: [original.id]) }
        XCTAssertTrue(outcome.failures.isEmpty)
        XCTAssertEqual(outcome.localOnlySongIDs, [original.id])
        let entry = try XCTUnwrap(outcome.localOnlyWrites.first)
        XCTAssertFalse(entry.canRetry, "A retry only rewrites the standard tags")
        XCTAssertEqual(outcome.originals.map(\.mood), ["Calm"])
        let stored = try XCTUnwrap(library.song(id: original.id))
        XCTAssertEqual(stored.mood, "Calm; Energetic")
        XCTAssertNotNil(stored.userMetadataEditedAt)
        let synced = try XCTUnwrap(sync.entry(forCloudRecordKey: CloudRecordNameEncoding.recordName(for: stored.id)))
        let tags = try XCTUnwrap(synced[.mood])
        XCTAssertEqual(tags.text, "Calm; Energetic")
        var remote = SongTagEdit(songID: stored.id)
        remote[.mood] = SongTagEditValue(text: "Live", modifiedAt: tags.modifiedAt + 10)
        _ = sync.applyRemote(remote)
        await sync.reconcileHoldingTheModelIfNeeded([stored.id])
        XCTAssertEqual(library.song(id: stored.id)?.mood, "Live")
        XCTAssertEqual(library.song(id: stored.id)?.genre, "Jazz")
    }
}
