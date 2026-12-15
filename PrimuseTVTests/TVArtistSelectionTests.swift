#if os(tvOS)
import PrimuseKit
import SwiftUI
import XCTest
@testable import PrimuseTV

@MainActor
final class TVArtistSelectionTests: XCTestCase {
    @MainActor private struct Fixture {
        let library: MusicLibrary
        let artist: Artist
        let store: TVStore
        let cleanup: () -> Void

        func draft(_ playlist: Playlist? = nil) -> ArtistSelectionDraft {
            ArtistSelectionDraft(artistID: artist.id, artistName: artist.name, playlist: playlist, library: library)
        }
    }

    private func fixture(count: Int = 3) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "src", name: "Music", type: .local))
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { true },
                                   catalogMirroring: .enabled(startDelay: .zero))
        func track(_ id: String, artist: String = "Mira", genre: String = "Pop") -> Song {
            Song(id: id, title: "Title \(id)", albumTitle: "\(artist) \(genre)", artistName: artist,
                 albumArtistName: artist, duration: 234, fileFormat: .mp3, filePath: "/\(id).mp3",
                 sourceID: "src", genre: genre)
        }
        var songs = (0..<count).map { track("track\($0)") }
        for id in ["outsider", "guest"] {
            var guest = track(id, artist: "Skye")
            guest.albumArtistName = "The Ensemble"
            songs.append(guest)
        }
        songs.append(track("chapter", genre: "Audiobook"))
        library.addSongs(songs, affectedSourceIDs: ["src"])
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let artist = try XCTUnwrap(library.visibleArtists.first { $0.name == "Mira" })
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        let catalog = store.caughtUpCatalog?.live
        return Fixture(library: library, artist: artist, store: store) {
            catalog?.close()
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func testArtistScopeSearchesBeyondFirstPageAndArtworkCanComeFromElsewhere() async throws {
        let f = try await fixture(count: 5001)
        defer { f.cleanup() }
        let catalog = try XCTUnwrap(f.store.caughtUpCatalog?.live)
        let rows = try ArtistSelectionQuery(artistID: f.artist.id, search: "").fetchRows(catalog)
        XCTAssertEqual(rows.ids.count, 5001)
        let browser = LibraryListModel(query: ArtistSelectionQuery(artistID: f.artist.id, search: ""),
                                       reader: try XCTUnwrap(f.library.readableCatalogReader), revisions: nil,
                                       pageSize: 64, prefetchDistance: 64)
        await browser.reload()
        let last = await browser.waitForItem(at: 5000)
        XCTAssertEqual(last?.id, try catalog.songs(rowids: rows.ids.suffix(1)).first?.id)
        XCTAssertLessThanOrEqual(browser.materializedCount, 192)
        browser.deactivate()
        let matches = try ArtistSelectionQuery(artistID: f.artist.id, search: "track5000").fetchRows(catalog)
        XCTAssertEqual(try catalog.songs(rowids: matches.ids).map(\.id), ["track5000"])
        let covers = try ArtistSelectionQuery(artistID: nil, search: "outsider").fetchRows(catalog)
        XCTAssertEqual(try catalog.songs(rowids: covers.ids).map(\.id), ["outsider"])
        for invalid in ["outsider", "chapter", "missing"] {
            var draft = f.draft()
            draft.name = "Invalid"
            draft.toggle(invalid)
            do {
                try await f.library.saveArtistSelection(draft)
                XCTFail("Accepted \(invalid)")
            } catch {}
        }
        XCTAssertTrue(f.library.artistSelections(for: "Mira").isEmpty)
    }

    func testArtistCreditedOnlyOnAlbumCanSelectThatAlbumsSongs() async throws {
        let f = try await fixture()
        defer { f.cleanup() }
        let catalog = try XCTUnwrap(f.store.caughtUpCatalog?.live)
        let artistID = LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey("The Ensemble"))
        XCTAssertTrue(try catalog.artistSongRowList(artistID: artistID).isEmpty)
        let rows = try ArtistSelectionQuery(artistID: artistID, search: "").fetchRows(catalog)
        XCTAssertEqual(Set(try catalog.songs(rowids: rows.ids).map(\.id)), ["outsider", "guest"])
        var draft = ArtistSelectionDraft(artistID: artistID, artistName: "The Ensemble", playlist: nil, library: f.library)
        draft.name = "Live"
        draft.toggle("guest")
        try await f.library.saveArtistSelection(draft)
        XCTAssertEqual(f.library.artistSelections(for: "The Ensemble").map(\.name), ["Live"])
    }

    func testMultipleSelectionsKeepOrderAndIdentityAcrossRenameAndDelete() async throws {
        let f = try await fixture()
        defer { f.cleanup() }
        let library = f.library
        library.toggleLiked(songID: "track0")
        var draft = f.draft()
        draft.name = "  "
        draft.toggle("track1")
        XCTAssertFalse(draft.canSave)
        draft.name = "  Evening  "
        draft.toggle("track2")
        draft.toggle("track0")
        draft.toggle("track1")
        draft.move("track0", by: -1)
        XCTAssertTrue(library.artistSelections(for: "Mira").isEmpty)
        try await library.saveArtistSelection(draft)
        XCTAssertEqual(library.playlistMemberIDs(draft.id), ["track0", "track2"])
        let saved = try XCTUnwrap(library.artistSelections(for: "Mira").first)
        XCTAssertEqual(saved.name, "Evening")
        let cloud = PlaylistCloudSyncEnvelope(playlist: saved, songIdentities: [])
        let restored = try JSONDecoder().decode(PlaylistCloudSyncEnvelope.self, from: JSONEncoder().encode(cloud))
        XCTAssertEqual(restored.playlist.artistSelectionKey, draft.artistKey)
        let ordinary = Playlist(name: "Evening")
        XCTAssertNil(try JSONDecoder().decode(Playlist.self, from: JSONEncoder().encode(ordinary)).artistSelectionKey)
        var second = f.draft()
        second.name = "Morning"
        second.toggle("track1")
        try await library.saveArtistSelection(second)
        XCTAssertEqual(library.artistSelections(for: "Mira").count, 2)
        XCTAssertTrue(library.artistSelections(for: "Skye").isEmpty)

        var edit = f.draft(saved)
        edit.move("track0", by: 1)
        try await library.saveArtistSelection(edit)
        XCTAssertEqual(library.playlistMemberIDs(saved.id), ["track2", "track0"])
        XCTAssertTrue(library.renamePlaylist(id: saved.id, to: "Night"))
        edit.name = "Stale"
        do {
            try await library.saveArtistSelection(edit)
            XCTFail("An old editor overwrote a newer playlist")
        } catch {}
        library.deletePlaylist(id: second.id)
        XCTAssertEqual(library.artistSelections(for: "Mira").map(\.name), ["Night"])
        XCTAssertTrue(library.isLiked(songID: "track0"))
        XCTAssertFalse(library.isLiked(songID: "track2"))
    }

    private func cover() throws -> ArtistSelectionDraft.Cover {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).pngData { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        return .image(try XCTUnwrap(LibraryArtworkImageProcessor.processUpload(image)))
    }

    func testCustomImageStaysWithPlaylistAndCanReturnToAutomatic() async throws {
        let f = try await fixture()
        defer { f.cleanup() }
        var draft = f.draft()
        draft.name = "Mix"
        draft.toggle("track0")
        draft.cover = try cover()
        let owner = LibraryArtworkOwner(kind: .playlist, id: draft.id)
        XCTAssertNil(f.library.artworkPresentation(for: owner).uploadedContentID)
        try await f.library.saveArtistSelection(draft)
        let contentID = try XCTUnwrap(f.library.artworkPresentation(for: owner).uploadedContentID)
        var edit = f.draft(try XCTUnwrap(f.library.artistSelections(for: "Mira").first))
        edit.toggle("track0")
        edit.toggle("track1")
        try await f.library.saveArtistSelection(edit)
        XCTAssertEqual(f.library.artworkPresentation(for: owner).uploadedContentID, contentID)
        var reset = f.draft(try XCTUnwrap(f.library.artistSelections(for: "Mira").first))
        reset.cover = .automatic
        try await f.library.saveArtistSelection(reset)
        XCTAssertNil(f.library.artworkPresentation(for: owner).uploadedContentID)
    }

    func testRemoteCanFocusEditorAndSavedSelections() async throws {
        let f = try await fixture(count: 20)
        defer { f.cleanup() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        func render(_ name: String, _ page: some View) async throws {
            let host = UIHostingController(rootView: page.environment(f.store).environment(TVThemeState.shared)
                .environment(TVAppearanceState()).preferredColorScheme(.dark))
            window.rootViewController = host
            window.makeKeyAndVisible()
            try await Task.sleep(for: .milliseconds(650))
            host.view.layoutIfNeeded()
            let focusSystem = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
            XCTAssertNotNil(focusSystem.focusedItem, name)
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let screenshot = XCTAttachment(image: image)
            screenshot.name = name
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
        let artist = TVArtist(id: f.artist.id, name: f.artist.name, tint: .cyan, tint2: .blue, glyph: "M", songCount: 20)
        try await render("artist-selection-entry", TVArtistDetailView(artist: artist).environment(MusicIntelligenceService()))
        let page = ArtistSelectionsView(artistID: f.artist.id, artistName: f.artist.name, library: f.library) { _ in false }
        try await render("artist-selection-editor", page)
        var draft = f.draft()
        draft.name = "Acoustic sessions"
        draft.cover = try cover()
        draft.toggle("track2")
        draft.toggle("track0")
        try await f.library.saveArtistSelection(draft)
        try await render("artist-selection-overview", page)
        try await render("artist-selection-covers", ArtistSelectionCoverPicker(library: f.library) { _ in })
    }
}
#endif
