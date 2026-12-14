#if os(iOS) || os(macOS) || os(tvOS)
import Foundation

#if os(tvOS)
/// The TV target still runs on tvOS 17, before Synchronization.Atomic.
/// Never wait for the producer on the render thread. A missed update stays pending.
public final class EQRenderMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var configuration = EQRenderConfiguration.flat
    private var pending = false
    private var resetRequested = false
    private var target = 1.0
    private var lastGain = 1.0

    public init() {}

    public func publish(_ configuration: EQRenderConfiguration) {
        precondition(configuration.filters.count <= EQFilterChain.capacity)
        lock.withLock {
            self.configuration = configuration
            pending = true
        }
    }

    public func setProgramGain(_ gain: Double) {
        lock.withLock { target = gain.isFinite ? max(0, gain) : 1 }
    }

    public var programGain: Double { lock.withLock { target } }

    public func requestReset() { lock.withLock { resetRequested = true } }

    fileprivate func takeReset() -> Bool {
        guard lock.try() else { return false }
        defer { lock.unlock() }
        defer { resetRequested = false }
        return resetRequested
    }

    fileprivate func loadProgramGain() -> Double {
        if lock.try() {
            lastGain = target
            lock.unlock()
        }
        return lastGain
    }

    fileprivate func consume(into chain: EQFilterChain, includeCurrent: Bool = false) -> Bool {
        guard lock.try() else { return false }
        defer { lock.unlock() }
        guard pending || includeCurrent else { return false }
        pending = false
        configuration.filters.withUnsafeBufferPointer { filters in
            if let pointer = filters.baseAddress {
                chain.configure(coefficients: pointer, count: filters.count, gain: configuration.linearGain)
            } else {
                chain.count = 0
                chain.gain = configuration.linearGain
                chain.reset()
            }
        }
        return true
    }
}
#else
import Synchronization

/// Single control-thread producer and single audio-thread consumer. Three fixed slots transfer
/// ownership atomically; a producer can never overwrite the slot the audio thread is reading.
public final class EQRenderMailbox: @unchecked Sendable {
    private final class Slot {
        let coefficients = UnsafeMutablePointer<EQBiquad>.allocate(capacity: ParametricEQ.maximumFilters)
        var count = 0
        var gain = 1.0
        init() { coefficients.initialize(repeating: EQBiquad(), count: ParametricEQ.maximumFilters) }
        deinit { coefficients.deinitialize(count: ParametricEQ.maximumFilters); coefficients.deallocate() }
    }
    private let slots = [Slot(), Slot(), Slot()]
    private let middle = Atomic<Int>(1)
    private var writing = 2
    private var reading = 0
    private let resetRequested = Atomic<Bool>(false)
    private let programGainBits = Atomic<UInt64>(Double(1.0).bitPattern)

    public init() {}

    public func publish(_ configuration: EQRenderConfiguration) {
        precondition(configuration.filters.count <= ParametricEQ.maximumFilters)
        let slot = slots[writing]
        slot.count = configuration.filters.count
        slot.gain = configuration.linearGain
        for index in 0..<slot.count { slot.coefficients[index] = configuration.filters[index] }
        writing = middle.exchange(writing | 4, ordering: .acquiringAndReleasing) & 3
    }

    public func setProgramGain(_ gain: Double) {
        let sanitized = gain.isFinite ? max(0, gain) : 1.0
        programGainBits.store(sanitized.bitPattern, ordering: .releasing)
    }

    public var programGain: Double {
        Double(bitPattern: programGainBits.load(ordering: .acquiring))
    }

    public func requestReset() { resetRequested.store(true, ordering: .releasing) }

    fileprivate func takeReset() -> Bool { resetRequested.exchange(false, ordering: .acquiringAndReleasing) }

    fileprivate func loadProgramGain() -> Double {
        Double(bitPattern: programGainBits.load(ordering: .acquiring))
    }

    fileprivate func consume(into chain: EQFilterChain, includeCurrent: Bool = false) -> Bool {
        if middle.load(ordering: .acquiring) & 4 != 0 {
            reading = middle.exchange(reading, ordering: .acquiringAndReleasing) & 3
        } else if !includeCurrent { return false }
        let slot = slots[reading]
        chain.configure(coefficients: slot.coefficients, count: slot.count, gain: slot.gain)
        return true
    }
}

#endif

private final class EQFilterChain {
    #if os(tvOS)
    static let capacity = ParametricEQ.maximumFilters + PrimuseConstants.eqBandCount + TVTone.allCases.count
    #else
    static let capacity = ParametricEQ.maximumFilters
    #endif
    struct State { var z1 = 0.0; var z2 = 0.0 }
    let coefficients = UnsafeMutablePointer<EQBiquad>.allocate(capacity: EQFilterChain.capacity)
    let states: UnsafeMutablePointer<State>
    let channels: Int
    var count = 0
    var gain = 1.0

    init(channels: Int) {
        self.channels = channels
        coefficients.initialize(repeating: EQBiquad(), count: EQFilterChain.capacity)
        states = .allocate(capacity: channels * EQFilterChain.capacity)
        states.initialize(repeating: State(), count: channels * EQFilterChain.capacity)
    }

    deinit {
        coefficients.deinitialize(count: EQFilterChain.capacity); coefficients.deallocate()
        states.deinitialize(count: channels * EQFilterChain.capacity); states.deallocate()
    }

    func reset() {
        for i in 0..<(channels * EQFilterChain.capacity) { states[i] = State() }
    }

    func configure(coefficients input: UnsafePointer<EQBiquad>, count: Int, gain: Double) {
        self.count = count; self.gain = gain
        for i in 0..<count { coefficients[i] = input[i] }
        reset()
    }

    @inline(__always) func process(_ input: Double, channel: Int) -> Double {
        var x = input * gain
        for i in 0..<count {
            let c = coefficients[i]
            let index = channel * EQFilterChain.capacity + i
            let y = c.b0 * x + states[index].z1
            states[index].z1 = c.b1 * x - c.a1 * y + states[index].z2
            states[index].z2 = c.b2 * x - c.a2 * y
            x = y
        }
        if !x.isFinite { reset(); return 0 }
        return x
    }
}

/// Allocate before starting audio; process is allocation-free and owns all mutable filter state.
public final class EQRealtimeProcessor {
    private let mailbox: EQRenderMailbox
    private var active: EQFilterChain
    private var incoming: EQFilterChain
    private let warmupFrames: Int
    private let fadeFrames: Int
    private let gainRampFrames: Int
    private var transitionFrame: Int?
    private var initialized = false
    private var currentProgramGain = 1.0
    private var programGainStart = 1.0
    private var programGainTarget = 1.0
    private var programGainStep = 0
    public let channels: Int

    public init(mailbox: EQRenderMailbox, sampleRate: Double, channels: Int) {
        self.mailbox = mailbox; self.channels = channels
        active = EQFilterChain(channels: channels)
        incoming = EQFilterChain(channels: channels)
        warmupFrames = max(1, Int(sampleRate * 0.02))
        fadeFrames = max(1, Int(sampleRate * 0.04))
        gainRampFrames = max(1, Int(sampleRate * 0.01))
    }

    public func beginBlock(reset: Bool = false) {
        let targetGain = mailbox.loadProgramGain()
        if mailbox.takeReset() || reset {
            active.reset()
            incoming.reset()
            currentProgramGain = targetGain
            programGainStart = targetGain
            programGainTarget = targetGain
            programGainStep = 0
        }
        if !initialized {
            _ = mailbox.consume(into: active, includeCurrent: true)
            currentProgramGain = targetGain
            programGainStart = targetGain
            programGainTarget = targetGain
            programGainStep = 0
            initialized = true
        } else {
            if transitionFrame == nil, mailbox.consume(into: incoming) {
                transitionFrame = 0
            }
            if abs(targetGain - programGainTarget) > 1e-9 {
                programGainStart = currentProgramGain
                programGainTarget = targetGain
                programGainStep = 0
            }
        }
    }

    /// Call for every channel in a frame, followed by endFrame exactly once.
    @inline(__always) public func process(_ input: Float, channel: Int) -> Float {
        let x = (input.isFinite ? Double(input) : 0) * currentProgramGain
        let old = active.process(x, channel: channel)
        guard let frame = transitionFrame else { return Float(old) }
        let new = incoming.process(x, channel: channel)
        let t = min(1, max(0, Double(frame - warmupFrames) / Double(fadeFrames)))
        return Float(old * (1 - t) + new * t)
    }

    @inline(__always) public func endFrame() {
        if currentProgramGain != programGainTarget {
            programGainStep += 1
            if programGainStep >= gainRampFrames {
                currentProgramGain = programGainTarget
            } else {
                let t = Double(programGainStep) / Double(gainRampFrames)
                currentProgramGain = programGainStart + (programGainTarget - programGainStart) * t
            }
        }
        guard let frame = transitionFrame else { return }
        if frame >= warmupFrames + fadeFrames {
            swap(&active, &incoming)
            transitionFrame = nil
        } else { transitionFrame = frame + 1 }
    }
}
#endif
