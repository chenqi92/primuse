import Foundation
import PrimuseKit
import SFBAudioEngine
import XCTest
@testable import Primuse

final class CloudPlaybackPriorityResilienceTests: XCTestCase {
    // MARK: - Priority propagation & URLSessionTask.priority

    func testBoundedSessionDataAndRangeRequestPropagateTaskPriority() async throws {
        let fixture = CloudPlaybackPriorityHTTPFixture(responses: [
            .init(status: 206, body: Data("ABCD".utf8)),
            .init(status: 206, body: Data("EFGH".utf8)),
            .init(status: 200, body: Data("IJKL".utf8)),
        ])
        defer { fixture.remove() }
        let helper = CloudDriveHelper(sourceID: fixture.id, requests: CloudRequestScheduler(), session: fixture.session)

        let highData = try await helper.rangeRequest(
            url: fixture.url, offset: 0, length: 4, priority: .userInitiated
        )
        let bgData = try await helper.rangeRequest(
            url: fixture.url, offset: 4, length: 4, priority: .background
        )
        let (normalData, _) = try await TrustedHTTPTransport.boundedSessionData(
            for: URLRequest(url: fixture.url), session: fixture.session, maxBytes: 4, priority: .normal
        )

        XCTAssertEqual(highData, Data("ABCD".utf8))
        XCTAssertEqual(bgData, Data("EFGH".utf8))
        XCTAssertEqual(normalData, Data("IJKL".utf8))
        let priorities = fixture.recordedTaskPriorities
        XCTAssertEqual(priorities.count, 3)
        XCTAssertEqual(priorities[0], 0.9, accuracy: 0.001)
        XCTAssertEqual(priorities[1], 0.2, accuracy: 0.001)
        XCTAssertEqual(priorities[2], URLSessionTask.defaultPriority, accuracy: 0.001)
    }

    func testGoogleDriveAndOpenListPropagateRangeFetchPriority() async throws {
        let gdFixture = CloudPlaybackPriorityHTTPFixture(responses: [
            .init(status: 206, body: Data("1234".utf8)),
            .init(status: 206, body: Data("5678".utf8)),
        ])
        defer { gdFixture.remove() }
        let google = GoogleDriveSource(
            sourceID: gdFixture.id,
            session: gdFixture.session,
            tokenProvider: { "tok" },
            requests: CloudRequestScheduler()
        )
        let fg = try await google.fetchRange(path: "file-1", offset: 0, length: 4, priority: .userInitiated)
        let bg = try await google.fetchRange(path: "file-1", offset: 4, length: 4, priority: .background)
        XCTAssertEqual(fg, Data("1234".utf8))
        XCTAssertEqual(bg, Data("5678".utf8))
        XCTAssertEqual(gdFixture.recordedTaskPriorities.count, 2)
        XCTAssertEqual(gdFixture.recordedTaskPriorities[0], 0.9, accuracy: 0.001)
        XCTAssertEqual(gdFixture.recordedTaskPriorities[1], 0.2, accuracy: 0.001)

        let openListFixture = OpenListPriorityTestFixture()
        defer { openListFixture.remove() }
        let openList = openListFixture.makeSource()
        let olFg = try await openList.fetchRange(path: "/Music/01.flac", offset: 0, length: 4, priority: .userInitiated)
        let olBg = try await openList.fetchRange(path: "/Music/01.flac", offset: 4, length: 4, priority: .background)
        XCTAssertEqual(olFg, Data("ABCD".utf8))
        XCTAssertEqual(olBg, Data("EFGH".utf8))
        XCTAssertEqual(openListFixture.mediaTaskPriorities.first ?? -1, 0.9, accuracy: 0.001)
        XCTAssertEqual(openListFixture.mediaTaskPriorities.last ?? -1, 0.2, accuracy: 0.001)
    }

    // MARK: - Google Drive 403 quota blind spot & transient 429/5xx retries

    func testGoogleDriveFetchRangeReads403QuotaJSONAndSharesCooldown() async throws {
        let quotaBody = Data(#"{"error":{"code":403,"errors":[{"reason":"userRateLimitExceeded"}]}}"#.utf8)
        let fixture = CloudPlaybackPriorityHTTPFixture(responses: [
            .init(status: 403, headers: ["Retry-After": "3600"], body: quotaBody),
            .init(status: 206, body: Data("LATE".utf8)),
        ])
        defer { fixture.remove() }
        let scheduler = CloudRequestScheduler()
        let source = GoogleDriveSource(
            sourceID: fixture.id,
            session: fixture.session,
            tokenProvider: { "tok" },
            requests: scheduler
        )
        for _ in 0..<2 {
            do {
                _ = try await source.fetchRange(path: "file-quota", offset: 0, length: 16, priority: .userInitiated)
                XCTFail("Expected Google Drive 403 quota failure")
            } catch let failure as HTTPResponseFailure {
                XCTAssertEqual(failure.statusCode, 403)
                XCTAssertTrue(failure.isRateLimited)
                XCTAssertGreaterThan(try XCTUnwrap(failure.retryAfter), 3590)
                XCTAssertTrue(String(decoding: failure.body, as: UTF8.self).contains("userRateLimitExceeded"))
            }
        }
        XCTAssertEqual(fixture.requestCount, 1, "Shared cooldown must block the second range request")
    }

    func testGoogleDriveFetchRangeKeepsOrdinary403NonRateLimitedAndRejectsHTTP200() async throws {
        let permBody = Data(#"{"error":{"code":403,"errors":[{"reason":"insufficientFilePermissions"}]}}"#.utf8)
        let permFixture = CloudPlaybackPriorityHTTPFixture(responses: [.init(status: 403, body: permBody)])
        defer { permFixture.remove() }
        let googlePerm = GoogleDriveSource(
            sourceID: permFixture.id,
            session: permFixture.session,
            tokenProvider: { "tok" },
            requests: CloudRequestScheduler()
        )
        do {
            _ = try await googlePerm.fetchRange(path: "file-perm", offset: 0, length: 16, priority: .userInitiated)
            XCTFail("Expected ordinary 403 API error")
        } catch CloudDriveError.apiError(let code, _) {
            XCTAssertEqual(code, 403)
        }
        XCTAssertEqual(permFixture.requestCount, 1)

        let ignoredFixture = CloudPlaybackPriorityHTTPFixture(responses: [
            .init(status: 200, body: Data(repeating: 0x5A, count: 65_536))
        ])
        defer { ignoredFixture.remove() }
        let googleIgnored = GoogleDriveSource(
            sourceID: ignoredFixture.id,
            session: ignoredFixture.session,
            tokenProvider: { "tok" },
            requests: CloudRequestScheduler()
        )
        do {
            _ = try await googleIgnored.fetchRange(path: "file-200", offset: 0, length: 16, priority: .userInitiated)
            XCTFail("Expected ignored Range error")
        } catch {
            XCTAssertTrue(SourceManager.isRangeIgnoredFailure(error))
            if case CloudDriveError.apiError(let code, _) = error {
                XCTAssertEqual(code, 200)
            } else {
                XCTFail("Expected CloudDriveError.apiError(200, ...), got \(error)")
            }
        }
    }

    func testCloudDriveRangeRequestBoundedTransientRetriesFor429And5xx() async throws {
        // Short retry backoffs return immediately while long request timeout watchdogs sleep normally.
        let fastTiming = RequestExecutor.Timing(sleep: { seconds in
            if seconds >= 10 {
                try await Task.sleep(for: .seconds(seconds))
            }
        })
        let retry503 = CloudPlaybackPriorityHTTPFixture(responses: [
            .init(status: 503, body: Data("unavailable".utf8)),
            .init(status: 206, body: Data("OK53".utf8)),
        ])
        defer { retry503.remove() }
        let helper503 = CloudDriveHelper(
            sourceID: retry503.id,
            requests: CloudRequestScheduler(timing: fastTiming, jitter: { _ in 0 }),
            session: retry503.session
        )
        let ok503 = try await helper503.rangeRequest(url: retry503.url, offset: 0, length: 4, priority: .userInitiated)
        XCTAssertEqual(ok503, Data("OK53".utf8))
        XCTAssertEqual(retry503.requestCount, 2)

        let retry429 = CloudPlaybackPriorityHTTPFixture(responses: [
            .init(status: 429, headers: ["Retry-After": "0"], body: Data("slow down".utf8)),
            .init(status: 206, body: Data("OK29".utf8)),
        ])
        defer { retry429.remove() }
        let helper429 = CloudDriveHelper(
            sourceID: retry429.id,
            requests: CloudRequestScheduler(timing: fastTiming, jitter: { _ in 0 }),
            session: retry429.session
        )
        let ok429 = try await helper429.rangeRequest(url: retry429.url, offset: 0, length: 4, priority: .userInitiated)
        XCTAssertEqual(ok429, Data("OK29".utf8))
        XCTAssertEqual(retry429.requestCount, 2)

        let boundedFg = CloudPlaybackPriorityHTTPFixture(responses: [
            .init(status: 503), .init(status: 503), .init(status: 503), .init(status: 206, body: Data("LATE".utf8))
        ])
        defer { boundedFg.remove() }
        let helperFg = CloudDriveHelper(
            sourceID: boundedFg.id,
            requests: CloudRequestScheduler(timing: fastTiming, jitter: { _ in 0 }),
            session: boundedFg.session
        )
        do {
            _ = try await helperFg.rangeRequest(url: boundedFg.url, offset: 0, length: 4, priority: .userInitiated)
            XCTFail("Expected bounded failure")
        } catch let failure as HTTPResponseFailure {
            XCTAssertEqual(failure.statusCode, 503)
        }
        XCTAssertEqual(boundedFg.requestCount, 3)

        let boundedBg = CloudPlaybackPriorityHTTPFixture(responses: [
            .init(status: 503), .init(status: 503), .init(status: 206, body: Data("LATE".utf8))
        ])
        defer { boundedBg.remove() }
        let helperBg = CloudDriveHelper(
            sourceID: boundedBg.id,
            requests: CloudRequestScheduler(timing: fastTiming, jitter: { _ in 0 }),
            session: boundedBg.session
        )
        do {
            _ = try await helperBg.rangeRequest(url: boundedBg.url, offset: 0, length: 4, priority: .background)
            XCTFail("Expected bounded background failure")
        } catch let failure as HTTPResponseFailure {
            XCTAssertEqual(failure.statusCode, 503)
        }
        XCTAssertEqual(boundedBg.requestCount, 2)
    }

    func testSourceManagerIsRangeIgnoredFailureClassification() {
        XCTAssertTrue(SourceManager.isRangeIgnoredFailure(CloudDriveError.apiError(200, "Server ignored byte-range request")))
        XCTAssertTrue(SourceManager.isRangeIgnoredFailure(CloudDriveError.apiError(200, "Range request failed (TCP)")))
        XCTAssertFalse(SourceManager.isRangeIgnoredFailure(CloudDriveError.apiError(403, "Forbidden")))
        XCTAssertFalse(SourceManager.isRangeIgnoredFailure(CloudDriveError.apiError(503, "Service Unavailable")))
    }

    // MARK: - CloudPlaybackSource resilience, prefetch trimming, stall isolation, trailing fill & OneDrive

    func testCloudPlaybackSourceTransientHTTP503RecoversAndDoesNotPoisonSession() async throws {
        let payload = Data((0..<(256 * 1_024)).map { UInt8(truncatingIfNeeded: $0) })

        let sourceID1 = "prio-transient-\(UUID().uuidString)"
        let dir1 = try makeTemporaryDirectory()
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID1)
            try? FileManager.default.removeItem(at: dir1)
        }
        let connector1 = ScriptedFailureRangeConnector(
            sourceID: sourceID1, payload: payload, scriptedErrors: [HTTPResponseFailure(statusCode: 503)]
        )
        let input1 = try makeInput(sourceID: sourceID1, cacheURL: dir1.appendingPathComponent("a.bin"), payload: payload, connector: connector1, prefetchAhead: 0)
        let read1 = await readOffMain(input1, offset: 0, length: 4_096)
        XCTAssertTrue(read1.success, read1.error ?? "")
        XCTAssertEqual(read1.data, payload.prefix(4_096))
        let attempts1 = await connector1.attempts
        XCTAssertEqual(attempts1, 2)

        let sourceID2 = "prio-no-poison-\(UUID().uuidString)"
        let dir2 = try makeTemporaryDirectory()
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID2)
            try? FileManager.default.removeItem(at: dir2)
        }
        let connector2 = ScriptedFailureRangeConnector(
            sourceID: sourceID2,
            payload: payload,
            scriptedErrors: [
                HTTPResponseFailure(statusCode: 503),
                HTTPResponseFailure(statusCode: 503),
                HTTPResponseFailure(statusCode: 503),
            ]
        )
        let input2 = try makeInput(sourceID: sourceID2, cacheURL: dir2.appendingPathComponent("b.bin"), payload: payload, connector: connector2, prefetchAhead: 0)
        let failedRead = await readOffMain(input2, offset: 0, length: 4_096)
        XCTAssertFalse(failedRead.success)
        let recoveredRead = await readOffMain(input2, offset: 0, length: 4_096)
        XCTAssertTrue(recoveredRead.success, recoveredRead.error ?? "")
        XCTAssertEqual(recoveredRead.data, payload.prefix(4_096))

        let sourceID3 = "prio-long-cooldown-\(UUID().uuidString)"
        let dir3 = try makeTemporaryDirectory()
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID3)
            try? FileManager.default.removeItem(at: dir3)
        }
        let connector3 = ScriptedFailureRangeConnector(
            sourceID: sourceID3, payload: payload, scriptedErrors: [HTTPResponseFailure(statusCode: 429, retryAfter: 3600)]
        )
        let input3 = try makeInput(sourceID: sourceID3, cacheURL: dir3.appendingPathComponent("c.bin"), payload: payload, connector: connector3, prefetchAhead: 0)
        let firstCooldown = await readOffMain(input3, offset: 0, length: 4_096)
        let secondCooldown = await readOffMain(input3, offset: 0, length: 4_096)
        XCTAssertFalse(firstCooldown.success)
        XCTAssertFalse(secondCooldown.success)
        let attempts3 = await connector3.attempts
        XCTAssertEqual(attempts3, 1, "Long server cooldown must poison the session without re-hitting the server")
    }

    func testNonAlignedSeedTrimsPrefetchWindowAndJoinsInFlightWithoutDuplicateRange() async throws {
        let trimmed = CloudPlaybackSource.trimmedPrefetchWindow(
            131_072..<1_048_576, cachedRanges: [0..<262_144], totalLength: 4 * 1_048_576
        )
        XCTAssertEqual(trimmed, 262_144..<1_048_576)
        XCTAssertEqual(
            CloudPlaybackSource.matchingInFlightPrefetchKey(
                for: 262_144, preferredKey: 262_144, inFlightRanges: [131_072: 131_072..<1_048_576]
            ),
            131_072
        )

        let sourceID = "prio-trim-\(UUID().uuidString)"
        let dir = try makeTemporaryDirectory()
        let cacheURL = dir.appendingPathComponent("track.flac")
        let partialURL = URL(fileURLWithPath: cacheURL.path + ".partial")
        let markerURL = URL(fileURLWithPath: partialURL.path + CloudPlaybackSource.prewarmMarkerSuffix)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: dir)
        }
        let payload = Data((0..<(2 * 1_048_576)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let seedBytes = 256 * 1_024
        try payload.prefix(seedBytes).write(to: partialURL)
        try CloudPlaybackSource.PrewarmMarker(v: 1, ranges: [[0, Int64(seedBytes)]]).write(to: markerURL)

        let gate = AsyncFetchTestGate()
        let connector = RecordingRangeConnector(sourceID: sourceID, payload: payload, backgroundGate: gate)
        let input = try makeInput(
            sourceID: sourceID, cacheURL: cacheURL, payload: payload, connector: connector,
            prefetchAhead: 1, startupChunkBytes: CloudStartupChunkPolicy.startupChunkBytes
        )

        let headRead = await readOffMain(input, offset: 0, length: 4_096)
        XCTAssertTrue(headRead.success)
        XCTAssertEqual(headRead.data, payload.prefix(4_096))

        let prefetchStarted = await gate.waitUntilEntered(timeout: 2)
        XCTAssertTrue(prefetchStarted, "Trimmed prefetch should launch for [256 KiB..1 MiB)")

        let inputBox = UncheckedInputBox(input)
        let foregroundReadTask = Task { await Self.readOffMain(inputBox, offset: seedBytes, length: 4_096) }
        try await Task.sleep(for: .milliseconds(80))
        await gate.release()
        let secondRead = await foregroundReadTask.value
        XCTAssertTrue(secondRead.success, secondRead.error ?? "")
        XCTAssertEqual(secondRead.data, payload.subdata(in: seedBytes..<(seedBytes + 4_096)))

        let recorded = await connector.recordedRequests
        let firstMiBRequests = recorded.filter { $0.offset < 1_048_576 }
        XCTAssertEqual(firstMiBRequests.count, 1, "Must not issue duplicate overlapping Range requests")
        XCTAssertEqual(firstMiBRequests.first?.offset, Int64(seedBytes))
        XCTAssertEqual(firstMiBRequests.first?.length, Int64(1_048_576 - seedBytes))
    }

    func testHungPrefetchAndSequentialFillStallEvenWithUnrelatedSourceTraffic() async throws {
        try await CloudPlaybackSource.withStallLimitOverride(1.0) {
            // 1) Hung joined prefetch is not masked by unrelated transfer notes on the same sourceID.
            let sourceID = "prio-stall-prefetch-\(UUID().uuidString)"
            let dir = try makeTemporaryDirectory()
            let cacheURL = dir.appendingPathComponent("hung.flac")
            let partialURL = URL(fileURLWithPath: cacheURL.path + ".partial")
            let markerURL = URL(fileURLWithPath: partialURL.path + CloudPlaybackSource.prewarmMarkerSuffix)
            let gate = AsyncFetchTestGate()
            defer {
                Task { await gate.release() }
                CloudPlaybackSource.cancelSessions(sourceID: sourceID)
                try? FileManager.default.removeItem(at: dir)
            }
            let payload = Data((0..<(2 * 1_048_576)).map { UInt8(truncatingIfNeeded: $0) })
            let seedBytes = 128 * 1_024
            try payload.prefix(seedBytes).write(to: partialURL)
            try CloudPlaybackSource.PrewarmMarker(v: 1, ranges: [[0, Int64(seedBytes)]]).write(to: markerURL)

            let connector = RecordingRangeConnector(sourceID: sourceID, payload: payload, backgroundGate: gate)
            let input = try makeInput(
                sourceID: sourceID, cacheURL: cacheURL, payload: payload, connector: connector,
                prefetchAhead: 1, startupChunkBytes: Int64(seedBytes)
            )
            _ = await readOffMain(input, offset: 0, length: 4_096)
            let entered = await gate.waitUntilEntered(timeout: 2)
            XCTAssertTrue(entered)

            // Continuously report unrelated traffic on the same sourceID.
            let noiseTask = Task {
                while !Task.isCancelled {
                    CloudPlaybackSource.noteTransferSucceeded(sourceID: sourceID)
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            defer { noiseTask.cancel() }

            let startedAt = Date()
            let stalledRead = await readOffMain(input, offset: seedBytes, length: 4_096)
            let elapsed = Date().timeIntervalSince(startedAt)
            XCTAssertFalse(stalledRead.success, "Hung joined prefetch must time out despite unrelated source traffic")
            XCTAssertLessThan(elapsed, 4.0)

            // 2) Hung sequential fill falls back to range requests despite unrelated source traffic.
            let seqSourceID = "prio-stall-seq-\(UUID().uuidString)"
            let seqCacheURL = dir.appendingPathComponent("hung-seq.flac")
            let seqGate = AsyncFetchTestGate()
            defer {
                Task { await seqGate.release() }
                CloudPlaybackSource.cancelSessions(sourceID: seqSourceID)
            }
            let seqConnector = RecordingRangeConnector(sourceID: seqSourceID, payload: payload)
            let song = Song(
                id: UUID().uuidString, title: "Hung Seq", fileFormat: .flac,
                filePath: "/hung-seq.flac", sourceID: seqSourceID, fileSize: Int64(payload.count)
            )
            let seqInput = try XCTUnwrap(
                CloudPlaybackSource.makeInputSource(
                    song: song,
                    totalLength: Int64(payload.count),
                    connector: seqConnector,
                    cacheURL: seqCacheURL,
                    streamEpoch: CloudPlaybackSource.streamEpochTicket(sourceID: seqSourceID),
                    persistOnComplete: true,
                    prefetchAhead: 0,
                    allowsTrailingFill: false,
                    sequentialFetch: { _ in
                        AsyncThrowingStream { continuation in
                            let task = Task {
                                await seqGate.enterAndWait()
                                continuation.finish()
                            }
                            continuation.onTermination = { _ in task.cancel() }
                        }
                    }
                ) as? CloudInputSourceObjC
            )
            let seqNoise = Task {
                while !Task.isCancelled {
                    CloudPlaybackSource.noteTransferSucceeded(sourceID: seqSourceID)
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            defer { seqNoise.cancel() }

            let seqStart = Date()
            let fallbackRead = await readOffMain(seqInput, offset: 0, length: 4_096)
            let seqElapsed = Date().timeIntervalSince(seqStart)
            XCTAssertTrue(fallbackRead.success, "Hung sequential fill must fall back to range request")
            XCTAssertEqual(fallbackRead.data, payload.prefix(4_096))
            XCTAssertLessThan(seqElapsed, 4.0)
            let fallbackRequests = await seqConnector.recordedRequests.count
            XCTAssertEqual(fallbackRequests, 1)
        }
    }

    func testChunkedTrailingFillWritesBoundedSlicesAndPromotesCompleteCache() async throws {
        let slices = CloudPlaybackSource.trailingFillSlices(offset: 1_048_576, length: 5 * 1_048_576)
        XCTAssertEqual(slices.count, 3)
        XCTAssertTrue(slices.allSatisfy { ($0.upperBound - $0.lowerBound) <= CloudPlaybackSource.trailingFillSliceBytes })

        let sourceID = "prio-chunked-trailing-\(UUID().uuidString)"
        let dir = try makeTemporaryDirectory()
        let cacheURL = dir.appendingPathComponent("song.flac")
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: dir)
        }
        let payload = Data((0..<(6 * 1_048_576)).map { UInt8(truncatingIfNeeded: $0 &* 11 &+ 3) })
        let connector = RecordingRangeConnector(sourceID: sourceID, payload: payload)
        let input = try makeInput(
            sourceID: sourceID, cacheURL: cacheURL, payload: payload, connector: connector,
            prefetchAhead: 0, allowsTrailingFill: true
        )

        let head = await readOffMain(input, offset: 0, length: 4_096)
        XCTAssertTrue(head.success)

        let promoted = await waitUntil(timeout: 5) { FileManager.default.fileExists(atPath: cacheURL.path) }
        XCTAssertTrue(promoted, "Chunked trailing fill should promote the completed cache file")
        XCTAssertEqual(try Data(contentsOf: cacheURL), payload)

        let bgRequests = await connector.recordedRequests.filter { $0.priority == .background }
        XCTAssertEqual(bgRequests.count, 3, "5 MiB trailing gap must be split into 2+2+1 MiB slices")
        XCTAssertTrue(bgRequests.allSatisfy { $0.length <= CloudPlaybackSource.trailingFillSliceBytes })
    }

    func testOneDriveSequentialFillCountsAsInFlightAndStartsProactivelyOnResumeAndPrewarmHit() async throws {
        let sourceID = "prio-onedrive-seq-\(UUID().uuidString)"
        let dir = try makeTemporaryDirectory()
        let cacheURL = dir.appendingPathComponent("onedrive.flac")
        let partialURL = URL(fileURLWithPath: cacheURL.path + ".partial")
        let markerURL = URL(fileURLWithPath: partialURL.path + CloudPlaybackSource.prewarmMarkerSuffix)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: dir)
        }
        let payload = Data((0..<(2 * 1_048_576)).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        let seedBytes = 256 * 1_024
        try payload.prefix(seedBytes).write(to: partialURL)
        try CloudPlaybackSource.PrewarmMarker(v: 1, ranges: [[0, Int64(seedBytes)]]).write(to: markerURL)

        let connector = RecordingRangeConnector(sourceID: sourceID, payload: payload)
        let openGate = AsyncFetchTestGate()
        let recordedOpens = LockedInt64Sequence()
        let song = Song(
            id: UUID().uuidString, title: "OneDrive Track", fileFormat: .flac,
            filePath: "/od.flac", sourceID: sourceID, fileSize: Int64(payload.count)
        )
        let input = try XCTUnwrap(
            CloudPlaybackSource.makeInputSource(
                song: song, totalLength: Int64(payload.count), connector: connector,
                cacheURL: cacheURL, streamEpoch: CloudPlaybackSource.streamEpochTicket(sourceID: sourceID),
                persistOnComplete: true, prefetchAhead: 0, allowsTrailingFill: false,
                sequentialFetch: { offset in
                    recordedOpens.append(offset)
                    return AsyncThrowingStream { continuation in
                        let task = Task {
                            await openGate.enterAndWait()
                            var cursor = Int(offset)
                            while cursor < payload.count, !Task.isCancelled {
                                let end = min(cursor + 128 * 1_024, payload.count)
                                continuation.yield(payload.subdata(in: cursor..<end))
                                cursor = end
                            }
                            continuation.finish()
                        }
                        continuation.onTermination = { _ in task.cancel() }
                    }
                },
                readAheadSuspended: true
            ) as? CloudInputSourceObjC
        )

        let standbyRead = await readOffMain(input, offset: 0, length: 4_096)
        XCTAssertTrue(standbyRead.success)
        XCTAssertTrue(recordedOpens.values.isEmpty)
        XCTAssertEqual(CloudPlaybackSource.playbackNetworkFetchesInFlight(), 0)

        CloudPlaybackSource.resumeReadAhead(partialPath: partialURL.path)
        let started = await openGate.waitUntilEntered(timeout: 2)
        XCTAssertTrue(started, "resumeReadAhead must proactively kick off sequentialFetch")
        XCTAssertEqual(recordedOpens.values, [Int64(seedBytes)])
        XCTAssertGreaterThanOrEqual(
            CloudPlaybackSource.playbackNetworkFetchesInFlight(), 1,
            "Active sequential fill must count as in-flight so seedUpcomingSong waits"
        )

        await openGate.release()
        let promoted = await waitUntil(timeout: 3) { FileManager.default.fileExists(atPath: cacheURL.path) }
        XCTAssertTrue(promoted)
    }

    func testActivePrewarmCacheHitProactivelyStartsOneDriveSequentialFill() async throws {
        let sourceID = "prio-onedrive-hit-\(UUID().uuidString)"
        let dir = try makeTemporaryDirectory()
        let cacheURL = dir.appendingPathComponent("onedrive-hit.flac")
        let partialURL = URL(fileURLWithPath: cacheURL.path + ".partial")
        let markerURL = URL(fileURLWithPath: partialURL.path + CloudPlaybackSource.prewarmMarkerSuffix)
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: sourceID)
            try? FileManager.default.removeItem(at: dir)
        }
        let payload = Data((0..<(2 * 1_048_576)).map { UInt8(truncatingIfNeeded: $0 &* 23) })
        let seedBytes = 256 * 1_024
        try payload.prefix(seedBytes).write(to: partialURL)
        try CloudPlaybackSource.PrewarmMarker(v: 1, ranges: [[0, Int64(seedBytes)]]).write(to: markerURL)

        let connector = RecordingRangeConnector(sourceID: sourceID, payload: payload)
        let recordedOpens = LockedInt64Sequence()
        let song = Song(
            id: UUID().uuidString, title: "OneDrive Hit", fileFormat: .flac,
            filePath: "/od-hit.flac", sourceID: sourceID, fileSize: Int64(payload.count)
        )
        let input = try XCTUnwrap(
            CloudPlaybackSource.makeInputSource(
                song: song, totalLength: Int64(payload.count), connector: connector,
                cacheURL: cacheURL, streamEpoch: CloudPlaybackSource.streamEpochTicket(sourceID: sourceID),
                persistOnComplete: true, prefetchAhead: 0, allowsTrailingFill: false,
                sequentialFetch: { offset in
                    recordedOpens.append(offset)
                    return AsyncThrowingStream { continuation in
                        continuation.yield(payload.subdata(in: Int(offset)..<payload.count))
                        continuation.finish()
                    }
                },
                readAheadSuspended: false
            ) as? CloudInputSourceObjC
        )
        let hitRead = await readOffMain(input, offset: 0, length: 4_096)
        XCTAssertTrue(hitRead.success)
        XCTAssertEqual(hitRead.data, payload.prefix(4_096))

        let started = await waitUntil(timeout: 2) { !recordedOpens.values.isEmpty }
        XCTAssertTrue(started, "Cache hit in prewarmed head must proactively start sequentialFetch")
        XCTAssertEqual(recordedOpens.values.first, Int64(seedBytes))
    }

    // MARK: - Cold-start WAV & M4A probe seeding

    @MainActor
    func testColdStartWAVAndM4AProbesSeedPartialCacheForZeroRedundantFetch() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let wavPayload = Self.makePCMWAV(totalSize: 512 * 1_024)
        let wavSource = MusicSource(id: "prio-wav-\(UUID().uuidString)", name: "CloudWAV", type: .googleDrive)
        let wavConnector = RecordingRangeConnector(sourceID: wavSource.id, payload: wavPayload)
        let manager = SourceManager(sourcesProvider: { [wavSource] }, connectorFactory: { _ in wavConnector })
        let wavSong = Song(
            id: UUID().uuidString, title: "Cold WAV", fileFormat: .wav,
            filePath: "/cold.wav", sourceID: wavSource.id, fileSize: Int64(wavPayload.count)
        )
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: wavSource.id)
            manager.deleteAudioCache(for: wavSong)
        }

        let suite = "ColdProbe.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.audioCacheEnabled = true
        let player = AudioPlayerService(
            sourceManager: manager,
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: dir.appendingPathComponent("session.json"))
        )
        let streamURL = URL(string: "\(SourceManager.cloudStreamingScheme)://\(wavSource.id)/cold.wav")!
        await manager.ensureOfflineAudioSnapshot(for: wavSong)
        XCTAssertTrue(manager.audioCacheReadsAreAllowed(for: wavSource.id))
        let wavOutcome = await player.probeRemoteWAVPayload(for: wavSong, playbackURL: streamURL)
        XCTAssertEqual(wavOutcome, .pcm)

        let seededHead = await manager.prewarmedBytes(for: wavSong, offset: 0, length: 256 * 1_024)
        XCTAssertEqual(seededHead, wavPayload.prefix(256 * 1_024))
        let requestsAfterProbe = await wavConnector.recordedRequests.count
        XCTAssertEqual(requestsAfterProbe, 1)

        let wavInput = try XCTUnwrap(
            CloudPlaybackSource.makeInputSource(
                song: wavSong, totalLength: Int64(wavPayload.count), connector: wavConnector,
                cacheURL: manager.audioCacheTargetURL(for: wavSong),
                streamEpoch: CloudPlaybackSource.streamEpochTicket(sourceID: wavSource.id),
                persistOnComplete: true, prefetchAhead: 0, allowsTrailingFill: false
            ) as? CloudInputSourceObjC
        )
        let wavBox = UncheckedInputBox(wavInput)
        let cachedHead = await Self.readOffMain(wavBox, offset: 0, length: 64 * 1_024)
        XCTAssertTrue(cachedHead.success)
        XCTAssertEqual(cachedHead.data, wavPayload.prefix(64 * 1_024))
        let requestsAfterOpen = await wavConnector.recordedRequests.count
        XCTAssertEqual(requestsAfterOpen, 1, "CloudPlaybackSource must reuse WAV probe bytes without re-fetching")

        let m4aPayload = Self.makeTrailingMoovM4A(totalSize: 512 * 1_024)
        let m4aSource = MusicSource(id: "prio-m4a-\(UUID().uuidString)", name: "CloudM4A", type: .googleDrive)
        let m4aConnector = RecordingRangeConnector(sourceID: m4aSource.id, payload: m4aPayload)
        let m4aManager = SourceManager(sourcesProvider: { [m4aSource] }, connectorFactory: { _ in m4aConnector })
        let m4aSong = Song(
            id: UUID().uuidString, title: "Cold M4A", fileFormat: .m4a,
            filePath: "/cold.m4a", sourceID: m4aSource.id, fileSize: Int64(m4aPayload.count)
        )
        defer {
            CloudPlaybackSource.cancelSessions(sourceID: m4aSource.id)
            m4aManager.deleteAudioCache(for: m4aSong)
        }
        let m4aPlayer = AudioPlayerService(
            sourceManager: m4aManager,
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: dir.appendingPathComponent("session-m4a.json"))
        )
        let m4aURL = URL(string: "\(SourceManager.cloudStreamingScheme)://\(m4aSource.id)/cold.m4a")!
        await m4aManager.ensureOfflineAudioSnapshot(for: m4aSong)
        XCTAssertTrue(m4aManager.audioCacheReadsAreAllowed(for: m4aSource.id))
        _ = await m4aPlayer.preferredSystemAudioProfile(for: m4aSong, url: m4aURL)
        let requestsAfterFirstM4AProbe = await m4aConnector.recordedRequests.count
        XCTAssertGreaterThanOrEqual(requestsAfterFirstM4AProbe, 2, "Should probe head and trailing moov once")

        let seededM4AHead = await m4aManager.prewarmedBytes(for: m4aSong, offset: 0, length: 64 * 1_024)
        XCTAssertEqual(seededM4AHead, m4aPayload.prefix(64 * 1_024))
        let seededM4ATail = await m4aManager.prewarmedBytes(for: m4aSong, offset: -64 * 1_024, length: 64 * 1_024)
        XCTAssertNotNil(seededM4ATail)

        _ = await m4aPlayer.preferredSystemAudioProfile(for: m4aSong, url: m4aURL)
        let requestsAfterSecondM4AProbe = await m4aConnector.recordedRequests.count
        XCTAssertEqual(requestsAfterSecondM4AProbe, requestsAfterFirstM4AProbe)
    }

    // MARK: - Helpers

    private static func makePCMWAV(totalSize: Int) -> Data {
        var wav = Data("RIFF".utf8)
        var riffSize = UInt32(totalSize - 8).littleEndian
        wav.append(Data(bytes: &riffSize, count: 4))
        wav.append(Data("WAVEfmt ".utf8))
        var fmtSize = UInt32(16).littleEndian
        wav.append(Data(bytes: &fmtSize, count: 4))
        var pcm: [UInt16] = [1, 2]
        wav.append(Data(bytes: &pcm, count: 4))
        var rate = UInt32(44_100).littleEndian
        var byteRate = UInt32(176_400).littleEndian
        wav.append(Data(bytes: &rate, count: 4))
        wav.append(Data(bytes: &byteRate, count: 4))
        var alignBits: [UInt16] = [4, 16]
        wav.append(Data(bytes: &alignBits, count: 4))
        wav.append(Data("data".utf8))
        var dataSize = UInt32(totalSize - 44).littleEndian
        wav.append(Data(bytes: &dataSize, count: 4))
        wav.append(Data(repeating: 0x12, count: totalSize - wav.count))
        return wav
    }

    private static func makeTrailingMoovM4A(totalSize: Int) -> Data {
        func box(_ type: String, payload: Data) -> Data {
            var out = Data()
            var size = UInt32(8 + payload.count).bigEndian
            out.append(Data(bytes: &size, count: 4))
            out.append(Data(type.utf8))
            out.append(payload)
            return out
        }
        var mp4aPayload = Data(repeating: 0, count: 28)
        mp4aPayload[16] = 0; mp4aPayload[17] = 2
        let mp4a = box("mp4a", payload: mp4aPayload)
        var stsdPayload = Data([0, 0, 0, 0, 0, 0, 0, 1])
        stsdPayload.append(mp4a)
        let moov = box("moov", payload: box("trak", payload: box("mdia", payload: box("minf", payload: box("stbl", payload: box("stsd", payload: stsdPayload))))))
        let ftyp = box("ftyp", payload: Data("M4A \0\0\0\0M4A mp42isom".utf8))
        let mdatPayloadLen = max(16, totalSize - ftyp.count - 8 - moov.count)
        let mdat = box("mdat", payload: Data(repeating: 0x33, count: mdatPayloadLen))
        return ftyp + mdat + moov
    }

    private func makeTemporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-prio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeInput(
        sourceID: String, cacheURL: URL, payload: Data,
        connector: any MusicSourceConnector, prefetchAhead: Int,
        allowsTrailingFill: Bool = false, startupChunkBytes: Int64? = nil
    ) throws -> CloudInputSourceObjC {
        let song = Song(
            id: UUID().uuidString, title: "Fixture", fileFormat: .flac,
            filePath: "/fixture.flac", sourceID: sourceID, fileSize: Int64(payload.count)
        )
        let input = CloudPlaybackSource.makeInputSource(
            song: song, totalLength: Int64(payload.count), connector: connector,
            cacheURL: cacheURL, streamEpoch: CloudPlaybackSource.streamEpochTicket(sourceID: sourceID),
            persistOnComplete: true, prefetchAhead: prefetchAhead,
            allowsTrailingFill: allowsTrailingFill, startupChunkBytes: startupChunkBytes
        )
        return try XCTUnwrap(input as? CloudInputSourceObjC)
    }

    private struct SyncReadResult: Sendable {
        let success: Bool
        let data: Data
        let error: String?
    }

    private final class UncheckedInputBox: @unchecked Sendable {
        let input: CloudInputSourceObjC
        init(_ input: CloudInputSourceObjC) { self.input = input }
    }

    private func readOffMain(_ input: CloudInputSourceObjC, offset: Int, length: Int) async -> SyncReadResult {
        await Self.readOffMain(UncheckedInputBox(input), offset: offset, length: length)
    }

    private static func readOffMain(_ box: UncheckedInputBox, offset: Int, length: Int) async -> SyncReadResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    if !box.input.isOpen { try box.input.open() }
                    try box.input.seek(toOffset: offset)
                    var buffer = [UInt8](repeating: 0, count: length)
                    let bytesRead = try buffer.withUnsafeMutableBytes { ptr in
                        try box.input.read(ptr.baseAddress!, length: length)
                    }
                    continuation.resume(returning: SyncReadResult(success: true, data: Data(buffer.prefix(bytesRead)), error: nil))
                } catch {
                    continuation.resume(returning: SyncReadResult(success: false, data: Data(), error: error.localizedDescription))
                }
            }
        }
    }

    private func waitUntil(timeout: TimeInterval, predicate: @escaping @Sendable () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }
}

// MARK: - Queue seeds

@MainActor
extension CloudPlaybackPriorityResilienceTests {
    private static let openSeed: [[Int64]] = [[0, 1_048_576], [8_126_464, 8_388_608]]
    private static let longHead: [[Int64]] = [[0, 3_145_728], [8_126_464, 8_388_608]]
    private static let longTail: [[Int64]] = [[0, 1_048_576], [7_340_032, 8_388_608]]
    private static let longBoth: [[Int64]] = [longHead[0], longTail[1]]
    private static let readers = ["probe", "prefetch", "cached audio"]

    /// Silent audio is real zero bytes: every reader returns it and nothing is fetched twice.
    func testNextSongSeedWritesExactlyTheBytesItFetchedEvenWhenAllAreZero() async throws {
        for silent in [false, true] {
            let seed = try await makeSeedFixture(silent: silent)
            for _ in 0..<2 {
                await seed.manager.cacheForUpcomingPlayback(song: seed.song, queueRank: 0)
                try await seed.check(Self.longHead, fetched: 3_407_872, written: [1_310_720, 2_097_152])
            }
            for reader in Self.readers {
                let tail = try await seed.tail(readBy: reader)
                XCTAssertEqual(tail, Data(seed.payload.suffix(262_144)), reader)
            }
        }
    }

    func testTrailingMP4IndexIsKeptWhenOnlyTheTailGrows() async throws {
        let seed = try await makeSeedFixture(duration: 400, trailingIndexBytes: 1_048_576)
        // A complete seed is neither fetched nor written again.
        for _ in 0..<2 {
            await seed.manager.cacheForUpcomingPlayback(song: seed.song, queueRank: 0)
            try await seed.check(Self.longTail, fetched: 2_097_152, written: [1_310_720, 786_432])
        }
        // After a library sweep: the head with the usual short tail.
        let swept = try await makeSeedFixture(duration: 400, trailingIndexBytes: 1_048_576, stored: Self.openSeed)
        await swept.manager.cacheForUpcomingPlayback(song: swept.song, queueRank: 0)
        try await swept.check(Self.longTail, fetched: 786_432, written: [1_310_720, 786_432])
    }

    func testCancelledSeedGrowthKeepsTheOpenSeedAndResumesFromIt() async throws {
        let seed = try await makeSeedFixture()
        seed.onStaged = { if seed.written.count == 2 { seed.manager.cancelBackgroundAudioCaching(keeping: []) } }
        await seed.manager.cacheForUpcomingPlayback(song: seed.song, queueRank: 0)
        try await seed.check(Self.openSeed, fetched: 3_407_872, written: [1_310_720, 2_097_152])
        await seed.manager.cacheForUpcomingPlayback(song: seed.song, queueRank: 0)
        try await seed.check(Self.longHead, fetched: 5_505_024, written: [1_310_720, 2_097_152, 2_097_152])
    }

    func testPlaybackThatOpensDuringASeedWriteKeepsItsFile() async throws {
        let seed = try await makeSeedFixture(stored: Self.openSeed)
        let before = try Data(contentsOf: seed.partial)
        var session: CloudInputSourceObjC?
        seed.onStaged = {
            session = try? self.makeInput(sourceID: seed.song.sourceID, cacheURL: seed.manager.cacheURL(for: seed.song),
                                          payload: seed.payload, connector: seed.connector, prefetchAhead: 0)
        }
        await seed.store(Self.longHead)
        XCTAssertEqual(try Data(contentsOf: seed.partial), before)
        XCTAssertEqual(seed.ranges, [], "the session owns the file, so no seed marker may return")
        XCTAssertEqual(seed.stagingFiles, [])
        let read = await Self.readOffMain(UncheckedInputBox(try XCTUnwrap(session)), offset: 1_044_480, length: 4_096)
        XCTAssertEqual(read.data, seed.payload.subdata(in: 1_044_480..<1_048_576))
        let requests = await seed.connector.recordedRequests.count
        XCTAssertEqual(requests, 0, "the session reads the seed it opened")
    }

    func testASeedPublishesOnlyItsOwnBytes() async throws {
        let seed = try await makeSeedFixture(stored: Self.openSeed)
        let a = seed.work(Self.longHead)
        let b = seed.work(Self.openSeed, bytes: Data(repeating: 0xA5, count: seed.payload.count))
        _ = try SourceManager.writePrewarmSeed(a)
        _ = try SourceManager.writePrewarmSeed(b)
        try SourceManager.publishPrewarmSeed(a)
        XCTAssertEqual(seed.stagingFiles.count, 2, "only B's staging files are left")
        // A publish that cannot finish must not cost the live seed.
        SourceManager.discardPrewarmSeed(b)
        XCTAssertThrowsError(try SourceManager.publishPrewarmSeed(b))
        try await seed.check(Self.longHead, fetched: 0, written: [1_310_720])
        // Tags at the end were rewritten, same size: no stored byte may be reused.
        seed.payload.replaceSubrange((seed.payload.count - 128)..<seed.payload.count, with: Data(repeating: 0xEE, count: 128))
        await seed.store(Self.longBoth)
        try await seed.check(Self.longBoth, fetched: 0, written: [1_310_720, 4_194_304])
    }

    /// The path lease does not serialize seeders: a prefetch, a cold-start probe and the synchronous
    /// call can each publish while another seed is staged, and its cache or source can go away.
    func testWhatHappensWhileASeedIsStagedDecidesWhatIsPublished() async throws {
        typealias Event = @MainActor (SeedFixture) async -> Void
        let clear: Event = { SourceManager.removeCacheFileFamily(at: $0.manager.cacheURL(for: $0.song)) }
        let seedHead: Event = { $0.manager.seedPrewarmCache(song: $0.song, head: Data($0.payload.prefix(2_097_152))) }
        let cases: [(name: String, live: [[Int64]]?, staged: [[Int64]], event: Event, result: [[Int64]]?)] = [
            ("longer tail published", nil, Self.longHead, { await $0.store(Self.longTail) }, Self.longBoth),
            ("longer head published", nil, Self.longTail, { await $0.store(Self.longHead) }, Self.longBoth),
            ("synchronous head published", nil, Self.longHead, seedHead, Self.longHead),
            ("cache removed", nil, Self.longHead, clear, nil),
            ("cache with a seed removed", Self.openSeed, Self.longHead, clear, nil),
            ("source changed", nil, Self.longHead, { CloudPlaybackSource.cancelSessions(sourceID: $0.song.sourceID) }, nil),
        ]
        for (name, live, staged, event, result) in cases {
            let seed = try await makeSeedFixture(stored: live)
            seed.onStaged = { seed.onStaged = nil; await event(seed) }
            await seed.store(staged)
            if let result { try await seed.check(result, fetched: 0) }
            XCTAssertEqual(FileManager.default.fileExists(atPath: seed.partial.path), result != nil, name)
            XCTAssertEqual(seed.ranges, result ?? [], name)
            XCTAssertEqual(seed.stagingFiles, [], name)
        }
    }

    /// A reader has the seed open when it is replaced once, or twice back to the same ranges. The
    /// marker then describes another file: believing it returned 786,432 zero bytes of a hole as audio.
    func testSeedReadersRejectTheMarkerOfAnotherFile() async throws {
        for replacements in [[Self.longTail], [Self.longTail, Self.openSeed]] {
            for reader in Self.readers {
                let seed = try await makeSeedFixture(stored: Self.openSeed)
                try seed.replaceWhenOpened(with: replacements)
                let tail = try await seed.tail(readBy: reader)
                XCTAssertNil(tail, reader)
                try await seed.check(replacements.last!, fetched: 0)
            }
        }
    }

    func testPrefetchWhoseSeedIsReplacedWhileReadStoresNoHoleAndCanBeCancelled() async throws {
        for cancels in [false, true] {
            let seed = try await makeSeedFixture(stored: Self.openSeed), manager = seed.manager
            try seed.replaceWhenOpened(with: [Self.longTail]) {
                if cancels { DispatchQueue.main.sync { MainActor.assumeIsolated { manager.cancelBackgroundAudioCaching(keeping: []) } } }
            }
            await manager.cacheForUpcomingPlayback(song: seed.song, queueRank: 0)
            try await seed.check(cancels ? Self.longTail : Self.longBoth, fetched: cancels ? 1_310_720 : 3_407_872)
        }
    }

    @MainActor
    private final class SeedFixture {
        let manager: SourceManager, connector: RecordingRangeConnector, song: Song
        var payload: Data, written: [Int64] = []
        var onStaged: (@MainActor () async -> Void)? // between staging a seed and publishing it
        var partial: URL { URL(fileURLWithPath: manager.cacheURL(for: song).path + ".partial") }
        var marker: URL { URL(fileURLWithPath: partial.path + CloudPlaybackSource.prewarmMarkerSuffix) }
        var ranges: [[Int64]] { CloudPlaybackSource.PrewarmMarker.read(from: marker)?.ranges ?? [] }
        var stagingFiles: [String] {
            let names = try? FileManager.default.contentsOfDirectory(atPath: partial.deletingLastPathComponent().path)
            return (names ?? []).filter { $0.hasSuffix(".seedstage") }
        }

        /// 8 MiB of bytes that differ by page and by MiB, or are all zero; an MP4 when it has a trailing `moov`.
        init(duration: TimeInterval, trailingIndexBytes index: Int, silent: Bool) {
            let size = 8 * 1_048_576
            var bytes = (0..<2_048).reduce(into: Data(capacity: size)) { bytes, page in
                bytes.append(Data(repeating: silent ? 0 : UInt8(truncatingIfNeeded: page &* 31 &+ page / 256), count: 4_096))
            }
            for (type, at, length) in [("ftyp", 0, 32), ("mdat", 32, size - index - 32), ("moov", size - index, index)] where index > 0 {
                bytes.replaceSubrange(at..<(at + 8), with: withUnsafeBytes(of: UInt32(length).bigEndian) { Data($0) } + Data(type.utf8))
            }
            payload = bytes
            let source = MusicSource(id: "seed-\(UUID().uuidString)", name: "Seed fixture", type: .googleDrive)
            let connector = RecordingRangeConnector(sourceID: source.id, payload: bytes)
            self.connector = connector
            manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
            song = Song(id: UUID().uuidString, title: "Seed fixture", duration: duration, fileFormat: index > 0 ? .m4a : .flac,
                        filePath: "/seed", sourceID: source.id, fileSize: Int64(size))
            manager.prewarmSeedStagedForTesting = { [weak self] in self?.written.append($0); await self?.onStaged?() }
        }

        /// A seed of the head and tail `ranges` describe.
        func work(_ ranges: [[Int64]], bytes: Data? = nil) -> SourceManager.PrewarmSeedWork {
            let bytes = bytes ?? payload, head = Data(bytes.prefix(Int(ranges[0][1])))
            return .init(partial: partial, marker: marker, head: head, tail: Data(bytes.dropFirst(Int(ranges[1][0]))), fileSize: song.fileSize)
        }
        func store(_ ranges: [[Int64]]) async {
            let work = work(ranges)
            await manager.seedPrewarmCache(song: song, head: work.head, tail: work.tail, fileSize: work.fileSize)
        }

        /// Publishes `replacements` once the next reader has the seed open.
        func replaceWhenOpened(with replacements: [[[Int64]]], then: @escaping @Sendable () -> Void = {}) throws {
            let works = replacements.map { work($0) }, live = partial.path, opened = LockedInt64Sequence()
            for work in works { _ = try SourceManager.writePrewarmSeed(work) }
            CloudPlaybackSource.PrewarmMarker.seedOpenedForTesting = { url in
                guard url.path == live, opened.values.isEmpty else { return }
                opened.append(1)
                for work in works { try? SourceManager.publishPrewarmSeed(work) }
                then()
            }
        }

        /// The last 256 KiB as one of the seed readers returns it; nil is a miss.
        func tail(readBy reader: String) async throws -> Data? {
            switch reader {
            case "probe": return await manager.prewarmedBytes(for: song, offset: -262_144, length: 262_144)
            case "prefetch": return await manager.existingPrewarmSeed(for: song)?.tail.suffix(262_144)
            default:
                let paths = [partial.path], id = song.sourceID, size = song.fileSize
                let cached = await CloudPlaybackSource.cachedAudioRanges(partialPaths: paths, sourceID: id, fileSize: size)
                return try await cached?.read(offset: song.fileSize - 262_144, length: 262_144) { @Sendable _, _ in Data() }
            }
        }

        func check(_ expected: [[Int64]], fetched: Int64, written: [Int64]? = nil, line: UInt = #line) async throws {
            let received = await connector.recordedRequests.reduce(Int64(0)) { $0 + $1.length }
            XCTAssertEqual(received, fetched, "fetched", line: line)
            XCTAssertEqual(self.written, written ?? self.written, "written", line: line)
            XCTAssertEqual(ranges, expected, line: line)
            XCTAssertEqual(stagingFiles, [], line: line)
            let stored = try Data(contentsOf: partial)
            for range in expected.map({ Int($0[0])..<Int($0[1]) }) {
                XCTAssertTrue(stored.count >= range.upperBound && stored[range] == payload[range], "\(range)", line: line)
            }
        }
    }

    private func makeSeedFixture(
        duration: TimeInterval = 60, trailingIndexBytes: Int = 0, silent: Bool = false, stored: [[Int64]]? = nil
    ) async throws -> SeedFixture {
        let fixture = SeedFixture(duration: duration, trailingIndexBytes: trailingIndexBytes, silent: silent)
        addTeardownBlock { @MainActor in
            fixture.onStaged = nil
            CloudPlaybackSource.PrewarmMarker.seedOpenedForTesting = nil
            CloudPlaybackSource.cancelSessions(sourceID: fixture.song.sourceID)
            fixture.manager.deleteAudioCache(for: fixture.song)
        }
        _ = await fixture.manager.ensureAudioCacheScopeValidated(for: fixture.song.sourceID)
        if let stored { await fixture.store(stored) }
        return fixture
    }
}
