import Dispatch
import Foundation
import Observation
import os
import PrimuseKit
#if os(iOS) || os(tvOS)
import UIKit
#endif

/// 管理「播放优先调度」与「整轨内存缓冲播放」的本机运行时协调器。
@MainActor
@Observable
final class PlaybackResourcePriorityController {
    private(set) var playbackPriorityEnabled: Bool
    private(set) var memoryPlaybackEnabled: Bool
    private(set) var isActivelyPlayingAudio = false
    private(set) var isUnderMemoryPressure = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let publishesGlobalSnapshot: Bool
    @ObservationIgnored nonisolated(unsafe) private var activityToken: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var memoryPressureSource: DispatchSourceMemoryPressure?
    @ObservationIgnored private var memoryPressureCooldownTask: Task<Void, Never>?
    #if os(iOS) || os(tvOS)
    @ObservationIgnored nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?
    #endif

    init(
        defaults: UserDefaults = .standard,
        installSystemObservers: Bool = true,
        publishesGlobalSnapshot: Bool? = nil
    ) {
        self.defaults = defaults
        let shouldPublish = publishesGlobalSnapshot ?? (defaults === UserDefaults.standard)
        self.publishesGlobalSnapshot = shouldPublish
        let priorityOn = defaults.bool(forKey: PlaybackResourcePriorityPolicy.playbackPriorityEnabledKey)
        let memoryOn = defaults.bool(forKey: PlaybackResourcePriorityPolicy.memoryPlaybackEnabledKey)
        self.playbackPriorityEnabled = priorityOn
        self.memoryPlaybackEnabled = memoryOn
        if shouldPublish {
            Self.publishRuntimeSnapshot(
                priorityEnabled: priorityOn,
                memoryEnabled: memoryOn,
                isPlaying: false,
                underMemoryPressure: false
            )
        }
        if installSystemObservers {
            installMemoryPressureObservers()
        }
    }

    deinit {
        memoryPressureCooldownTask?.cancel()
        memoryPressureSource?.cancel()
        if let activityToken {
            ProcessInfo.processInfo.endActivity(activityToken)
        }
        #if os(iOS) || os(tvOS)
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        #endif
    }
}

extension PlaybackResourcePriorityController {
    static let shared = PlaybackResourcePriorityController()

    private static let recommendationPauseToken = UUID()

    private struct RuntimeSnapshot: Sendable {
        var priorityEnabled = false
        var memoryEnabled = false
        var isPlaying = false
        var underMemoryPressure = false
    }

    nonisolated private static let runtimeState = OSAllocatedUnfairLock(initialState: RuntimeSnapshot())

    nonisolated private static func publishRuntimeSnapshot(
        priorityEnabled: Bool,
        memoryEnabled: Bool,
        isPlaying: Bool,
        underMemoryPressure: Bool
    ) {
        runtimeState.withLock { state in
            state.priorityEnabled = priorityEnabled
            state.memoryEnabled = memoryEnabled
            state.isPlaying = isPlaying
            state.underMemoryPressure = underMemoryPressure
        }
    }

    func setPlaybackPriorityEnabled(_ enabled: Bool) {
        guard playbackPriorityEnabled != enabled else { return }
        playbackPriorityEnabled = enabled
        defaults.set(enabled, forKey: PlaybackResourcePriorityPolicy.playbackPriorityEnabledKey)
        syncRuntimeState()
    }

    func setMemoryPlaybackEnabled(_ enabled: Bool) {
        guard memoryPlaybackEnabled != enabled else { return }
        memoryPlaybackEnabled = enabled
        defaults.set(enabled, forKey: PlaybackResourcePriorityPolicy.memoryPlaybackEnabledKey)
        syncRuntimeState()
    }

    func updateActivePlayback(isPlaying: Bool) {
        guard isActivelyPlayingAudio != isPlaying else { return }
        isActivelyPlayingAudio = isPlaying
        syncRuntimeState()
    }

    func handleMemoryPressureEvent() {
        isUnderMemoryPressure = true
        syncRuntimeState()
        memoryPressureCooldownTask?.cancel()
        let seconds = PlaybackResourcePriorityPolicy.memoryPressureCooldownSeconds
        memoryPressureCooldownTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Int((seconds * 1_000).rounded())))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.isUnderMemoryPressure = false
            self.memoryPressureCooldownTask = nil
            self.syncRuntimeState()
        }
    }

    private func syncRuntimeState() {
        if publishesGlobalSnapshot {
            Self.publishRuntimeSnapshot(
                priorityEnabled: playbackPriorityEnabled,
                memoryEnabled: memoryPlaybackEnabled,
                isPlaying: isActivelyPlayingAudio,
                underMemoryPressure: isUnderMemoryPressure
            )
        }

        let shouldPrioritize = PlaybackResourcePriorityPolicy.shouldHoldLatencyCriticalActivity(
            priorityModeEnabled: playbackPriorityEnabled,
            isActivelyPlayingAudio: isActivelyPlayingAudio
        )
        if shouldPrioritize {
            if activityToken == nil {
                activityToken = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .latencyCritical],
                    reason: "Primuse prioritized audio playback"
                )
            }
        } else if let activityToken {
            ProcessInfo.processInfo.endActivity(activityToken)
            self.activityToken = nil
        }

        ListeningIntentService.shared.setRefreshSuspended(
            shouldPrioritize,
            for: .player(Self.recommendationPauseToken)
        )
        AlbumRecommendationService.shared.setRefreshSuspended(
            shouldPrioritize,
            for: .player(Self.recommendationPauseToken)
        )
    }

    private func installMemoryPressureObservers() {
        #if os(iOS) || os(tvOS)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMemoryPressureEvent()
            }
        }
        #endif

        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.handleMemoryPressureEvent()
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    func canLoadLocalFileIntoMemory(url: URL) -> Bool {
        guard url.isFileURL, memoryPlaybackEnabled, !isUnderMemoryPressure else { return false }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        return PlaybackResourcePriorityPolicy.shouldLoadFileIntoMemory(
            memoryPlaybackEnabled: memoryPlaybackEnabled,
            isUnderMemoryPressure: isUnderMemoryPressure,
            fileSizeBytes: size
        )
    }

    func currentEffectiveBackgroundDutyCycle(base: Double) -> Double {
        PlaybackResourcePriorityPolicy.effectiveBackgroundDutyCycle(
            baseDutyCycle: base,
            priorityModeEnabled: playbackPriorityEnabled,
            isActivelyPlayingAudio: isActivelyPlayingAudio
        )
    }

    // MARK: - Nonisolated Fast Queries for Decoders & Background Workers

    nonisolated static func shouldLoadLocalFileIntoMemory(url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let snap = runtimeState.withLock { $0 }
        guard snap.memoryEnabled, !snap.underMemoryPressure else { return false }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        return PlaybackResourcePriorityPolicy.shouldLoadFileIntoMemory(
            memoryPlaybackEnabled: snap.memoryEnabled,
            isUnderMemoryPressure: snap.underMemoryPressure,
            fileSizeBytes: size
        )
    }

    nonisolated static func effectiveStreamPrefetchAhead(base: Int, totalLengthBytes: Int64) -> Int {
        let snap = runtimeState.withLock { $0 }
        return PlaybackResourcePriorityPolicy.effectiveStreamPrefetchAhead(
            basePrefetchAhead: base,
            memoryPlaybackEnabled: snap.memoryEnabled,
            isUnderMemoryPressure: snap.underMemoryPressure,
            totalLengthBytes: totalLengthBytes
        )
    }

    nonisolated static func effectiveBackgroundDutyCycle(base: Double) -> Double {
        let snap = runtimeState.withLock { $0 }
        return PlaybackResourcePriorityPolicy.effectiveBackgroundDutyCycle(
            baseDutyCycle: base,
            priorityModeEnabled: snap.priorityEnabled,
            isActivelyPlayingAudio: snap.isPlaying
        )
    }
}
