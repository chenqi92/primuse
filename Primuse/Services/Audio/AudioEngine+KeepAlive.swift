import AVFoundation
import Foundation

extension AudioEngine {
    // MARK: - DLNA Background Keep-Alive (主要 iOS 用; macOS 没 background
    // suspend 问题, 但 API 保留跨平台一致, 调用方一律可用)

    /// 启动一个静音 AVAudioPlayerNode 喂极小振幅 buffer ── 让 iOS 的
    /// audio background mode 把 app 标记为 "正在播音频", 进程不被 suspend,
    /// NWListener / POSIX socket 才能在后台继续接 SSDP / control 请求。
    ///
    /// 振幅用 1/32768 (-90 dB FS, 已经在 16-bit 量化噪声以下), 用户听不到。
    /// 用交替正负避免全 0 buffer 被 iOS 静音检测当成"没在播"。
    var isSilenceKeepAliveActive: Bool {
        keepAlivePlayerNode != nil
    }

    /// 静音此刻真的在放。音频中断、输出设备变化会让系统停掉引擎，节点却还挂着，只看节点会以为还开着。
    var isSilenceKeepAliveRunning: Bool {
        guard let keepAlivePlayerNode else { return false }
        return (standaloneKeepAliveEngine ?? engine)?.isRunning == true && keepAlivePlayerNode.isPlaying
    }

    /// `restartingIfStalled`：节点还挂着但被系统停掉时重建一份，不当成还在放。
    func startSilenceKeepAlive(restartingIfStalled: Bool = false) {
        #if os(macOS)
        // macOS does not suspend non-playing processes, so spinning a silent
        // CoreAudio AUHAL render loop wastes CPU and prevents hardware sleep.
        return
        #else
        if restartingIfStalled, !isSilenceKeepAliveRunning { stopSilenceKeepAlive() }
        guard keepAlivePlayerNode == nil else { return }
        _ = AudioSessionManager.shared.activatePlaybackSession()
        let keepAliveEngine: AVAudioEngine
        let mainMixer: AVAudioMixerNode
        if outputMode == .effects {
            do { try setUp() } catch {
                plog("⚠️ AudioEngine keepAlive setUp failed: \(error.localizedDescription)")
                return
            }
            guard let engine else { return }
            keepAliveEngine = engine
            mainMixer = engine.mainMixerNode
        } else {
            // Do not materialize mainMixerNode in the direct playback graph.
            // A tiny independent engine owns the silent loop instead.
            let engine = AVAudioEngine()
            keepAliveEngine = engine
            mainMixer = engine.mainMixerNode
            standaloneKeepAliveEngine = engine
        }

        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)
            ?? mainMixer.outputFormat(forBus: 0)
        let frames: AVAudioFrameCount = 4_800   // 0.1s @ 48k
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames

        let amplitude: Float = 1.0 / 32_768
        if let channelData = buffer.floatChannelData {
            for ch in 0..<Int(format.channelCount) {
                for i in 0..<Int(frames) {
                    channelData[ch][i] = (i % 2 == 0) ? amplitude : -amplitude
                }
            }
        }

        let node = AVAudioPlayerNode()
        keepAliveEngine.attach(node)
        do {
            try Self.connect(node, to: mainMixer, format: format, in: keepAliveEngine)
        } catch {
            keepAliveEngine.detach(node)
            standaloneKeepAliveEngine = nil
            return
        }
        node.volume = 0.001

        if !keepAliveEngine.isRunning {
            do { try keepAliveEngine.start() } catch {
                plog("⚠️ AudioEngine keepAlive engine.start failed: \(error.localizedDescription)")
                keepAliveEngine.detach(node)
                standaloneKeepAliveEngine = nil
                return
            }
        }

        node.scheduleBuffer(buffer, at: nil, options: [.loops], completionHandler: nil)
        guard startPlayerNode(node) else {
            plog("⚠️ AudioEngine keepAlive node start rejected")
            keepAliveEngine.detach(node)
            standaloneKeepAliveEngine = nil
            return
        }
        keepAlivePlayerNode = node
        keepAliveBuffer = buffer
        plog("🛡 AudioEngine silence keepAlive ON")
        #endif
    }

    func stopSilenceKeepAlive() {
        guard let node = keepAlivePlayerNode else { return }
        node.stop()
        if let standaloneKeepAliveEngine {
            standaloneKeepAliveEngine.stop()
            standaloneKeepAliveEngine.detach(node)
            self.standaloneKeepAliveEngine = nil
        } else {
            engine?.detach(node)
        }
        keepAlivePlayerNode = nil
        keepAliveBuffer = nil
        plog("🛡 AudioEngine silence keepAlive OFF")
    }
}
