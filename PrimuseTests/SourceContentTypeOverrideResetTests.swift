import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class SourceContentTypeOverrideResetTests: XCTestCase {
    private var directory: URL!
    private let source = MusicSource(id: "tr-source", name: "Ting Reader", type: .tingReader)

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SourceContentTypeOverrideResetTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private func makeStore() -> SpokenWordStore {
        let store = SpokenWordStore(storeURL: directory.appendingPathComponent("spoken_word.json"))
        store.updateFolderTagSources([source])
        return store
    }

    private func episode(_ id: String, bookID: String, title: String, libraryID: String) -> Song {
        Song(
            id: id,
            title: title,
            albumID: bookID,
            albumTitle: "极乐鸟冥想",
            duration: 600,
            fileFormat: .m4a,
            filePath: TingReaderAPIProtocol.trackPath(bookID: bookID, chapterID: id, fileExtension: "m4a"),
            sourceID: source.id,
            serverLibraryID: libraryID
        )
    }

    func testReselectingExistingPodcastChoicePromptsAndResetsPerSongAmbientOverridesOnSave() {
        let store = makeStore()
        let meditationLib = ServerLibraryDescriptor(id: "lib-meditation", name: "极乐鸟冥想", kind: .podcasts)
        let noiseLib = ServerLibraryDescriptor(id: "lib-noise", name: "白噪音", kind: .podcasts)
        store.registerDefaultSpokenWordLibraries(sourceID: source.id, libraries: [meditationLib, noiseLib])

        let ep1 = episode("ep-1", bookID: "book-1", title: "Day 1", libraryID: meditationLib.id)
        let ep2 = episode("ep-2", bookID: "book-1", title: "Day 2", libraryID: meditationLib.id)
        let noiseEp = episode("ep-noise", bookID: "book-2", title: "Rain", libraryID: noiseLib.id)

        // 整档播客设为环境音:落为单曲级 `.ambient` 修正。
        store.move([ep1, ep2, noiseEp], to: .ambient)
        XCTAssertEqual(store.kind(for: ep1), .ambient)
        XCTAssertEqual(store.kind(for: ep2), .ambient)
        XCTAssertEqual(store.kind(for: noiseEp), .ambient)

        let model = SourceContentTypeModel()
        model.prepare(sourceType: .tingReader, editingSource: source, store: store)
        model.libraries = [meditationLib, noiseLib]
        model.libraryChoices = [meditationLib.id: .podcast, noiseLib.id: .podcast]
        model.initialLibraryChoices = model.libraryChoices
        model.librariesLoad = .loaded
        model.mergesSingleLibrary = false
        model.perSongOverrides = store.perSongOverridesSnapshot
        model.overrideLocations = [ep1, ep2, noiseEp].map {
            LibrarySongOverrideLocation(id: $0.id, filePath: $0.filePath, serverLibraryID: $0.serverLibraryID)
        }

        XCTAssertEqual(model.allConflictingOverrideIDs, ["ep-1", "ep-2", "ep-noise"])

        // 再次点选当前已打勾的「播客」,也弹出该分库的单独归类还原确认。
        model.selectLibraryChoice(.podcast, for: meditationLib.id)
        XCTAssertEqual(
            model.activeResetPrompt,
            SourceOverrideResetPrompt(scope: .library(meditationLib.id), count: 2)
        )

        // 若用户点保留单独归类并保存,原有单曲归类保持不动。
        model.dismissActiveResetPrompt()
        model.apply(sourceID: source.id, store: store, library: nil)
        XCTAssertEqual(store.kind(for: ep1), .ambient)

        // 确认一并还原该分库并保存:即使分库类型原本就是 `.podcast`,里面的单曲 `.ambient` 也被清除恢复为播客,且不影响另一分库。
        model.selectLibraryChoice(.podcast, for: meditationLib.id)
        model.confirmActiveResetPrompt()
        model.apply(sourceID: source.id, store: store, library: nil)

        XCTAssertFalse(store.hasOverride(songID: ep1.id))
        XCTAssertFalse(store.hasOverride(songID: ep2.id))
        XCTAssertEqual(store.kind(for: ep1), .podcast)
        XCTAssertEqual(store.kind(for: ep2), .podcast)
        XCTAssertEqual(store.kind(for: noiseEp), .ambient)
    }

    func testMovingEntireAmbientGroupBackToPodcastClearsPerSongOverrides() {
        let store = makeStore()
        let meditationLib = ServerLibraryDescriptor(id: "lib-meditation", name: "极乐鸟冥想", kind: .podcasts)
        store.registerDefaultSpokenWordLibraries(sourceID: source.id, libraries: [meditationLib])

        let episodes = (1...5).map {
            episode("ep-\($0)", bookID: "book-1", title: "Day \($0)", libraryID: meditationLib.id)
        }
        store.move(episodes, to: .ambient)
        XCTAssertTrue(episodes.allSatisfy { store.hasOverride(songID: $0.id) && store.kind(for: $0) == .ambient })

        let groups = AmbientSoundGrouping.groups(for: episodes)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].title, "极乐鸟冥想")
        XCTAssertTrue(episodes.allSatisfy { AmbientSoundGrouping.groupID(for: $0) == groups[0].id })

        store.move(episodes, to: .podcast)
        XCTAssertTrue(episodes.allSatisfy { !store.hasOverride(songID: $0.id) && store.kind(for: $0) == .podcast })
    }
}
