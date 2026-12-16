#if os(tvOS)
import AVFoundation
import Foundation
import PrimuseKit
import SFBAudioEngine

protocol TVDecodedAudioOutput: AnyObject {
    var maximumOutputNumberOfChannels: Int { get }
    var outputNumberOfChannels: Int { get }
    var preferredOutputNumberOfChannels: Int { get }
    func setPreferredOutputNumberOfChannels(_ count: Int) throws
}

extension AVAudioSession: TVDecodedAudioOutput {}

/// 首帧解出的格式与文件扩展名、HDMI 当前接受的声道数是三件独立的事。
struct TVDecodedAudioInfo: Equatable {
    let channels: String?
    let audioVividLayout: String?
    let isDTS: Bool

    init(decoder: any PCMDecoding) {
        let ffmpeg = decoder as? TVFFmpegPCMDecoder
        channels = TVAudioChannels.text(format: decoder.processingFormat)
        audioVividLayout = ffmpeg?.audioVividLayout
        isDTS = ffmpeg?.decodesDTS == true
    }

    func formatName(_ name: String?) -> String? {
        guard isDTS else { return name }
        return name?.uppercased() == "WAV" ? "DTS (WAV)" : "DTS"
    }
}

enum TVAudioChannels {
    static func text(format: AVAudioFormat) -> String? {
        let tag = format.channelLayout?.layoutTag
        let hasLFE: Bool
        switch tag {
        case kAudioChannelLayoutTag_MPEG_5_1_A, kAudioChannelLayoutTag_MPEG_5_1_B,
             kAudioChannelLayoutTag_MPEG_5_1_C, kAudioChannelLayoutTag_MPEG_5_1_D,
             kAudioChannelLayoutTag_MPEG_7_1_A, kAudioChannelLayoutTag_MPEG_7_1_B,
             kAudioChannelLayoutTag_MPEG_7_1_C, kAudioChannelLayoutTag_WAVE_7_1:
            hasLFE = true
        default:
            hasLFE = false
        }
        return text(count: Int(format.channelCount), hasLFE: hasLFE)
    }

    static func output(_ output: any TVDecodedAudioOutput, labels: [AudioChannelLabel]) -> String? {
        let count = output.outputNumberOfChannels
        // 有些接收器只报数量，不能据此把 6.0 标成 5.1。
        return text(count: count, hasLFE: labels.count == count && labels.contains(kAudioChannelLabel_LFEScreen))
    }

    private static func text(count: Int, hasLFE: Bool) -> String? {
        guard count > 0 else { return nil }
        let channels = String(format: String(localized: "tv_audio_channel_count"), count)
        return hasLFE && (count == 6 || count == 8) ? "\(count - 1).1 · \(channels)" : channels
    }
}

struct TVDecodedAudioRoute {
    private let output: any TVDecodedAudioOutput
    private let channels: Int
    private var previousChannels: Int?
    private var requestedChannels: Int?

    init?(output: (any TVDecodedAudioOutput)?, format: AVAudioFormat) {
        guard let output, format.channelCount > 2 else { return nil }
        self.output = output
        channels = Int(format.channelCount)
    }

    var needsMoreChannels: Bool { output.outputNumberOfChannels < channels }

    mutating func refresh(reapply: Bool = false) {
        guard needsMoreChannels else { return }
        let maximum = output.maximumOutputNumberOfChannels
        guard maximum > output.outputNumberOfChannels, maximum > 2 else { return }
        let preferred = output.preferredOutputNumberOfChannels
        let previous = preferred > 0 ? preferred : output.outputNumberOfChannels
        // 优先匹配音源。设备只接受固定声道数时，主混音器按扬声器布局转换。
        let candidates = [channels] + [8, 6].filter { $0 != channels }
        for count in candidates where count <= maximum && count > output.outputNumberOfChannels {
            if count == preferred && !reapply { return }
            do {
                try output.setPreferredOutputNumberOfChannels(count)
                if previousChannels == nil { previousChannels = max(2, previous) }
                requestedChannels = count
                plog("TV decoded audio: source=\(channels) requested=\(count) output=\(output.outputNumberOfChannels)")
                return
            } catch {
                plog("TV decoded audio: \(count) channel request failed: \(error)")
            }
        }
    }

    func restore() {
        guard let previousChannels, previousChannels != requestedChannels,
              previousChannels <= output.maximumOutputNumberOfChannels,
              output.preferredOutputNumberOfChannels == requestedChannels else { return }
        try? output.setPreferredOutputNumberOfChannels(previousChannels)
    }
}

/// tvOS 上播放【AVPlayer 解不了的格式】,统一经 SFBAudioEngine 的 `AudioPlayer`(AVAudioEngine)输出。
/// APE/WavPack/DSD/OGG 等用 SFBAudioEngine 自带的解码器;它没有解码器的 WMA/DTS/TrueHD/ATRAC/TAK 等
/// 由 `TVFFmpegPCMDecoder` 把 FFmpeg 解出的 PCM 交给同一个播放器,暂停、跳转、进度、频谱都走同一条路。
/// 由 `TVAudioEngine` 在遇到非原生格式时下载到本地文件后交给本引擎(与 AVPlayer 路径并列)。
final class TVSFBEngine: NSObject, @unchecked Sendable {
    typealias Generation = UInt64

    private var player = AudioPlayer()
    private(set) var decodedAudioInfo: TVDecodedAudioInfo?
    private var route: TVDecodedAudioRoute?
    private var outputRecheck: Task<Void, Never>?
    private var delegateProxy: DelegateProxy?
    private var nextGeneration: Generation = 0
    private var mixVolume: Float = 1
    private var programVolume: Float = 1
    private var replayGainUnit: AVAudioUnitEQ?
    /// 听书语速。每个 `AudioPlayer` 在源节点与主混音之间挂一个变速单元;1× 时旁路,
    /// 音乐(APE、DSD 等也走这条路)不经过任何处理。
    private var playbackRate: Float = 1
    private var timePitch: PlaybackTimePitchProcessor?

    func setPlaybackRate(_ rate: Float) {
        let clamped = SpokenWordPlaybackRatePolicy.clamped(rate)
        playbackRate = clamped
        guard let timePitch else { return }
        player.modifyProcessingGraph { _ in
            timePitch.apply(rate: clamped, isSpokenWord: true)
        }
    }

    /// 把变速单元插进 `sourceNode → mainMixerNode` 这一段(SFBAudioEngine 允许改动的唯一一段)。
    /// 之后源格式变化时,SFBAudioEngine 会经代理的 `reconfigureProcessingGraph` 回来问该接到哪个节点。
    private func insertTimePitch(into player: AudioPlayer, dsp: AVAudioUnitEffect) -> PlaybackTimePitchProcessor {
        let unit = PlaybackTimePitchProcessor()
        let gainUnit = AVAudioUnitEQ(numberOfBands: 1)
        gainUnit.bands[0].bypass = true
        gainUnit.globalGain = 20 * log10(max(1, programVolume))
        replayGainUnit = gainUnit
        unit.apply(rate: playbackRate, isSpokenWord: true)
        let source = player.sourceNode
        player.modifyProcessingGraph { engine in
            let format = source.outputFormat(forBus: 0)
            if let timeDomain = unit.timeDomainNode { engine.attach(timeDomain) }
            engine.attach(unit.spectralNode)
            engine.attach(gainUnit)
            engine.attach(dsp)
            engine.disconnectNodeOutput(source)
            // crash-pattern: allow avaudioengine-connect 格式取自源节点刚接到主混音的输出格式, SFBAudioEngine 已接过一次
            engine.connect(source, to: unit.inputNode, format: format)
            Self.connectEffects(in: engine, format: format, timePitch: unit, gainUnit: gainUnit, dsp: dsp)
        }
        return unit
    }

    static func connectEffects(in engine: AVAudioEngine, format: AVAudioFormat,
                               timePitch: PlaybackTimePitchProcessor, gainUnit: AVAudioUnitEQ,
                               dsp: AVAudioUnitEffect) {
        if let timeDomain = timePitch.timeDomainNode {
            // crash-pattern: allow avaudioengine-connect 沿用 SFB 源节点的处理格式。
            engine.connect(timeDomain, to: timePitch.spectralNode, format: format)
        }
        // crash-pattern: allow avaudioengine-connect 变速、增益和 DSP 保留源节点的声道布局。
        engine.connect(timePitch.spectralNode, to: gainUnit, format: format)
        // crash-pattern: allow avaudioengine-connect DSP 以增益节点的同一格式原位处理。
        engine.connect(gainUnit, to: dsp, format: format)
        // crash-pattern: allow avaudioengine-connect 仅主混音器按实际输出设备转换声道。
        engine.connect(dsp, to: engine.mainMixerNode, format: format)
    }

    func setMixVolume(_ volume: Float) {
        mixVolume = min(1, max(0, volume))
        let gain = mixVolume * min(1, programVolume)
        player.modifyProcessingGraph { $0.mainMixerNode.outputVolume = gain }
    }

    func setReplayGain(_ volume: Float) {
        programVolume = volume.isFinite ? min(ReplayGainPolicy.maximumLinearGain, max(0, volume)) : 1
        let gain = mixVolume * min(1, programVolume)
        let boost = 20 * log10(max(1, programVolume))
        let unit = replayGainUnit
        player.modifyProcessingGraph {
            unit?.globalGain = boost
            $0.mainMixerNode.outputVolume = gain
        }
    }

    var onEnded: (@MainActor (Generation) -> Void)?
    var onStateChange: (@MainActor (Generation) -> Void)?
    var onFailure: (@MainActor (Generation, String) -> Void)?

    override init() {
        super.init()
    }

    /// `startTime` is where playback begins, in seconds of the file. The player
    /// accepts a seek only once decoding has started, after `play` returns, so
    /// the decoder is positioned before it is handed over.
    @discardableResult
    func play(url: URL, decoder: TVLocalDecoder, startingAt startTime: Double = 0,
              output: (any TVDecodedAudioOutput)?) throws -> Generation {
        invalidateCurrentPlayer()
        nextGeneration &+= 1
        let generation = nextGeneration
        // DTS-CD 的 WAV 头写的是双声道。用解码首帧的布局，在 AudioPlayer 准备输出节点前申请声道。
        let pcm = try Self.openedDecoder(url: url, preferred: decoder)
        decodedAudioInfo = TVDecodedAudioInfo(decoder: pcm)
        route = TVDecodedAudioRoute(output: output, format: pcm.processingFormat)
        refreshOutputChannels()
        let player = AudioPlayer()
        let dsp = TVDSPAudioUnit.makeNode()
        let unit = insertTimePitch(into: player, dsp: dsp)
        let proxy = DelegateProxy(owner: self, generation: generation, timePitch: unit, gainUnit: replayGainUnit!, dsp: dsp)
        player.delegate = proxy
        self.player = player
        timePitch = unit
        delegateProxy = proxy
        let gain = mixVolume * min(1, programVolume)
        player.modifyProcessingGraph { $0.mainMixerNode.outputVolume = gain }
        do {
            Self.position(pcm, at: startTime)
            try player.play(pcm)
            return generation
        } catch {
            invalidateCurrentPlayer()
            throw error
        }
    }

    /// SFBAudioEngine opens a queued decoder on its decoding thread and reports
    /// a failure only to the delegate, too late to choose another decoder. Open
    /// it here instead, so a file it picks a decoder for but cannot open still
    /// falls back to FFmpeg.
    private static func openedDecoder(url: URL, preferred: TVLocalDecoder) throws -> any PCMDecoding {
        switch preferred {
        case .ffmpeg:
            // Opens the file in its initializer.
            return try TVFFmpegPCMDecoder(url: url)
        case .sfbAudioEngine:
            do {
                let sfbDecoder: AudioDecoder
                if AudioFormat.from(fileExtension: url.pathExtension)?.isTrackerModule == true {
                    // SFB's content sniffing hands `.s3m`/`.it` to the
                    // wrong decoder; DUMB has to be named.
                    sfbDecoder = try AudioDecoder(url: url, decoderName: .module)
                } else {
                    sfbDecoder = try AudioDecoder(url: url)
                }
                try sfbDecoder.open()
                return sfbDecoder
            } catch {
                // 与 iOS 一致:FFmpeg 兜底扩展名标错、SFBAudioEngine 认不出或打不开的文件。
                guard let fallback = try? TVFFmpegPCMDecoder(url: url) else { throw error }
                return fallback
            }
        }
    }

    /// A decoder that is not at frame 0 when it is queued starts playback there.
    private static func position(_ decoder: any PCMDecoding, at seconds: Double) {
        let sampleRate = decoder.processingFormat.sampleRate
        guard seconds > 0, seconds.isFinite, sampleRate > 0, decoder.supportsSeeking else { return }
        if let flacClass = NSClassFromString("SFBFLACDecoder"),
           (decoder as? NSObject)?.isKind(of: flacClass) == true,
           decoder.position == 0,
           let prime = AVAudioPCMBuffer(pcmFormat: decoder.processingFormat, frameCapacity: 1) {
            try? decoder.decode(into: prime, length: 1)
        }
        var frame = AVAudioFramePosition(seconds * sampleRate)
        if decoder.length > 0 {
            frame = min(frame, decoder.length - 1)
        }
        do {
            try decoder.seek(to: frame)
        } catch {
            plog("TV decoded playback could not start at \(seconds)s: \(error.localizedDescription)")
        }
    }

    // HDMI 握手可能晚于会话激活。只在起播、恢复和换设备后短时复查，停止时取消。
    func refreshOutputChannels(reapply: Bool = true) {
        outputRecheck?.cancel()
        route?.refresh(reapply: reapply)
        guard route?.needsMoreChannels == true else { return }
        outputRecheck = Task { @MainActor [weak self] in
            for delay in [500, 1500, 2500] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, let self, self.route?.needsMoreChannels == true else { return }
                self.route?.refresh()
            }
        }
    }

    @discardableResult
    func resume() -> Bool {
        // Deactivating AVAudioSession can stop the graph while preserving its
        // decoder. resume() requires a running graph; play() also restarts it.
        do {
            refreshOutputChannels()
            try player.play()
            return true
        } catch {
            outputRecheck?.cancel()
            plog("TV decoded playback resume failed: \(error.localizedDescription)")
            return false
        }
    }
    func pause() {
        outputRecheck?.cancel()
        _ = player.pause()
    }
    func stop() { invalidateCurrentPlayer() }
    func seek(_ time: Double) { _ = player.seek(time: time) }

    /// 在 SFBAudioEngine 自己的 AVAudioEngine 图上安全挂接/移除只读频谱 tap。
    func modifyProcessingGraph(_ block: @escaping (AVAudioEngine) -> Void) {
        player.modifyProcessingGraph(block)
    }

    var isPlaying: Bool { player.isPlaying }
    /// Nil until the first decoded frame is audible.
    var currentTime: Double? { player.currentTime }
    var duration: Double { player.totalTime ?? 0 }

    private func invalidateCurrentPlayer() {
        // Detach the weak delegate before stopping. SFBAudioEngine can enqueue a
        // final state/end callback during teardown; that callback must never be
        // attributed to the next file loaded into this wrapper.
        player.delegate = nil
        delegateProxy = nil
        player.stop()
        outputRecheck?.cancel()
        route?.restore()
        route = nil
        decodedAudioInfo = nil
    }

    private final class DelegateProxy: NSObject, AudioPlayer.Delegate, @unchecked Sendable {
        weak var owner: TVSFBEngine?
        let generation: Generation
        let timePitch: PlaybackTimePitchProcessor
        let gainUnit: AVAudioUnitEQ
        let dsp: AVAudioUnitEffect

        init(owner: TVSFBEngine, generation: Generation, timePitch: PlaybackTimePitchProcessor, gainUnit: AVAudioUnitEQ, dsp: AVAudioUnitEffect) {
            self.owner = owner
            self.generation = generation
            self.timePitch = timePitch
            self.gainUnit = gainUnit
            self.dsp = dsp
        }

        /// 源格式变了(换了解码器、采样率或声道数):变速单元照旧接在源节点后面,
        /// 按新格式重接到主混音。
        func audioPlayer(
            _ audioPlayer: AudioPlayer,
            reconfigureProcessingGraph engine: AVAudioEngine,
            with format: AVAudioFormat
        ) -> AVAudioNode {
            if let timeDomain = timePitch.timeDomainNode {
                engine.disconnectNodeOutput(timeDomain)
            }
            engine.disconnectNodeOutput(timePitch.spectralNode)
            engine.disconnectNodeOutput(gainUnit)
            engine.disconnectNodeOutput(dsp)
            TVSFBEngine.connectEffects(in: engine, format: format, timePitch: timePitch, gainUnit: gainUnit, dsp: dsp)
            return timePitch.inputNode
        }

        func audioPlayerEndOfAudio(_ audioPlayer: AudioPlayer) {
            guard let callback = owner?.onEnded else { return }
            let callbackGeneration = generation
            Task { @MainActor in callback(callbackGeneration) }
        }

        func audioPlayer(
            _ audioPlayer: AudioPlayer,
            playbackStateChanged playbackState: AudioPlayer.PlaybackState
        ) {
            guard let callback = owner?.onStateChange else { return }
            let callbackGeneration = generation
            Task { @MainActor in callback(callbackGeneration) }
        }

        func audioPlayer(
            _ audioPlayer: AudioPlayer,
            decodingAborted decoder: any PCMDecoding,
            error: any Error,
            framesRendered: AVAudioFramePosition
        ) {
            guard let callback = owner?.onFailure else { return }
            let callbackGeneration = generation
            let message = error.localizedDescription
            Task { @MainActor in callback(callbackGeneration, message) }
        }

        func audioPlayer(_ audioPlayer: AudioPlayer, encounteredError error: any Error) {
            guard let callback = owner?.onFailure else { return }
            let callbackGeneration = generation
            let message = error.localizedDescription
            Task { @MainActor in callback(callbackGeneration, message) }
        }
    }
}
#endif
