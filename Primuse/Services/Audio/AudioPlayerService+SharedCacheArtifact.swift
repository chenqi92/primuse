import Foundation
import PrimuseKit

extension Song {
    /// Canonical per-source audio cache artifact identity (`<sourceID>/<cacheFileName>`).
    /// Virtual CUE tracks belonging to the same remote album image have distinct
    /// `Song.id`s (`cue_1`, `cue_2`, ...) while sharing one underlying cache file
    /// and `<cacheURL>.partial` session.
    nonisolated var audioCacheArtifactFileName: String {
        CacheFileNamePolicy.make(
            path: filePath,
            preferredExtension: isDiscImageTrack ? "iso" : fileFormat.rawValue
        )
    }

    nonisolated var audioCacheArtifactKey: String? {
        guard !sourceID.isEmpty, !filePath.isEmpty else { return nil }
        return "\(sourceID)/\(audioCacheArtifactFileName)"
    }

    /// True when `self` and `other` target the same audio cache / `.partial` file.
    nonisolated func sharesAudioCacheArtifact(with other: Song?) -> Bool {
        guard let other else { return false }
        if id == other.id { return true }
        guard !sourceID.isEmpty,
              sourceID == other.sourceID,
              !filePath.isEmpty,
              !other.filePath.isEmpty else {
            return false
        }
        return audioCacheArtifactFileName == other.audioCacheArtifactFileName
    }
}

extension AudioPlayerService {
    /// True when `candidate` shares its audio cache artifact with `currentSong`
    /// while `currentSong` is still streaming from an unmaterialized `.partial`
    /// or full-download writer. Once `cachedPlaybackURL(for: candidate)` exists
    /// on disk, normal `file://` gapless and crossfade preparation may proceed.
    func shouldDeferSharedArtifactPreparation(for candidate: Song) -> Bool {
        guard candidate.sharesAudioCacheArtifact(with: currentSong) else {
            return false
        }
        let currentUsesActiveRemoteWriter = activeDecoderKind == .cloudStream
            || activeDecoderKind == .httpStream
            || activeDecoderKind == .streaming
        guard currentUsesActiveRemoteWriter else {
            return false
        }
        return sourceManager?.cachedPlaybackURL(for: candidate) == nil
    }

    /// Prevents an outgoing CUE virtual track from calling `finalizeStreamingSession`
    /// (which closes or renames `<cacheURL>.partial`) while the incoming track is
    /// actively reading or taking over that same shared `.partial` artifact.
    func shouldFinalizeOutgoingSharedSession(
        outgoing: Song,
        incoming: Song?,
        incomingDecoderKind: DecoderKind? = nil
    ) -> Bool {
        guard let incoming else { return true }
        guard outgoing.sharesAudioCacheArtifact(with: incoming) else { return true }
        guard let incomingDecoderKind else { return false }
        switch incomingDecoderKind {
        case .cloudStream, .httpStream, .streaming:
            return false
        case .native, .ffmpeg, .assetReader:
            return sourceManager?.hasLiveStreamingSession(for: incoming) != true
        }
    }

    func noteRenderedHealthyPlaybackProgress(_ delta: TimeInterval) {
        guard isPlaying, !isLoading, delta.isFinite, delta > 0, delta <= 2.5 else { return }
        renderedHealthyProgressSeconds += delta
        if renderedHealthyProgressSeconds >= 2.0 {
            consecutiveFailureAdvanceCount = 0
        }
    }

    func makeHTTPStreamingRefreshClosure(
        for song: Song,
        sourceStreamEpoch: UInt64
    ) -> (@Sendable () async throws -> URL?)? {
        sourceManager.map { manager in
            { @Sendable in
                guard CloudPlaybackSource.isStreamEpochTicketCurrent(
                    sourceID: song.sourceID,
                    ticket: sourceStreamEpoch
                ) else { return nil }
                guard let fresh = try? await manager.resolveURL(
                    for: song,
                    acquirePlaybackCacheLease: false,
                    transcodePlanOverride: .original
                ), fresh.scheme == "http" || fresh.scheme == "https" else {
                    return nil
                }
                return fresh
            }
        }
    }

    /// Runs URL resolution, disc-image track extraction, iCloud materialization,
    /// and `playFromURL` inside a tracked per-`playID` startup task so rapid
    /// multi-track clicks cancel superseded startups immediately.
    func runTrackedPlayStartup(
        song initialSong: Song,
        playID id: UUID,
        transportTicket: PlaybackAdvanceTicket,
        preparedHandoff: PreparedPlaybackStart?
    ) async {
        var startupOutcome: Result<Song, Error> = .success(initialSong)
        let startupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let song = await self.prepareSongBeforePlayback(initialSong)
                try Task.checkCancellation()
                if preparedHandoff == nil,
                   await self.sourceManager?.playbackSourceIsUnavailable(
                       for: song, retryKnownUnavailable: true
                   ) == true {
                    if let sourceManager = self.sourceManager, sourceManager.isSourceManuallyOffline(song.sourceID) {
                        let message = await sourceManager.playbackSourceUnreachableMessage(
                            sourceID: song.sourceID,
                            skippedSongs: false
                        )
                        throw SourceError.connectionFailed(message)
                    }
                    throw SourceError.connectionFailed(String(localized: "status_network_unavailable"))
                }
                guard self.isLocalTransportStartAuthorized(
                    playID: id,
                    itemID: song.id,
                    trigger: "play-after-source-probe",
                    expectedTicket: transportTicket
                ) else {
                    if let unused = preparedHandoff { self.releasePreparedStart(unused, reason: "start did not use it") }
                    return
                }
                self.logPlayStage("source-checked", playID: id)
                let musicVideoStartResult = await self.startMusicVideoPlaybackIfAvailable(for: song, playID: id)
                if case .started = musicVideoStartResult {
                    if let unused = preparedHandoff { self.releasePreparedStart(unused, reason: "mv took over") }
                    self.sourceManager?.cancelBackgroundAudioCaching(keeping: [])
                    return
                }
                if case .cancelled = musicVideoStartResult {
                    if let unused = preparedHandoff { self.releasePreparedStart(unused, reason: "mv cancelled") }
                    return
                }
                if case .needsAudioFallback = musicVideoStartResult,
                   song.isStandaloneMusicVideo || PodcastPlaybackSong.isVideoEpisode(song),
                   SpokenWordStore.shared.isSpokenWord(song) {
                    self.spokenWordVideoFailedSongID = song.id
                }
                self.logPlayStage("mv-checked", playID: id)

                let sourceStreamEpoch = CloudPlaybackSource.streamEpochTicket(sourceID: song.sourceID)
                await self.sourceManager?.settleBackgroundAudioCacheForPlayback(of: song)
                try Task.checkCancellation()
                guard self.isLocalTransportStartAuthorized(
                    playID: id,
                    itemID: song.id,
                    trigger: "play-after-cache-wait",
                    expectedTicket: transportTicket
                ) else {
                    if let unused = preparedHandoff { self.releasePreparedStart(unused, reason: "start did not use it") }
                    return
                }
                self.logPlayStage("cache-settled", playID: id)
                let url: URL
                if let prepared = preparedHandoff {
                    url = prepared.url
                } else {
                    url = try await self.resolvedURL(for: song)
                }
                try Task.checkCancellation()
                guard self.isLocalTransportStartAuthorized(
                    playID: id,
                    itemID: song.id,
                    trigger: "play-after-url-resolution",
                    expectedTicket: transportTicket
                ) else {
                    if let unused = preparedHandoff { self.releasePreparedStart(unused, reason: "start did not use it") }
                    return
                }
                self.logPlayStage("url-resolved", playID: id)
                if url.isFileURL, self.playbackMetadataSourceType?(song.sourceID) == .local {
                    await self.sourceManager?.noteCloudBackedLocalSourceIfNeeded(song.sourceID, url: url)
                }
                if url.isFileURL, await UbiquitousPlaybackFile.needsDownload(url) {
                    try await self.downloadFromICloudBeforePlayback(url: url, song: song, playID: id)
                    guard self.isLocalTransportStartAuthorized(
                        playID: id,
                        itemID: song.id,
                        trigger: "play-after-icloud-download",
                        expectedTicket: transportTicket
                    ) else {
                        if let unused = preparedHandoff { self.releasePreparedStart(unused, reason: "start did not use it") }
                        return
                    }
                    self.logPlayStage("icloud-downloaded", playID: id)
                }
                self.activePlaybackURL = url
                await self.playFromURL(
                    song: song,
                    url: url,
                    playID: id,
                    sourceStreamEpoch: sourceStreamEpoch,
                    bypassSystemMediaPlayback: preparedHandoff != nil,
                    preparedStart: preparedHandoff
                )
                if case .needsAudioFallback = musicVideoStartResult {
                    self.markMusicVideoAudioFallbackIfNeeded(playID: id)
                }
                startupOutcome = .success(song)
            } catch {
                if let unused = preparedHandoff {
                    self.releasePreparedStart(unused, reason: "startup failed")
                }
                startupOutcome = .failure(error)
            }
        }
        activePlayStartup = (id, startupTask)
        await withTaskCancellationHandler {
            await startupTask.value
        } onCancel: {
            startupTask.cancel()
        }
        if activePlayStartup?.playID == id {
            activePlayStartup = nil
        }

        if case .failure(let error) = startupOutcome {
            await handlePlayStartupResolutionFailure(error: error, song: initialSong, playID: id)
        }
    }

    private func handlePlayStartupResolutionFailure(
        error: Error,
        song: Song,
        playID id: UUID
    ) async {
        let action = PlaybackPipelineFailurePolicy.action(
            requestIsCurrent: playID == id,
            error: error
        )
        switch action {
        case .discardStaleResult:
            return
        case .preserveCurrentItem:
            if let assetError = error as? AppleMusicLocalAssetError {
                plog("Apple Music local playback rejected reason=\(assetError.rawValue)")
                suspendPlaybackAfterFailure(
                    reason: "apple-music-local-asset-unavailable",
                    message: assetError.localizedDescription
                )
                return
            }
            plog("🛡️ Playback URL resolution cancelled; preserving current item '\(song.title)'")
            invalidateAutomaticAdvance(reason: "playback-resolution-cancelled")
            isLoading = false
            isPlaying = false
            hasPreparedLocalPlayback = false
            pendingRecoveryTime = currentTime
            needsPlaybackRecovery = currentTime > 0
            updateNowPlayingInfo()
            updatePlaybackState()
            return
        case .advanceAfterFailure:
            break
        }
        plog("Playback URL resolution error: \(error)")
        if case CloudDriveError.downloadQuotaExceeded = error {
            await handleUnavailableSourceFailure(song: song, reason: error.localizedDescription)
            return
        }
        if playbackMetadataSourceType?(song.sourceID) == .appleMusicLibrary {
            suspendPlaybackAfterFailure(
                reason: "apple-music-local-resolution-failure",
                message: error.localizedDescription
            )
            return
        }
        #if os(macOS)
        let unmountedVolumeError = Self.unmountedExternalVolumeRoot(
            for: error,
            sourceID: song.sourceID,
            song: song
        ) != nil
        #else
        let unmountedVolumeError = false
        #endif
        showPlaybackError(
            unmountedVolumeError
                ? String(localized: "source_unavailable")
                : ((error as? UbiquitousPlaybackFile.DownloadError)?.errorDescription
                    ?? String(localized: "playback_error_connection"))
        )
        isLoading = false
        let sourceUnavailable: Bool
        if unmountedVolumeError {
            sourceUnavailable = true
        } else {
            sourceUnavailable = await isSourceWideResolutionFailure(error, sourceID: song.sourceID)
        }
        guard playID == id else { return }
        if sourceUnavailable {
            plog("⏭️ Source-wide playback failure; skipping unavailable entries from source \(song.sourceID.prefix(8))")
            let outageIsKnown = sourceManager?.isSourceKnownUnavailableForPlayback(song.sourceID) == true
            await autoAdvanceAfterFailure(skippingSourceID: song.sourceID)
            if outageIsKnown { await announceSkippedUnreachableSource(song.sourceID) }
            return
        }
        await autoAdvanceAfterFailure()
    }
}
