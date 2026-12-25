import AppKit
import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class MacWidgetPublisherReloadStormTests: XCTestCase {
    // MARK: - WIN-P1-8: MacWidgetPlaybackPublisher reload storm prevention

    private func makePublishRequest(
        songID: String = "song-1",
        albumTitle: String? = "Harbor Lights",
        currentTime: TimeInterval = 10,
        isPlaying: Bool = true,
        sequence: UInt64
    ) -> MacWidgetPlaybackPublishRequest {
        let song = Song(
            id: songID,
            title: "Paper Boat",
            albumID: albumTitle.map { "album-\($0)" },
            albumTitle: albumTitle,
            artistName: "River",
            fileFormat: .flac,
            filePath: "/\(songID).flac",
            sourceID: "fixture",
            coverArtFileName: "cover-\(songID).jpg"
        )
        return MacWidgetPlaybackPublishRequest(
            currentSong: song,
            artistDisplayName: "River",
            isPlaying: isPlaying,
            sampledAt: Date(timeIntervalSince1970: 1_700_000_000),
            currentTime: currentTime,
            duration: 240,
            queueSongIDs: [songID],
            playbackKind: .track,
            radioStationID: nil,
            repeatMode: .off,
            isLiked: false,
            spokenWord: nil,
            listeningSpace: .music,
            sequence: sequence
        )
    }

    func testDisabledWidgetSyncClearsOnceAndStopsTimelineReloadStorm() async {
        let harness = WidgetPublisherTestHarness()
        harness.syncEnabled = false

        let publisher = MacWidgetPlaybackPublisher(publication: { request, context in
            MacWidgetPlaybackPublisher.publish(request, context: context, dependencies: harness.dependencies)
        })

        // Cold start with sync disabled and clean storage: zero reloads, zero playback clears,
        // and cover/recent-album cleanups checked at most once (not repeated on calls 2..5).
        for seq in UInt64(1)...5 {
            await publisher.enqueue(makePublishRequest(currentTime: Double(seq), sequence: seq))
            await publisher.waitForPendingPublication()
        }
        XCTAssertEqual(harness.reloadCount, 0)
        XCTAssertEqual(harness.clearPlaybackCount, 0)
        XCTAssertEqual(harness.clearSharedCoversCount, 1)
        XCTAssertEqual(harness.clearRecentAlbumsCount, 1)

        // Enable sync and publish active playback: reloads once.
        harness.syncEnabled = true
        await publisher.enqueue(makePublishRequest(currentTime: 10, sequence: 6))
        await publisher.waitForPendingPublication()
        XCTAssertEqual(harness.reloadCount, 1)
        XCTAssertTrue(harness.hasStoredPlaybackState)
        XCTAssertTrue(harness.mainCoverPresent)
        XCTAssertFalse(harness.recentAlbums.isEmpty)

        // Disable sync again: clears playback state, covers, and recent albums ONCE (+1 reload).
        harness.syncEnabled = false
        for seq in UInt64(7)...12 {
            await publisher.enqueue(makePublishRequest(currentTime: Double(seq * 5), sequence: seq))
            await publisher.waitForPendingPublication()
        }
        XCTAssertEqual(harness.reloadCount, 2)
        XCTAssertEqual(harness.clearPlaybackCount, 1)
        XCTAssertEqual(harness.clearSharedCoversCount, 2)
        XCTAssertEqual(harness.clearRecentAlbumsCount, 2)
        XCTAssertFalse(harness.hasStoredPlaybackState)
        XCTAssertFalse(harness.mainCoverPresent)
        XCTAssertTrue(harness.albumCovers.isEmpty)
        XCTAssertTrue(harness.recentAlbums.isEmpty)

        // Re-enabling sync resumes publishing cleanly.
        harness.syncEnabled = true
        await publisher.enqueue(makePublishRequest(currentTime: 70, sequence: 13))
        await publisher.waitForPendingPublication()
        XCTAssertEqual(harness.reloadCount, 3)
        XCTAssertTrue(harness.hasStoredPlaybackState)
    }

    func testDisablingOnlyNowPlayingClearsOnceAndKeepsRecentAlbumsUntilSyncDisabled() async {
        let harness = WidgetPublisherTestHarness()
        let publisher = MacWidgetPlaybackPublisher(publication: { request, context in
            MacWidgetPlaybackPublisher.publish(request, context: context, dependencies: harness.dependencies)
        })

        await publisher.enqueue(makePublishRequest(currentTime: 10, sequence: 1))
        await publisher.waitForPendingPublication()
        XCTAssertEqual(harness.reloadCount, 1)
        XCTAssertFalse(harness.recentAlbums.isEmpty)

        // Turn off only the now-playing widget while sync and recent albums remain enabled.
        harness.nowPlayingEnabled = false
        for seq in UInt64(2)...5 {
            await publisher.enqueue(makePublishRequest(currentTime: Double(seq * 10), sequence: seq))
            await publisher.waitForPendingPublication()
        }
        XCTAssertEqual(harness.reloadCount, 2)
        XCTAssertEqual(harness.clearPlaybackCount, 1)
        XCTAssertEqual(harness.clearRecentAlbumsCount, 0)
        XCTAssertFalse(harness.hasStoredPlaybackState)
        XCTAssertFalse(harness.mainCoverPresent)
        XCTAssertFalse(harness.recentAlbums.isEmpty)

        // Now turn off global sync: clears remaining recent albums & album covers once (+1 reload).
        harness.syncEnabled = false
        for seq in UInt64(6)...9 {
            await publisher.enqueue(makePublishRequest(currentTime: Double(seq * 10), sequence: seq))
            await publisher.waitForPendingPublication()
        }
        XCTAssertEqual(harness.reloadCount, 3)
        XCTAssertEqual(harness.clearRecentAlbumsCount, 1)
        XCTAssertTrue(harness.recentAlbums.isEmpty)
        XCTAssertTrue(harness.albumCovers.isEmpty)
    }

    func testDisabledRecentAlbumsChecksClearReturnValueAndAvoidsReloadStorm() async {
        let harness = WidgetPublisherTestHarness()
        harness.recentAlbumsEnabled = false
        harness.recentAlbums = [
            RecentAlbumEntry(
                id: "stale",
                title: "Old Album",
                artistName: "Old Artist",
                coverImageName: "widget_album_stale.jpg"
            )
        ]

        let publisher = MacWidgetPlaybackPublisher(publication: { request, context in
            MacWidgetPlaybackPublisher.publish(request, context: context, dependencies: harness.dependencies)
        })

        // First publish clears stale recent albums and writes initial snapshot: 1 reload.
        await publisher.enqueue(makePublishRequest(currentTime: 12, sequence: 1))
        await publisher.waitForPendingPublication()
        XCTAssertEqual(harness.reloadCount, 1)
        XCTAssertTrue(harness.recentAlbums.isEmpty)

        // Repeated publishes with unchanged timeline signature must not reload when clear() returns false.
        for seq in UInt64(2)...6 {
            await publisher.enqueue(makePublishRequest(currentTime: 12, sequence: seq))
            await publisher.waitForPendingPublication()
        }
        XCTAssertEqual(harness.reloadCount, 1)
    }

    func testRecordRecentAlbumReturnValueGatesSpuriousReloads() {
        let harness = WidgetPublisherTestHarness()
        let request = makePublishRequest(songID: "song-1", albumTitle: "Harbor Lights", currentTime: 25, sequence: 1)

        // Initial publish writes cover and records album -> reloads once.
        let first = MacWidgetPlaybackPublisher.publish(
            request,
            context: .init(lastCoverKey: nil, lastTimelineSignature: nil, albumCoverContents: [:]),
            dependencies: harness.dependencies
        )
        XCTAssertEqual(harness.reloadCount, 1)
        XCTAssertEqual(harness.recentAlbums.count, 1)

        // Force cover rewrite while signature and recorded album entry stay identical:
        // RecentAlbumsStore.record returns false, so no spurious timeline reload fires.
        harness.mainCoverPresent = false
        _ = MacWidgetPlaybackPublisher.publish(
            request,
            context: .init(
                lastCoverKey: first.lastCoverKey,
                lastTimelineSignature: first.lastTimelineSignature,
                albumCoverContents: first.albumCoverContents
            ),
            dependencies: harness.dependencies
        )
        XCTAssertEqual(harness.reloadCount, 1)

        // If recent albums storage actually changes (record returns true), timeline reloads.
        harness.mainCoverPresent = false
        harness.recentAlbums.removeAll()
        _ = MacWidgetPlaybackPublisher.publish(
            request,
            context: .init(
                lastCoverKey: first.lastCoverKey,
                lastTimelineSignature: first.lastTimelineSignature,
                albumCoverContents: first.albumCoverContents
            ),
            dependencies: harness.dependencies
        )
        XCTAssertEqual(harness.reloadCount, 2)
    }
}

// MARK: - Test Doubles

private final class WidgetPublisherTestHarness: @unchecked Sendable {
    private let lock = NSLock()
    private var _syncEnabled = true
    private var _nowPlayingEnabled = true
    private var _recentAlbumsEnabled = true
    private var _scope: WidgetSharedDataScope = .titleArtistCoverProgressLyrics
    private var _hasStoredPlaybackState = false
    private var _mainCoverPresent = false
    private var _albumCovers: Set<String> = []
    private var _recentAlbums: [RecentAlbumEntry] = []
    private var _reloadCount = 0
    private var _clearPlaybackCount = 0
    private var _clearSharedCoversCount = 0
    private var _clearRecentAlbumsCount = 0

    var syncEnabled: Bool {
        get { lock.withLock { _syncEnabled } }
        set { lock.withLock { _syncEnabled = newValue } }
    }
    var nowPlayingEnabled: Bool {
        get { lock.withLock { _nowPlayingEnabled } }
        set { lock.withLock { _nowPlayingEnabled = newValue } }
    }
    var recentAlbumsEnabled: Bool {
        get { lock.withLock { _recentAlbumsEnabled } }
        set { lock.withLock { _recentAlbumsEnabled = newValue } }
    }
    var scope: WidgetSharedDataScope {
        get { lock.withLock { _scope } }
        set { lock.withLock { _scope = newValue } }
    }
    var hasStoredPlaybackState: Bool {
        get { lock.withLock { _hasStoredPlaybackState } }
        set { lock.withLock { _hasStoredPlaybackState = newValue } }
    }
    var mainCoverPresent: Bool {
        get { lock.withLock { _mainCoverPresent } }
        set { lock.withLock { _mainCoverPresent = newValue } }
    }
    var albumCovers: Set<String> {
        get { lock.withLock { _albumCovers } }
        set { lock.withLock { _albumCovers = newValue } }
    }
    var recentAlbums: [RecentAlbumEntry] {
        get { lock.withLock { _recentAlbums } }
        set { lock.withLock { _recentAlbums = newValue } }
    }
    var reloadCount: Int { lock.withLock { _reloadCount } }
    var clearPlaybackCount: Int { lock.withLock { _clearPlaybackCount } }
    var clearSharedCoversCount: Int { lock.withLock { _clearSharedCoversCount } }
    var clearRecentAlbumsCount: Int { lock.withLock { _clearRecentAlbumsCount } }

    var dependencies: MacWidgetPlaybackPublisher.PublicationDependencies {
        MacWidgetPlaybackPublisher.PublicationDependencies(
            syncEnabled: { self.syncEnabled },
            widgetEnabled: { key in
                switch key {
                case PrimuseConstants.widgetNowPlayingEnabledKey:
                    return self.nowPlayingEnabled
                case PrimuseConstants.widgetRecentAlbumsEnabledKey:
                    return self.recentAlbumsEnabled
                default:
                    return true
                }
            },
            sharedDataScope: { self.scope },
            hasStoredPlaybackState: { self.hasStoredPlaybackState },
            clearPlaybackState: {
                self.lock.withLock {
                    self._clearPlaybackCount += 1
                    self._hasStoredPlaybackState = false
                }
            },
            savePlaybackState: { _ in
                self.lock.withLock { self._hasStoredPlaybackState = true }
                return true
            },
            recordRecentAlbum: { entry in
                self.lock.withLock {
                    let previous = self._recentAlbums
                    var albums = previous
                    albums.removeAll { $0.id == entry.id }
                    albums.insert(entry, at: 0)
                    if albums.count > 8 { albums = Array(albums.prefix(8)) }
                    if albums == previous { return false }
                    self._recentAlbums = albums
                    return true
                }
            },
            clearRecentAlbums: {
                self.lock.withLock {
                    self._clearRecentAlbumsCount += 1
                    guard !self._recentAlbums.isEmpty else { return false }
                    self._recentAlbums.removeAll()
                    return true
                }
            },
            sharedCoverExists: { name in
                self.lock.withLock {
                    name == "widget_cover.png" ? self._mainCoverPresent : self._albumCovers.contains(name)
                }
            },
            writeCover: { _, fileName, _, _, _ in
                self.lock.withLock {
                    if fileName == "widget_cover.png" {
                        self._mainCoverPresent = true
                    } else if fileName.hasPrefix("widget_album_") {
                        self._albumCovers.insert(fileName)
                    }
                    return true
                }
            },
            removeSharedCover: { name in
                self.lock.withLock {
                    if name == "widget_cover.png" {
                        let existed = self._mainCoverPresent
                        self._mainCoverPresent = false
                        return existed
                    }
                    return self._albumCovers.remove(name) != nil
                }
            },
            clearSharedAlbumCovers: {
                self.lock.withLock {
                    let existed = !self._albumCovers.isEmpty
                    self._albumCovers.removeAll()
                    return existed
                }
            },
            clearSharedCovers: {
                self.lock.withLock {
                    self._clearSharedCoversCount += 1
                    let existed = self._mainCoverPresent || !self._albumCovers.isEmpty
                    self._mainCoverPresent = false
                    self._albumCovers.removeAll()
                    return existed
                }
            },
            reloadAllTimelines: {
                self.lock.withLock { self._reloadCount += 1 }
            },
            logReceipts: {}
        )
    }
}
