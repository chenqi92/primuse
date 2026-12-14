import AVFoundation
import Foundation
import XCTest
import PrimuseKit
@testable import Primuse

@MainActor
final class DLNAReceiverAndResourcePriorityTests: XCTestCase {
    func testInsecureHTTPPromptRemainsStableAcrossControllerRetryCancellation() async throws {
        let endpoint = "http://retry-test-\(UUID().uuidString.prefix(8)).example.com:80"
        let store = SSLTrustStore.shared
        let previousGrace = SSLTrustStore.insecureHTTPPromptGraceDuration
        SSLTrustStore.interactiveTrustPromptsOverrideForTesting = true
        SSLTrustStore.insecureHTTPPromptGraceDuration = 5
        defer {
            store.cancelInsecureHTTPGraceTimer()
            if let leftover = store.pendingInsecureHTTPTrustRequest {
                store.resolveTransportPrompt(id: leftover.id, approved: false)
            }
            store.disallowInsecureHTTP(domain: endpoint)
            SSLTrustStore.interactiveTrustPromptsOverrideForTesting = nil
            SSLTrustStore.insecureHTTPPromptGraceDuration = previousGrace
        }

        let firstAttempt = Task { await store.requestInsecureHTTPTrust(domain: endpoint) }
        try await Task.sleep(for: .milliseconds(30))
        let firstPromptID = try XCTUnwrap(store.pendingInsecureHTTPTrustRequest?.id)

        // Simulate DLNA controller sending Stop / new URI during start timeout.
        firstAttempt.cancel()
        let firstResult = await firstAttempt.value
        XCTAssertFalse(firstResult)
        try await Task.sleep(for: .milliseconds(30))

        // The prompt stays alive with the exact same request ID during the grace period.
        XCTAssertEqual(store.pendingInsecureHTTPTrustRequest?.id, firstPromptID)
        XCTAssertEqual(store.pendingInsecureHTTPTrustRequest?.waiters.count, 0)

        // Immediate retry re-attaches to the same prompt without dismissing/recreating it.
        let retryAttempt = Task { await store.requestInsecureHTTPTrust(domain: endpoint) }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(store.pendingInsecureHTTPTrustRequest?.id, firstPromptID)
        XCTAssertEqual(store.pendingInsecureHTTPTrustRequest?.waiters.count, 1)

        store.resolveTransportPrompt(id: firstPromptID, approved: true)
        let retryApproved = await retryAttempt.value
        XCTAssertTrue(retryApproved)
        XCTAssertTrue(SSLTrustStore.allowsInsecureHTTPHostSync(domain: endpoint))
    }

    func testApprovingPromptDuringZeroWaiterGraceWindowStillPersistsTrust() async throws {
        let endpoint = "http://grace-tap-\(UUID().uuidString.prefix(8)).example.com:80"
        let store = SSLTrustStore.shared
        let previousGrace = SSLTrustStore.insecureHTTPPromptGraceDuration
        SSLTrustStore.interactiveTrustPromptsOverrideForTesting = true
        SSLTrustStore.insecureHTTPPromptGraceDuration = 5
        defer {
            store.cancelInsecureHTTPGraceTimer()
            if let leftover = store.pendingInsecureHTTPTrustRequest {
                store.resolveTransportPrompt(id: leftover.id, approved: false)
            }
            store.disallowInsecureHTTP(domain: endpoint)
            SSLTrustStore.interactiveTrustPromptsOverrideForTesting = nil
            SSLTrustStore.insecureHTTPPromptGraceDuration = previousGrace
        }

        let attempt = Task { await store.requestInsecureHTTPTrust(domain: endpoint) }
        try await Task.sleep(for: .milliseconds(30))
        let promptID = try XCTUnwrap(store.pendingInsecureHTTPTrustRequest?.id)

        attempt.cancel()
        _ = await attempt.value
        try await Task.sleep(for: .milliseconds(30))

        // User taps "Allow HTTP" while controller is between retries (0 active waiters).
        store.resolveTransportPrompt(id: promptID, approved: true)
        XCTAssertTrue(SSLTrustStore.allowsInsecureHTTPHostSync(domain: endpoint))
        XCTAssertNil(store.pendingInsecureHTTPTrustRequest)
    }

    func testPlaybackResourcePriorityControllerPersistsAndDecodesInMemory() async throws {
        let suiteName = "DLNAReceiverAndResourcePriorityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = PlaybackResourcePriorityController(
            defaults: defaults,
            installSystemObservers: false,
            publishesGlobalSnapshot: false
        )
        XCTAssertFalse(controller.playbackPriorityEnabled)
        XCTAssertFalse(controller.memoryPlaybackEnabled)

        controller.setPlaybackPriorityEnabled(true)
        controller.setMemoryPlaybackEnabled(true)
        controller.updateActivePlayback(isPlaying: true)

        XCTAssertTrue(defaults.bool(forKey: PlaybackResourcePriorityPolicy.playbackPriorityEnabledKey))
        XCTAssertTrue(defaults.bool(forKey: PlaybackResourcePriorityPolicy.memoryPlaybackEnabledKey))
        XCTAssertEqual(
            controller.currentEffectiveBackgroundDutyCycle(base: 0.15),
            PlaybackResourcePriorityPolicy.throttledBackgroundAnalysisDutyCycle
        )

        // Write a tiny valid WAV file (closing AVAudioFile so RIFF header flushes) and decode in-memory.
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ram-buffer-\(UUID().uuidString).wav")
        let shared = PlaybackResourcePriorityController.shared
        let prevSharedMemory = shared.memoryPlaybackEnabled
        shared.setMemoryPlaybackEnabled(true)
        defer {
            try? FileManager.default.removeItem(at: tempURL)
            shared.setMemoryPlaybackEnabled(prevSharedMemory)
            controller.updateActivePlayback(isPlaying: false)
            controller.setPlaybackPriorityEnabled(false)
            controller.setMemoryPlaybackEnabled(false)
        }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        do {
            let audioFile = try AVAudioFile(forWriting: tempURL, settings: format.settings)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_410))
            pcm.frameLength = 4_410
            if let ch0 = pcm.floatChannelData?[0], let ch1 = pcm.floatChannelData?[1] {
                for i in 0..<4_410 {
                    ch0[i] = 0.1
                    ch1[i] = -0.1
                }
            }
            try audioFile.write(from: pcm)
        }

        XCTAssertTrue(controller.canLoadLocalFileIntoMemory(url: tempURL))
        XCTAssertTrue(PlaybackResourcePriorityController.shouldLoadLocalFileIntoMemory(url: tempURL))

        let decoder = NativeAudioDecoder()
        var decodedFrames: AVAudioFrameCount = 0
        for try await chunk in decoder.decode(from: tempURL, outputFormat: format) {
            decodedFrames += chunk.frameLength
        }
        XCTAssertEqual(decodedFrames, 4_410)

        // Memory pressure event immediately disables RAM loading.
        controller.handleMemoryPressureEvent()
        XCTAssertFalse(controller.canLoadLocalFileIntoMemory(url: tempURL))
    }

    func testSettingsDiscoveryAndActionsExposePrewarmPriorityAndMemoryBuffer() throws {
        XCTAssertNotNil(SettingsCatalog.byID["playback.prewarmQueue"])
        XCTAssertNotNil(SettingsCatalog.byID["playback.priorityMode"])
        XCTAssertNotNil(SettingsCatalog.byID["playback.memoryBuffer"])
        XCTAssertTrue(SettingsCatalog.search("内存播放").contains { $0.id == "playback.memoryBuffer" })
        XCTAssertTrue(SettingsCatalog.search("播放优先").contains { $0.id == "playback.priorityMode" })

        let suiteName = "SettingsPriorityActionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = PlaybackSettingsStore(defaults: defaults)
        let service = SettingsActionService(playback: store, defaults: defaults)

        XCTAssertEqual(service.booleanValue(for: "playback.priorityMode"), false)
        XCTAssertEqual(service.booleanValue(for: "playback.memoryBuffer"), false)
        try service.setEnabled(true, for: "playback.priorityMode")
        try service.setEnabled(true, for: "playback.memoryBuffer")
        XCTAssertEqual(service.booleanValue(for: "playback.priorityMode"), true)
        XCTAssertEqual(service.booleanValue(for: "playback.memoryBuffer"), true)
    }
}
