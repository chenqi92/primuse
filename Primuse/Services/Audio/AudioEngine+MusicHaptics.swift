import AVFoundation
import Foundation

/// Lifecycle events emitted by `AudioEngine` so `MusicHapticsEngine` stays locked to
/// local playback transitions without polling.
enum AudioEngineHapticsEvent: Sendable {
    case graphReady
    case graphTeardown
    case started
    case paused
    case discontinuity
    case rateChanged
}

extension AudioEngine {
    /// Dedicated tap node for iOS Music Haptics.
    ///
    /// In `.effects` mode this returns a unity-gain post-varispeed mixer node right before
    /// `mainMixerNode`, so Music Haptics receives EQ/effects/varispeed-processed audio with
    /// zero tap conflict against `AudioVisualizerService` (`mainMixerNode`) or karaoke recording
    /// (`timePitchProcessor.spectralNode`). The mixer is only in the graph while Music Haptics
    /// is turned on (`graphIncludesHapticsTap`); listeners who never turn it on keep the old graph.
    ///
    /// High-fidelity direct bypass avoids inserting any mixer; DoP carriers are never analyzed.
    var hapticsTapNode: AVAudioNode? {
        #if os(iOS)
        if outputMode == .effects {
            return hapticsTapMixer
        }
        return nil
        #else
        return nil
        #endif
    }

    /// Underlying `AVAudioEngine` for installing/removing the haptics tap.
    var engineForMusicHaptics: AVAudioEngine? {
        engine
    }

    /// Total downstream audio buffering + hardware/Bluetooth output latency (seconds) from the tap
    /// node to acoustic output, used by `MusicHapticsEngine` for phase-locked scheduling.
    var hapticsOutputDelaySeconds: TimeInterval {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let raw = session.outputLatency + session.ioBufferDuration
        guard raw.isFinite, raw > 0 else { return 0 }
        return min(0.60, raw)
        #else
        return 0
        #endif
    }

    func notifyMusicHapticsLifecycle(_ event: AudioEngineHapticsEvent) {
        onMusicHapticsLifecycleEvent?(event)
    }

    // MARK: - Exception-Safe Graph Connections

    static func connect(
        _ source: AVAudioNode,
        to destination: AVAudioNode,
        format: AVAudioFormat?,
        in engine: AVAudioEngine
    ) throws {
        var error: NSError?
        guard PrimuseConnectNodes(engine, source, destination, format, &error) else {
            throw connectFailure(source, "\(type(of: destination))", format: format, error: error)
        }
    }

    static func connect(
        _ source: AVAudioNode,
        fromBus sourceBus: AVAudioNodeBus,
        to destination: AVAudioNode,
        toBus destinationBus: AVAudioNodeBus,
        format: AVAudioFormat?,
        in engine: AVAudioEngine
    ) throws {
        var error: NSError?
        guard PrimuseConnectNodeBuses(engine, source, sourceBus, destination, destinationBus, format, &error) else {
            throw connectFailure(source, "\(type(of: destination))#\(destinationBus)", format: format, error: error)
        }
    }

    static func connect(
        _ source: AVAudioNode,
        to destinations: [AVAudioConnectionPoint],
        format: AVAudioFormat?,
        in engine: AVAudioEngine
    ) throws {
        var error: NSError?
        guard PrimuseConnectNodeToPoints(engine, source, destinations, format, &error) else {
            let names = destinations.map { $0.node.map { "\(type(of: $0))" } ?? "nil" }.joined(separator: ", ")
            throw connectFailure(source, "[\(names)]", format: format, error: error)
        }
    }

    private static func connectFailure(
        _ source: AVAudioNode,
        _ destination: String,
        format: AVAudioFormat?,
        error: NSError?
    ) -> Error {
        let description = format.map { "sr\($0.sampleRate)/ch\($0.channelCount)/\($0.commonFormat.rawValue)" } ?? "nil"
        plog("⚠️ AudioEngine connect \(type(of: source)) → \(destination) failed for \(description): \(error?.localizedDescription ?? "unknown")")
        return error ?? NSError(domain: "PrimuseAudioEngine", code: 1)
    }
}
