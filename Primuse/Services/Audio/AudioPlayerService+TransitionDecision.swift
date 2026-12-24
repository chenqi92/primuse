@preconcurrency import AVFoundation
import Foundation
import PrimuseKit

/// What the player keeps for the transition decision of the coming boundary:
/// the cached decision, the probe results, and the probe task. One per player;
/// it lives in an object because the player's own stored properties cannot
/// grow (see `isSuccessorReplanScheduled`, which now lives here too).
@MainActor
final class TransitionBoundaryState {
    /// The settings that can change a decision. Equality of two of these is
    /// the "settings revision": a changed switch, mode or length is a new key.
    struct SettingsKey: Equatable {
        var outputMode: AudioOutputMode
        var crossfadeEnabled: Bool
        var crossfadeMode: CrossfadeMode
        var crossfadeDuration: Double
        var keepAlbumsAsMastered: Bool

        init(_ settings: PlaybackSettings) {
            outputMode = settings.outputMode
            crossfadeEnabled = settings.crossfadeEnabled
            crossfadeMode = settings.crossfadeMode
            crossfadeDuration = settings.crossfadeDuration
            keepAlbumsAsMastered = settings.keepAlbumsAsMastered
        }
    }

    struct Key: Equatable {
        var currentSongID: String
        var plannedSuccessor: UUID?
        var queueGeneration: Int
        var settings: SettingsKey
        var probeEpoch: Int
        var shuffle: Bool
        var repeatMode: RepeatMode
        var isMedley: Bool
        /// 存的过渡改了、删了、别的设备同步来了、编辑器在试听:都要重新决定。
        var savedRevision: Int
    }

    struct Cached {
        var key: Key
        /// The queue entry the decision was made for.
        var nextEntryID: UUID?
        var decision: TransitionBoundaryPolicy.Decision?
    }

    /// An outcome that is kept so a failed or refused probe is not repeated.
    enum Probe<Value> {
        case measured(Value)
        case unavailable
    }

    /// A small bounded map of probe outcomes by song id.
    struct ProbeCache<Value> {
        static var capacity: Int { 64 }
        private var entries: [String: Probe<Value>] = [:]
        private var order: [String] = []

        subscript(songID: String) -> Probe<Value>? {
            get { entries[songID] }
            set {
                if entries[songID] == nil, newValue != nil { order.append(songID) }
                entries[songID] = newValue
                while order.count > Self.capacity {
                    entries[order.removeFirst()] = nil
                }
            }
        }

        var count: Int { entries.count }
    }

    var cached: Cached?
    var probeEpoch = 0
    var tails = ProbeCache<TransitionBoundaryPolicy.OutgoingMeasurement>()
    var heads = ProbeCache<TransitionEnvelopeClassifier.HeadCharacter>()
    var probeTask: Task<Void, Never>?
    var probeSignature: [String]?
    var isReplanScheduled = false
    /// Songs whose closing silence the stream cut when it was prepared; only
    /// the log line for a mastered join looks at this.
    var closingSilenceTrimmed = Set<String>()
    var loggedMasteredPair: [String]?
    /// 存的过渡被夹过或放不下时记过日志的那一对,同一对只记一次。
    var loggedSavedPair: [String]?
    /// Tests: 用临时的存档,不碰 `SavedSongTransitionStore.shared`。
    var savedTransitionStoreOverride: SavedSongTransitionStore?
    /// 「只用于这首歌」的速度与升降调(REQ-495):它决定前后两首能不能连着放,也住在这里。
    let songSpeedPitch = SongSpeedPitchState()
    /// How long a probe waits for playback to settle before it touches a file.
    var probeStartDelay: Duration = .seconds(3)
    /// Tests: where a song's complete file is, instead of the source manager.
    var fileResolverOverride: (@MainActor (Song) async -> URL?)?
    /// Tests: sees the two volumes every time an adaptive ramp sets them.
    var rampObserver: (@MainActor (_ outgoing: Float, _ incoming: Float) -> Void)?
    /// The outgoing song of a committed crossfade, kept until its decoder stops.
    var outgoingCrossfadeSong: (attemptID: UUID, song: Song)?
    /// The opening skip of the standby stream currently being prepared.
    var preparingStartOpeningSkip: TimeInterval = 0

    func noteClosingSilenceTrimmed(_ songID: String) {
        if closingSilenceTrimmed.count >= ProbeCache<Void>.capacity { closingSilenceTrimmed.removeAll() }
        closingSilenceTrimmed.insert(songID)
    }
}

extension AudioPlayerService {
    // The player's own flag, forwarded to the state object so the stored slot
    // in the class body could be reused without growing the file.
    var isSuccessorReplanScheduled: Bool {
        get { transitionBoundary.isReplanScheduled }
        set { transitionBoundary.isReplanScheduled = newValue }
    }

    // MARK: - Facts

    func transitionFacts(_ song: Song) -> TransitionBoundaryPolicy.SongFacts {
        TransitionBoundaryPolicy.SongFacts(
            id: song.id,
            album: Self.albumKey(song),
            sourceID: song.sourceID,
            discNumber: song.discNumber,
            trackNumber: song.trackNumber,
            filePath: song.filePath,
            cueSheetPath: song.cueSheetPath,
            cueStartTime: song.cueStartTime,
            cueEndTime: song.cueEndTime
        )
    }

    /// True while the boundary into `next` would be crossed as mastered: the
    /// two songs are consecutive on one album (or CUE sheet), Smart crossfade
    /// is on, "keep albums as mastered" is on and shuffle is off. Like a #335
    /// link, such a boundary is joined gapless and crossfade yields to it.
    func nextPlaysAsMastered(_ next: Song?, settings: PlaybackSettings) -> Bool {
        guard let next, let current = currentSong,
              settings.crossfadeMode == .smart, settings.keepAlbumsAsMastered,
              !shuffleEnabled, !isMedleyActive, shouldUseCrossfade(settings),
              pendingManualSkipCrossfade == nil else { return false }
        return TransitionBoundaryPolicy.albumContinuity(
            from: transitionFacts(current),
            to: transitionFacts(next)
        ) != nil && savedTransition(from: current, to: next, settings: settings) == nil
    }

    /// Whether the stream prepared for `song` (the next song of the queue,
    /// just now) is followed by a song it plays into as mastered. The
    /// successor is known here only if the queue already holds it; when it
    /// is not, the stream keeps today's trimming.
    func songPlaysIntoMasteredSuccessor(_ song: Song, settings: PlaybackSettings) -> Bool {
        guard settings.crossfadeMode == .smart, settings.keepAlbumsAsMastered,
              !shuffleEnabled, !isMedleyActive, pendingManualSkipCrossfade == nil,
              repeatMode != .one else { return false }
        let targets = upcomingQueueTraversalTargets(maximumCount: 2)
        guard targets.count == 2,
              queueEntries.indices.contains(targets[0].queueIndex),
              queueEntries.indices.contains(targets[1].queueIndex),
              queueEntries[targets[0].queueIndex].song.id == song.id else { return false }
        let successor = queueEntries[targets[1].queueIndex].song
        return TransitionBoundaryPolicy.albumContinuity(from: transitionFacts(song), to: transitionFacts(successor)) != nil
            && savedTransition(from: song, to: successor, settings: settings) == nil
    }

    // MARK: - Decision cache

    private func transitionDecisionKey(settings: PlaybackSettings) -> TransitionBoundaryState.Key? {
        guard let id = currentSong?.id else { return nil }
        return TransitionBoundaryState.Key(
            currentSongID: id,
            plannedSuccessor: plannedSuccessorEntryID,
            queueGeneration: queueGeneration,
            settings: .init(settings),
            probeEpoch: transitionBoundary.probeEpoch,
            shuffle: shuffleEnabled,
            repeatMode: repeatMode,
            isMedley: isMedleyActive,
            savedRevision: savedTransitionStore.revision
        )
    }

    private func transitionDecisionInput(
        current: Song,
        next: Song,
        settings: PlaybackSettings
    ) -> TransitionBoundaryPolicy.Input {
        let state = transitionBoundary
        var outgoing: TransitionBoundaryPolicy.OutgoingMeasurement?
        if case .measured(let value)? = state.tails[current.id] { outgoing = value }
        var incoming: TransitionEnvelopeClassifier.HeadCharacter?
        if case .measured(let value)? = state.heads[next.id] { incoming = value }
        return TransitionBoundaryPolicy.Input(
            savedTransition: savedBoundaryTransition(current: current, next: next, settings: settings),
            crossfadeIsOn: settings.outputMode == .effects && (settings.crossfadeEnabled || isMedleyActive),
            isSmartMode: settings.crossfadeMode == .smart,
            keepAlbumsAsMastered: settings.keepAlbumsAsMastered,
            shuffleIsOn: shuffleEnabled,
            isMedley: isMedleyActive,
            current: transitionFacts(current),
            next: transitionFacts(next),
            longestTransition: settings.crossfadeDuration,
            currentDuration: duration > 0 ? duration : current.duration,
            currentIsWindowed: current.appliedPlaybackRange != nil || current.cueStartTime != nil,
            nextIsWindowed: songApplyingPlaybackRange(next).appliedPlaybackRange != nil || next.cueStartTime != nil,
            outgoing: outgoing,
            incoming: incoming
        )
    }

    /// Decides the coming boundary and caches the answer. Called when the
    /// song or its successor changes, when a probe result arrives, and when a
    /// tick finds the key stale; never from a tick that finds it current.
    @discardableResult
    func refreshTransitionDecision(settings: PlaybackSettings) -> TransitionBoundaryState.Cached? {
        guard let key = transitionDecisionKey(settings: settings), let current = currentSong else {
            transitionBoundary.cached = nil
            return nil
        }
        let entry = nextQueueEntryInQueue()
        let decision = entry.map {
            TransitionBoundaryPolicy.decide(transitionDecisionInput(current: current, next: $0.song, settings: settings))
        }
        let cached = TransitionBoundaryState.Cached(key: key, nextEntryID: entry?.id, decision: decision)
        transitionBoundary.cached = cached
        reschedulePreparedStartIfOpeningChanged()
        if let decision, decision.rule == .masteredGapless, let entry {
            let pair = [current.id, entry.song.id]
            if transitionBoundary.loggedMasteredPair != pair {
                transitionBoundary.loggedMasteredPair = pair
                let trimmed = transitionBoundary.closingSilenceTrimmed.contains(current.id)
                    ? "; the closing silence of the playing song was trimmed earlier"
                    : ""
                plog("🎚️ Transition rule=\(decision.rule.rawValue): \(decision.reason)\(trimmed)")
            }
        }
        return cached
    }

    /// What a clock tick reads: the cached decision when its key is still
    /// current, otherwise a fresh one.
    func cachedTransitionDecision(settings: PlaybackSettings) -> TransitionBoundaryState.Cached? {
        guard let key = transitionDecisionKey(settings: settings) else { return nil }
        if let cached = transitionBoundary.cached, cached.key == key { return cached }
        return refreshTransitionDecision(settings: settings)
    }

    struct AdaptiveTransitionChoice {
        var plan: TransitionBoundaryPolicy.AdaptivePlan
        var nextEntryID: UUID
        var reason: String
        /// `.adaptive` 或 `.savedTransition`。
        var rule: TransitionBoundaryPolicy.Rule = .adaptive
        /// 存的过渡里下一首从哪里放(歌曲时间);其余是 0。
        var incomingStart: TimeInterval = 0
    }

    /// The adaptive plan for the coming boundary, if the decision is
    /// adaptive and it is not too late to start it. Its times are song time.
    /// 存的过渡走同一条路:淡入淡出哪种模式都用,正在放的这首放着播放时间段也用(时间同样是歌曲时间)。
    func adaptiveTransitionChoice(settings: PlaybackSettings, isWindowed: Bool) -> AdaptiveTransitionChoice? {
        guard !isMedleyActive, settings.crossfadeMode == .smart || !savedTransitionStore.isEmpty,
              let cached = cachedTransitionDecision(settings: settings),
              let decision = cached.decision,
              decision.rule == .savedTransition
                || (decision.rule == .adaptive && settings.crossfadeMode == .smart && !isWindowed),
              let plan = decision.plan, let nextEntryID = cached.nextEntryID,
              currentTime < plan.playableEndpoint - TransitionBoundaryPolicy.latestStartBeforeEnd
        else { return nil }
        return AdaptiveTransitionChoice(
            plan: plan, nextEntryID: nextEntryID, reason: decision.reason,
            rule: decision.rule, incomingStart: decision.incomingStart
        )
    }

    /// The one log line of a boundary that is crossed by a blend: which rule
    /// decided and why.
    func logBlendRule(adaptive: AdaptiveTransitionChoice?, settings: PlaybackSettings) {
        if let adaptive, adaptive.rule == .savedTransition {
            plog("Transition rule=savedTransition: \(adaptive.reason)")
            return
        }
        if let adaptive {
            plog("🎚️ Transition rule=adaptive: \(adaptive.reason)")
            return
        }
        let rule = settings.crossfadeMode == .smart ? "smart" : "fixed"
        let why = transitionBoundary.cached?.decision.flatMap { $0.rule == .smart ? $0.reason : nil }
            ?? (settings.crossfadeMode == .smart ? "no usable measurement" : "fixed mode")
        plog("🎚️ Transition rule=\(rule): \(why)")
    }

    // MARK: - Probes

    /// Called whenever the planned successor is set. Drops the cached
    /// decision and, for a Smart blend, measures the playing song's end and
    /// its successor's opening in the background.
    func transitionSuccessorMayHaveChanged() {
        let state = transitionBoundary
        state.cached = nil
        let settings = playbackSettings.snapshot()
        guard settings.crossfadeEnabled, settings.crossfadeMode == .smart,
              settings.outputMode == .effects, !isMedleyActive,
              let current = currentSong,
              let entry = nextQueueEntryInQueue(),
              entry.song.id != current.id,
              crossfadeSuitsBoundary(into: entry.song),
              !shouldBypassContinuousAudioTransition(for: entry.song) else {
            state.probeTask?.cancel()
            state.probeTask = nil
            state.probeSignature = nil
            return
        }
        // A mastered join is not blended: nothing to measure for it. 存的过渡也不用量。
        if nextPlaysAsMastered(entry.song, settings: settings)
            || savedTransition(from: current, to: entry.song, settings: settings) != nil { return }
        let signature = [current.id, entry.song.id]
        if state.probeSignature == signature, state.probeTask != nil { return }
        state.probeTask?.cancel()
        state.probeSignature = signature
        let probedCurrent = current
        let probedNext = songApplyingPlaybackRange(entry.song)
        state.probeTask = Task { [weak self] in
            // Let playback settle before any file work starts.
            try? await Task.sleep(for: state.probeStartDelay)
            guard !Task.isCancelled else { return }
            await self?.runTransitionProbes(current: probedCurrent, next: probedNext)
        }
    }

    private func runTransitionProbes(current: Song, next: Song) async {
        let state = transitionBoundary
        var arrived = false
        if state.tails[current.id] == nil {
            let outcome = await measureTail(of: current)
            // A cancelled probe says nothing about the song; keep no verdict.
            guard !Task.isCancelled else { return }
            state.tails[current.id] = outcome
            arrived = true
        }
        if state.heads[next.id] == nil {
            let outcome = await measureHead(of: next)
            guard !Task.isCancelled else { return }
            state.heads[next.id] = outcome
            arrived = true
        }
        guard arrived else { return }
        state.probeEpoch += 1
        state.cached = nil
        refreshTransitionDecision(settings: playbackSettings.snapshot())
    }

    private func measureTail(of song: Song) async -> TransitionBoundaryState.Probe<TransitionBoundaryPolicy.OutgoingMeasurement> {
        guard song.appliedPlaybackRange == nil, song.cueStartTime == nil,
              let source = await probeSource(for: song) else { return .unavailable }
        let length = duration > 0 && currentSong?.id == song.id ? duration : song.duration
        let started = ProcessInfo.processInfo.systemUptime
        let measured = await Self.runProbe {
            await TransitionEnvelopeProbe.measureTail(duration: length, makeStream: source)
        }
        plog(String(
            format: "🎚️ Transition probe tail %@: %@ in %.0f ms",
            String(song.id.prefix(8)),
            measured == nil ? "no result" : "measured",
            (ProcessInfo.processInfo.systemUptime - started) * 1000
        ))
        return measured.map { .measured($0) } ?? .unavailable
    }

    private func measureHead(of song: Song) async -> TransitionBoundaryState.Probe<TransitionEnvelopeClassifier.HeadCharacter> {
        guard song.appliedPlaybackRange == nil, song.cueStartTime == nil,
              let source = await probeSource(for: song) else { return .unavailable }
        let started = ProcessInfo.processInfo.systemUptime
        let measured = await Self.runProbe {
            await TransitionEnvelopeProbe.measureHead(makeStream: source)
        }
        plog(String(
            format: "🎚️ Transition probe head %@: %@ in %.0f ms",
            String(song.id.prefix(8)),
            measured == nil ? "no result" : "measured",
            (ProcessInfo.processInfo.systemUptime - started) * 1000
        ))
        return measured.map { .measured($0) } ?? .unavailable
    }

    /// Runs the measurement at utility priority, off the main actor, and
    /// cancels it with the calling task.
    nonisolated private static func runProbe<Value: Sendable>(
        _ work: @escaping @Sendable () async -> Value?
    ) async -> Value? {
        let task = Task.detached(priority: .utility) { await work() }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// A way to open the song's decoder, or nil unless the song is a
    /// complete file on this device. Nothing here starts a download.
    private func probeSource(for song: Song) async -> TransitionEnvelopeProbe.StreamFactory? {
        guard let url = await completeLocalFileForProbe(song),
              let format = TransitionEnvelopeProbe.requestedFormat else { return nil }
        let useFFmpeg = await usesFFmpegDecoder(for: song, url: url)
        guard useFFmpeg || nativeDecoder.canDecode(url: url) else { return nil }
        let native = nativeDecoder
        let ffmpeg = ffmpegDecoder
        return { start in
            useFFmpeg
                ? ffmpeg.decode(from: url, outputFormat: format, startingAt: start, onResolveSourceLength: nil)
                : native.decode(from: url, outputFormat: format, startingAt: start, onResolveSourceLength: nil)
        }
    }

    /// The song's file when it is complete on this device (a cached copy, or
    /// a local file that is not waiting on iCloud); never a stream.
    func completeLocalFileForProbe(_ song: Song) async -> URL? {
        if let resolve = transitionBoundary.fileResolverOverride { return await resolve(song) }
        guard let sourceManager, !shouldBypassContinuousAudioTransition(for: song) else { return nil }
        if let cached = sourceManager.cachedPlaybackURL(for: song), cached.isFileURL { return cached }
        guard playbackMetadataSourceType?(song.sourceID) == .local,
              !sourceManager.isCloudBackedLocalSourceID(song.sourceID),
              let url = try? await sourceManager.resolveURL(for: song, acquirePlaybackCacheLease: false),
              url.isFileURL,
              await UbiquitousPlaybackFile.needsDownload(url) == false else { return nil }
        return url
    }
}
