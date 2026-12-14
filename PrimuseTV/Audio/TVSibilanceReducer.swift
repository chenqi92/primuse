#if os(tvOS)
import Foundation

/// A unity-peak bandpass supplies both the detector and the signal to subtract.
/// One envelope for all channels keeps the stereo image stable through a consonant.
final class TVSibilanceReducer {
    private struct State {
        var z1: Float = 0
        var z2: Float = 0
    }

    private let states: UnsafeMutablePointer<State>
    private let count: Int
    private let b0: Float
    private let a1: Float
    private let a2: Float
    private let attack: Float
    private let release: Float
    private var amount: Float = 0
    private var energy: Float = 0
    private var bandEnergy: Float = 0
    private var bandPeak: Float = 0
    private var running = false

    init(rate: Double, channels: Int) {
        count = channels
        states = .allocate(capacity: channels)
        states.initialize(repeating: State(), count: channels)
        let w = 2 * Double.pi * min(6_500, rate * 0.4) / rate
        let alpha = sin(w) / (2 * 2.2)
        b0 = Float(alpha / (1 + alpha))
        a1 = Float(-2 * cos(w) / (1 + alpha))
        a2 = Float((1 - alpha) / (1 + alpha))
        attack = Float(1 - exp(-1 / (rate * 0.003)))
        release = Float(1 - exp(-1 / (rate * 0.075)))
    }

    deinit {
        states.deinitialize(count: count)
        states.deallocate()
    }

    func reset() {
        for i in 0..<count { states[i] = State() }
        energy = 0
        bandEnergy = 0
        amount = 0
        running = false
    }

    func beginBlock(depth: Float) -> Bool {
        if depth > 0 || amount > 0.00001 {
            running = true
        } else if running {
            reset()
        }
        return running
    }

    @inline(__always) func filter(_ input: Float, channel i: Int) -> Float {
        let y = input * b0 + states[i].z1
        states[i].z1 = states[i].z2 - a1 * y
        states[i].z2 = -b0 * input - a2 * y
        bandPeak = i == 0 ? abs(y) : max(bandPeak, abs(y))
        return input - y * amount
    }

    @inline(__always) func update(peak: Float, depth: Float) {
        energy += attack * (peak * peak - energy)
        bandEnergy += attack * (bandPeak * bandPeak - bandEnergy)
        let fraction = bandEnergy / max(0.00001, energy)
        let target = depth * min(1, max(0, (fraction - 0.08) / 0.35))
        amount += (target > amount ? attack : release) * (target - amount)
    }
}
#endif
