import Foundation
import PrimuseKit

extension KaraokeSession {
    /// Shares the Sing-Along playback guards so Karaoke Stage never activates DSP reduction,
    /// loads/aligns an AI vocal stem, or starts a recording when audio is bypassing the local
    /// karaoke processing node (spatial audio, system media playback, or medley crossfades).
    var playbackPassesThroughKaraokeGraph: Bool {
        Self.playbackPassesThroughKaraokeGraph(
            availability: availability,
            supportsKaraokeVocalReduction: player.audioEngine.supportsKaraokeVocalReduction,
            isSpatialAudio: player.audioEngine.spatialAudioEnabled,
            isSystemMediaPlayback: player.isSystemMediaPlaybackActive,
            isMedley: player.isMedleyActive
        )
    }

    nonisolated static func playbackPassesThroughKaraokeGraph(
        availability: KaraokeAvailability,
        supportsKaraokeVocalReduction: Bool,
        isSpatialAudio: Bool,
        isSystemMediaPlayback: Bool,
        isMedley: Bool
    ) -> Bool {
        availability == .available
            && supportsKaraokeVocalReduction
            && !isSpatialAudio
            && !isSystemMediaPlayback
            && !isMedley
    }

    /// Removes temporary raw `.caf` recording takes regardless of whether mixdown succeeded,
    /// failed, or exited early due to a missing side.
    nonisolated static func removeTemporaryRecordingFiles(
        accompanimentURL: URL?,
        voiceURL: URL?,
        fileManager: FileManager = .default
    ) {
        if let accompanimentURL { try? fileManager.removeItem(at: accompanimentURL) }
        if let voiceURL { try? fileManager.removeItem(at: voiceURL) }
    }

    nonisolated static func mixAndCleanUpRecording(
        accompanimentURL: URL,
        voiceURL: URL,
        fileManager: FileManager = .default,
        mix: @Sendable () async throws -> URL
    ) async -> URL? {
        defer {
            removeTemporaryRecordingFiles(
                accompanimentURL: accompanimentURL,
                voiceURL: voiceURL,
                fileManager: fileManager
            )
        }
        do {
            return try await mix()
        } catch {
            plog("⚠️ Karaoke: mixdown failed: \(error.localizedDescription)")
            return nil
        }
    }
}
