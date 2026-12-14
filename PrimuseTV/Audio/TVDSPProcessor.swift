#if os(tvOS)
import AVFoundation
import MediaToolbox
import PrimuseKit

/// Registration and filter design run outside the render callback. Each decoder (including
/// both decks of a medley) has its own filter history and its own processing sample rate.
final class TVDSPControl: @unchecked Sendable {
    static let shared = TVDSPControl()

    private final class Entry {
        weak var processor: TVDSPProcessor?
        init(_ processor: TVDSPProcessor) { self.processor = processor }
    }

    private let lock = NSLock()
    private var profile = TVSoundProfile()
    private var reference: TVSoundProfile?
    private var entries: [Entry] = []

    func publish(_ profile: TVSoundProfile, matching reference: TVSoundProfile? = nil) {
        lock.withLock {
            guard self.profile != profile || self.reference != reference else { return }
            self.profile = profile
            self.reference = reference
            entries.removeAll { $0.processor == nil }
            for entry in entries { entry.processor?.apply(profile, matching: reference) }
        }
    }

    var displayRate: Double {
        lock.withLock { entries.reversed().lazy.compactMap { $0.processor?.rate }.first ?? 48_000 }
    }

    func register(_ processor: TVDSPProcessor) {
        lock.withLock {
            processor.apply(profile, matching: reference)
            entries.removeAll { $0.processor == nil }
            entries.append(Entry(processor))
        }
    }
}

final class TVDSPProcessor: @unchecked Sendable {
    private struct Dynamics {
        var enabled = false
        var threshold: Float = 0
        var limiter = false
        var deEss: Float = 0
    }

    private let mailbox = EQRenderMailbox()
    private let eq: EQRealtimeProcessor
    private let reducer: TVSibilanceReducer
    fileprivate let rate: Double
    private let channels: Int
    private let attack: Float
    private let release: Float
    private let interleaved: Bool
    private let lock = NSLock()
    private var pending = Dynamics()
    private var current = Dynamics()
    private var compression: Float = 1
    private var ceiling: Float = 1
    private var fadeRemaining = 0
    private var resetOnStart = true

    init?(format: AudioStreamBasicDescription, control: TVDSPControl = .shared) {
        let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32, format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              (1...8).contains(format.mChannelsPerFrame), (8_000...768_000).contains(format.mSampleRate),
              format.mBytesPerFrame == (planar ? 4 : format.mChannelsPerFrame * 4) else { return nil }
        rate = format.mSampleRate
        channels = Int(format.mChannelsPerFrame)
        interleaved = !planar
        reducer = TVSibilanceReducer(rate: rate, channels: channels)
        eq = EQRealtimeProcessor(mailbox: mailbox, sampleRate: rate, channels: channels)
        attack = Float(exp(-1 / (rate * 0.008)))
        release = Float(exp(-1 / (rate * 0.150)))
        control.register(self)
    }

    fileprivate func apply(_ profile: TVSoundProfile, matching reference: TVSoundProfile?) {
        let config = profile.audition(sampleRate: rate, against: reference)
        let enabled = (profile.enabled || reference != nil) && config != nil
        let next = Dynamics(enabled: enabled,
                            threshold: enabled && profile.enabled && profile.compressor ? Float(pow(10, profile.threshold / 20)) : 0,
                            limiter: enabled && profile.enabled && profile.limiter,
                            deEss: enabled && profile.enabled && rate > 13_000 ? Float(1 - pow(10, -profile.dynamicReductionDB / 20)) : 0)
        lock.withLock {
            mailbox.publish(config ?? .flat)
            pending = next
        }
    }

    func reset() { mailbox.requestReset() }

    /// Linked peak detection keeps channel balance intact. Use a 3:1 curve above the threshold
    /// and a separate fast peak ceiling. The dry path leaves every sample untouched.
    @discardableResult
    func process(_ buffers: UnsafeMutablePointer<AudioBufferList>, frames: Int, startOfStream: Bool = false) -> Bool {
        let wasEnabled = current.enabled
        if lock.try() {
            current = pending
            lock.unlock()
        }
        // A queued change can follow an in-flight 60 ms EQ transition.
        if wasEnabled && !current.enabled { fadeRemaining = Int(rate * 0.13) }
        if current.enabled { fadeRemaining = 0 }
        guard frames > 0, current.enabled || fadeRemaining > 0 else {
            resetOnStart = true
            return false
        }
        let list = UnsafeMutableAudioBufferListPointer(buffers)
        let stride = interleaved ? channels : 1
        guard list.count == (interleaved ? 1 : channels), frames <= Int(UInt32.max) / (stride * 4) else { return false }
        for buffer in list {
            guard buffer.mData != nil, buffer.mNumberChannels == stride,
                  Int(buffer.mDataByteSize) >= frames * stride * 4 else { return false }
        }
        let reset = startOfStream || resetOnStart
        if reset { compression = 1; ceiling = 1; reducer.reset() }
        let deEss = reducer.beginBlock(depth: current.deEss)
        resetOnStart = false
        eq.beginBlock(reset: reset)
        for frame in 0..<frames {
            var peak: Float = 0
            var inputPeak: Float = 0
            for channel in 0..<channels {
                let samples = list[interleaved ? 0 : channel].mData!.assumingMemoryBound(to: Float.self)
                let i = interleaved ? frame * channels + channel : frame
                var sample = eq.process(samples[i], channel: channel)
                if deEss {
                    inputPeak = max(inputPeak, abs(sample))
                    sample = reducer.filter(sample, channel: channel)
                }
                samples[i] = sample.isFinite ? sample : 0
                peak = max(peak, abs(samples[i]))
            }
            if deEss { reducer.update(peak: inputPeak, depth: current.deEss) }
            eq.endFrame()
            let target: Float = current.threshold > 0 && peak > current.threshold
                ? powf(current.threshold / peak, 2.0 / 3.0) : 1
            let recovery = current.enabled ? release : attack
            compression = target + (compression - target) * (target < compression ? attack : recovery)
            let compressed = peak * compression
            let limit: Float = current.limiter && compressed > 0.98 ? 0.98 / compressed : 1
            ceiling = min(limit, 1 + (ceiling - 1) * recovery)
            let gain = compression * ceiling
            if gain < 1 {
                for channel in 0..<channels {
                    let samples = list[interleaved ? 0 : channel].mData!.assumingMemoryBound(to: Float.self)
                    samples[interleaved ? frame * channels + channel : frame] *= gain
                }
            }
        }
        fadeRemaining = max(0, fadeRemaining - frames)
        return true
    }
}

// MARK: - AVPlayer

/// One tap per item. Gain and karaoke precede DSP so the spectrum reads the signal after effects.
/// The tap retains the context until its finalize callback.
final class TVAudioTapContext: @unchecked Sendable {
    let pipeline: TVRealtimeSpectrumPipeline
    let karaoke: TVKaraokeTapRenderer
    let replayGain: TVReplayGainRenderer

    let includeDSP: Bool
    var dsp: TVDSPProcessor?

    init(pipeline: TVRealtimeSpectrumPipeline, includeDSP: Bool, karaoke: TVKaraokeTapRenderer, replayGain: TVReplayGainRenderer) {
        self.pipeline = pipeline
        self.includeDSP = includeDSP
        self.karaoke = karaoke
        self.replayGain = replayGain
    }
}

enum TVAudioProcessingTapFactory {
    static func make(context: TVAudioTapContext) -> MTAudioProcessingTap? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(context).toOpaque(),
            init: { _, clientInfo, storageOut in
                storageOut.pointee = clientInfo
            },
            finalize: { tap in
                Unmanaged<TVAudioTapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, maxFrames, processingFormat in
                let context = Unmanaged<TVAudioTapContext>
                    .fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue()
                context.pipeline.configure(format: processingFormat.pointee)
                context.replayGain.configure(processingFormat.pointee)
                if context.includeDSP { context.dsp = TVDSPProcessor(format: processingFormat.pointee) }
                context.karaoke.configure(format: processingFormat.pointee, maxFrames: Int(maxFrames))
            },
            unprepare: { tap in
                Unmanaged<TVAudioTapContext>
                    .fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue()
                    .karaoke.unprepare()
            },
            process: { tap, frameCount, _, bufferList, frameCountOut, flagsOut in
                var timeRange = CMTimeRange()
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap,
                    frameCount,
                    bufferList,
                    flagsOut,
                    &timeRange,
                    frameCountOut
                )
                guard status == noErr, frameCountOut.pointee > 0 else { return }
                let context = Unmanaged<TVAudioTapContext>
                    .fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue()
                let start = timeRange.start
                context.replayGain.process(bufferList, frames: Int(frameCountOut.pointee))
                context.karaoke.process(
                    bufferList: bufferList,
                    frameCount: Int(frameCountOut.pointee),
                    startOfStream: flagsOut.pointee & kMTAudioProcessingTapFlag_StartOfStream != 0,
                    sourceTime: start.isValid && start.isNumeric ? start.seconds : nil
                )
                context.dsp?.process(bufferList, frames: Int(frameCountOut.pointee),
                                     startOfStream: flagsOut.pointee & kMTAudioProcessingTapFlag_StartOfStream != 0)
                context.pipeline.fill(from: bufferList, frameCount: frameCountOut.pointee)
            }
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects,
            &tap
        )
        guard status == noErr, let tap else {
            // No tap means no finalize: balance the retain here.
            Unmanaged<TVAudioTapContext>.fromOpaque(callbacks.clientInfo!).release()
            return nil
        }
        return tap
    }
}
#endif
