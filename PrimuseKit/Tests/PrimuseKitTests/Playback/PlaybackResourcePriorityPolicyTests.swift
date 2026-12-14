import Testing
@testable import PrimuseKit

@Suite("Playback resource priority & full-track memory buffer policy")
struct PlaybackResourcePriorityPolicyTests {
    @Test("Full-track memory buffer enforces 256 MiB cap and memory pressure fallback")
    func memoryBufferEligibility() {
        let cap = PlaybackResourcePriorityPolicy.maxMemoryPlaybackTrackBytes
        #expect(!PlaybackResourcePriorityPolicy.shouldLoadFileIntoMemory(
            memoryPlaybackEnabled: false,
            isUnderMemoryPressure: false,
            fileSizeBytes: 32 * 1_024 * 1_024
        ))
        #expect(PlaybackResourcePriorityPolicy.shouldLoadFileIntoMemory(
            memoryPlaybackEnabled: true,
            isUnderMemoryPressure: false,
            fileSizeBytes: cap
        ))
        #expect(!PlaybackResourcePriorityPolicy.shouldLoadFileIntoMemory(
            memoryPlaybackEnabled: true,
            isUnderMemoryPressure: false,
            fileSizeBytes: cap + 1
        ))
        #expect(!PlaybackResourcePriorityPolicy.shouldLoadFileIntoMemory(
            memoryPlaybackEnabled: true,
            isUnderMemoryPressure: true,
            fileSizeBytes: 32 * 1_024 * 1_024
        ))
        #expect(!PlaybackResourcePriorityPolicy.shouldLoadFileIntoMemory(
            memoryPlaybackEnabled: true,
            isUnderMemoryPressure: false,
            fileSizeBytes: 0
        ))
    }

    @Test("Stream prefetch window expands only when memory buffer is active and bounded")
    func streamPrefetchExpansion() {
        #expect(PlaybackResourcePriorityPolicy.effectiveStreamPrefetchAhead(
            basePrefetchAhead: 4,
            memoryPlaybackEnabled: false,
            isUnderMemoryPressure: false,
            totalLengthBytes: 40 * 1_024 * 1_024
        ) == 4)

        #expect(PlaybackResourcePriorityPolicy.effectiveStreamPrefetchAhead(
            basePrefetchAhead: 4,
            memoryPlaybackEnabled: true,
            isUnderMemoryPressure: false,
            totalLengthBytes: 40 * 1_024 * 1_024
        ) == PlaybackResourcePriorityPolicy.boostedStreamPrefetchChunks)

        #expect(PlaybackResourcePriorityPolicy.effectiveStreamPrefetchAhead(
            basePrefetchAhead: 4,
            memoryPlaybackEnabled: true,
            isUnderMemoryPressure: true,
            totalLengthBytes: 40 * 1_024 * 1_024
        ) == 4)
    }

    @Test("Playback priority throttles background analysis duty cycle only during active audio playback")
    func backgroundDutyCycleThrottling() {
        #expect(PlaybackResourcePriorityPolicy.effectiveBackgroundDutyCycle(
            baseDutyCycle: 0.15,
            priorityModeEnabled: false,
            isActivelyPlayingAudio: true
        ) == 0.15)

        #expect(PlaybackResourcePriorityPolicy.effectiveBackgroundDutyCycle(
            baseDutyCycle: 0.15,
            priorityModeEnabled: true,
            isActivelyPlayingAudio: false
        ) == 0.15)

        #expect(PlaybackResourcePriorityPolicy.effectiveBackgroundDutyCycle(
            baseDutyCycle: 0.15,
            priorityModeEnabled: true,
            isActivelyPlayingAudio: true
        ) == PlaybackResourcePriorityPolicy.throttledBackgroundAnalysisDutyCycle)

        #expect(PlaybackResourcePriorityPolicy.shouldHoldLatencyCriticalActivity(
            priorityModeEnabled: true,
            isActivelyPlayingAudio: true
        ))
        #expect(!PlaybackResourcePriorityPolicy.shouldHoldLatencyCriticalActivity(
            priorityModeEnabled: true,
            isActivelyPlayingAudio: false
        ))
    }
}
