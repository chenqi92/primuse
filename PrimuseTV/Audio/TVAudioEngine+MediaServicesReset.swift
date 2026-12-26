#if os(tvOS)
import AVFoundation
import Foundation
import PrimuseKit

extension TVAudioEngine {
    var sfb: TVSFBEngine {
        if let existing = sfbStorage { return existing }
        let created = makeSFBEngine()
        sfbStorage = created
        return created
    }

    private func makeSFBEngine() -> TVSFBEngine {
        let engine = TVSFBEngine()
        engine.onEnded = { [weak self] generation in
            self?.handleSFBEnded(generation: generation)
        }
        engine.onStateChange = { [weak self] generation in
            self?.syncFromSFB(generation: generation)
        }
        engine.onFailure = { [weak self] generation, message in
            self?.handleSFBFailure(message, generation: generation)
        }
        engine.setPlaybackRate(Float(spokenWordRate))
        engine.setMixVolume(mixVolume)
        engine.setReplayGain(replayGainVolume)
        return engine
    }

    /// Rebuilds every AVFoundation / CoreAudio object invalidated by
    /// `AVAudioSession.mediaServicesWereResetNotification` instead of attempting
    /// to resume dead player or audio-engine instances.
    func handleMediaServicesReset() {
        let shouldResume = isPlaying
            || shouldResumeAfterInterruption
            || (isLiveStream && status == .loading)
        let resumePosition = currentTime
        let wasLive = isLiveStream
        let hadPrepared = hasPreparedAudio || isLiveStream || usingLivePCM || usingSFB

        shouldResumeAfterInterruption = false
        sessionCategoryConfigured = false
        sessionIsActive = false
        requestedOutputSampleRate = nil
        pendingSessionDeactivation?.cancel()
        pendingSessionDeactivation = nil

        if isExternallyDriven {
            updateNowPlayingInfo()
            if externalOwnsAudioSession {
                onMediaServicesReset?(shouldResume, resumePosition)
            }
            return
        }

        discardParkedMedia(tearingDownItem: false)
        loadedMediaKey = nil
        reusedCurrentItemForSelection = false
        activeSelectionReusesItem = false
        removePeriodicObserver()
        removeEndObserver()
        removeSegmentBoundaryObserver()
        removeStalledObserver()
        itemStatusObs?.invalidate()
        itemStatusObs = nil
        pendingStartID = nil
        pendingSeekID = nil

        // Tear down invalidated taps, SFB decoder engine, and live PCM graph.
        resetSFBIfNeeded()
        sfbStorage?.stop()
        sfbStorage = nil
        livePCMNode.stop()
        livePCMEngine.stop()
        livePCMEngine.reset()
        livePCMEngine = AVAudioEngine()
        livePCMNode = AVAudioPlayerNode()
        livePCMNodeAttached = false
        usingLivePCM = false

        // Replace the invalidated AVPlayer instance while preserving gain/mute settings.
        let volume = player.volume
        let isMuted = player.isMuted
        player.pause()
        player.replaceCurrentItem(with: nil)
        player = makePlayer()
        player.automaticallyWaitsToMinimizeStalling = true
        player.volume = volume
        player.isMuted = isMuted

        activeItemID = nil
        resourceLoader = nil
        protocolLoader = nil
        liveMetadataOutput = nil
        liveMetadataReceiver = nil
        liveStartedAt = nil
        setPlaybackStateAfterMediaServicesReset(status: hadPrepared ? .paused : .idle, isPlaying: false)
        updateNowPlayingInfo()

        plog("📺 TV engine: rebuilt audio pipeline after media services reset (resume=\(shouldResume), live=\(wasLive))")
        if wasLive {
            if shouldResume {
                reportFailureFromMediaServicesReset(PMString("ext.tv.playback.failed"))
            }
        } else if hadPrepared {
            onMediaServicesReset?(shouldResume, resumePosition)
        }
    }

    func handleObservedItemFailure(error: Error?) {
        let msg = error?.localizedDescription ?? PMString("ext.tv.playback.failed")
        plog("📺 TV engine: item FAILED — \(msg)")
        if TVRemoteFailureText.isUserAuthenticationRefusal(error) {
            lastFailureWasUserRefusal = true
            reportFailure(msg)
            return
        }
        if beginDecodedLiveRadioFallbackIfNeeded() { return }
        if let remoteFailure = TVRemoteFailureText.failure(for: error), !isLiveStream {
            reportRemoteFailure(remoteFailure)
        } else {
            reportFailure(msg)
        }
    }
}
#endif
