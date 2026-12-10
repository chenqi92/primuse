import Foundation
#if canImport(AVFAudio) && !os(watchOS)
import AVFAudio
#endif

public enum AudioChannelConversionPolicy {
    public static func requiresDownmix(
        sourceChannelCount: Int,
        outputChannelCount: Int
    ) -> Bool {
        sourceChannelCount > outputChannelCount && outputChannelCount > 0
    }
}

#if canImport(AVFAudio) && !os(watchOS)
public enum SpatialAudioMixingPolicy {
    public static func configureEnvironment(_ environment: AVAudioEnvironmentNode, enabled: Bool) {
        environment.outputType = enabled ? .headphones : .auto
        environment.listenerPosition = AVAudio3DPoint(x: 0, y: 0, z: 0)
        environment.distanceAttenuationParameters.referenceDistance = 1
        environment.distanceAttenuationParameters.maximumDistance = 4
        environment.distanceAttenuationParameters.rolloffFactor = 0
        environment.reverbParameters.enable = false
    }

    public static func configureSource(_ node: AVAudioPlayerNode, enabled: Bool) {
        node.position = AVAudio3DPoint(x: 0, y: 0, z: -1)
        let spatialMode: AVAudio3DMixingSourceMode = node.outputFormat(forBus: 0).channelCount == 1
            ? .pointSource
            : .ambienceBed
        node.sourceMode = enabled ? spatialMode : .bypass
        node.renderingAlgorithm = enabled ? .auto : .stereoPassThrough
    }
}
#endif
