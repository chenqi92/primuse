import Testing
@testable import PrimuseKit
#if canImport(AVFAudio) && !os(watchOS)
import AVFAudio
#endif

@Suite("Audio channel conversion policy")
struct AudioChannelConversionPolicyTests {
    @Test("Multichannel audio is mixed when the output has fewer channels")
    func enablesDownmixForSurroundToStereo() {
        #expect(AudioChannelConversionPolicy.requiresDownmix(
            sourceChannelCount: 6,
            outputChannelCount: 2
        ))
    }

    @Test("Equal and expanding channel layouts do not enable downmix")
    func leavesNonReducingConversionsAlone() {
        #expect(!AudioChannelConversionPolicy.requiresDownmix(
            sourceChannelCount: 2,
            outputChannelCount: 2
        ))
        #expect(!AudioChannelConversionPolicy.requiresDownmix(
            sourceChannelCount: 1,
            outputChannelCount: 2
        ))
        #expect(!AudioChannelConversionPolicy.requiresDownmix(
            sourceChannelCount: 6,
            outputChannelCount: 0
        ))
    }

    #if canImport(AVFAudio) && !os(watchOS)
    @Test("Spatial audio preserves left and right stereo separation instead of collapsing to mono")
    func spatialAudioPreservesStereoSeparation() throws {
        func render(
            inputChannels: AVAudioChannelCount = 2,
            activeChannel: Int,
            spatialEnabled: Bool,
            listenerYaw: Float = 0
        ) throws -> (leftRMS: Double, rightRMS: Double) {
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            let environment = AVAudioEnvironmentNode()
            engine.attach(player)
            engine.attach(environment)

            let inputFormat = try #require(
                AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: inputChannels)
            )
            let outputFormat = try #require(
                AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)
            )
            // crash-pattern: allow avaudioengine-connect 离线渲染夹具，整条链路统一用本夹具的标准格式
            engine.connect(player, to: environment, format: inputFormat)
            // crash-pattern: allow avaudioengine-connect 同上，沿用夹具的标准格式
            engine.connect(environment, to: engine.mainMixerNode, format: outputFormat)

            SpatialAudioMixingPolicy.configureEnvironment(environment, enabled: spatialEnabled)
            SpatialAudioMixingPolicy.configureSource(player, enabled: spatialEnabled)
            environment.listenerAngularOrientation = AVAudio3DAngularOrientation(
                yaw: listenerYaw,
                pitch: 0,
                roll: 0
            )

            try engine.enableManualRenderingMode(.offline, format: outputFormat, maximumFrameCount: 512)
            try engine.start()
            defer { engine.stop() }

            let totalFrames: AVAudioFrameCount = 24_000
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: totalFrames))
            buffer.frameLength = totalFrames
            let data = try #require(buffer.floatChannelData)
            for ch in 0..<Int(inputChannels) {
                for frame in 0..<Int(totalFrames) {
                    let sample = Float(0.5 * sin(2.0 * .pi * 440.0 * Double(frame) / 48_000.0))
                    data[ch][frame] = ch == activeChannel ? sample : 0
                }
            }
            player.scheduleBuffer(buffer)
            // crash-pattern: allow audio-player-node-play 离线渲染夹具，引擎刚启动成功、节点已接好
            player.play()

            let renderedBuffer = try #require(
                AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 512)
            )
            var sumLeft = 0.0
            var sumRight = 0.0
            var counted = 0
            var cursor: AVAudioFrameCount = 0
            while cursor < totalFrames {
                let chunk = min(512, totalFrames - cursor)
                let status = try engine.renderOffline(chunk, to: renderedBuffer)
                #expect(status == .success)
                if cursor >= 4_096, let out = renderedBuffer.floatChannelData {
                    for frame in 0..<Int(renderedBuffer.frameLength) {
                        let l = Double(out[0][frame])
                        let r = Double(out[1][frame])
                        sumLeft += l * l
                        sumRight += r * r
                    }
                    counted += Int(renderedBuffer.frameLength)
                }
                cursor += chunk
            }
            let divisor = Double(max(1, counted))
            return (sqrt(sumLeft / divisor), sqrt(sumRight / divisor))
        }

        let bypassLeft = try render(activeChannel: 0, spatialEnabled: false)
        let bypassRight = try render(activeChannel: 1, spatialEnabled: false)
        #expect(bypassLeft.leftRMS > 0.3)
        #expect(bypassLeft.rightRMS < 1e-6)
        #expect(bypassRight.rightRMS > 0.3)
        #expect(bypassRight.leftRMS < 1e-6)

        let spatialLeft = try render(activeChannel: 0, spatialEnabled: true)
        let spatialRight = try render(activeChannel: 1, spatialEnabled: true)
        #expect(spatialLeft.leftRMS > spatialLeft.rightRMS * 1.4)
        #expect(spatialRight.rightRMS > spatialRight.leftRMS * 1.4)

        let headTurnedRight = try render(activeChannel: 1, spatialEnabled: true, listenerYaw: 35)
        let centerRatioBeforeTurn = spatialRight.leftRMS / spatialRight.rightRMS
        let centerRatioAfterTurn = headTurnedRight.leftRMS / headTurnedRight.rightRMS
        #expect(centerRatioAfterTurn > centerRatioBeforeTurn * 1.3)

        let spatialMono = try render(inputChannels: 1, activeChannel: 0, spatialEnabled: true)
        #expect(spatialMono.leftRMS > 0.2)
        #expect(spatialMono.rightRMS > 0.2)
    }
    #endif
}
