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
///
/// 用户存的过渡让下一首从中间某处放起时,解码器直接从那里开;跳过的这一段也记在这里
/// (`begin` 的 `openingSkip`),和切掉的静音一样算「没听到、时钟从这里起」。
final class TransitionLeadingTrimLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: (token: UInt64, base: TimeInterval, duration: TimeInterval)] = [:]
    private var lastToken: UInt64 = 0

    /// Starts a new stream for `songID`, forgetting what an earlier one cut.
    /// The returned token lets only this stream record its result.
    func begin(songID: String, openingSkip: TimeInterval = 0) -> UInt64 {
        lock.withLock {
            lastToken &+= 1
            if entries.count >= 64, entries[songID] == nil, let oldestKey = entries.keys.first {
                entries[oldestKey] = nil
            }
            let base = openingSkip.isFinite ? max(0, openingSkip) : 0
            entries[songID] = (lastToken, base, base)
            return lastToken
        }
    }

    func record(_ duration: TimeInterval, songID: String, token: UInt64) {
        guard duration.isFinite, duration > 0 else { return }
        lock.withLock {
            guard let entry = entries[songID], entry.token == token else { return }
            entries[songID] = (token, entry.base, entry.base + duration)
        }
    }

    func duration(songID: String) -> TimeInterval {
        lock.withLock { entries[songID]?.duration ?? 0 }
    }
}

extension AudioPlayerService {
    /// Song time at the first sample of a song activated by gapless or
    /// crossfade: its playback range start, if any, plus the opening silence
    /// its prepared stream cut (and the opening a saved transition skipped).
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
        // 存的过渡让这首从中间放起:解码器已经从那里开(`decodeStream` 的 `openingSkip`)。
        let openingSkip = max(0, sourceStartTime - decoderStartTime(for: song))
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
        // 存的过渡两头都按用户挑的时间走:智能模式自己的切静音关掉,用户明确打开的照旧;
        // 从中间放起时开头不切,起点要原样。
        let opensSaved = smartCrossfade && savedTransitionOpens(into: song, settings: settings)
        let closesSaved = smartCrossfade && songClosesIntoSavedTransition(song, settings: settings)
        let trimLeading = effectsEnabled && openingSkip == 0
            && (settings.skipLeadingSilenceEnabled || (smartCrossfade && !opensAsMastered && !opensSaved))
        let trimTrailing = effectsEnabled
            && (settings.skipTrailingSilenceEnabled || (smartCrossfade && !closesAsMastered && !closesSaved))
        if trimTrailing { transitionBoundary.noteClosingSilenceTrimmed(song.id) }

        silenceProfiles[song.id] = nil
        let leadingTrimToken = transitionLeadingTrims.begin(songID: song.id, openingSkip: openingSkip)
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
            // 从中间放起的流量出的时间对不上歌曲时间,不留;这首的结尾按名义长度接。
            guard openingSkip == 0 else { return }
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

        guard smartCrossfade, openingSkip == 0 else {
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
