import Foundation
import PrimuseKit

extension AudioPlayerService {
    /// 启动 DLNA 接收曲目时安装独立的单曲队列，避免本机遗留播放队列污染曲终汇报或使无缝下一首预装落空。
    func playDLNARendererTrack(_ song: Song, from playbackURL: URL) async {
        prepareRecentMusicQueueForDirectPlayback(song)
        invalidatePreparedQueueSuccessor()
        setQueueContinuation(nil)
        queueStopAfterEntryID = nil
        queueEntries = [QueueEntry(song: song)]
        currentIndex = 0
        shuffledIndices = [0]
        shufflePosition = 0
        pendingNextShuffleIndices = nil
        plannedSuccessorEntryID = nil
        remembersMusicQueue = false
        await play(song: song, from: playbackURL)
    }

    /// DLNA 接收曲终交接或静音保活生效时暂不立即停用 `AVAudioSession`，由接收端宽限期统一收尾。
    func deactivateAudioSessionAtTrackEndIfAppropriate() {
        if currentSong?.sourceID == Self.dlnaSourceID
            || shouldMaintainCastingKeepAlive
            || audioEngine.isSilenceKeepAliveActive {
            return
        }
        AudioSessionManager.shared.deactivate()
    }

    func probeRemoteWAVPayload(
        for song: Song,
        playbackURL: URL
    ) async -> RemoteWAVPlaybackPolicy.ProbeOutcome {
        do {
            let prefix: Data
            if song.sourceID == Self.dlnaSourceID {
                prefix = try await TrustedHTTPTransport.withCredentialFreeDLNAMediaAccess(
                    initialURL: playbackURL
                ) {
                    try await SourceManager.fetchRemoteMetadataRange(
                        url: playbackURL,
                        offset: 0,
                        length: 256 * 1024,
                        intent: .bulkBounded
                    )
                }
            } else {
                guard let manager = sourceManager else { return .unavailable }
                if let seeded = await manager.prewarmedBytes(for: song, offset: 0, length: 256 * 1024) {
                    prefix = seeded
                } else {
                    prefix = try await manager.fetchMetadataRange(
                        for: song,
                        offset: 0,
                        length: 256 * 1024
                    )
                }
            }
            guard !prefix.isEmpty else { return .unavailable }
            return FFmpegAudioDecoder.dataContainsDTSSync(prefix) ? .dts : .pcm
        } catch {
            plog("Remote WAV content probe unavailable: \(error.localizedDescription)")
            return .unavailable
        }
    }

    /// 将 DLNA 接收端预装的下一首（`SetNextAVTransportURI` 或 OpenHome 后续曲目）同步到播放队列尾部，
    /// 使当前曲目解码完成前即可进入原生 Gapless / SampleRateHandoff 无缝衔接管线。
    func syncDLNARendererUpcomingQueue(_ upcoming: [Song]) {
        guard let active = currentSong,
              active.sourceID == "dlna",
              queueEntries.indices.contains(currentIndex) else {
            return
        }

        let existingTail = Array(queueEntries[(currentIndex + 1)...])
        if existingTail.map(\.song.filePath) == upcoming.map(\.filePath) {
            var didMutateMetadata = false
            for (offset, song) in upcoming.enumerated() {
                let targetIndex = currentIndex + 1 + offset
                if queueEntries[targetIndex].song != song {
                    queueEntries[targetIndex].song = song
                    didMutateMetadata = true
                }
            }
            if didMutateMetadata {
                updateNowPlayingInfo()
            }
            return
        }

        let hasScheduledOldSuccessor = gaplessPreparationTransition?.prepared?.hasScheduledBuffers == true
        if hasScheduledOldSuccessor {
            invalidatePreparedQueueSuccessor()
        }

        var updatedEntries = Array(queueEntries[0...currentIndex])
        updatedEntries.append(contentsOf: upcoming.map { QueueEntry(song: $0) })
        queueEntries = updatedEntries
        plannedSuccessorEntryID = nextQueueEntryInQueue()?.id

        if !hasScheduledOldSuccessor {
            discardPreparedSuccessorForTraversalChange()
        }
    }

    /// 回填 DLNA 接收流异步补齐的封面引用，并立即刷新正在播放界面与系统锁屏封面。
    func applyDLNAResolvedArtwork(_ coverRef: String, toSongID songID: String) {
        guard !coverRef.isEmpty else { return }
        var touchedCurrent = false
        if currentSong?.id == songID, currentSong?.coverArtFileName != coverRef {
            currentSong?.coverArtFileName = coverRef
            touchedCurrent = true
        }
        for index in queueEntries.indices where queueEntries[index].song.id == songID {
            queueEntries[index].song.coverArtFileName = coverRef
        }
        if touchedCurrent {
            updateNowPlayingInfo()
            updateNowPlayingArtworkIfNeeded()
        }
    }

    static func persistedDLNAReceiverTrebleRollOff(defaults: UserDefaults = .standard) -> DLNAReceiverTrebleRollOff {
        guard let raw = defaults.string(forKey: DLNAReceiverTrebleRollOff.storageKey),
              let parsed = DLNAReceiverTrebleRollOff(rawValue: raw) else {
            return .off
        }
        return parsed
    }

    /// 按当前曲目是否属于 DLNA 接收流同步高频柔化状态；非 DLNA 本地曲目播放时自动归零，确保零副作用。
    func syncDLNAReceiverToneFilter(forDLNA isDLNA: Bool, defaults: UserDefaults = .standard) {
        let effective = isDLNA ? Self.persistedDLNAReceiverTrebleRollOff(defaults: defaults) : .off
        equalizerService.dlnaTrebleRollOff = effective
        let needsRebuild = audioEngine.updateDirectTrebleRollOff(effective)
        if needsRebuild, (isPlaying || (!isAtTrackEnd && currentSong != nil)) {
            seek(to: currentTime, startPlaying: isPlaying, isRecovery: true)
        }
    }

    /// 用户在 DLNA 菜单切换高频柔化档位时立即生效。
    func applyDLNAReceiverTrebleRollOff(_ rollOff: DLNAReceiverTrebleRollOff, defaults: UserDefaults = .standard) {
        defaults.set(rollOff.rawValue, forKey: DLNAReceiverTrebleRollOff.storageKey)
        syncDLNAReceiverToneFilter(forDLNA: currentSong?.sourceID == "dlna", defaults: defaults)
    }

    /// 生成 DLNA 接收端实时音频信号链路快照。
    func makeDLNAReceiverSignalPathSnapshot(
        transportProtocol: String?,
        fallbackMedia: DLNARendererMediaItem?,
        defaults: UserDefaults = .standard
    ) -> DLNAReceiverSignalPathSnapshot {
        audioEngine.refreshObservedOutputSampleRate()
        let activeSong = (currentSong?.sourceID == "dlna" && !isAtTrackEnd) ? currentSong : nil
        let rollOff = Self.persistedDLNAReceiverTrebleRollOff(defaults: defaults)
        return DLNAReceiverSignalPathSnapshot.build(
            transportProtocol: transportProtocol,
            sourceFormat: activeSong?.fileFormat ?? fallbackMedia?.fileFormat,
            sourceCodec: activeSong?.audioCodec ?? fallbackMedia?.audioCodec,
            sourceSampleRateHz: activeSong?.sampleRate ?? fallbackMedia?.sampleRate,
            sourceBitDepth: activeSong?.bitDepth ?? fallbackMedia?.bitDepth,
            isHighFidelityOutputMode: playbackSettings.outputMode == .highFidelity,
            usesDSDCarrier: audioEngine.usesDSDCarrier,
            matchOutputSampleRateEnabled: playbackSettings.matchOutputSampleRate,
            eqEnabled: equalizerService.isEnabled,
            trebleRollOff: rollOff,
            outputDeviceName: equalizerService.currentOutputDevice?.name,
            observedHardwareSampleRateHz: audioEngine.observedOutputSampleRate
        )
    }
}
