#if os(macOS)
import AppKit
import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class MacLibraryEditorsTests: XCTestCase {
    private var librariesToCleanUp: [MusicLibrary] = []
    private var directoriesToCleanUp: [URL] = []

    override func tearDown() async throws {
        for library in librariesToCleanUp {
            await library.stopCatalogMirror()
        }
        librariesToCleanUp.removeAll()
        for directory in directoriesToCleanUp {
            try? FileManager.default.removeItem(at: directory)
        }
        directoriesToCleanUp.removeAll()
        try await super.tearDown()
    }

    // MARK: - LIB-P1-9: TagEditorView macOS candidates, queue navigation & cover/shortcut UI

    func testTagEditorCandidateLoaderSkipsSiblingAndArtistQueriesOnMacOSByDefaultAndLoadsGenresOffMain() async throws {
        let source = MusicSource(id: "src-w3-\(UUID().uuidString)", name: "Studio Local", type: .webdav)
        let song1 = Song(
            id: "w3-song-1",
            title: "So What",
            albumID: "album-kind-of-blue",
            albumTitle: "Kind of Blue",
            artistName: "Miles Davis",
            fileFormat: .flac,
            filePath: "/Jazz/Kind of Blue/01 - Miles Davis - So What.flac",
            sourceID: source.id,
            fileSize: 1024,
            genre: "Jazz"
        )
        let song2 = Song(
            id: "w3-song-2",
            title: "Freddie Freeloader",
            albumID: "album-kind-of-blue",
            albumTitle: "Kind of Blue",
            artistName: "Miles Davis",
            fileFormat: .flac,
            filePath: "/Jazz/Kind of Blue/02 - Miles Davis - Freddie Freeloader.flac",
            sourceID: source.id,
            fileSize: 1024,
            genre: "Jazz"
        )
        let song3 = Song(
            id: "w3-song-3",
            title: "Time",
            albumID: "album-dsotm",
            albumTitle: "Dark Side",
            artistName: "Pink Floyd",
            fileFormat: .flac,
            filePath: "/Rock/Dark Side/04 - Pink Floyd - Time.flac",
            sourceID: source.id,
            fileSize: 1024,
            genre: "Rock"
        )

        let (library, _) = try await makeCatalogLibrary(songs: [song1, song2, song3], source: source)

        // Default on macOS skips unused sibling-filename & artist chip queries while keeping genre chips.
        XCTAssertFalse(TagEditorCandidateLoader.defaultIncludesFilenameAndArtistCandidates)
        let macCandidates = await TagEditorCandidateLoader.load(
            for: song1,
            locationSong: song1,
            fileNameDisplay: "01 - Miles Davis - So What.flac",
            sourceType: source.type,
            library: library
        )
        XCTAssertTrue(macCandidates.siblingNames.isEmpty)
        XCTAssertTrue(macCandidates.artistChips.isEmpty)
        XCTAssertEqual(macCandidates.genreChips, ["Jazz", "Rock"])

        // Full (iOS-equivalent) mode computes all three candidate sets off the main thread.
        let fullCandidates = await TagEditorCandidateLoader.load(
            for: song1,
            locationSong: song1,
            fileNameDisplay: "01 - Miles Davis - So What.flac",
            sourceType: source.type,
            library: library,
            includesFilenameAndArtistCandidates: true
        )
        XCTAssertEqual(Set(fullCandidates.siblingNames), [
            "01 - Miles Davis - So What.flac",
            "02 - Miles Davis - Freddie Freeloader.flac",
        ])
        XCTAssertTrue(fullCandidates.artistChips.contains("Miles Davis"))
        XCTAssertEqual(fullCandidates.genreChips, ["Jazz", "Rock"])
    }

    func testTagEditorCandidateLoaderTopGenreChipsSortsByCountThenNameAndCapsLimit() {
        let genres = [
            LibraryGenre(id: "g1", name: "Synthpop", songCount: 5, albumCount: 1, representativeSongIDs: []),
            LibraryGenre(id: "g2", name: "ambient", songCount: 5, albumCount: 1, representativeSongIDs: []),
            LibraryGenre(id: "g3", name: "Jazz", songCount: 20, albumCount: 3, representativeSongIDs: []),
            LibraryGenre(id: "g4", name: "Classical", songCount: 12, albumCount: 2, representativeSongIDs: []),
        ]
        XCTAssertEqual(
            TagEditorCandidateLoader.topGenreChips(from: genres, limit: 3),
            ["Jazz", "Classical", "ambient"]
        )
        XCTAssertEqual(TagEditorCandidateLoader.topGenreChips(from: genres, limit: 0), [])
    }

    func testTagEditorMacQueueNavigationResolvesPreviousNextAndBoundaries() {
        let s1 = makeSong(id: "q1", title: "Track 1", path: "/a/01.flac")
        let s2 = makeSong(id: "q2", title: "Track 2", path: "/a/02.flac")
        let s3 = makeSong(id: "q3", title: "Track 3", path: "/a/03.flac")

        XCTAssertNil(TagEditorMacQueueNavigation.state(queue: [], currentSongID: "q1"))
        XCTAssertNil(TagEditorMacQueueNavigation.state(queue: [s1], currentSongID: "q1"))
        XCTAssertNil(TagEditorMacQueueNavigation.state(queue: [s1, s2], currentSongID: "missing"))

        let first = TagEditorMacQueueNavigation.state(queue: [s1, s2, s3], currentSongID: "q1")
        XCTAssertEqual(first?.position, 1)
        XCTAssertEqual(first?.total, 3)
        XCTAssertNil(first?.previous)
        XCTAssertEqual(first?.next?.id, "q2")

        let middle = TagEditorMacQueueNavigation.state(queue: [s1, s2, s3], currentSongID: "q2")
        XCTAssertEqual(middle?.position, 2)
        XCTAssertEqual(middle?.previous?.id, "q1")
        XCTAssertEqual(middle?.next?.id, "q3")

        let last = TagEditorMacQueueNavigation.state(queue: [s1, s2, s3], currentSongID: "q3")
        XCTAssertEqual(last?.position, 3)
        XCTAssertEqual(last?.previous?.id, "q2")
        XCTAssertNil(last?.next)
    }

    func testTagEditorMacBodyRendersCoverPickerMenuQueueBarAndSaveCancelControls() async throws {
        let source = MusicSource(id: "src-tag-ui-\(UUID().uuidString)", name: "Tag UI Fixture", type: .webdav)
        let s1 = makeSong(id: "ui-1", title: "First", path: "/dir/01.flac", sourceID: source.id, genre: "Jazz")
        let s2 = makeSong(id: "ui-2", title: "Second", path: "/dir/02.flac", sourceID: source.id, genre: "Jazz")
        let s3 = makeSong(id: "ui-3", title: "Third", path: "/dir/03.flac", sourceID: source.id, genre: "Jazz")
        let (library, directory) = try await makeCatalogLibrary(songs: [s1, s2, s3], source: source)
        let sources = SourcesStore(storageDirectoryURL: directory)
        sources.add(source)
        let sourceManager = SourceManager(sourcesProvider: { [source] })

        let window = mountInWindow(
            TagEditorView(song: s2, queue: [s1, s2, s3], onNavigate: { _ in })
                .environment(library)
                .environment(sourceManager)
                .environment(sources),
            width: 560,
            height: 660
        )
        defer { window.contentView = nil; window.orderOut(nil); window.close() }
        let host = try XCTUnwrap(window.contentView)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        XCTAssertGreaterThan(host.fittingSize.height, 0)

        try await skipUnlessSwiftUIAccessibilityIsAvailable(in: host)
        try await waitUntil(in: host, "tag editor mac controls mounted") {
            let ids = self.accessibilityIdentifiers(in: host)
            return ids.contains("tagEditor.cover.replace")
                && ids.contains("tagEditor.queue.previous")
                && ids.contains("tagEditor.queue.next")
                && ids.contains("tagEditor.save")
                && ids.contains("tagEditor.cancel")
        }
    }

    // MARK: - LIB-P1-10: LyricsEditorView dirty-state detection & cancel confirmation policy

    func testLyricsEditorDismissPolicyDetectsManualTimingTextClearAndDraftChanges() {
        let original = LyricsEditorDocument(parsing: """
        [00:10.00]First line
        Second line without stamp
        """)
        let formattedEquivalent = LyricsEditorDocument(parsing: """
        [00:10.000]First line
        Second line without stamp
        """)

        // Unmodified or formatting-only equivalent closes immediately.
        XCTAssertFalse(LyricsEditorDismissPolicy.hasUnsavedChanges(
            currentDocument: original,
            originalDocument: original
        ))
        XCTAssertFalse(LyricsEditorDismissPolicy.hasUnsavedChanges(
            currentDocument: formattedEquivalent,
            originalDocument: original
        ))
        XCTAssertEqual(
            LyricsEditorDismissPolicy.decisionForCancel(hasUnsavedChanges: false),
            .dismissImmediately
        )

        // Manual timing stamp marks document dirty and requires discard confirmation.
        var stamped = original
        stamped.stamp(at: 1, time: 14.25)
        XCTAssertTrue(LyricsEditorDismissPolicy.hasUnsavedChanges(
            currentDocument: stamped,
            originalDocument: original
        ))
        XCTAssertEqual(
            LyricsEditorDismissPolicy.decisionForCancel(hasUnsavedChanges: true),
            .confirmDiscard
        )

        // Editing lyric text marks document dirty.
        var editedText = original
        editedText.updateText("First line edited", at: 0)
        XCTAssertTrue(LyricsEditorDismissPolicy.hasUnsavedChanges(
            currentDocument: editedText,
            originalDocument: original
        ))

        // Clearing all lyrics when original was non-empty marks document dirty.
        XCTAssertTrue(LyricsEditorDismissPolicy.hasUnsavedChanges(
            currentDocument: LyricsEditorDocument(),
            originalDocument: original
        ))

        // Dirty version drafts, pending paste draft, or live writing draft also require confirmation.
        XCTAssertTrue(LyricsEditorDismissPolicy.hasUnsavedChanges(
            currentDocument: original,
            originalDocument: original,
            hasDirtyVersionDrafts: true
        ))
        XCTAssertTrue(LyricsEditorDismissPolicy.hasUnsavedChanges(
            currentDocument: original,
            originalDocument: original,
            hasPendingPasteDraft: true
        ))
        XCTAssertTrue(LyricsEditorDismissPolicy.hasUnsavedChanges(
            currentDocument: original,
            originalDocument: original,
            hasLiveWritingDraft: true
        ))
    }

    // MARK: - LIB-P1-11: MacNewPlaylistSheet, SmartPlaylistEditorView & AmbientSoundRulesEditorView+Mac

    func testSmartPlaylistParsedPositiveLimitClampsNonPositiveAndInvalidInputsToUnlimited() async throws {
        XCTAssertNil(SmartPlaylistEditorView.parsedPositiveLimit(from: ""))
        XCTAssertNil(SmartPlaylistEditorView.parsedPositiveLimit(from: "   "))
        XCTAssertNil(SmartPlaylistEditorView.parsedPositiveLimit(from: "0"))
        XCTAssertNil(SmartPlaylistEditorView.parsedPositiveLimit(from: "-1"))
        XCTAssertNil(SmartPlaylistEditorView.parsedPositiveLimit(from: "-250"))
        XCTAssertNil(SmartPlaylistEditorView.parsedPositiveLimit(from: "abc"))
        XCTAssertEqual(SmartPlaylistEditorView.parsedPositiveLimit(from: "1"), 1)
        XCTAssertEqual(SmartPlaylistEditorView.parsedPositiveLimit(from: " 50 "), 50)

        // End-to-end check: limitText "0" produces nil (unlimited) so preview matches all songs rather than 0.
        let source = MusicSource(id: "src-smart-limit-\(UUID().uuidString)", name: "Smart Limit", type: .webdav)
        let s1 = makeSong(id: "sl-1", title: "Alpha", path: "/s/1.flac", sourceID: source.id, genre: "Jazz")
        let s2 = makeSong(id: "sl-2", title: "Beta", path: "/s/2.flac", sourceID: source.id, genre: "Jazz")
        let (library, _) = try await makeCatalogLibrary(songs: [s1, s2], source: source)

        var playlist = SmartPlaylist(name: "All Jazz")
        playlist.ruleGroups = [
            SmartPlaylistRuleGroup(
                rules: [SmartPlaylistRule(field: .genre, op: .equals, value: "Jazz")],
                combinator: .and
            ),
        ]
        playlist.limit = SmartPlaylistEditorView.parsedPositiveLimit(from: "0")
        XCTAssertNil(playlist.limit)

        let summary = await SmartPlaylistEngine.preview(
            for: playlist,
            in: library,
            history: PlayHistoryStore.shared
        )
        XCTAssertEqual(summary.count, 2)
    }

    func testMacNewPlaylistSheetPolicyAndRenderingRemovesFakeCoverDropzone() async throws {
        XCTAssertFalse(MacNewPlaylistSheetPolicy.canCreate(name: ""))
        XCTAssertFalse(MacNewPlaylistSheetPolicy.canCreate(name: "   \n\t "))
        XCTAssertTrue(MacNewPlaylistSheetPolicy.canCreate(name: "  Road Trip  "))
        XCTAssertEqual(MacNewPlaylistSheetPolicy.trimmedName("  Road Trip  "), "Road Trip")

        var name = "Road Trip"
        var description = ""
        var cancelled = false
        var createdName: String?

        let sheet = MacNewPlaylistSheet(
            name: Binding(get: { name }, set: { name = $0 }),
            description: Binding(get: { description }, set: { description = $0 }),
            onCancel: { cancelled = true },
            onCreate: { createdName = $0 }
        )

        let window = mountInWindow(sheet, width: 440, height: 340)
        defer { window.contentView = nil; window.orderOut(nil); window.close() }
        let host = try XCTUnwrap(window.contentView)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        XCTAssertGreaterThan(host.fittingSize.height, 0)

        // Verify the non-interactive fake cover dropzone label is completely gone.
        let fakeDropText = String(localized: "playlist_drop_cover")
        let renderedLabels = descendants(of: host)
            .compactMap { $0 as? NSTextField }
            .map(\.stringValue)
        XCTAssertFalse(renderedLabels.contains(fakeDropText), "Fake cover dropzone must not be rendered")

        try await skipUnlessSwiftUIAccessibilityIsAvailable(in: host)
        try await waitUntil(in: host, "new playlist sheet chrome controls mounted") {
            let ids = self.accessibilityIdentifiers(in: host)
            return ids.contains("macNewPlaylist.close")
                && ids.contains("macNewPlaylist.cancel")
                && ids.contains("macNewPlaylist.create")
        }

        XCTAssertTrue(pressAccessibilityElement(identifier: "macNewPlaylist.create", in: host))
        try await waitUntil(in: host, "onCreate invoked with trimmed name") {
            createdName == "Road Trip"
        }
        XCTAssertTrue(pressAccessibilityElement(identifier: "macNewPlaylist.cancel", in: host))
        try await waitUntil(in: host, "onCancel invoked") {
            cancelled
        }
    }

    func testSmartPlaylistAndAmbientRulesMacSheetsMountStandardHeaderFooterAndBadge() async throws {
        let source = MusicSource(id: "src-sheet-chrome-\(UUID().uuidString)", name: "Sheets", type: .webdav)
        let (library, directory) = try await makeCatalogLibrary(songs: [], source: source)
        let sources = SourcesStore(storageDirectoryURL: directory)
        sources.add(source)
        let sourceManager = SourceManager(sourcesProvider: { [source] })

        // SmartPlaylistEditorView
        do {
            let window = mountInWindow(
                SmartPlaylistEditorView(existing: nil)
                    .environment(library)
                    .environment(sourceManager)
                    .environment(sources),
                width: 840,
                height: 640
            )
            defer { window.contentView = nil; window.orderOut(nil); window.close() }
            let host = try XCTUnwrap(window.contentView)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.width, 0)
            XCTAssertGreaterThan(host.fittingSize.height, 0)

            try await skipUnlessSwiftUIAccessibilityIsAvailable(in: host)
            try await waitUntil(in: host, "smart playlist mac sheet controls mounted") {
                let ids = self.accessibilityIdentifiers(in: host)
                return ids.contains("smartPlaylist.close")
                    && ids.contains("smartPlaylist.cancel")
                    && ids.contains("smartPlaylist.save")
                    && ids.contains("smartPlaylist.liveUpdateBadge")
            }
        }

        // AmbientSoundRulesEditorView+Mac
        do {
            let window = mountInWindow(
                AmbientSoundRulesEditorView()
                    .environment(library)
                    .environment(sourceManager)
                    .environment(sources),
                width: 840,
                height: 640
            )
            defer { window.contentView = nil; window.orderOut(nil); window.close() }
            let host = try XCTUnwrap(window.contentView)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.width, 0)
            XCTAssertGreaterThan(host.fittingSize.height, 0)

            try await skipUnlessSwiftUIAccessibilityIsAvailable(in: host)
            try await waitUntil(in: host, "ambient rules mac sheet controls mounted") {
                let ids = self.accessibilityIdentifiers(in: host)
                return ids.contains("ambientRules.close")
                    && ids.contains("ambientRules.cancel")
                    && ids.contains("ambientRules.save")
            }
        }
    }

    func testAllReusedWave3EditorLocalizationKeysResolveInMainBundle() {
        let keys = [
            "artwork_choose_image_file",
            "artwork_choose_photo",
            "tag_editor_mac_change_cover",
            "tag_editor_mac_save",
            "tag_editor_next_song %@",
            "tag_editor_queue_last",
            "tag_editor_queue_position %lld %lld",
            "lyric_alignment_title",
            "lyrics_editor_more_actions",
            "lyrics_editor_clear_all",
            "lyrics_editor_clear_confirm_title",
            "lyrics_sources_discard_title",
            "lyrics_sources_discard",
            "new_playlist",
            "smart_playlist_name",
            "playlist_name_example",
            "playlist_description_optional",
            "smart_mac_live_update",
            "smart_mac_save",
            "ambient_rules_title",
            "ambient_rules_clear",
            "cancel",
            "create",
            "save",
            "close",
        ]
        for key in keys {
            let resolved = Bundle.main.localizedString(forKey: key, value: "__MISSING__", table: nil)
            XCTAssertNotEqual(resolved, "__MISSING__", "Missing localization for \(key)")
            XCTAssertNotEqual(resolved, key, "Raw key leaked for \(key)")
        }
    }

    // MARK: - Helpers

    private func makeSong(
        id: String,
        title: String,
        path: String,
        sourceID: String = "src-default",
        genre: String? = nil
    ) -> Song {
        Song(
            id: id,
            title: title,
            fileFormat: .flac,
            filePath: path,
            sourceID: sourceID,
            fileSize: 512,
            genre: genre
        )
    }

    private func makeCatalogLibrary(
        songs: [Song],
        source: MusicSource
    ) async throws -> (MusicLibrary, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacWave3Editors-\(UUID().uuidString)", isDirectory: true)
        directoriesToCleanUp.append(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let library = MusicLibrary(
            storageDirectory: directory.appendingPathComponent("library", isDirectory: true),
            catalogMirroring: .enabled(startDelay: .zero)
        )
        librariesToCleanUp.append(library)
        await library.whenReady()
        if !songs.isEmpty {
            library.addSongs(songs, affectedSourceIDs: [source.id])
            await library.waitForCatalogMirror()
        }
        return (library, directory)
    }

    private func mountInWindow<V: View>(_ view: V, width: CGFloat, height: CGFloat) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        host.frame = window.contentLayoutRect
        window.contentView = host
        window.orderFront(nil)
        return window
    }

    private func waitUntil(
        in view: NSView,
        timeout: Duration = .seconds(3),
        _ description: String,
        condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            view.layoutSubtreeIfNeeded()
            if condition() { return }
            await Task.yield()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(condition(), "Timed out waiting for: \(description)")
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func visitAccessibilityTree(in root: NSObject, _ visit: (NSObject) -> Void) {
        var visited = Set<ObjectIdentifier>()
        func walk(_ object: NSObject) {
            guard visited.insert(ObjectIdentifier(object)).inserted else { return }
            visit(object)
            if let ax = object as? NSAccessibilityProtocol {
                if let children = ax.accessibilityChildren() as? [NSObject] {
                    for child in children { walk(child) }
                }
            } else if object.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren)),
                      let children = object.perform(#selector(NSAccessibilityProtocol.accessibilityChildren))?.takeUnretainedValue() as? [NSObject] {
                for child in children { walk(child) }
            }
            if let view = object as? NSView {
                for subview in view.subviews { walk(subview) }
            }
        }
        walk(root)
    }

    private func axString(_ object: NSObject, _ selector: Selector) -> String? {
        guard object.responds(to: selector) else { return nil }
        return object.perform(selector)?.takeUnretainedValue() as? String
    }

    private func accessibilityIdentifiers(in root: NSObject) -> Set<String> {
        var identifiers = Set<String>()
        visitAccessibilityTree(in: root) { object in
            if let id = axString(object, #selector(NSAccessibilityProtocol.accessibilityIdentifier)), !id.isEmpty {
                identifiers.insert(id)
            }
        }
        return identifiers
    }

    private func accessibilityButtons(withIdentifier identifier: String, in root: NSObject) -> [NSObject] {
        var matches: [NSObject] = []
        visitAccessibilityTree(in: root) { object in
            guard axString(object, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == identifier,
                  let role = axString(object, #selector(NSAccessibilityProtocol.accessibilityRole)),
                  NSAccessibility.Role(rawValue: role) == .button else { return }
            matches.append(object)
        }
        return matches
    }

    private func pressAccessibilityElement(identifier: String, in root: NSObject) -> Bool {
        let pressSelector = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        for candidate in accessibilityButtons(withIdentifier: identifier, in: root)
        where candidate.responds(to: pressSelector) {
            typealias PressIMP = @convention(c) (NSObject, Selector) -> ObjCBool
            let imp = unsafeBitCast(candidate.method(for: pressSelector), to: PressIMP.self)
            if imp(candidate, pressSelector).boolValue { return true }
        }
        return false
    }
}
#endif
