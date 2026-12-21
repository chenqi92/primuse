import AudioToolbox
import AVFoundation
import Foundation
import PrimuseKit
import Synchronization

/// Lock-free single-producer / single-consumer float ring. The render thread
/// writes, one analysis task reads; neither side ever blocks or allocates.
final class KaraokeSampleRing: @unchecked Sendable {
    let capacity: Int
    private let storage = Atomic<UnsafeMutablePointer<Float>?>(nil)
    /// Total samples ever written / read; indexes wrap by `capacity`.
    private let written = Atomic<Int>(0)
    private let consumed = Atomic<Int>(0)

    init(capacity: Int) {
        self.capacity = capacity
    }

    deinit {
        if let pointer = storage.load(ordering: .acquiring) {
            pointer.deinitialize(count: capacity)
            pointer.deallocate()
        }
    }

    /// Allocates the backing ring outside the real-time audio thread before
    /// karaoke/sing-along or a microphone tap starts producing samples.
    func prepareStorage() {
        guard storage.load(ordering: .acquiring) == nil else { return }
        let allocated = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        allocated.initialize(repeating: 0, count: capacity)
        let (exchanged, _) = storage.compareExchange(
            expected: nil,
            desired: allocated,
            ordering: .acquiringAndReleasing
        )
        if !exchanged {
            allocated.deinitialize(count: capacity)
            allocated.deallocate()
        }
    }

    /// Producer side. Overwrites the oldest samples when the reader lags.
    func write(_ samples: UnsafePointer<Float>, count: Int) {
        guard count > 0, let storage = storage.load(ordering: .acquiring) else { return }
        let start = written.load(ordering: .relaxed)
        for offset in 0..<count {
            storage[(start + offset) % capacity] = samples[offset]
        }
        written.store(start + count, ordering: .releasing)
    }

    /// Consumer side: copies the newest `count` samples into `destination`
    /// when at least that many arrived since the previous read. Older unread
    /// samples are skipped; analysis only cares about "now".
    func readLatest(_ count: Int, into destination: UnsafeMutablePointer<Float>) -> Bool {
        guard let storage = storage.load(ordering: .acquiring) else { return false }
        let end = written.load(ordering: .acquiring)
        let start = end - count
        guard count <= capacity, start >= 0, end > consumed.load(ordering: .relaxed) else { return false }
        for offset in 0..<count {
            destination[offset] = storage[(start + offset) % capacity]
        }
        // A producer lapping the reader mid-copy would tear the window.
        guard written.load(ordering: .acquiring) - start <= capacity else { return false }
        consumed.store(end, ordering: .relaxed)
        return true
    }

    func reset() {
        consumed.store(written.load(ordering: .relaxed), ordering: .relaxed)
    }

    /// Samples written so far; the absolute index of the next sample.
    var totalWritten: Int {
        written.load(ordering: .acquiring)
    }

    /// Copies contiguous microphone frames without advancing the scoring reader.
    func copy(_ range: Range<Int>, into destination: UnsafeMutablePointer<Float>) -> Bool {
        let end = totalWritten
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= end,
              end - range.lowerBound <= capacity,
              let storage = storage.load(ordering: .acquiring) else { return false }
        let offset = range.lowerBound % capacity
        let first = min(capacity - offset, range.count)
        destination.update(from: storage + offset, count: first)
        if first < range.count {
            (destination + first).update(from: storage, count: range.count - first)
        }
        return totalWritten - range.lowerBound <= capacity
    }

    /// The newest `count` samples and the absolute index just past them,
    /// without consuming anything.
    func latestWindow(_ count: Int) -> (samples: [Float], endIndex: Int)? {
        guard let storage = storage.load(ordering: .acquiring) else { return nil }
        let end = written.load(ordering: .acquiring)
        let start = end - count
        guard count <= capacity, start >= 0 else { return nil }
        var samples = [Float](repeating: 0, count: count)
        for offset in 0..<count {
            samples[offset] = storage[(start + offset) % capacity]
        }
        guard written.load(ordering: .acquiring) - start <= capacity else { return nil }
        return (samples, end)
    }
}

/// A pre-separated vocal stem at the playback graph's sample rate, as
/// 16-bit interleaved stereo. Immutable once built, so the render thread can
/// read it through a raw pointer.
final class KaraokeStemTrack: @unchecked Sendable {
    let frames: Int
    let sampleRate: Double
    let samples: UnsafeMutablePointer<Int16>
    let preview: KaraokeStemFile.Preview?
    let firstFrame: Int

    init(
        sampleRate: Double, frameCapacity: Int, preview: KaraokeStemFile.Preview? = nil,
        fill: (UnsafeMutableBufferPointer<Int16>) throws -> Int
    ) throws {
        self.preview = preview
        firstFrame = preview.map {
            Int((Double($0.range.lowerBound) * sampleRate / KaraokeDemucsLayout.standard.sampleRate).rounded())
        } ?? 0
        guard frameCapacity >= 0, frameCapacity <= Int.max / 2 else { throw CocoaError(.fileReadCorruptFile) }
        let storage = UnsafeMutablePointer<Int16>.allocate(capacity: max(1, frameCapacity * 2))
        do {
            let count = try fill(UnsafeMutableBufferPointer(start: storage, count: frameCapacity * 2))
            guard count >= 0, count <= frameCapacity else { throw CocoaError(.fileReadCorruptFile) }
            frames = count
            self.sampleRate = sampleRate
            samples = storage
        } catch {
            storage.deallocate()
            throw error
        }
    }

    init(left: [Float], right: [Float], sampleRate: Double) {
        precondition(left.count == right.count)
        preview = nil
        firstFrame = 0
        frames = left.count
        self.sampleRate = sampleRate
        samples = .allocate(capacity: max(1, frames * 2))
        for i in 0..<frames {
            samples[2 * i] = Int16(max(-32_768, min(32_767, (left[i] * 32_767).rounded())))
            samples[2 * i + 1] = Int16(max(-32_768, min(32_767, (right[i] * 32_767).rounded())))
        }
    }

    deinit {
        samples.deallocate()
    }

    /// Mono samples of `range` for alignment searches.
    func monoExcerpt(_ range: Range<Int>) -> [Float] {
        let scale: Float = 0.5 / 32_767
        return range.map { i in
            (Float(samples[2 * i]) + Float(samples[2 * i + 1])) * scale
        }
    }
}

/// Settings the main actor writes and the render thread reads, plus what the
/// render thread reports back. Shared across graph rebuilds.
final class KaraokeRenderControl: Sendable {
    enum StemBridge: UInt8, AtomicRepresentable { case off, untilAligned, singAlong }

    private let activeFlag = Atomic<Bool>(false)
    private let reductionBits = Atomic<UInt32>(Float(1).bitPattern)
    private let backingBits = Atomic<UInt32>(Float(1).bitPattern)
    private let stemScaleBits = Atomic<UInt32>(Float(1).bitPattern)
    private let stemFadeBits = Atomic<UInt32>(Float(0).bitPattern)
    private let capturesVocalFlag = Atomic<Bool>(false)
    private let bridgeMode = Atomic<StemBridge>(.off)
    private let effectivelyMonoFlag = Atomic<Bool>(false)
    private let processingFlag = Atomic<Bool>(false)
    private let discontinuityFlag = Atomic<Bool>(false)
    // The render thread must never pair the new buffer with the old bounds.
    // An odd revision means a swap is in progress. Never spin on this thread.
    private let revision = Atomic<Int>(0)
    private let previewOrigin = Atomic<Int>(-1)
    private let stemAddress = Atomic<UInt>(0)
    private let stemFrames = Atomic<Int>(0)
    /// Aligned windows of one song share an epoch. Seeks and track changes
    /// invalidate all offsets from the previous timeline.
    private let inputEpoch = Atomic<Int>(0)
    private let lockEpoch = Atomic<Int>(-1)
    private let lockDelta = Atomic<Int>(0)
    /// Mono copy of the playback input with absolute sample indices, for
    /// aligning the stem.
    let inputRing = KaraokeSampleRing(capacity: 1 << 17)
    /// Mono estimate of the removed lead vocal, for the reference melody.
    let vocalRing = KaraokeSampleRing(capacity: 1 << 16)

    var isActive: Bool {
        get { activeFlag.load(ordering: .relaxed) }
        set {
            if newValue {
                inputRing.prepareStorage()
                vocalRing.prepareStorage()
            }
            activeFlag.store(newValue, ordering: .relaxed)
        }
    }

    var backingGain: Float {
        get { Float(bitPattern: backingBits.load(ordering: .relaxed)) }
        set { backingBits.store(min(1, max(0, newValue)).bitPattern, ordering: .relaxed) }
    }

    /// 0 keeps the vocal, 1 removes it.
    var reduction: Float {
        get { Float(bitPattern: reductionBits.load(ordering: .relaxed)) }
        set { reductionBits.store(min(1, max(0, newValue)).bitPattern, ordering: .relaxed) }
    }

    /// 人声轨相对播放信号的比例:ReplayGain 在消除单元之前就调了整首的音量,人声轨是从原文件
    /// 分离的,要跟着缩放再减,否则减多(或减少)会留下一份反相的人声。1 = 原样。
    /// 只作用在减人声轨上;普通消除直接处理播放信号,用不着它。
    var stemScale: Float {
        get { Float(bitPattern: stemScaleBits.load(ordering: .relaxed)) }
        set {
            let clamped = newValue.isFinite ? min(4, max(0, newValue)) : 1
            stemScaleBits.store(clamped.bitPattern, ordering: .relaxed)
        }
    }

    /// 减人声轨的量变到新值用多久(秒)。0 是一个渲染块里变完:卡拉OK舞台要的是跟手
    /// (原唱带唱、对唱门控每 50 毫秒改一次)。伴唱是听歌,原唱慢慢淡出淡入。
    var stemFadeDuration: Float {
        get { Float(bitPattern: stemFadeBits.load(ordering: .relaxed)) }
        set {
            let clamped = newValue.isFinite ? min(5, max(0, newValue)) : 0
            stemFadeBits.store(clamped.bitPattern, ordering: .relaxed)
        }
    }

    var capturesVocal: Bool {
        get { capturesVocalFlag.load(ordering: .relaxed) }
        set {
            if newValue {
                vocalRing.prepareStorage()
            }
            capturesVocalFlag.store(newValue, ordering: .relaxed)
        }
    }

    var stemBridge: StemBridge {
        get { bridgeMode.load(ordering: .relaxed) }
        set { bridgeMode.store(newValue, ordering: .relaxed) }
    }

    /// The stage only needs a bridge until alignment. Sing-along also checks
    /// that the aligned samples actually attenuate the centre of the mix.
    var bridgesStem: Bool {
        get { stemBridge != .off }
        set { stemBridge = newValue ? .untilAligned : .off }
    }

    /// Reported by the render thread.
    var isEffectivelyMono: Bool { effectivelyMonoFlag.load(ordering: .relaxed) }
    var isProcessing: Bool { processingFlag.load(ordering: .relaxed) }

    /// The graph was flushed (seek, new song). The render thread restarts
    /// the reducer on its next cycle; resetting it here would race a render.
    func markDiscontinuity() {
        discontinuityFlag.store(true, ordering: .relaxed)
    }

    func takeDiscontinuity() -> Bool {
        discontinuityFlag.exchange(false, ordering: .relaxed)
    }

    // MARK: Stem

    /// Main actor: installs (or with nil removes) the stem to subtract.
    func installStem(_ track: KaraokeStemTrack?, keepingAlignment: Bool = false) {
        if track != nil {
            inputRing.prepareStorage()
            vocalRing.prepareStorage()
        }
        revision.add(1, ordering: .sequentiallyConsistent)
        if !keepingAlignment || track == nil { inputEpoch.add(1, ordering: .releasing) }
        if track == nil { backingGain = 1 }
        previewOrigin.store(track?.preview == nil ? -1 : track?.firstFrame ?? -1, ordering: .releasing)
        stemAddress.store(track.map { UInt(bitPattern: $0.samples) } ?? 0, ordering: .releasing)
        stemFrames.store(track?.frames ?? 0, ordering: .releasing)
        revision.add(1, ordering: .sequentiallyConsistent)
    }

    var currentEpoch: Int { inputEpoch.load(ordering: .acquiring) }

    /// Publishes an alignment: input sample `i` lines up with stem frame
    /// `i + delta`. Ignored by the render thread if the epoch moved on.
    func publishLock(delta: Int, epoch: Int) {
        lockDelta.store(delta, ordering: .relaxed)
        lockEpoch.store(epoch, ordering: .releasing)
    }

    var isStemLocked: Bool {
        stemFrames.load(ordering: .acquiring) > 0
            && lockEpoch.load(ordering: .acquiring) == inputEpoch.load(ordering: .acquiring)
    }

    var lockedDelta: Int? {
        isStemLocked ? lockDelta.load(ordering: .relaxed) : nil
    }

    /// Render thread: the stem to subtract right now, if any.
    struct RenderStem {
        var samples: UnsafePointer<Int16>
        var frames: Int
        var delta: Int?
        var isPreview: Bool
    }

    func renderStem() -> RenderStem? {
        let stamp = revision.load(ordering: .sequentiallyConsistent)
        // If a swap spans this render block the input ring will miss its
        // frames. Invalidate the old offset rather than applying it late.
        guard stamp & 1 == 0 else { advanceEpoch(); return nil }
        let origin = previewOrigin.load(ordering: .acquiring)
        let frames = stemFrames.load(ordering: .acquiring)
        guard frames > 0,
              let pointer = UnsafePointer<Int16>(bitPattern: stemAddress.load(ordering: .acquiring)) else {
            return nil
        }
        let epoch = inputEpoch.load(ordering: .acquiring)
        let delta = lockEpoch.load(ordering: .acquiring) == epoch ? lockDelta.load(ordering: .relaxed) : nil
        guard stamp == revision.load(ordering: .sequentiallyConsistent) else {
            advanceEpoch()
            return nil
        }
        return RenderStem(samples: pointer, frames: frames, delta: delta.map { $0 - max(0, origin) }, isPreview: origin >= 0)
    }

    fileprivate func advanceEpoch() {
        inputEpoch.add(1, ordering: .releasing)
    }

    func report(isEffectivelyMono: Bool, isProcessing: Bool) {
        effectivelyMonoFlag.store(isEffectivelyMono, ordering: .relaxed)
        processingFlag.store(isProcessing, ordering: .relaxed)
    }
}

/// In-process effect unit that runs `KaraokeVocalReducer` inside the
/// playback graph. It sits between the player mixer and the EQ so crossfades
/// and gapless transitions are processed as one stream.
final class KaraokeVocalReducerUnit: AUAudioUnit {
    static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: fourCharacterCode("kvrd"),
        componentManufacturer: fourCharacterCode("Prms"),
        // This in-process DSP only uses its supplied audio buffers. Without
        // this flag, macOS rejects it when the playback host is sandboxed.
        componentFlags: AudioComponentFlags.sandboxSafe.rawValue,
        componentFlagsMask: 0
    )

    private static let registration: Void = {
        AUAudioUnit.registerSubclass(
            KaraokeVocalReducerUnit.self,
            as: componentDescription,
            name: "Primuse: Karaoke Vocal Reducer",
            version: 1
        )
    }()

    /// Instantiates the unit synchronously for the graph being built.
    static func makeNode(control: KaraokeRenderControl) -> AVAudioUnitEffect? {
        _ = registration
        let node = AVAudioUnitEffect(audioComponentDescription: componentDescription)
        guard let unit = node.auAudioUnit as? KaraokeVocalReducerUnit else {
            plog("⚠️ Karaoke: vocal reducer unit did not instantiate in-process")
            return nil
        }
        unit.control = control
        return node
    }

    private static func fourCharacterCode(_ text: String) -> FourCharCode {
        text.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) }
    }

    /// Normalised correlation also locks onto a very faint copy of the mix.
    /// Check the effect of subtracting the aligned stem at program gain,
    /// independently of the two faders. Keep the offset for the next phrase.
    private struct StemAttenuation {
        private(set) var usesStem: Bool
        private var count = 0
        private var inputEnergy: Float = 0
        private var stemEnergy: Float = 0
        private var cross: Float = 0
        private var consecutive = 0

        init(usesStem: Bool = false) {
            self.usesStem = usesStem
        }

        mutating func observe(
            mono: UnsafePointer<Float>, vocal: UnsafePointer<Int16>, frames: Int,
            scale: Float, sampleRate: Double
        ) {
            let factor = scale * (0.5 / 32_767)
            for i in 0..<frames {
                let centre = mono[i]
                let voice = (Float(vocal[i * 2]) + Float(vocal[i * 2 + 1])) * factor
                inputEnergy += centre * centre
                stemEnergy += voice * voice
                cross += centre * voice
            }
            count += frames
            guard count >= Int(sampleRate * 0.1) else { return }
            // Energy lost by subtracting the stem: |mix|² - |mix - voice|².
            // A silent stem in a real instrumental break is not a failed
            // separation. Switch back only on sustained, correlated leakage.
            let removed = 2 * cross - stemEnergy
            let minimum = Float(KaraokeStemAligner.lockConfidence)
            let correlated = cross > 0 && cross * cross >= minimum * minimum * inputEnergy * stemEnergy
            let change = usesStem ? correlated && removed < inputEnergy * 0.03 : removed > inputEnergy * 0.10
            consecutive = change && inputEnergy > Float(count) * 1e-8 ? consecutive + 1 : 0
            if consecutive >= (usesStem ? 2 : 3) {
                usesStem.toggle()
                consecutive = 0
            }
            count = 0
            inputEnergy = 0
            stemEnergy = 0
            cross = 0
        }
    }

    /// Everything the render block touches, rebuilt per allocation.
    private final class RenderResources: @unchecked Sendable {
        let reducer: KaraokeVocalReducer?
        let control: KaraokeRenderControl
        let sampleRate: Double
        let scratch: UnsafeMutablePointer<Float>
        let vocal: UnsafeMutablePointer<Float>
        let mono: UnsafeMutablePointer<Float>
        let capacity: Int
        /// Last applied stem gain, ramped per block.
        var stemGain: Float = 0
        var backingGain: Float = 1
        var attenuation = StemAttenuation()

        init(
            reducer: KaraokeVocalReducer?,
            control: KaraokeRenderControl,
            sampleRate: Double,
            capacity: Int,
            channels: Int
        ) {
            self.reducer = reducer
            self.control = control
            self.sampleRate = sampleRate
            self.capacity = capacity
            scratch = .allocate(capacity: capacity * max(1, channels))
            scratch.initialize(repeating: 0, count: capacity * max(1, channels))
            vocal = .allocate(capacity: capacity)
            vocal.initialize(repeating: 0, count: capacity)
            mono = .allocate(capacity: capacity)
            mono.initialize(repeating: 0, count: capacity)
        }

        deinit {
            scratch.deallocate()
            vocal.deallocate()
            mono.deallocate()
        }
    }

    /// Box the render block reads; swapped only while render resources are
    /// (de)allocated, when the host guarantees no render is in flight.
    private final class ResourceSlot: @unchecked Sendable {
        var resources: RenderResources?
    }

    var control: KaraokeRenderControl?
    private let slot = ResourceSlot()
    private var inputBus: AUAudioUnitBus!
    private var outputBus: AUAudioUnitBus!
    private var inputBusArray: AUAudioUnitBusArray!
    private var outputBusArray: AUAudioUnitBusArray!

    override init(
        componentDescription: AudioComponentDescription,
        options: AudioComponentInstantiationOptions = []
    ) throws {
        try super.init(componentDescription: componentDescription, options: options)
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        inputBus = try AUAudioUnitBus(format: format)
        outputBus = try AUAudioUnitBus(format: format)
        inputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inputBus])
        outputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outputBus])
        maximumFramesToRender = 4_096
    }

    override var inputBusses: AUAudioUnitBusArray { inputBusArray }
    override var outputBusses: AUAudioUnitBusArray { outputBusArray }
    override var canProcessInPlace: Bool { true }

    override var latency: TimeInterval {
        guard let reducer = slot.resources?.reducer, control?.isActive == true else { return 0 }
        return Double(reducer.latencySamples) / reducer.sampleRate
    }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        let format = outputBus.format
        guard inputBus.format.channelCount == format.channelCount else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }
        let resolvedControl = control ?? {
            let created = KaraokeRenderControl()
            control = created
            return created
        }()
        // Only deinterleaved stereo can be split into left/right spectra;
        // anything else passes through untouched.
        let reducer = format.channelCount == 2 && !format.isInterleaved
            && format.commonFormat == .pcmFormatFloat32
            ? KaraokeVocalReducer(sampleRate: format.sampleRate)
            : nil
        slot.resources = RenderResources(
            reducer: reducer,
            control: resolvedControl,
            sampleRate: format.sampleRate,
            capacity: Int(maximumFramesToRender),
            channels: Int(format.channelCount)
        )
    }

    override func reset() {
        super.reset()
        control?.markDiscontinuity()
    }

    override func deallocateRenderResources() {
        slot.resources = nil
        super.deallocateRenderResources()
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let slot = self.slot
        return { _, timestamp, frameCount, _, outputData, _, pullInputBlock in
            guard let pullInputBlock else { return kAudioUnitErr_NoConnection }
            guard let resources = slot.resources else { return kAudioUnitErr_Uninitialized }
            let frames = Int(frameCount)
            guard frames <= resources.capacity else { return kAudioUnitErr_TooManyFramesToProcess }

            // Pull straight into the output buffers; give the host our own
            // memory for any channel it left without storage.
            let buffers = UnsafeMutableAudioBufferListPointer(outputData)
            let byteSize = UInt32(frames * MemoryLayout<Float>.stride)
            for index in 0..<buffers.count {
                if buffers[index].mData == nil {
                    buffers[index].mData = UnsafeMutableRawPointer(resources.scratch + index * resources.capacity)
                }
                buffers[index].mDataByteSize = byteSize
            }
            var pullFlags = AudioUnitRenderActionFlags()
            let status = pullInputBlock(&pullFlags, timestamp, frameCount, 0, outputData)
            guard status == noErr else { return status }

            guard let reducer = resources.reducer,
                  buffers.count == 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }
            let control = resources.control
            if control.takeDiscontinuity() {
                reducer.restartAfterDiscontinuity()
                control.vocalRing.reset()
                control.advanceEpoch()
            }

            let bridge = control.stemBridge
            if let stem = control.renderStem() {
                let startIndex = control.inputRing.totalWritten
                for i in 0..<frames {
                    resources.mono[i] = (left[i] + right[i]) * 0.5
                }
                control.inputRing.write(resources.mono, count: frames)
                let from = resources.stemGain
                let backingFrom = resources.backingGain
                let backing = (stem.delta != nil || bridge != .off) ? control.backingGain : 1
                let reduction = control.reduction
                let programGain = control.stemScale
                // B * mix + (V - B) * vocal. The stage always uses B = 1.
                let difference = reduction - (1 - backing)
                let requested: Float = stem.delta == nil ? 0 : difference * programGain
                var bridges = stem.delta == nil && bridge != .off
                var primeBridge = false
                if bridge == .singAlong, let delta = stem.delta {
                    let start = startIndex + delta
                    if start >= 0, start <= stem.frames - frames {
                        resources.attenuation.observe(
                            mono: resources.mono, vocal: stem.samples + 2 * start, frames: frames,
                            scale: programGain, sampleRate: resources.sampleRate
                        )
                        bridges = difference > 0 && !resources.attenuation.usesStem
                        // Prime the delay line before a stalled preview runs out.
                        primeBridge = stem.isPreview && difference > 0 && !bridges
                            && stem.frames - start - frames < Int(resources.sampleRate * 0.25)
                    } else {
                        resources.attenuation = StemAttenuation()
                        bridges = true
                    }
                } else {
                    // Keep a locked stage playing through a direct handoff to sing-along.
                    resources.attenuation = StemAttenuation(usesStem: stem.delta != nil)
                }
                let fade = control.stemFadeDuration
                let limit: Float = fade > 0 ? Float(Double(frames) / (Double(fade) * resources.sampleRate)) : .infinity
                let target = from + min(max(requested - from, -limit), limit)
                let backingTarget = backingFrom + min(max(backing - backingFrom, -limit), limit)
                resources.stemGain = target
                resources.backingGain = backingTarget
                let captures = control.capturesVocal
                if let delta = stem.delta, !bridges, frames > 0,
                   from != 0 || target != 0 || backingFrom != 1 || backingTarget != 1 || captures {
                    let scale: Float = 1 / 32_767
                    let step = (target - from) / Float(frames)
                    let backingStep = (backingTarget - backingFrom) / Float(frames)
                    let edge = stem.isPreview ? Float(1 / (resources.sampleRate * 0.04)) : 0
                    for i in 0..<frames {
                        let index = startIndex + i + delta
                        guard index >= 0, index < stem.frames else {
                            resources.vocal[i] = 0
                            continue
                        }
                        let stemLeft = Float(stem.samples[2 * index]) * scale
                        let stemRight = Float(stem.samples[2 * index + 1]) * scale
                        let wet = stem.isPreview ? min(1, Float(min(index, stem.frames - 1 - index)) * edge) : 1
                        let gain = (from + step * Float(i)) * wet
                        let mix = backingFrom + backingStep * Float(i)
                        left[i] = mix * left[i] - gain * stemLeft
                        right[i] = mix * right[i] - gain * stemRight
                        resources.vocal[i] = (stemLeft + stemRight) * 0.5
                    }
                    // The separated vocal is the cleanest melody reference.
                    if captures {
                        control.vocalRing.write(resources.vocal, count: frames)
                    }
                }
                if bridges || primeBridge || reducer.phase != .bypassed {
                    let capturesBridge = bridges && captures
                    reducer.process(
                        left: left,
                        right: right,
                        frameCount: frames,
                        isActive: bridges || primeBridge,
                        reduction: bridge == .singAlong && backing > 0 ? max(0, difference / backing) : reduction,
                        vocal: capturesBridge ? resources.vocal : nil
                    )
                    if bridges, frames > 0, (backingFrom != 1 || backingTarget != 1) {
                        let backingStep = (backingTarget - backingFrom) / Float(frames)
                        for i in 0..<frames {
                            let b = backingFrom + backingStep * Float(i)
                            left[i] *= b
                            right[i] *= b
                        }
                    }
                    if capturesBridge {
                        control.vocalRing.write(resources.vocal, count: frames)
                    }
                }
                control.report(isEffectivelyMono: false, isProcessing: stem.delta != nil || bridges)
                return noErr
            }
            resources.stemGain = 0
            resources.attenuation = StemAttenuation()

            let active = control.isActive || bridge == .singAlong
            if !active, reducer.phase == .bypassed {
                resources.backingGain = 1
                return noErr
            }
            let captures = control.capturesVocal
            reducer.process(
                left: left,
                right: right,
                frameCount: frames,
                isActive: active,
                reduction: control.reduction,
                vocal: captures ? resources.vocal : nil
            )
            let backingFrom = resources.backingGain
            let desiredBacking: Float = active ? control.backingGain : 1
            let fade = control.stemFadeDuration
            let limit: Float = fade > 0 ? Float(Double(frames) / (Double(fade) * resources.sampleRate)) : .infinity
            let backingTarget = backingFrom + min(max(desiredBacking - backingFrom, -limit), limit)
            resources.backingGain = backingTarget
            if frames > 0, (backingFrom != 1 || backingTarget != 1) {
                let backingStep = (backingTarget - backingFrom) / Float(frames)
                for i in 0..<frames {
                    let b = backingFrom + backingStep * Float(i)
                    left[i] *= b
                    right[i] *= b
                }
            }
            if captures {
                control.vocalRing.write(resources.vocal, count: frames)
            }
            control.report(
                isEffectivelyMono: reducer.isEffectivelyMono,
                isProcessing: reducer.phase != .bypassed
            )
            return noErr
        }
    }
}
