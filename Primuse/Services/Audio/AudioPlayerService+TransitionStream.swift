@preconcurrency import AVFoundation
import Foundation
import PrimuseKit

/// How much opening silence was cut from the stream prepared for a song's
/// transition.
///
/// Gapless and crossfade open the next song through a stream that drops its
/// opening silence. The song's own timeline does not move: lyrics, karaoke
/// stems and the progress bar all read song time, so the clock of a song that
/// starts this way begins at the cut length instead of at 0. The stream
/// records the length here before it delivers its first buffer, which is
/// before either transition can activate the song.
final class TransitionLeadingTrimLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: (token: UInt64, duration: TimeInterval)] = [:]
    private var lastToken: UInt64 = 0

    /// Starts a new stream for `songID`, forgetting what an earlier one cut.
    /// The returned token lets only this stream record its result.
    func begin(songID: String) -> UInt64 {
        lock.withLock {
            lastToken &+= 1
            if entries.count >= 64, entries[songID] == nil, let oldestKey = entries.keys.first {
                entries[oldestKey] = nil
            }
            entries[songID] = (lastToken, 0)
            return lastToken
        }
    }

    func record(_ duration: TimeInterval, songID: String, token: UInt64) {
        guard duration.isFinite, duration > 0 else { return }
        lock.withLock {
            guard entries[songID]?.token == token else { return }
            entries[songID] = (token, duration)
        }
    }

    func duration(songID: String) -> TimeInterval {
        lock.withLock { entries[songID]?.duration ?? 0 }
    }
}

extension AudioPlayerService {
    /// Song time at the first sample of a song activated by gapless or
    /// crossfade: its playback range start, if any, plus the opening silence
    /// its prepared stream cut.
    func transitionTimelineStart(for song: Song) -> TimeInterval {
        (song.appliedPlaybackRange?.start ?? 0) + transitionLeadingTrims.duration(songID: song.id)
    }

    /// The opening silence the current song skipped when a transition brought
    /// it in, while its clock still runs from there; 0 once a seek or a fresh
    /// play has restarted the clock, and for a song that skipped nothing.
    /// What was heard of the song so far is its clock minus this.
    var currentTransitionOpeningSkip: TimeInterval {
        guard let song = currentSong else { return 0 }
        let skipped = transitionLeadingTrims.duration(songID: song.id)
        guard skipped > 0 else { return 0 }
        let origin = isCrossfading ? audioEngine.crossfadeTimelineOrigin : audioEngine.timelineOrigin
        return abs(origin - transitionTimelineStart(for: song)) < 0.001 ? skipped : 0
    }

    func transitionPreparedStream(
        _ stream: AudioBufferStream,
        for song: Song,
        sourceStartTime: TimeInterval = 0,
        completeFileURL: URL? = nil
    ) -> AudioBufferStream {
        let segmentedStream = segmented(stream, for: song, sourceStartTime: sourceStartTime)
        let settings = playbackSettings.snapshot()
        let effectsEnabled = settings.outputMode == .effects
        let smartCrossfade = effectsEnabled
            && settings.crossfadeEnabled
            && settings.crossfadeMode == .smart
        // A boundary that plays as mastered keeps the silence an album left
        // there: Smart mode's own trimming is off for it on both sides, while
        // what the user switched on explicitly stays. The successor of this
        // song may not be known yet; then its ending is trimmed as before.
        let opensAsMastered = smartCrossfade
            && pendingManualSkipCrossfade == nil
            && nextPlaysAsMastered(song, settings: settings)
        let closesAsMastered = smartCrossfade && songPlaysIntoMasteredSuccessor(song, settings: settings)
        let trimLeading = effectsEnabled
            && (settings.skipLeadingSilenceEnabled || (smartCrossfade && !opensAsMastered))
        let trimTrailing = effectsEnabled
            && (settings.skipTrailingSilenceEnabled || (smartCrossfade && !closesAsMastered))
        if trimTrailing { transitionBoundary.noteClosingSilenceTrimmed(song.id) }

        silenceProfiles[song.id] = nil
        let leadingTrimToken = transitionLeadingTrims.begin(songID: song.id)
        resetSmartMixAnalysis(for: song.id)
        if smartCrossfade, let completeFileURL {
            scheduleMusicUnderstandingAnalysis(
                for: song.id,
                completeFileURL: completeFileURL
            )
        }
        guard trimLeading || trimTrailing else { return smartSpeedProcessed(segmentedStream, for: song) }

        let songID = song.id
        let maximumTrimDuration = max(12, settings.crossfadeDuration)
        let leadingTrimHandler: @Sendable (TimeInterval) -> Void = { [ledger = transitionLeadingTrims] duration in
            ledger.record(duration, songID: songID, token: leadingTrimToken)
        }
        let profileHandler: @Sendable (AudioSilenceProfile) -> Void = { [weak self] profile in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.silenceProfiles.count >= 64,
                   self.silenceProfiles[songID] == nil,
                   let oldestKey = self.silenceProfiles.keys.first {
                    self.silenceProfiles[oldestKey] = nil
                }
                self.silenceProfiles[songID] = profile
                if profile.leadingTrimmedDuration > 0.01
                    || profile.trailingTrimmedDuration > 0.01 {
                    plog(String(
                        format: "Smart transition profile %@: head %.2fs, tail %.2fs, playable %.2fs",
                        String(songID.prefix(8)),
                        profile.leadingTrimmedDuration,
                        profile.trailingTrimmedDuration,
                        profile.playableDuration
                    ))
                }
            }
        }

        guard smartCrossfade else {
            return smartSpeedProcessed(AudioSilenceStream.trim(
                segmentedStream,
                leading: trimLeading,
                trailing: trimTrailing,
                maximumLeadingDuration: maximumTrimDuration,
                maximumTrailingDuration: maximumTrimDuration,
                onLeadingTrim: leadingTrimHandler,
                onProfile: profileHandler
            ), for: song)
        }

        return smartSpeedProcessed(AudioSilenceStream.trimAnalyzingSmartMix(
            segmentedStream,
            leading: trimLeading,
            trailing: trimTrailing,
            maximumLeadingDuration: maximumTrimDuration,
            maximumTrailingDuration: maximumTrimDuration,
            onSmartMixAnalysis: { [weak self] analysis in
                Task { @MainActor [weak self] in
                    self?.storeSmartMixAnalysis(analysis, for: songID)
                }
            },
            onLeadingTrim: leadingTrimHandler,
            onProfile: profileHandler
        ), for: song)
    }
}
