import AppKit
import Observation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class SpokenWordTranscriptSelectionTests: XCTestCase {
    func testCopyUsesOnlyTheSelectedRangeAcrossParagraphs() throws {
        let policy = SpokenWordTranscriptReadingPolicy.self
        let cues = [
            policy.Cue(text: "雾散后，灯塔亮了。", start: 2, translation: "The lighthouse lit up."),
            policy.Cue(text: "船继续向北。🌊", start: 14),
        ]
        let document = SpokenWordTranscriptSelectionSheet.Document(
            title: "潮水往北",
            paragraphs: policy.paragraphs(from: cues, mode: .perCue)
        )
        let scrollView = SpokenWordSelectableTranscript(text: document.plainText()).makeScrollView()
        let textView = try XCTUnwrap(scrollView.documentView as? NSTextView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 420),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        defer { window.close() }
        XCTAssertTrue(window.makeFirstResponder(textView))
        window.layoutIfNeeded()
        textView.textLayoutManager?.textViewportLayoutController.layoutViewport()

        XCTAssertFalse(textView.isEditable)
        XCTAssertTrue(textView.isSelectable)
        XCTAssertNotNil(textView.textLayoutManager)
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertEqual(textView.string, "雾散后，灯塔亮了。\nThe lighthouse lit up.\n\n船继续向北。🌊")

        let expected = "灯塔亮了。\nThe lighthouse lit up.\n\n船继续"
        let range = (textView.string as NSString).range(of: expected)
        XCTAssertNotEqual(range.location, NSNotFound)
        textView.setSelectedRange(range)
        XCTAssertEqual(textView.selectedRange(), range)

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(textView.writeSelection(to: pasteboard, types: textView.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), expected)
    }
}

@MainActor
final class MacGenreLibraryViewRegressionTests: XCTestCase {
    func testReadableGenresRegistersObservationBeforeActivateSetsHost() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacGenreObs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        library.addSongs([
            Song(
                id: "obs-1",
                title: "Placeholder Waltz",
                albumTitle: "Placeholder Waltz",
                artistName: "Kieran Vale",
                duration: 180,
                fileFormat: .flac,
                filePath: "/music/obs-1.flac",
                sourceID: "src-1",
                genre: "Jazz"
            )
        ])
        await library.waitForPendingIndex()
        let host = try XCTUnwrap(library.catalogHost)

        let list = GenreCatalogList()
        defer { list.deactivate() }

        let invalidated = expectation(description: "Initial read before activate(host:) subscribes to genres")
        let initial = withObservationTracking {
            list.readableGenres(host: host)
        } onChange: {
            invalidated.fulfill()
        }
        XCTAssertNil(initial)

        list.activate(host: host)
        await fulfillment(of: [invalidated], timeout: 5.0)
        let deadline = ContinuousClock.now + .seconds(5)
        while list.readableGenres(host: host) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(list.readableGenres(host: host)?.map(\.name), ["Jazz"])
        list.deactivate()
        await host.mirror.stop()
    }

    func testHostedGenreLibraryViewExitsLoadingAndStaysSubscribedAfterTransition() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacGenreHost-\(UUID().uuidString)", isDirectory: true)
        let defaultsName = "MacGenreHost.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let previousPlayback = PlaybackState.load()
        let previousLyrics = LyricsSnapshot.load()
        defer {
            if let previousPlayback { previousPlayback.save() } else { PlaybackState.clear() }
            if let previousLyrics { previousLyrics.save() } else { LyricsSnapshot.clear() }
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }

        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        library.addSongs([
            Song(
                id: "genre-jazz-1",
                title: "Quiet Sample",
                albumTitle: "Blue Sample Sessions",
                artistName: "Mira Sol",
                duration: 240,
                fileFormat: .flac,
                filePath: "/music/jazz-1.flac",
                sourceID: "src-local",
                genre: "Jazz"
            ),
            Song(
                id: "genre-rock-1",
                title: "Sample Days",
                albumTitle: "Paper Lanterns Sample",
                artistName: "Harbor Band",
                duration: 250,
                fileFormat: .flac,
                filePath: "/music/rock-1.flac",
                sourceID: "src-local",
                genre: "Rock"
            )
        ])
        await library.waitForPendingIndex()

        let sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        let manager = SourceManager(sourcesProvider: { [] })
        let backfill = MetadataBackfillService(
            library: library,
            sourceManager: manager,
            storageDirectory: directory.appendingPathComponent("backfill")
        )
        let scraper = MusicScraperService(
            sourceManager: manager,
            checkpointDirectory: directory.appendingPathComponent("scrape")
        )
        let scraperSettings = ScraperSettingsStore(defaults: defaults)
        let playbackSettings = PlaybackSettingsStore(defaults: defaults)
        let player = AudioPlayerService(
            library: library,
            playbackSettings: playbackSettings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        let removal = SongBatchRemovalService(
            library: library,
            sourceManager: manager,
            sourcesStore: sources,
            player: player
        )

        let rootView = NavigationStack {
            GenreLibraryView()
        }
        .environment(ThemeService())
        .environment(library)
        .environment(player)
        .environment(manager)
        .environment(sources)
        .environment(backfill)
        .environment(scraper)
        .environment(scraperSettings)
        .environment(removal)
        .defaultAppStorage(defaults)

        var renderedGenres: [String] = []
        var renderedSelectedGenre: String?
        GenreLibraryRenderProbe.didRender = { names, selected in
            renderedGenres = names
            renderedSelectedGenre = selected
        }
        defer { GenreLibraryRenderProbe.didRender = nil }

        let host = NSHostingView(rootView: rootView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_040, height: 680),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        window.displayIfNeeded()

        func collectViewClasses(in root: NSView) -> Set<String> {
            var classes = Set<String>()
            func walk(_ view: NSView) {
                classes.insert(String(describing: type(of: view)))
                for subview in view.subviews { walk(subview) }
            }
            walk(root)
            return classes
        }

        host.layoutSubtreeIfNeeded()
        let loadDeadline = ContinuousClock.now + .seconds(5)
        // 列表画出来的那一拍,转圈可能还没从视图树里拆掉;给它同样的期限。
        while renderedGenres != ["Jazz", "Rock"] || collectViewClasses(in: host).contains("NSProgressIndicator"),
              ContinuousClock.now < loadDeadline {
            try await Task.sleep(for: .milliseconds(25))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        let viewClasses = collectViewClasses(in: host)
        XCTAssertFalse(viewClasses.contains("NSProgressIndicator"), "GenreLibraryView must exit ProgressView")
        XCTAssertTrue(viewClasses.contains("HostingScrollView"), "GenreLibraryView must mount master-detail scroll panes")
        XCTAssertEqual(renderedGenres, ["Jazz", "Rock"])
        XCTAssertEqual(renderedSelectedGenre, "Jazz")

        // Mutate catalog after ProgressView disappeared to ensure ZStack kept GenreCatalogList subscribed.
        library.addSongs([
            Song(
                id: "genre-synth-1",
                title: "Night Sample",
                albumTitle: "Neon Sample Drive",
                artistName: "Nora Sample",
                duration: 258,
                fileFormat: .flac,
                filePath: "/music/synth-1.flac",
                sourceID: "src-extra",
                genre: "Synthwave"
            )
        ])
        await library.waitForPendingIndex()

        let updateDeadline = ContinuousClock.now + .seconds(5)
        while renderedGenres != ["Jazz", "Rock", "Synthwave"], ContinuousClock.now < updateDeadline {
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        XCTAssertEqual(renderedGenres, ["Jazz", "Rock", "Synthwave"])

        window.contentView = nil
        window.orderOut(nil)
        window.close()
        await library.catalogHost?.mirror.stop()
    }
}
