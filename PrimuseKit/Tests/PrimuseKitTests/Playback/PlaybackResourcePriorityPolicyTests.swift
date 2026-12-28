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

    @Test("Memory buffer respects zero-prefetch and constrained-source caps")
    func constrainedSourcePrefetchCaps() {
        // OneDrive (basePrefetchAhead == 0) must stay 0 so it never double-downloads over sequential fill.
        #expect(PlaybackResourcePriorityPolicy.effectiveStreamPrefetchAhead(
            basePrefetchAhead: 0,
            memoryPlaybackEnabled: true,
            isUnderMemoryPressure: false,
            totalLengthBytes: 40 * 1_024 * 1_024
        ) == 0)

        // Constrained sources (115/OpenList/WebDAV/InfiniCloud/FTP/Synology, base == 1) stay conservatively capped.
        #expect(PlaybackResourcePriorityPolicy.effectiveStreamPrefetchAhead(
            basePrefetchAhead: 1,
            memoryPlaybackEnabled: true,
            isUnderMemoryPressure: false,
            totalLengthBytes: 40 * 1_024 * 1_024
        ) == PlaybackResourcePriorityPolicy.constrainedBoostedStreamPrefetchChunks)
        #expect(PlaybackResourcePriorityPolicy.constrainedBoostedStreamPrefetchChunks <= 3)

        // Moderate bases (2..3) scale proportionally instead of jumping straight to 16.
        #expect(PlaybackResourcePriorityPolicy.effectiveStreamPrefetchAhead(
            basePrefetchAhead: 2,
            memoryPlaybackEnabled: true,
            isUnderMemoryPressure: false,
            totalLengthBytes: 40 * 1_024 * 1_024
        ) == 4)
        #expect(PlaybackResourcePriorityPolicy.effectiveStreamPrefetchAhead(
            basePrefetchAhead: 3,
            memoryPlaybackEnabled: true,
            isUnderMemoryPressure: false,
            totalLengthBytes: 40 * 1_024 * 1_024
        ) == 6)

        // Tracks above the 256 MiB memory buffer cap keep their base prefetch window.
        #expect(PlaybackResourcePriorityPolicy.effectiveStreamPrefetchAhead(
            basePrefetchAhead: 4,
            memoryPlaybackEnabled: true,
            isUnderMemoryPressure: false,
            totalLengthBytes: PlaybackResourcePriorityPolicy.maxMemoryPlaybackTrackBytes + 1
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
