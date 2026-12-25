import AppKit
import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class MacPlayerMoreMenuAndQueueTests: XCTestCase {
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

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        directoriesToCleanUp.append(dir)
        return dir
    }

    private func makeSong(
        id: String,
        title: String? = nil,
        duration: TimeInterval = 180,
        genre: String? = nil,
        albumTitle: String? = "Album",
        trackNumber: Int? = nil
    ) -> Song {
        var song = Song(
            id: id,
            title: title ?? "Song \(id)",
            albumTitle: albumTitle,
            artistName: "Artist",
            duration: duration,
            fileFormat: .flac,
            filePath: "/\(id).flac",
            sourceID: "test-source"
        )
        song.genre = genre
        song.trackNumber = trackNumber
        return song
    }

    private func makeIsolatedPlayer(directory: URL, library: MusicLibrary? = nil) -> AudioPlayerService {
        let suite = "MacWave2Tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        return AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in true }
        )
    }

    // MARK: - NP-P1-1: Cascading submenu weak coordinator & host teardown

    func testCascadingMenuCoordinatorBreaksRetainCycleAndTearsDownPanelsOnDealloc() {
        let rootWindow = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 260, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let anchorView = NSView(frame: NSRect(x: 8, y: 200, width: 244, height: 28))
        rootWindow.contentView?.addSubview(anchorView)
        rootWindow.orderFront(nil)
        defer { rootWindow.orderOut(nil) }

        weak var weakCoordinator: MacCascadingMenuCoordinator?
        weak var weakLevel0Panel: NSPanel?
        weak var weakLevel1Panel: NSPanel?

        autoreleasepool {
            let coordinator = MacCascadingMenuCoordinator()
            weakCoordinator = coordinator
            coordinator.attachRoot(window: rootWindow, onDismissRoot: nil)

            let nestedAnchor = MacSubmenuAnchorBox()
            coordinator.openSubmenuImmediately(
                id: "audioEffects",
                level: 0,
                anchorView: anchorView,
                colorScheme: .dark
            ) {
                Text("Audio Effects")
                    .frame(width: 220, height: 120)
                    .macCascadingSubmenuDismissOnHover()
                    .background(MacSubmenuAnchorReader(box: nestedAnchor))
            }
            weakLevel0Panel = coordinator.submenuPanel(at: 0)
            weakLevel0Panel?.contentView?.layoutSubtreeIfNeeded()

            coordinator.openSubmenuImmediately(
                id: "equalizer",
                level: 1,
                anchorView: nestedAnchor.view,
                colorScheme: .dark
            ) {
                Text("Equalizer").frame(width: 200, height: 100)
            }
            weakLevel1Panel = coordinator.submenuPanel(at: 1)

            XCTAssertEqual(coordinator.openLevelCount, 2)
            XCTAssertTrue(coordinator.hasInstalledMonitors)
            XCTAssertFalse((rootWindow.childWindows ?? []).isEmpty)
        }

        XCTAssertNil(weakCoordinator, "MacCascadingSubmenuShell must hold coordinator weakly to avoid retain cycles")
        XCTAssertTrue((rootWindow.childWindows ?? []).isEmpty, "Deallocating coordinator must detach orphan panels")
        XCTAssertFalse(weakLevel0Panel?.isVisible ?? false)
        XCTAssertFalse(weakLevel1Panel?.isVisible ?? false)
    }

    func testPlayerMoreMenuOnDisappearClosesOpenSubmenusAndMonitors() {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 240, y: 240, width: 320, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let anchorView = NSView(frame: NSRect(x: 12, y: 220, width: 220, height: 28))
        hostWindow.contentView?.addSubview(anchorView)
        hostWindow.orderFront(nil)
        defer { hostWindow.orderOut(nil) }

        let coordinator = MacCascadingMenuCoordinator()
        defer { coordinator.closeAll() }
        coordinator.attachRoot(window: hostWindow, onDismissRoot: nil)

        let host = NSHostingView(
            rootView: PlayerMoreMenu(
                surface: .playerBar,
                rendersInlineForTesting: false,
                submenuCoordinator: coordinator
            ) {
                Text("More")
            }
            .applyPrimuseEnvironments()
        )
        host.frame = NSRect(x: 12, y: 12, width: 60, height: 32)
        hostWindow.contentView?.addSubview(host)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        coordinator.openSubmenuImmediately(
            id: "audioEffects",
            level: 0,
            anchorView: anchorView,
            colorScheme: .dark
        ) {
            Text("Submenu").frame(width: 200, height: 100)
        }
        XCTAssertEqual(coordinator.openLevelCount, 1)
        XCTAssertTrue(coordinator.hasInstalledMonitors)

        // Unmounting the host view must close all cascading panels and uninstall monitors.
        host.removeFromSuperview()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(coordinator.openLevelCount, 0)
        XCTAssertFalse(coordinator.hasInstalledMonitors)
        XCTAssertTrue((hostWindow.childWindows ?? []).isEmpty)
    }

    // MARK: - NP-P1-11: Frozen sheet targets across auto-advance

    func testMoreMenuSheetTargetsFreezeSongAcrossAutoAdvanceAndNil() throws {
        let dir = try makeTempDirectory(prefix: "Wave2SheetTargets")
        defer { try? FileManager.default.removeItem(at: dir) }
        let player = makeIsolatedPlayer(directory: dir)
        let songA = makeSong(id: "song-a", title: "Track A")
        let songB = makeSong(id: "song-b", title: "Track B")
        player.currentSong = songA

        var targets = PlayerMoreMenuSheetTargets()
        targets.openSongInfo(for: player.currentSong)
        targets.openTagEditor(for: player.currentSong)
        targets.openComments(for: player.currentSong)

        // Auto-advancing playback to another song or clearing currentSong must not mutate open sheet targets.
        player.currentSong = songB
        XCTAssertEqual(targets.songInfo?.id, songA.id)
        XCTAssertEqual(targets.tagEditor?.id, songA.id)
        XCTAssertEqual(targets.comments?.id, songA.id)

        player.currentSong = nil
        XCTAssertEqual(targets.songInfo?.id, songA.id)
        XCTAssertEqual(targets.tagEditor?.id, songA.id)
        XCTAssertEqual(targets.comments?.id, songA.id)
    }

    // MARK: - NP-P1-12: MacSleepTimerPopover chapter status & persistence

    func testSleepTimerStatusTextHandlesSelectedChapterSleepOnCurrentAndFutureBookItems() async throws {
        let dir = try makeTempDirectory(prefix: "Wave2SleepTimer")
        let library = MusicLibrary(storageDirectory: dir)
        librariesToCleanUp.append(library)
        await library.whenReady()

        let bookPart1 = makeSong(id: "book-1", title: "Part 1", duration: 1_800, genre: "Audiobook", albumTitle: "Novel", trackNumber: 1)
        let bookPart2 = makeSong(id: "book-2", title: "Part 2", duration: 1_800, genre: "Audiobook", albumTitle: "Novel", trackNumber: 2)
        library.addSongs([bookPart1, bookPart2])
        await library.waitForPendingIndex()

        let player = makeIsolatedPlayer(directory: dir, library: library)
        defer {
            player.cancelSleep()
            player.currentSong = nil
        }
        player.queueEntries = [bookPart1, bookPart2].map { QueueEntry(song: $0) }
        player.currentIndex = 0
        player.currentSong = bookPart1
        player.currentItemIsSpokenWord = true
        player.spokenWordChapters = [
            MediaChapter(startTime: 0, title: "Chapter 1"),
            MediaChapter(startTime: 600, title: "Chapter 2"),
            MediaChapter(startTime: 1_200, title: "Chapter 3"),
        ]
        player.currentTime = 120

        // Off state
        XCTAssertEqual(MacSleepTimerPopover.statusText(for: player), Lz("Not Enabled"))

        // Selected chapter on current item
        let chapterTwo = try XCTUnwrap(player.sleepChapterChoices.first { $0.title == "Chapter 2" })
        XCTAssertTrue(player.scheduleSleep(after: chapterTwo))
        XCTAssertTrue(player.isSleepTimerActive)
        let currentChapterStatus = MacSleepTimerPopover.statusText(for: player)
        XCTAssertNotEqual(currentChapterStatus, Lz("Not Enabled"))
        XCTAssertTrue(currentChapterStatus.contains("Chapter 2"))

        // Selected chapter on a future book file (`sleepStopAfterSongID` is nil here!)
        let partTwoChoice = try XCTUnwrap(player.sleepChapterChoices.first { $0.songID == bookPart2.id })
        XCTAssertTrue(player.scheduleSleep(after: partTwoChoice))
        XCTAssertNil(player.sleepStopAfterSongID)
        XCTAssertTrue(player.isSleepTimerActive)
        let futureChapterStatus = MacSleepTimerPopover.statusText(for: player)
        XCTAssertNotEqual(futureChapterStatus, Lz("Not Enabled"))
        XCTAssertTrue(futureChapterStatus.contains(partTwoChoice.title))

        // Countdown timer
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        player.cancelSleep()
        player.sleepTimerEndDate = now.addingTimeInterval(600)
        let countdownStatus = MacSleepTimerPopover.statusText(for: player, now: now)
        XCTAssertTrue(countdownStatus.contains(Lz("Remaining")))
        XCTAssertNotEqual(countdownStatus, Lz("Not Enabled"))
    }

    func testSleepTimerCustomMinutesUsesSharedAppStorageKeyAndRendersPopover() {
        XCTAssertEqual(MacSleepTimerPopover.customMinutesStorageKey, "primuse.sleepTimer.customMinutes")
        let key = MacSleepTimerPopover.customMinutesStorageKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        UserDefaults.standard.set(45, forKey: key)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: key), 45)

        let host = NSHostingView(
            rootView: MacSleepTimerPopover(onClose: {})
                .applyPrimuseEnvironments()
        )
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 200)
    }

    // MARK: - NP-P1-13: Live radio gating in MacQueuePanel & PlayerMoreMenu convergence

    func testQueuePanelGatesMoreMenuAndMoreMenuConvergesForLiveRadio() {
        XCTAssertTrue(MacQueuePanelPolicy.showsMoreMenu(isQueueEmpty: false, hasCurrentSong: true, isLiveRadio: false))
        XCTAssertTrue(MacQueuePanelPolicy.showsMoreMenu(isQueueEmpty: true, hasCurrentSong: true, isLiveRadio: false))
        XCTAssertFalse(MacQueuePanelPolicy.showsMoreMenu(isQueueEmpty: true, hasCurrentSong: false, isLiveRadio: false))
        XCTAssertFalse(MacQueuePanelPolicy.showsMoreMenu(isQueueEmpty: false, hasCurrentSong: true, isLiveRadio: true))
        XCTAssertFalse(MacQueuePanelPolicy.showsMoreMenu(isQueueEmpty: true, hasCurrentSong: true, isLiveRadio: true))

        XCTAssertFalse(PlayerMoreMenuPolicy.showsSongActions(isLiveRadio: true))
        XCTAssertTrue(PlayerMoreMenuPolicy.showsSongActions(isLiveRadio: false))
        XCTAssertEqual(PlayerMoreMenuPolicy.mode(isLiveRadio: true, isSpokenWord: false), .liveRadio)

        let player = AppServices.shared.playerService
        let prevKind = player.playbackKind
        let prevStation = player.currentRadioStation
        let prevSong = player.currentSong
        defer {
            player.playbackKind = prevKind
            player.currentRadioStation = prevStation
            player.currentSong = prevSong
        }

        let musicSong = makeSong(id: "radio-cmp-music", title: "Normal Song")
        player.playbackKind = .track
        player.currentRadioStation = nil
        player.currentSong = musicSong

        let musicHost = NSHostingView(
            rootView: PlayerMoreMenu(surface: .playerBar, rendersInlineForTesting: true) {
                EmptyView()
            }
            .applyPrimuseEnvironments()
        )
        musicHost.layoutSubtreeIfNeeded()
        let musicHeight = musicHost.fittingSize.height

        let station = RadioStation(
            id: "wave2-live-radio",
            name: "Classic FM",
            streamURL: "https://radio.example.com/classic.aac",
            streamFormat: .aac
        )
        player.playbackKind = .liveRadio
        player.currentRadioStation = station
        player.currentSong = station.playbackSong

        let radioHost = NSHostingView(
            rootView: PlayerMoreMenu(surface: .playerBar, rendersInlineForTesting: true) {
                EmptyView()
            }
            .applyPrimuseEnvironments()
        )
        radioHost.layoutSubtreeIfNeeded()
        let radioHeight = radioHost.fittingSize.height

        XCTAssertGreaterThan(radioHeight, 60)
        XCTAssertLessThan(radioHeight, musicHeight - 100, "Live radio menu must omit song-specific sections")
    }

    // MARK: - NP-P1-16: Queue cache, shuffle-preserving deletion, stop-before-delete & bounded up-next

    func testQueuePanelSnapshotCacheReusesSnapshotAndDurationAcrossUnchangedFrames() throws {
        let dir = try makeTempDirectory(prefix: "Wave2QueueCache")
        defer { try? FileManager.default.removeItem(at: dir) }
        let player = makeIsolatedPlayer(directory: dir)
        let songs = (0..<5).map { makeSong(id: "q-\($0)", duration: TimeInterval(100 + $0 * 10)) }
        player.queueEntries = songs.map { QueueEntry(song: $0) }
        player.currentIndex = 1
        player.currentSong = songs[1]

        let cache = MacQueuePanelSnapshotCache()
        let first = cache.snapshot(for: player, historyLimit: QueueHistoryLayout.pageSize, orderRevision: 0)
        XCTAssertEqual(cache.snapshotBuildCount, 1)
        XCTAssertEqual(cache.durationBuildCount, 1)
        XCTAssertEqual(first.entryCount, 5)
        XCTAssertEqual(first.totalDuration, 600, accuracy: 0.001)
        XCTAssertEqual(first.historyRows.count, 1)
        XCTAssertEqual(first.queuedRows.count, 3)

        // Repeated calls with identical queue state (hover / focus / drag-target frames) hit the cache.
        for _ in 0..<10 {
            let hit = cache.snapshot(for: player, historyLimit: QueueHistoryLayout.pageSize, orderRevision: 0)
            XCTAssertEqual(hit.totalDuration, 600, accuracy: 0.001)
        }
        XCTAssertEqual(cache.snapshotBuildCount, 1)
        XCTAssertEqual(cache.durationBuildCount, 1)

        // Moving currentIndex refreshes the list layout without rescanning total duration.
        player.currentIndex = 2
        let moved = cache.snapshot(for: player, historyLimit: QueueHistoryLayout.pageSize, orderRevision: 0)
        XCTAssertEqual(cache.snapshotBuildCount, 2)
        XCTAssertEqual(cache.durationBuildCount, 1)
        XCTAssertEqual(moved.historyRows.count, 2)
        XCTAssertEqual(moved.queuedRows.count, 2)

        // Mutating queueEntries invalidates both total duration and snapshot.
        player.queueEntries.append(QueueEntry(song: makeSong(id: "q-5", duration: 250)))
        let appended = cache.snapshot(for: player, historyLimit: QueueHistoryLayout.pageSize, orderRevision: 0)
        XCTAssertEqual(cache.snapshotBuildCount, 3)
        XCTAssertEqual(cache.durationBuildCount, 2)
        XCTAssertEqual(appended.entryCount, 6)
        XCTAssertEqual(appended.totalDuration, 850, accuracy: 0.001)
    }

    func testRemoveQueuedSongsPreservesManagedShuffleOrderAndRebasesPendingRound() throws {
        let dir = try makeTempDirectory(prefix: "Wave2ShuffleRemove")
        defer { try? FileManager.default.removeItem(at: dir) }
        let player = makeIsolatedPlayer(directory: dir)
        let songs = ["a", "b", "c", "d", "e"].map { makeSong(id: $0) }
        player.queueEntries = songs.map { QueueEntry(song: $0) }
        player.currentIndex = 4
        player.currentSong = songs[4]
        player.isApplyingListeningPlayMode = true
        player.shuffleEnabled = true
        player.isApplyingListeningPlayMode = false
        // Traversal order: c(2) -> a(0) -> [e(4) current] -> b(1) -> d(3)
        player.shuffledIndices = [2, 0, 4, 1, 3]
        player.shufflePosition = 2
        player.pendingNextShuffleIndices = [3, 1, 0, 4, 2]

        let removedCount = player.removeQueuedSongs(withID: "a")
        XCTAssertEqual(removedCount, 1)
        XCTAssertEqual(player.queueEntries.map(\.song.id), ["b", "c", "d", "e"])
        XCTAssertEqual(player.currentIndex, 3)
        XCTAssertEqual(player.queueEntries[player.currentIndex].song.id, "e")
        // Rebased shuffle order preserves exact relative sequence: c(1) -> [e(3) current] -> b(0) -> d(2)
        XCTAssertEqual(player.shuffledIndices, [1, 3, 0, 2])
        XCTAssertEqual(player.shufflePosition, 1)
        XCTAssertEqual(player.shuffledIndices[player.shufflePosition], player.currentIndex)
        XCTAssertEqual(player.pendingNextShuffleIndices, [2, 0, 3, 1])

        // Removing duplicate occurrences in a single call compacts all matching slots.
        player.queueEntries.append(QueueEntry(song: songs[1]))
        player.shuffledIndices.append(4)
        let duplicateRemoved = player.removeQueuedSongs(withID: "b")
        XCTAssertEqual(duplicateRemoved, 2)
        XCTAssertEqual(player.queueEntries.map(\.song.id), ["c", "d", "e"])
        XCTAssertEqual(player.queueEntries[player.currentIndex].song.id, "e")
        XCTAssertEqual(player.shuffledIndices.map { player.queueEntries[$0].song.id }, ["c", "e", "d"])
    }

    func testPrepareForDeletingSingleSongQueueStopsPlaybackBeforeFileDeletion() async throws {
        let dir = try makeTempDirectory(prefix: "Wave2SingleDelete")
        defer { try? FileManager.default.removeItem(at: dir) }
        let player = makeIsolatedPlayer(directory: dir)
        let soleSong = makeSong(id: "sole-track")

        for mode in [RepeatMode.off, .one, .all] {
            player.queueEntries = [QueueEntry(song: soleSong)]
            player.currentIndex = 0
            player.currentSong = soleSong
            player.isPlaying = true
            player.repeatMode = mode

            await player.prepareForDeletingSong(withID: soleSong.id)
            XCTAssertFalse(player.isPlaying, "Single-song queue must stop before deleting file under repeat=\(mode)")
            XCTAssertNil(player.currentSong, "Single-song queue must release currentSong before file deletion under repeat=\(mode)")

            let removed = player.removeQueuedSongs(withID: soleSong.id)
            XCTAssertEqual(removed, 1)
            XCTAssertTrue(player.queueEntries.isEmpty)
        }
    }

    func testFirstCurrentRoundUpcomingEntriesReturnsBoundedCurrentRoundPrefix() throws {
        let dir = try makeTempDirectory(prefix: "Wave2BoundedUpNext")
        defer { try? FileManager.default.removeItem(at: dir) }
        let player = makeIsolatedPlayer(directory: dir)

        let manySongs = (0..<250).map { makeSong(id: "ep-\($0)") }
        player.queueEntries = manySongs.map { QueueEntry(song: $0) }
        player.currentIndex = 10
        player.currentSong = manySongs[10]
        player.repeatMode = .all

        let bounded = player.firstCurrentRoundUpcomingEntries(limit: 100)
        XCTAssertEqual(bounded.count, 100)
        XCTAssertTrue(bounded.allSatisfy { $0.id.roundOffset == 0 })
        XCTAssertEqual(bounded.first?.entry.song.id, "ep-11")
        XCTAssertEqual(bounded.last?.entry.song.id, "ep-110")

        // Under managed shuffle + repeat-all, never spills into roundOffset == 1 next-round entries.
        let fiveSongs = (0..<5).map { makeSong(id: "sh-\($0)") }
        player.queueEntries = fiveSongs.map { QueueEntry(song: $0) }
        player.currentIndex = 2
        player.currentSong = fiveSongs[2]
        player.isApplyingListeningPlayMode = true
        player.shuffleEnabled = true
        player.isApplyingListeningPlayMode = false
        player.repeatMode = .all
        player.shuffledIndices = [1, 2, 4, 0, 3]
        player.shufflePosition = 1

        let shuffledPrefix = player.firstCurrentRoundUpcomingEntries(limit: 100)
        XCTAssertEqual(shuffledPrefix.map(\.entry.song.id), ["sh-4", "sh-0", "sh-3"])
        XCTAssertTrue(shuffledPrefix.allSatisfy { $0.id.roundOffset == 0 })
        XCTAssertNil(player.pendingNextShuffleIndices, "Bounded current-round prefix must not generate next shuffle round")
    }
}
