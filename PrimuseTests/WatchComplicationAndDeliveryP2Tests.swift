import AVFoundation
import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

final class WatchComplicationAndDeliveryP2Tests: XCTestCase {
    func testDelayedLyricMessageAdvancesThroughNextBoundariesWithoutAnotherDelivery() throws {
        let lyrics = ["灯影", "留在风里", "石阶", "向晚", "回声", "星海"].enumerated().map {
            LyricLine(id: String($0.offset), timestamp: 10 + Double($0.offset) * 0.5,
                      text: $0.element, isSynchronized: true)
        }
        let lead = WidgetLyricsPresentationPolicy.handoffLookahead(for: lyrics)
        let sample = WatchPlaybackSample(anchor: Date(timeIntervalSince1970: 100), position: 10,
                                         extras: WatchStateExtras(), lyrics: lyrics, hasBackground: false, lookahead: lead)
        let next = try XCTUnwrap(sample.extras.lyricNextIndex)
        let payload = try XCTUnwrap(WatchLyricWindow.payload(
            next: next, count: lyrics.count,
            timestamp: { WidgetLyricsPresentationPolicy.displayTime(of: lyrics[$0], lookahead: lead) },
            text: { lyrics[$0].text }
        ))
        let data = try PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)
        let decoded = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let window = try XCTUnwrap(WatchLyricWindow(payload: decoded as? [String: Any],
                                                   current: sample.lyric, next: sample.extras.nextLyric))
        func position(_ now: TimeInterval, playing: Bool = true, loading: Bool = false) -> TimeInterval {
            WatchPlaybackClock.position(sample: sample.position, anchor: sample.anchor.timeIntervalSince1970,
                                        now: now, duration: 40, rate: 1.5, playing: playing, loading: loading)
        }
        XCTAssertEqual(sample.lyric, "灯影")
        XCTAssertEqual(window.visibleLines(at: position(100.5)).current, "石阶")
        XCTAssertEqual(window.visibleLines(at: position(100.5)).next, "向晚")
        XCTAssertEqual(window.visibleLines(at: position(101)).current, "向晚")
        XCTAssertEqual(window.visibleLines(at: position(102, playing: false)).current, "灯影")
        XCTAssertEqual(window.visibleLines(at: position(102, loading: true)).current, "灯影")
        XCTAssertEqual(window.visibleLines(at: position(99)).current, "灯影")
        XCTAssertTrue(window.visibleLines(at: 2).current.isEmpty)
        XCTAssertTrue(window.visibleLines(at: 12.5).current.isEmpty)
        let newSong = WatchPlaybackSample(anchor: Date(), position: 0, extras: WatchStateExtras(),
                                          lyrics: [], hasBackground: false, lookahead: 0)
        XCTAssertNil(newSong.extras.lyricNextIndex)
        XCTAssertTrue(newSong.lyric.isEmpty)
    }

    func testWatchLyricLookupAndTransferAreBoundedForLongTranscripts() throws {
        var inspected = 0
        let next = WatchOfflineLyric.nextIndex(count: 50_000, at: 49_990.25) { index in
            inspected += 1
            return Double(index)
        }
        XCTAssertEqual(next, 49_991)
        XCTAssertLessThanOrEqual(inspected, 16)
        var read = 0
        let payload = WatchLyricWindow.payload(next: next, count: 50_000, timestamp: { Double($0) }) { _ in
            read += 1
            return String(repeating: "晚", count: 800)
        }
        let window = try XCTUnwrap(WatchLyricWindow(payload: payload, current: "石阶", next: "回声"))
        XCTAssertEqual(read, 1)
        XCTAssertEqual(window.visibleLines(at: 49_991).current, "回声")
        XCTAssertTrue(window.visibleLines(at: 49_992).current.isEmpty)
        XCTAssertNil(WatchLyricWindow(payload: nil, current: "石阶", next: "回声"))
        XCTAssertNil(WatchLyricWindow(payload: ["times": [2.0, 1.0], "tail": [String]()], current: "", next: ""))
    }

    // MARK: - W-07: Complication refresh storm prevention

    func testLiveRadioDoesNotTriggerRepeatedComplicationReloadsAsTimeAdvances() {
        let key = WatchComplicationRefreshPolicy.Key(
            songID: "radio:jazz",
            title: "Jazz FM",
            artist: "Live",
            isPlaying: true,
            isLiveStream: true,
            durationSeconds: 0,
            rateThousandths: 1000
        )

        let initial = WatchComplicationRefreshPolicy.evaluate(
            key: key, lastKey: nil, lastPosition: nil, hasPendingCover: false,
            isLiveStream: true, isLoading: false, isPlaying: true,
            duration: 0, elapsed: 0, playbackRate: 1, now: 1_000
        )
        XCTAssertTrue(initial.shouldPublish)
        XCTAssertNil(initial.nextPosition)

        // Repeated pings 5s, 15s, and 60s later (e.g., volume crown / heartbeats) must NOT reload.
        for offset in [5.0, 15.0, 60.0] {
            let later = WatchComplicationRefreshPolicy.evaluate(
                key: key, lastKey: key, lastPosition: initial.nextPosition, hasPendingCover: false,
                isLiveStream: true, isLoading: false, isPlaying: true,
                duration: 0, elapsed: 0, playbackRate: 1, now: 1_000 + offset
            )
            XCTAssertFalse(later.shouldPublish, "Live stream ping at +\(offset)s must not reload complication")
        }
    }

    func testZeroDurationAndLoadingStatesSuppressPositionDriftReloads() {
        let zeroDurationKey = WatchComplicationRefreshPolicy.Key(
            songID: "stream-1", title: "Unknown Length", artist: "Artist",
            isPlaying: true, isLiveStream: false, durationSeconds: 0, rateThousandths: 1000
        )
        let first = WatchComplicationRefreshPolicy.evaluate(
            key: zeroDurationKey, lastKey: nil, lastPosition: nil, hasPendingCover: false,
            isLiveStream: false, isLoading: false, isPlaying: true,
            duration: 0, elapsed: 0, playbackRate: 1, now: 2_000
        )
        XCTAssertTrue(first.shouldPublish)
        XCTAssertNil(first.nextPosition)

        let repeatZero = WatchComplicationRefreshPolicy.evaluate(
            key: zeroDurationKey, lastKey: zeroDurationKey, lastPosition: first.nextPosition, hasPendingCover: false,
            isLiveStream: false, isLoading: false, isPlaying: true,
            duration: 0, elapsed: 0, playbackRate: 1, now: 2_010
        )
        XCTAssertFalse(repeatZero.shouldPublish)

        // Track loading with known duration must not storm while buffering,
        // and must publish once when loading finishes and real playback starts.
        let loadingKey = WatchComplicationRefreshPolicy.Key(
            songID: "track-1", title: "Song", artist: "Artist",
            isPlaying: true, isLiveStream: false, durationSeconds: 240, rateThousandths: 1000
        )
        let startedLoading = WatchComplicationRefreshPolicy.evaluate(
            key: loadingKey, lastKey: nil, lastPosition: nil, hasPendingCover: false,
            isLiveStream: false, isLoading: true, isPlaying: true,
            duration: 240, elapsed: 0, playbackRate: 1, now: 3_000
        )
        XCTAssertTrue(startedLoading.shouldPublish)
        XCTAssertNil(startedLoading.nextPosition)

        let stillLoading = WatchComplicationRefreshPolicy.evaluate(
            key: loadingKey, lastKey: loadingKey, lastPosition: startedLoading.nextPosition, hasPendingCover: false,
            isLiveStream: false, isLoading: true, isPlaying: true,
            duration: 240, elapsed: 0, playbackRate: 1, now: 3_008
        )
        XCTAssertFalse(stillLoading.shouldPublish)

        let playbackBegan = WatchComplicationRefreshPolicy.evaluate(
            key: loadingKey, lastKey: loadingKey, lastPosition: stillLoading.nextPosition, hasPendingCover: false,
            isLiveStream: false, isLoading: false, isPlaying: true,
            duration: 240, elapsed: 0, playbackRate: 1, now: 3_009
        )
        XCTAssertTrue(playbackBegan.shouldPublish)
        XCTAssertEqual(playbackBegan.nextPosition ?? -1, 3_009, accuracy: 0.001)
    }

    func testNormalTrackSuppressesNaturalAdvanceAndPublishesOnSeekJump() {
        let key = WatchComplicationRefreshPolicy.Key(
            songID: "book-1", title: "Chapter 1", artist: "Author",
            isPlaying: true, isLiveStream: false, durationSeconds: 600, rateThousandths: 2000
        )
        let initial = WatchComplicationRefreshPolicy.evaluate(
            key: key, lastKey: nil, lastPosition: nil, hasPendingCover: false,
            isLiveStream: false, isLoading: false, isPlaying: true,
            duration: 600, elapsed: 20, playbackRate: 2.0, now: 5_000
        )
        XCTAssertTrue(initial.shouldPublish)
        // Anchor = 5000 - 20 / 2.0 = 4990.
        XCTAssertEqual(initial.nextPosition ?? -1, 4_990, accuracy: 0.001)

        // 10s later at 2.0× -> elapsed is 40s, anchor is still 4990 -> no reload.
        let steady = WatchComplicationRefreshPolicy.evaluate(
            key: key, lastKey: key, lastPosition: initial.nextPosition, hasPendingCover: false,
            isLiveStream: false, isLoading: false, isPlaying: true,
            duration: 600, elapsed: 40, playbackRate: 2.0, now: 5_010
        )
        XCTAssertFalse(steady.shouldPublish)

        // Seek forward by 60s media (elapsed 100s at t=5010 -> anchor = 4960, delta = 30s > 3s) -> reload!
        let seeked = WatchComplicationRefreshPolicy.evaluate(
            key: key, lastKey: key, lastPosition: initial.nextPosition, hasPendingCover: false,
            isLiveStream: false, isLoading: false, isPlaying: true,
            duration: 600, elapsed: 100, playbackRate: 2.0, now: 5_010
        )
        XCTAssertTrue(seeked.shouldPublish)
        XCTAssertEqual(seeked.nextPosition ?? -1, 4_960, accuracy: 0.001)
    }

    // MARK: - W-08: Background RPC delivery hold & empty audio route classification

    func testWatchStateDeliveryStaysHeldAcrossNestedExtendedRPCHold() {
        let activeHolds = OSAllocatedUnfairLock(initialState: 0)
        let startedCount = OSAllocatedUnfairLock(initialState: 0)
        let allReleased = expectation(description: "all holds released")
        let queue = DispatchQueue(label: "test.watch.state.delivery", attributes: .concurrent)

        let delivery = WatchStateDelivery { body in
            startedCount.withLock { $0 += 1 }
            activeHolds.withLock { $0 += 1 }
            queue.async {
                body(false)
                let remaining = activeHolds.withLock { count -> Int in
                    count -= 1
                    return count
                }
                if remaining == 0 { allReleased.fulfill() }
            }
        }

        // Outer receivePhoneState begins a 400ms hold.
        delivery.begin(holdingProcess: true, timeout: .milliseconds(400))
        XCTAssertFalse(delivery.isIdle)

        // Inner latestWidgetState RPC begins a longer 5s hold before outer defer finishes.
        delivery.begin(holdingProcess: true, timeout: .seconds(5))
        XCTAssertEqual(startedCount.withLock { $0 }, 2)

        // Outer receivePhoneState finishes, but RPC hold keeps delivery non-idle and process held.
        delivery.finish()
        XCTAssertFalse(delivery.isIdle)

        // RPC reply arrives and completes.
        delivery.finish()
        XCTAssertTrue(delivery.isIdle)

        // Extra defensive finish() must not underflow.
        delivery.finish()
        XCTAssertTrue(delivery.isIdle)

        wait(for: [allReleased], timeout: 2.0)
    }

    func testOfflineOutputRouteClassifiesNilAndBuiltInSpeakerAsWatch() {
        XCTAssertEqual(WatchOfflineOutputRoute.kind(portType: nil), "watch")
        XCTAssertEqual(WatchOfflineOutputRoute.kind(portType: .builtInSpeaker), "watch")
        XCTAssertEqual(WatchOfflineOutputRoute.kind(portType: .bluetoothA2DP), "bluetooth")
        XCTAssertEqual(WatchOfflineOutputRoute.kind(portType: .bluetoothHFP), "bluetooth")
    }
}
