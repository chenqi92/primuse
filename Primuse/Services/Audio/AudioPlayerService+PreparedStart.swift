import AVFoundation
import Foundation
import PrimuseKit
import SFBAudioEngine

/// The song after the current one, opened while the current one plays: its
/// URL resolved, its range stream attached to the prefetched seed and its
/// decoder already holding the first seconds of audio. Pressing Next or
/// reaching the end hands that stream to the output instead of starting the
/// song from nothing.
final class PreparedPlaybackStart {
    let queueEntryID: UUID
    let song: Song
    let url: URL
    let decoderKind: AudioPlayerService.DecoderKind
    /// The output format the audio was decoded for. A song whose output
    /// pipeline comes up in another format is opened again.
    let outputFormat: AVAudioFormat
    let sourceStreamEpoch: UInt64
    let networkGeneration: UInt64
    let preparedWithAudioCache: Bool
    let openingSkip: TimeInterval
    let preparedAt: TimeInterval
    /// Replays the first decoded buffer, then carries on with the decoder.
    let stream: AudioBufferStream
    private let feed: Task<Void, Never>

    init(
        queueEntryID: UUID,
        song: Song,
        url: URL,
        decoderKind: AudioPlayerService.DecoderKind,
        outputFormat: AVAudioFormat,
        sourceStreamEpoch: UInt64,
        networkGeneration: UInt64,
        preparedWithAudioCache: Bool,
        openingSkip: TimeInterval = 0,
        stream: AudioBufferStream,
        feed: Task<Void, Never>
    ) {
        self.queueEntryID = queueEntryID
        self.song = song
        self.url = url
        self.decoderKind = decoderKind
        self.outputFormat = outputFormat
        self.sourceStreamEpoch = sourceStreamEpoch
        self.networkGeneration = networkGeneration
        self.preparedWithAudioCache = preparedWithAudioCache
        self.openingSkip = openingSkip
        self.preparedAt = ProcessInfo.processInfo.systemUptime
        self.stream = stream
        self.feed = feed
    }

    var age: TimeInterval { ProcessInfo.processInfo.systemUptime - preparedAt }

    /// Stops the decoder behind the stream when nobody will play it.
    func cancelFeed() {
        feed.cancel()
    }

    /// Ends a decoder's stream that nobody is reading: a read from a
    /// cancelled task terminates it, and the decoder then closes its source.
    static func endDecoding(_ iterator: BufferIteratorBox) {
        let task = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
            }
            _ = try? await iterator.next()
        }
        task.cancel()
    }

    /// A stream that yields `first`, then everything else `rest` produces.
    /// Ending it early, from either side, also ends the decoder's own stream:
    /// a read from the cancelled feed task terminates it, so the decoder
    /// closes its source instead of waiting for a reader that never comes.
    static func replaying(
        first: AVAudioPCMBuffer,
        then rest: BufferIteratorBox
    ) -> (stream: AudioBufferStream, feed: Task<Void, Never>) {
        var captured: AudioBufferStream.Continuation?
        let stream = AudioBufferStreamFactory.make { captured = $0 }
        guard let continuation = captured else {
            return (stream, Task {})
        }
        let feed = Task {
            do {
                try await continuation.send(first)
                while let buffer = try await rest.next() {
                    try await continuation.send(buffer)
                }
                continuation.finish()
            } catch {
                if Task.isCancelled {
                    _ = try? await rest.next()
                }
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in feed.cancel() }
        return (stream, feed)
    }
}

extension AudioPlayerService {
    /// Saved transition skip for `entrySong` when the current boundary will
    /// crossfade into it; 0 when playback opens from the song's top.
    func plannedPreparedOpeningSkip(for entrySong: Song) -> TimeInterval {
        let settings = playbackSettings.snapshot()
        guard shouldUseCrossfade(settings),
              !isMedleyActive,
              let current = currentSong,
              let saved = savedBoundaryTransition(current: current, next: entrySong, settings: settings) else {
            return 0
        }
        return savedTransitionOpeningSkip(saved.incomingStart, for: songApplyingPlaybackRange(entrySong))
    }

    func reschedulePreparedStartIfOpeningChanged() {
        guard preparedStart != nil || preparedStartTask != nil else { return }
        guard let entry = nextQueueEntryInQueue() else {
            discardPreparedStart(reason: "no successor")
            return
        }
        let plannedSkip = plannedPreparedOpeningSkip(for: entry.song)
        if let prepared = preparedStart,
           prepared.queueEntryID == entry.id,
           prepared.song.id == entry.song.id,
           abs(prepared.openingSkip - plannedSkip) < 0.01 {
            return
        }
        if preparingStartEntryID == entry.id,
           abs(transitionBoundary.preparingStartOpeningSkip - plannedSkip) < 0.01,
           preparedStartTask != nil {
            return
        }
        schedulePreparedStart()
    }

    /// Opens the song after the current one, once its prefetched seed is in
    /// place. Runs while the current song plays; nothing here is on the path
    /// of the song the listener hears.
    func schedulePreparedStart() {
        guard let entry = nextQueueEntryInQueue() else {
            discardPreparedStart(reason: "no successor")
            return
        }
        let openingSkip = plannedPreparedOpeningSkip(for: entry.song)
        if let prepared = preparedStart {
            if prepared.queueEntryID == entry.id,
               prepared.song.id == entry.song.id,
               abs(prepared.openingSkip - openingSkip) < 0.01 { return }
            discardPreparedStart(reason: "successor changed")
        }
        if preparingStartEntryID == entry.id,
           abs(transitionBoundary.preparingStartOpeningSkip - openingSkip) < 0.01,
           preparedStartTask != nil { return }
        preparedStartTask?.cancel()
        preparingStartEntryID = entry.id
        preparingStartSongID = entry.song.id
        transitionBoundary.preparingStartOpeningSkip = openingSkip
        let ownerID = playID
        preparedStartTask = Task { [weak self] in
            await self?.prepareStart(for: entry, ownerID: ownerID, openingSkip: openingSkip)
        }
    }

    /// The successor moved (queue edit, shuffle, a source went away): drop
    /// what was opened for the old one.
    func discardPreparedStartIfSuccessorChanged() {
        let nextID = nextQueueEntryInQueue()?.id
        if let prepared = preparedStart, prepared.queueEntryID != nextID {
            discardPreparedStart(reason: "successor changed")
        }
        if let preparing = preparingStartEntryID, preparing != nextID {
            preparedStartTask?.cancel()
            preparedStartTask = nil
            preparingStartEntryID = nil
            preparingStartSongID = nil
        }
    }

    func discardPreparedStart(reason: String) {
        preparedStartTask?.cancel()
        preparedStartTask = nil
        preparingStartEntryID = nil
        preparingStartSongID = nil
        guard let prepared = preparedStart else { return }
        preparedStart = nil
        releasePreparedStart(prepared, reason: reason)
    }

    func releasePreparedStart(_ prepared: PreparedPlaybackStart, reason: String) {
        plog("🔥 Prepared start dropped for '\(prepared.song.title)': \(reason)")
        prepared.cancelFeed()
        sourceManager?.releaseStandbyStreamingSession(for: prepared.song)
    }

    /// Takes the prepared start for `song` when playback is about to start
    /// it, or drops a prepared start that no longer fits.
    func takePreparedStart(
        for song: Song,
        expectedOpeningSkip: TimeInterval = 0
    ) -> PreparedPlaybackStart? {
        preparedStartTask?.cancel()
        preparedStartTask = nil
        preparingStartEntryID = nil
        preparingStartSongID = nil
        transitionBoundary.preparingStartOpeningSkip = 0
        guard let prepared = preparedStart else { return nil }
        preparedStart = nil
        guard !spokenWordRequiresOpeningSeek(for: song) else {
            releasePreparedStart(prepared, reason: "spoken-word opening position changed")
            return nil
        }
        let verdict = PreparedPlaybackStartPolicy.verdict(
            prepared: PreparedPlaybackStartPolicy.Identity(prepared.song),
            requested: PreparedPlaybackStartPolicy.Identity(song),
            preparedNetworkGeneration: prepared.networkGeneration,
            currentNetworkGeneration: NetworkMonitor.shared.pathGeneration,
            streamEpochIsCurrent: CloudPlaybackSource.isStreamEpochTicketCurrent(
                sourceID: prepared.song.sourceID,
                ticket: prepared.sourceStreamEpoch
            ),
            preparedWithAudioCache: prepared.preparedWithAudioCache,
            audioCacheEnabled: playbackSettings.audioCacheEnabled,
            age: prepared.age,
            preparedOpeningSkip: prepared.openingSkip,
            requestedOpeningSkip: expectedOpeningSkip
        )
        switch verdict {
        case .adopt:
            return prepared
        case .discard(let reason):
            releasePreparedStart(prepared, reason: reason)
            return nil
        }
    }

    private func prepareStart(
        for entry: QueueEntry,
        ownerID: UUID?,
        openingSkip: TimeInterval
    ) async {
        defer {
            if preparingStartEntryID == entry.id {
                preparingStartEntryID = nil
                preparingStartSongID = nil
                transitionBoundary.preparingStartOpeningSkip = 0
                preparedStartTask = nil
            }
        }
        let song = songApplyingPlaybackRange(entry.song)
        guard let manager = sourceManager,
              isStillPreparing(entry, ownerID: ownerID, openingSkip: openingSkip) else { return }
        let hasMusicVideo = usesVideoPipeline(for: song)
        let startsMidFile = song.appliedPlaybackRange != nil
            || song.cueStartTime != nil
            || spokenWordRequiresOpeningSeek(for: song)
            || decoderStartTime(for: song) > 0
        guard castingController == nil,
              !isLiveRadio,
              !isAppleMusicMode,
              !isMedleyActive,
              !(song.isCueTrack && song.cueStartTime == nil),
              !song.sharesAudioCacheArtifact(with: currentSong),
              song.sourceID != AppleMusicLibraryService.systemSourceID,
              isSourceEnabledForPlayback(song.sourceID),
              manager.cachedPlaybackURL(for: song) == nil,
              PreparedPlaybackStartPolicy.allowsPreparation(
                  streamsByRange: true,
                  startsMidFile: startsMidFile,
                  format: song.fileFormat,
                  requiresCompleteLocalFile: FileFormatRouter.requiresCompleteLocalFile(song.audioDecodingFormat),
                  isEpisodeOrStreamDescriptor: PodcastPlaybackSong.isEpisode(song)
                      || song.isStreamDescriptor
                      || isExternalURLItem(song),
                  hasMusicVideo: hasMusicVideo,
                  queuePrefetchEnabled: playbackSettings.prewarmQueueCount > 0,
                  audioCacheEnabled: playbackSettings.audioCacheEnabled
              ) else { return }

        guard await manager.queuePrefetchSeedsNextSong(song),
              isStillPreparing(entry, ownerID: ownerID, openingSkip: openingSkip) else { return }
        let startedAt = ProcessInfo.processInfo.systemUptime
        let networkGeneration = NetworkMonitor.shared.pathGeneration
        // The reachability check runs here, while the current song plays,
        // instead of in front of this song's first sound.
        guard await manager.playbackSourceIsUnavailable(for: song) == false,
              isStillPreparing(entry, ownerID: ownerID, openingSkip: openingSkip) else { return }
        let sourceStreamEpoch = CloudPlaybackSource.streamEpochTicket(sourceID: song.sourceID)
        let url: URL
        do {
            url = try await resolvedURL(for: song)
        } catch {
            plog("🔥 Prepared start skipped for '\(song.title)': \(error.localizedDescription)")
            return
        }
        guard isStillPreparing(entry, ownerID: ownerID, openingSkip: openingSkip) else { return }
        let kind = await decoderKind(for: song, url: url)
        guard kind == .cloudStream || kind == .httpStream else { return }
        // A multichannel M4A plays through the system player, which opens its
        // own stream; read its profile now, while the seed is still a seed.
        let prefersSystemPlayer = await preferredSystemAudioProfile(for: song, url: url) != nil
        guard !prefersSystemPlayer,
              isStillPreparing(entry, ownerID: ownerID, openingSkip: openingSkip),
              let currentFormat = audioEngine.outputFormat else { return }
        let outputFormat = airPlayDecodeFormat(
            sourceRate: song.audioQuality == .dsd ? nil : song.sampleRate.map(Double.init),
            url: url, base: currentFormat
        )

        let inputSource: InputSource?
        if kind == .cloudStream {
            inputSource = try? await manager.makeStreamingInputSource(
                for: song,
                cacheEnabled: true,
                expectedStreamEpoch: sourceStreamEpoch,
                readAheadSuspended: true
            )
        } else {
            inputSource = await makeHTTPStreamingInputSource(
                for: song,
                url: url,
                sourceStreamEpoch: sourceStreamEpoch,
                readAheadSuspended: true
            )
        }
        guard let inputSource else { return }
        guard isStillPreparing(entry, ownerID: ownerID, openingSkip: openingSkip) else {
            manager.releaseStandbyStreamingSession(for: song)
            return
        }

        let decoded = nativeDecoder.decode(
            from: inputSource,
            outputFormat: outputFormat,
            startingAt: openingSkip > 0 ? openingSkip : nil,
            onResolveSourceLength: makeResolveLengthCallback(for: song),
            lengthCanWait: song.duration > 0
        )
        let iterator = BufferIteratorBox(decoded.makeAsyncIterator())
        let first: AVAudioPCMBuffer?
        do {
            first = try await awaitFirstBuffer(
                from: iterator,
                timeoutSeconds: Self.firstBufferTimeoutSeconds
            )
        } catch {
            first = nil
            plog("🔥 Prepared start for '\(song.title)' could not decode: \(error.localizedDescription)")
        }
        guard let first, isStillPreparing(entry, ownerID: ownerID, openingSkip: openingSkip) else {
            PreparedPlaybackStart.endDecoding(iterator)
            manager.releaseStandbyStreamingSession(for: song)
            return
        }
        let replay = PreparedPlaybackStart.replaying(first: first, then: iterator)
        let prepared = PreparedPlaybackStart(
            queueEntryID: entry.id,
            song: song,
            url: url,
            decoderKind: kind,
            outputFormat: outputFormat,
            sourceStreamEpoch: sourceStreamEpoch,
            networkGeneration: networkGeneration,
            preparedWithAudioCache: playbackSettings.audioCacheEnabled,
            openingSkip: openingSkip,
            stream: replay.stream,
            feed: replay.feed
        )
        if let previous = preparedStart {
            preparedStart = nil
            releasePreparedStart(previous, reason: "replaced")
        }
        preparedStart = prepared
        let elapsed = Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000).rounded())
        plog("🔥 Prepared start ready for '\(song.title)' kind=\(kind) skip=\(String(format: "%.2f", openingSkip))s in \(elapsed)ms")
    }

    /// The preparation still serves the song that will play next.
    private func isStillPreparing(
        _ entry: QueueEntry,
        ownerID: UUID?,
        openingSkip: TimeInterval
    ) -> Bool {
        !Task.isCancelled
            && playID == ownerID
            && preparingStartEntryID == entry.id
            && abs(transitionBoundary.preparingStartOpeningSkip - openingSkip) < 0.01
            && nextQueueEntryInQueue()?.id == entry.id
    }

    enum CrossfadeStreamOrigin {
        case preparedStart(PreparedPlaybackStart)
        case streamingSession(Song)
        case localFile
    }

    struct PreparedCrossfadeStream {
        let url: URL
        let decoderKind: DecoderKind
        let stream: AudioBufferStream
        let origin: CrossfadeStreamOrigin
    }

    enum CrossfadeStreamPreparation {
        case ready(PreparedCrossfadeStream)
        case ineligible
        case openFailed
    }

    func hasCompletedAdaptiveTranscodeForPlayback(_ song: Song) async -> Bool {
        guard let manager = sourceManager else { return false }
        let plan = await manager.transcodePlan(for: song)
        guard let bitRateKbps = plan.transcodedBitRateKbps else { return false }
        return manager.completedAdaptiveTranscodeURL(
            for: song,
            bitRateKbps: bitRateKbps,
            format: plan.transcodedFormat ?? .mp3
        ) != nil
    }

    func prepareCrossfadeStream(
        for nextSong: Song,
        openingSkip: TimeInterval,
        deadline: Date
    ) async throws -> CrossfadeStreamPreparation {
        let sliceStart = decoderStartTime(for: nextSong) + openingSkip
        let canAdoptStandby = !nextSong.sharesAudioCacheArtifact(with: currentSong)
            && nextSong.appliedPlaybackRange == nil
            && nextSong.cueStartTime == nil

        if preparingStartSongID == nextSong.id, let inFlight = preparedStartTask {
            if canAdoptStandby,
               abs(transitionBoundary.preparingStartOpeningSkip - openingSkip) < 0.01 {
                let remaining = deadline.timeIntervalSinceNow
                if remaining > 0 {
                    await Self.awaitStandbyTask(inFlight, timeout: remaining)
                }
                if preparedStartTask != nil, preparingStartSongID == nextSong.id {
                    discardPreparedStart(reason: "crossfade preparation timed out")
                }
            } else {
                discardPreparedStart(reason: "crossfade opening differs")
            }
        }

        if canAdoptStandby,
           let adopted = takePreparedStart(for: nextSong, expectedOpeningSkip: openingSkip) {
            if let outputFormat = audioEngine.outputFormat,
               adopted.outputFormat.isEqual(outputFormat) {
                let wrapped = transitionPreparedStream(
                    adopted.stream,
                    for: nextSong,
                    sourceStartTime: sliceStart
                )
                return .ready(PreparedCrossfadeStream(
                    url: adopted.url,
                    decoderKind: adopted.decoderKind,
                    stream: wrapped,
                    origin: .preparedStart(adopted)
                ))
            }
            releasePreparedStart(adopted, reason: "crossfade output format mismatch")
        } else if preparedStart?.song.id == nextSong.id {
            discardPreparedStart(reason: "crossfade opening fresh stream")
        }

        if sourceManager?.cachedPlaybackURL(for: nextSong) == nil {
            let remaining = deadline.timeIntervalSinceNow
            if remaining > 0 {
                let settleTask = Task<Void, Never> { [weak self] in
                    _ = await self?.sourceManager?.settleBackgroundAudioCacheForPlayback(of: nextSong)
                }
                await Self.awaitStandbyTask(settleTask, timeout: remaining)
                settleTask.cancel()
            }
        }
        let sourceStreamEpoch = CloudPlaybackSource.streamEpochTicket(sourceID: nextSong.sourceID)
        let nextURL = try await resolvedURL(for: nextSong, forContinuousPreparation: true)
        if nextURL.isFileURL, await UbiquitousPlaybackFile.needsDownload(nextURL) {
            _ = try? await UbiquitousPlaybackFile.requestDownloadIfNeeded(nextURL)
            return .ineligible
        }
        let nextDecoderKind = await decoderKind(for: nextSong, url: nextURL)
        guard let outputFormat = audioEngine.outputFormat else { return .ineligible }

        var decodeURL = nextURL
        switch nextDecoderKind {
        case .native:
            guard nativeDecoder.canDecode(url: nextURL) else { return .ineligible }
        case .ffmpeg:
            break
        case .cloudStream, .httpStream:
            let wavProbe = nextSong.fileFormat == .wav
                ? await probeRemoteWAVPayload(for: nextSong, playbackURL: nextURL)
                : nil
            let prefersSystem = await preferredSystemAudioProfile(for: nextSong, url: nextURL) != nil
            guard StreamCrossfadeAdmissionPolicy.allowsRangeStream(
                isSameSongAsCurrent: nextSong.sharesAudioCacheArtifact(with: currentSong),
                format: nextSong.fileFormat,
                fileSize: nextSong.fileSize,
                requiresCompleteLocalFile: FileFormatRouter.requiresCompleteLocalFile(nextSong.audioDecodingFormat),
                isDiscImageOrStreamDescriptor: nextSong.isDiscImageTrack || nextSong.isStreamDescriptor,
                prefersSystemAudioPlayer: prefersSystem,
                remoteWAVProbe: wavProbe
            ) else {
                return .ineligible
            }
        case .streaming:
            let transcodePlan = AdaptiveStreamQualityPolicy.plan(fromResolvedURL: nextURL)
            guard let bitRateKbps = transcodePlan.transcodedBitRateKbps,
                  let manager = sourceManager else {
                return .ineligible
            }
            let format = transcodePlan.transcodedFormat ?? .mp3
            guard manager.completedAdaptiveTranscodeURL(
                for: nextSong,
                bitRateKbps: bitRateKbps,
                format: format
            ) != nil,
            let localTranscode = await manager.materializeAdaptiveTranscode(
                song: nextSong,
                bitRateKbps: bitRateKbps,
                streamURL: nextURL,
                sourceStreamEpoch: sourceStreamEpoch
            ),
            nativeDecoder.canDecode(url: localTranscode) else {
                return .ineligible
            }
            decodeURL = localTranscode
        case .assetReader:
            return .ineligible
        }

        let ownsStreamingSession = nextDecoderKind == .cloudStream || nextDecoderKind == .httpStream
        guard let stream = await decodeStream(
            for: nextSong,
            url: decodeURL,
            outputFormat: outputFormat,
            sourceStreamEpoch: sourceStreamEpoch,
            openingSkip: openingSkip
        ) else {
            if ownsStreamingSession, sourceManager?.hasLiveStreamingSession(for: nextSong) == true {
                sourceManager?.finalizeStreamingSession(for: nextSong)
            }
            return .openFailed
        }
        return .ready(PreparedCrossfadeStream(
            url: nextURL,
            decoderKind: nextDecoderKind,
            stream: stream,
            origin: ownsStreamingSession ? .streamingSession(nextSong) : .localFile
        ))
    }

    func abandonUncommittedCrossfadeStream(
        _ origin: CrossfadeStreamOrigin,
        iterator: BufferIteratorBox
    ) {
        PreparedPlaybackStart.endDecoding(iterator)
        switch origin {
        case .preparedStart(let prepared):
            releasePreparedStart(prepared, reason: "crossfade aborted before commit")
        case .streamingSession(let song):
            sourceManager?.finalizeStreamingSession(for: song)
        case .localFile:
            break
        }
    }

    func activateCommittedCrossfadeStream(
        _ origin: CrossfadeStreamOrigin,
        activatedSong: Song
    ) {
        if case .preparedStart = origin {
            sourceManager?.resumeStandbyStreamingSession(for: activatedSong)
        }
    }

    func finalizeOutgoingCrossfadeSession(
        attemptID: UUID? = nil,
        excludingSongID: String?,
        excludingSong: Song? = nil,
        excludingDecoderKind: DecoderKind? = nil
    ) {
        guard let outgoing = transitionBoundary.outgoingCrossfadeSong else { return }
        if let attemptID, outgoing.attemptID != attemptID { return }
        transitionBoundary.outgoingCrossfadeSong = nil
        guard outgoing.song.id != excludingSongID,
              shouldFinalizeOutgoingSharedSession(
                  outgoing: outgoing.song,
                  incoming: excludingSong,
                  incomingDecoderKind: excludingDecoderKind
              ) else { return }
        sourceManager?.finalizeStreamingSession(for: outgoing.song)
    }

    private static func awaitStandbyTask(_ task: Task<Void, Never>, timeout: TimeInterval) async {
        let race = CancellableResultRace<Void>()
        let waiter = Task {
            await task.value
            race.resolve(.success(()))
        }
        let timer = Task {
            try? await Task.sleep(for: .seconds(timeout))
            race.resolve(.success(()))
        }
        defer {
            waiter.cancel()
            timer.cancel()
        }
        _ = try? await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { race.install($0) }
        } onCancel: {
            race.cancel()
        }
    }
}
