import AVFoundation
import Combine
import Foundation
import PrimuseKit
import Synchronization

/// Single producer on the input render thread, sampled by the network queue.
final class KaraokeInputCadence: Sendable {
    private let blocks = Atomic<Int>(0)
    private let largest = Atomic<Int>(0)

    var blockCount: Int { blocks.load(ordering: .relaxed) }
    var maximumFrames: Int { largest.load(ordering: .relaxed) }

    func observe(_ frames: Int) {
        blocks.store(blockCount + 1, ordering: .relaxed)
        if frames > maximumFrames { largest.store(frames, ordering: .relaxed) }
    }
}

/// Writes tapped buffers to a file off the main actor and remembers when the
/// first buffer arrived, which the mixdown needs to line the two takes up.
final class KaraokeTakeWriter: @unchecked Sendable {
    let url: URL
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var firstHostSeconds: Double?
    private var failed = false

    init(url: URL, format: AVAudioFormat) throws {
        self.url = url
        file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
    }

    func append(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        lock.lock()
        defer { lock.unlock() }
        guard let file, !failed, buffer.frameLength > 0 else { return }
        if firstHostSeconds == nil {
            let hostTime = time.isHostTimeValid ? time.hostTime : mach_absolute_time()
            firstHostSeconds = AVAudioTime.seconds(forHostTime: hostTime)
        }
        do {
            try file.write(from: buffer)
        } catch {
            failed = true
            plog("⚠️ Karaoke: take write failed: \(error.localizedDescription)")
        }
    }

    /// Closes the file; returns the host time of its first frame.
    func finish() -> Double? {
        lock.lock()
        defer { lock.unlock() }
        file = nil
        return failed ? nil : firstHostSeconds
    }
}

/// Tap closures must not be formed inside a `@MainActor` type: Core Audio
/// calls them on its own queue (see `AudioVisualizerTap`).
enum KaraokeTap {
    static func makeLiveInput(ring: KaraokeSampleRing, cadence: KaraokeInputCadence) -> AVAudioSinkNode {
        ring.prepareStorage()
        return AVAudioSinkNode { _, frames, input in
            let buffer = input.pointee.mBuffers
            if let data = buffer.mData, buffer.mNumberChannels == 1 {
                ring.write(data.assumingMemoryBound(to: Float.self), count: Int(frames))
                cadence.observe(Int(frames))
            }
            return noErr
        }
    }

    static func installRing(
        on node: AVAudioNode,
        format: AVAudioFormat,
        ring: KaraokeSampleRing
    ) throws {
        ring.prepareStorage()
        var error: NSError?
        guard PrimuseInstallNodeTap(node, 0, 1_024, format, { buffer, _ in
            guard let channel = buffer.floatChannelData?[0] else { return }
            ring.write(channel, count: Int(buffer.frameLength))
        }, &error) else {
            throw error ?? NSError(domain: "PrimuseAudioEngine", code: 2)
        }
    }

    static func installWriter(
        on node: AVAudioNode,
        format: AVAudioFormat,
        writer: KaraokeTakeWriter
    ) throws {
        var error: NSError?
        guard PrimuseInstallNodeTap(node, 0, 4_096, format, { buffer, time in
            writer.append(buffer, at: time)
        }, &error) else {
            throw error ?? NSError(domain: "PrimuseAudioEngine", code: 2)
        }
    }
}

/// The microphone side of karaoke: its own engine so the playback graph is
/// never rebuilt around an input. Input feeds a pitch ring (dry) and, through
/// a reverb, the optional headphone monitor and the recording take (wet).
@MainActor
final class KaraokeMicrophone {
    enum StartError: Error {
        case permissionDenied
        case noInput
    }

    /// Dry microphone samples for pitch analysis.
    let ring = KaraokeSampleRing(capacity: 1 << 16)
    private(set) var sampleRate: Double = 48_000
    private(set) var isRunning = false
    private(set) var usesLiveInput = false
    private(set) var inputCadence = KaraokeInputCadence()

    private var engine: AVAudioEngine?
    private var reverb: AVAudioUnitReverb?
    private var monitorMixer: AVAudioMixerNode?
    private var takeWriter: KaraokeTakeWriter?
    private var configurationObserver: NSObjectProtocol?
    private var engineGeneration: UInt = 0
    private var lastRecoveryAttempt: ContinuousClock.Instant?
    #if os(iOS)
    private var previousBufferDuration: TimeInterval?
    #endif

    /// Called when a hardware/session configuration change stops the microphone engine mid-take.
    var onRecordingInterrupted: (() -> Void)?

    var isEngineRunning: Bool {
        isRunning && engine?.isRunning == true
    }

    var monitorVolume: Float = 0 {
        didSet { monitorMixer?.outputVolume = monitorVolume }
    }

    var reverbMix: Float = 25 {
        didSet { reverb?.wetDryMix = reverbMix }
    }

    /// Microphone → delivery delay plus this engine's output delay.
    var inputLatency: TimeInterval {
        engine?.inputNode.presentationLatency ?? 0
    }

    /// Stereo float format at `inputFormat`'s hardware sample rate.
    /// Connecting `monitor` to `mainMixerNode` with `format: nil` defaults `monitor`'s
    /// output to 44.1 kHz, introducing a 48 kHz -> 44.1 kHz -> 48 kHz mismatch on iOS
    /// that leaves both the input pitch tap and the reverb recording tap without callbacks.
    static func monitorOutputFormat(for inputFormat: AVAudioFormat) -> AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: inputFormat.sampleRate, channels: 2)
            ?? inputFormat
    }

    /// Connects `input -> reverb -> monitor -> mainMixerNode` while preserving
    /// `inputFormat.sampleRate` across every node in the chain.
    static func connectLocalCaptureChain(
        input: AVAudioNode,
        reverb: AVAudioUnitReverb,
        monitor: AVAudioMixerNode,
        inputFormat: AVAudioFormat,
        in engine: AVAudioEngine
    ) throws {
        let monitorFormat = monitorOutputFormat(for: inputFormat)
        // The input node only connects in its hardware format.
        if inputFormat.channelCount > 2 {
            let downmix = AVAudioMixerNode()
            engine.attach(downmix)
            try AudioEngine.connect(input, to: downmix, format: inputFormat, in: engine)
            try AudioEngine.connect(downmix, to: reverb, format: monitorFormat, in: engine)
        } else {
            try AudioEngine.connect(input, to: reverb, format: inputFormat, in: engine)
        }
        do {
            try AudioEngine.connect(reverb, to: monitor, format: monitorFormat, in: engine)
        } catch {
            try AudioEngine.connect(reverb, to: monitor, format: inputFormat, in: engine)
        }
        // Keep the graph pulling the input at the hardware sample rate even when muted.
        try AudioEngine.connect(monitor, to: engine.mainMixerNode, format: monitorFormat, in: engine)
    }

    #if os(iOS)
    /// 音频引擎配置变了,在主线程上报是哪一个。系统在自己的线程上发通知,引擎可能正在释放,所以当场只取编号,
    /// 不把引擎带到主线程;`nonisolated` 是因为取编号的闭包就在系统的线程上跑。
    nonisolated static func engineConfigurationChanges() -> some Publisher<ObjectIdentifier, Never> {
        NotificationCenter.default.publisher(for: .AVAudioEngineConfigurationChange)
            .compactMap { ($0.object as? AVAudioEngine).map { ObjectIdentifier($0) } }
            .receive(on: DispatchQueue.main)
    }

    func remoteInputNeedsRestart(changedEngine: ObjectIdentifier?) -> Bool {
        guard usesLiveInput, let engine, changedEngine == nil || changedEngine == ObjectIdentifier(engine) else { return false }
        return !engine.isRunning || AVAudioSession.sharedInstance().sampleRate != sampleRate
            || engine.inputNode.outputFormat(forBus: 0).sampleRate != sampleRate
    }
    #endif

    static func requestPermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }

    func start(forRemoteStage: Bool = false) async throws {
        guard !isRunning else { return }
        guard await Self.requestPermission() else { throw StartError.permissionDenied }
        try Task.checkCancellation()
        try AudioSessionManager.shared.setMicrophoneCaptureActive(true)

        #if os(iOS)
        if forRemoteStage {
            let session = AVAudioSession.sharedInstance()
            let previous = session.preferredIOBufferDuration
            do {
                try session.setPreferredIOBufferDuration(0.005)
                previousBufferDuration = previous
            } catch {
                plog("Karaoke remote mic: using the current I/O buffer duration")
            }
        }
        defer {
            if !usesLiveInput { restoreBufferDuration() }
        }
        #endif

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            try? AudioSessionManager.shared.setMicrophoneCaptureActive(false)
            throw StartError.noInput
        }

        // A sink gets each hardware I/O cycle. A recording tap can batch
        // many cycles together, which is audible when singing through a TV.
        if forRemoteStage, inputFormat.commonFormat == .pcmFormatFloat32, !inputFormat.isInterleaved {
            inputCadence = KaraokeInputCadence()
            let sink = KaraokeTap.makeLiveInput(ring: ring, cadence: inputCadence)
            engine.attach(sink)
            do {
                try AudioEngine.connect(input, to: sink, format: inputFormat, in: engine)
                engine.prepare()
                try engine.start()
                self.engine = engine
                sampleRate = inputFormat.sampleRate
                usesLiveInput = true
                isRunning = true
                #if os(iOS)
                let session = AVAudioSession.sharedInstance()
                plog("Karaoke remote mic: input=\(Int(sampleRate))Hz hardwareInput=\(session.inputLatency * 1_000)ms ioBuffer=\(session.ioBufferDuration * 1_000)ms")
                #endif
                return
            } catch {
                engine.stop()
                engine.detach(sink)
                plog("Karaoke remote mic: low-latency input unavailable, using scoring tap: \(error.localizedDescription)")
            }
        }

        do {
            try startLocalCaptureEngine(using: engine, input: input, inputFormat: inputFormat)
        } catch {
            try? AudioSessionManager.shared.setMicrophoneCaptureActive(false)
            throw error
        }
        isRunning = true
    }

    private func startLocalCaptureEngine(
        using existingEngine: AVAudioEngine? = nil,
        input existingInput: AVAudioInputNode? = nil,
        inputFormat existingFormat: AVAudioFormat? = nil
    ) throws {
        let engine = existingEngine ?? AVAudioEngine()
        let input = existingInput ?? engine.inputNode
        let inputFormat = existingFormat ?? input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw StartError.noInput
        }

        let reverb = AVAudioUnitReverb()
        reverb.loadFactoryPreset(.mediumHall)
        reverb.wetDryMix = reverbMix
        let monitor = AVAudioMixerNode()
        engine.attach(reverb)
        engine.attach(monitor)
        try Self.connectLocalCaptureChain(
            input: input,
            reverb: reverb,
            monitor: monitor,
            inputFormat: inputFormat,
            in: engine
        )
        monitor.outputVolume = monitorVolume

        try KaraokeTap.installRing(on: input, format: inputFormat, ring: ring)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            _ = PrimuseRemoveNodeTap(input, 0)
            throw error
        }

        engineGeneration &+= 1
        let generation = engineGeneration
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleLocalConfigurationChange(generation: generation)
            }
        }
        self.engine = engine
        self.reverb = reverb
        monitorMixer = monitor
        sampleRate = inputFormat.sampleRate
    }

    private func tearDownLocalEngine() {
        if let observer = configurationObserver {
            NotificationCenter.default.removeObserver(observer)
            configurationObserver = nil
        }
        engineGeneration &+= 1
        if let engine {
            if !usesLiveInput { _ = PrimuseRemoveNodeTap(engine.inputNode, 0) }
            engine.stop()
        }
        engine = nil
        reverb = nil
        monitorMixer = nil
    }

    private func handleLocalConfigurationChange(generation: UInt) {
        guard isRunning, !usesLiveInput, engineGeneration == generation else { return }
        if takeWriter != nil {
            onRecordingInterrupted?()
            _ = finishTake()
        }
        _ = restartLocalCaptureIfNeeded(force: true)
    }

    /// Rebuilds and restarts the local capture engine if Core Audio stopped it
    /// (for example after an interruption or sample-rate/route reconfiguration).
    @discardableResult
    func restartLocalCaptureIfNeeded(force: Bool = false) -> Bool {
        guard isRunning, !usesLiveInput else { return isEngineRunning }
        if !force, engine?.isRunning == true { return true }
        let now = ContinuousClock.now
        if !force, let last = lastRecoveryAttempt, now - last < .seconds(1) {
            return false
        }
        lastRecoveryAttempt = now
        if takeWriter != nil {
            onRecordingInterrupted?()
            _ = finishTake()
        }
        tearDownLocalEngine()
        do {
            try AudioSessionManager.shared.requirePlaybackSession()
            try startLocalCaptureEngine()
            plog("🎤 Karaoke: restarted microphone engine at \(Int(sampleRate))Hz")
            return true
        } catch {
            plog("⚠️ Karaoke: microphone restart failed: \(error.localizedDescription)")
            return false
        }
    }

    func stop() {
        guard isRunning || engine != nil else { return }
        _ = finishTake()
        tearDownLocalEngine()
        isRunning = false
        usesLiveInput = false
        lastRecoveryAttempt = nil
        ring.reset()
        #if os(iOS)
        restoreBufferDuration()
        #endif
        do {
            try AudioSessionManager.shared.setMicrophoneCaptureActive(false)
        } catch {
            plog("⚠️ Karaoke: restoring playback session failed: \(error.localizedDescription)")
        }
    }

    #if os(iOS)
    private func restoreBufferDuration() {
        if let duration = previousBufferDuration {
            try? AVAudioSession.sharedInstance().setPreferredIOBufferDuration(duration)
            previousBufferDuration = nil
        }
    }
    #endif

    /// Starts writing the wet voice to `url`.
    func startTake(url: URL) throws {
        guard takeWriter == nil else { return }
        if !isEngineRunning, !restartLocalCaptureIfNeeded(force: true) {
            throw StartError.noInput
        }
        guard let reverb else { throw StartError.noInput }
        let format = reverb.outputFormat(forBus: 0)
        let writer = try KaraokeTakeWriter(url: url, format: format)
        try KaraokeTap.installWriter(on: reverb, format: format, writer: writer)
        takeWriter = writer
    }

    /// Stops the take; returns the file and the host time of its first frame.
    func finishTake() -> (url: URL, firstHostSeconds: Double)? {
        guard let writer = takeWriter else { return nil }
        if let reverb { _ = PrimuseRemoveNodeTap(reverb, 0) }
        takeWriter = nil
        guard let first = writer.finish() else { return nil }
        return (writer.url, first)
    }
}

/// Mixes the accompaniment take and the voice take into one shareable file.
enum KaraokeMixdown {
    private final class FileInput: @unchecked Sendable {
        let file: AVAudioFile
        let buffer: AVAudioPCMBuffer
        private(set) var failure: Error?

        init(file: AVAudioFile) throws {
            self.file = file
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8_192) else {
                throw MixError.unreadable
            }
            self.buffer = buffer
        }

        func next(_ requested: AVAudioPacketCount) -> AVAudioPCMBuffer? {
            let remaining = file.length - file.framePosition
            guard failure == nil, remaining > 0 else { return nil }
            let count = min(buffer.frameCapacity, requested, AVAudioFrameCount(min(remaining, 8_192)))
            do {
                try file.read(into: buffer, frameCount: count)
                return buffer.frameLength > 0 ? buffer : nil
            } catch {
                failure = error
                return nil
            }
        }
    }

    /// Streams a take file converted to `targetFormat` in bounded 8,192-frame chunks,
    /// avoiding full-take PCM allocations and multi-call converter truncation.
    private final class StreamingTakeReader: @unchecked Sendable {
        private let file: AVAudioFile
        private let input: FileInput?
        private let converter: AVAudioConverter?
        private let staging: AVAudioPCMBuffer
        private var stagingOffset = 0
        private var stagingCount = 0
        private var reachedEOF = false

        init(file: AVAudioFile, targetFormat: AVAudioFormat) throws {
            guard file.length > 0 else { throw MixError.unreadable }
            self.file = file
            guard let staging = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 8_192) else {
                throw MixError.unreadable
            }
            self.staging = staging
            let sourceFormat = file.processingFormat
            if sourceFormat.sampleRate == targetFormat.sampleRate,
               sourceFormat.channelCount == targetFormat.channelCount {
                self.input = nil
                self.converter = nil
            } else {
                guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
                    throw MixError.unreadable
                }
                converter.downmix = sourceFormat.channelCount > targetFormat.channelCount
                self.converter = converter
                self.input = try FileInput(file: file)
            }
        }

        func skip(frames toSkip: Int) throws {
            var remaining = toSkip
            while remaining > 0 {
                if stagingOffset < stagingCount {
                    let drop = min(remaining, stagingCount - stagingOffset)
                    stagingOffset += drop
                    remaining -= drop
                    continue
                }
                if reachedEOF { break }
                try refill()
            }
        }

        func read(frames requested: Int, into destination: AVAudioPCMBuffer) throws -> Int {
            guard requested > 0,
                  let destChannels = destination.floatChannelData else { return 0 }
            let limit = min(requested, Int(destination.frameCapacity))
            let channelCount = min(Int(destination.format.channelCount), Int(staging.format.channelCount))
            var copied = 0
            while copied < limit {
                if stagingOffset < stagingCount, let srcChannels = staging.floatChannelData {
                    let take = min(limit - copied, stagingCount - stagingOffset)
                    for channel in 0..<channelCount {
                        (destChannels[channel] + copied).update(from: srcChannels[channel] + stagingOffset, count: take)
                    }
                    stagingOffset += take
                    copied += take
                    continue
                }
                if reachedEOF { break }
                try refill()
            }
            destination.frameLength = AVAudioFrameCount(copied)
            return copied
        }

        private func refill() throws {
            guard let converter, let input else {
                let remaining = file.length - file.framePosition
                guard remaining > 0 else {
                    stagingOffset = 0
                    stagingCount = 0
                    reachedEOF = true
                    return
                }
                let count = AVAudioFrameCount(min(remaining, AVAudioFramePosition(staging.frameCapacity)))
                staging.frameLength = 0
                try file.read(into: staging, frameCount: count)
                stagingOffset = 0
                stagingCount = Int(staging.frameLength)
                if stagingCount == 0 { reachedEOF = true }
                return
            }

            var emptyPasses = 0
            while true {
                staging.frameLength = 0
                var conversionError: NSError?
                let status = converter.convert(to: staging, error: &conversionError) { requested, inputStatus in
                    let next = input.next(requested)
                    inputStatus.pointee = next == nil ? .endOfStream : .haveData
                    return next
                }
                if let failure = input.failure { throw failure }
                if status == .error { throw conversionError ?? MixError.unreadable }
                if staging.frameLength > 0 {
                    stagingOffset = 0
                    stagingCount = Int(staging.frameLength)
                    if status == .endOfStream { reachedEOF = true }
                    return
                }
                if status == .endOfStream {
                    stagingOffset = 0
                    stagingCount = 0
                    reachedEOF = true
                    return
                }
                emptyPasses += 1
                guard emptyPasses < 3 else { throw MixError.unreadable }
            }
        }
    }

    struct Take: Sendable {
        var url: URL
        var firstHostSeconds: Double
    }

    enum MixError: Error {
        case unreadable
    }

    static var recordingsDirectory: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Karaoke", isDirectory: true)
    }

    /// Runs off the main actor; files can be minutes long.
    nonisolated static func mix(
        accompaniment: Take,
        voice: Take,
        outputLatency: Double,
        inputLatency: Double,
        voiceGain: Float,
        destination: URL
    ) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try mixSynchronously(
                accompaniment: accompaniment,
                voice: voice,
                outputLatency: outputLatency,
                inputLatency: inputLatency,
                voiceGain: voiceGain,
                destination: destination
            )
        }.value
    }

    private nonisolated static func mixSynchronously(
        accompaniment: Take,
        voice: Take,
        outputLatency: Double,
        inputLatency: Double,
        voiceGain: Float,
        destination: URL
    ) throws -> URL {
        let accompanimentFile = try AVAudioFile(forReading: accompaniment.url)
        let voiceFile = try AVAudioFile(forReading: voice.url)
        let sourceFormat = accompanimentFile.processingFormat
        // AAC output must not inherit a DAC's high sample rate or channel layout.
        guard accompanimentFile.length > 0,
              voiceFile.length > 0,
              let format = AVAudioFormat(
                standardFormatWithSampleRate: sourceFormat.sampleRate == 44_100 ? 44_100 : 48_000,
                channels: min(2, sourceFormat.channelCount)
              ),
              let converter = AVAudioConverter(from: sourceFormat, to: format) else {
            throw MixError.unreadable
        }
        converter.downmix = sourceFormat.channelCount > format.channelCount
        let input = try FileInput(file: accompanimentFile)
        let voiceReader = try StreamingTakeReader(file: voiceFile, targetFormat: format)

        let lead = KaraokeRecordingAlignment.microphoneLeadFrames(
            accompanimentFirstHostSeconds: accompaniment.firstHostSeconds,
            microphoneFirstHostSeconds: voice.firstHostSeconds,
            outputLatency: outputLatency,
            inputLatency: inputLatency,
            sampleRate: format.sampleRate
        )
        if lead > 0 {
            try voiceReader.skip(frames: lead)
        }

        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: min(2, Int(format.channelCount)),
            AVEncoderBitRateKey: 192_000,
        ]
        let output = try AVAudioFile(
            forWriting: destination,
            settings: outputSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        defer { output.close() }

        let chunk: AVAudioFrameCount = 8_192
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk),
              let voiceBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else {
            throw MixError.unreadable
        }
        var frame = 0
        var emptyPasses = 0
        while true {
            buffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: buffer, error: &conversionError) { requested, inputStatus in
                let next = input.next(requested)
                inputStatus.pointee = next == nil ? .endOfStream : .haveData
                return next
            }
            if let failure = input.failure { throw failure }
            if status == .error { throw conversionError ?? MixError.unreadable }
            let count = Int(buffer.frameLength)
            if count == 0 {
                if status == .endOfStream { break }
                emptyPasses += 1
                guard emptyPasses < 3 else { throw MixError.unreadable }
                continue
            }
            emptyPasses = 0
            guard let channels = buffer.floatChannelData else { throw MixError.unreadable }
            let voiceStartInChunk = max(0, -lead - frame)
            let voiceRead: Int
            if voiceStartInChunk < count {
                voiceRead = try voiceReader.read(frames: count - voiceStartInChunk, into: voiceBuffer)
            } else {
                voiceRead = 0
            }
            let voiceChannels = voiceRead > 0 ? voiceBuffer.floatChannelData : nil
            for channel in 0..<Int(format.channelCount) {
                let voiceChannel = min(channel, Int(voiceBuffer.format.channelCount) - 1)
                let samples = channels[channel]
                let voiceSamples = voiceChannels?[voiceChannel]
                for index in 0..<count {
                    var value = samples[index]
                    let voiceOffset = index - voiceStartInChunk
                    if let voiceSamples, voiceOffset >= 0, voiceOffset < voiceRead {
                        value += voiceGain * voiceSamples[voiceOffset]
                    }
                    // Soft clip instead of wrapping when the two sum hot.
                    samples[index] = value / (1 + abs(value) * 0.25)
                }
            }
            try output.write(from: buffer)
            frame += count
            if status == .endOfStream { break }
        }
        return destination
    }
}
