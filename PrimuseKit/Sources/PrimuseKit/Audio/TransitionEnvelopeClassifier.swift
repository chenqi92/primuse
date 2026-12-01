import Foundation

/// Reads how a song ends and how it opens from a loudness envelope.
///
/// The envelope is one level per 20 ms block in dBFS (`frameDuration`), measured
/// by the probe off the main actor. Every detector errs towards `.ordinary` /
/// `nil`: an unclear envelope must never steer a transition, because the caller
/// then plays exactly the transition it always played.
public enum TransitionEnvelopeClassifier {
    public static let frameDuration: TimeInterval = 0.02
    /// The same floor the silence trimmer uses (`AudioSilenceStream`).
    public static let audibleFloorDB: Float = -50
    /// A level reported for a block with no signal at all.
    public static let silenceDB: Float = -120

    public enum TailKind: Equatable, Sendable {
        /// Nothing special: today's smart plan applies.
        case ordinary
        /// A gain ramp (or very slow decay) that ends in silence on its own.
        case fadeOut(length: TimeInterval)
        /// Ends abruptly while loud.
        case coldEnd
        /// A hit that rings out into silence.
        case ringOut(length: TimeInterval)
    }

    public struct TailCharacter: Equatable, Sendable {
        public var kind: TailKind
        /// Silence after the last audible block, up to the end of the data.
        public var trailingSilence: TimeInterval

        public init(kind: TailKind, trailingSilence: TimeInterval) {
            self.kind = kind
            self.trailingSilence = trailingSilence
        }
    }

    public enum OpeningKind: Equatable, Sendable {
        case immediate
        case rising
        case quiet
    }

    public struct HeadCharacter: Equatable, Sendable {
        public var kind: OpeningKind
        /// From the first audible block to the first 100 ms block within 6 dB
        /// of the song's level; 4 s and more are reported as 4.
        public var riseTime: TimeInterval

        public init(kind: OpeningKind, riseTime: TimeInterval) {
            self.kind = kind
            self.riseTime = riseTime
        }
    }

    private static let minimumAudibleFrames = 100
    private static let binFrames = 25

    // MARK: - Tail

    /// `envelope` ends where the decoded data ends. Nil: too little audio to say anything.
    public static func classifyTail(_ envelope: [Float]) -> TailCharacter? {
        guard envelope.count >= minimumAudibleFrames else { return nil }
        let level = medianOfThree(envelope)
        let audible = level.indices.filter { level[$0] > audibleFloorDB }
        guard audible.count >= minimumAudibleFrames, let end = audible.last else { return nil }
        let reference = percentile90(audible.map { level[$0] })
        let trailing = Double(level.count - 1 - end) * frameDuration
        func result(_ kind: TailKind) -> TailCharacter { TailCharacter(kind: kind, trailingSilence: trailing) }
        guard end >= binFrames else { return result(.ordinary) }
        let beforeEnd = level[end - binFrames]  // level 0.5 s before the audible end

        // A hit that rings out: a peak clearly above the song's level, then a
        // steady decay into silence. Before the fade test because a fade that
        // starts from a peak is the same shape.
        let windowStart = max(0, end - 300)
        var peak = windowStart
        for index in windowStart...end where level[index] > level[peak] { peak = index }
        let decay = Double(end - peak) * frameDuration
        if level[peak] >= reference + 3, decay >= 1.5, decay <= 6,
           beforeEnd <= reference - 20, isNonIncreasing(level, from: peak, to: end) {
            return result(.ringOut(length: decay))
        }

        // A fade-out: from the last block at the song's level down to the
        // audible end, over at least 3 s, in steps that keep going down.
        if let fadeStart = (0...end).last(where: { level[$0] >= reference - 3 }) {
            let length = Double(end - fadeStart) * frameDuration
            if length >= 3, beforeEnd <= reference - 20, isNonIncreasing(level, from: fadeStart, to: end) {
                return result(.fadeOut(length: length))
            }
        }

        // A cold end: still at the song's level 0.3 to 1 s before the end, and
        // from within 6 dB of that level to the floor in no more than 0.3 s.
        if end >= 50 {
            let before = mean(level[(end - 50)..<(end - 14)])
            if before >= reference - 6,
               let last = (0...end).last(where: { level[$0] >= before - 6 }),
               end + 1 - last <= 15 {
                return result(.coldEnd)
            }
        }
        return result(.ordinary)
    }

    // MARK: - Head

    /// `envelope` starts at the first sample of the file; leading silence is skipped here.
    public static func classifyHead(_ envelope: [Float]) -> HeadCharacter? {
        let level = medianOfThree(envelope)
        guard let first = level.firstIndex(where: { $0 > audibleFloorDB }) else { return nil }
        let window = Array(level[first..<min(level.count, first + 400)])
        let audible = window.filter { $0 > audibleFloorDB }
        guard audible.count >= 50 else { return nil }
        let reference = percentile90(audible)
        // 100 ms blocks: the power mean of five 20 ms blocks.
        var rise: TimeInterval?
        if window.count >= 5 {
            for start in 0...(window.count - 5) {
                let power = window[start..<(start + 5)].reduce(0.0) { $0 + pow(10, Double($1) / 10) } / 5
                if 10 * log10(power) >= Double(reference) - 6 {
                    rise = Double(start) * frameDuration
                    break
                }
            }
        }
        let firstThreeSeconds = window.prefix(150).sorted()
        let median = firstThreeSeconds[firstThreeSeconds.count / 2]
        guard let rise, rise <= 4, median > reference - 15 else {
            return HeadCharacter(kind: .quiet, riseTime: min(rise ?? 4, 4))
        }
        return HeadCharacter(kind: rise <= 0.3 ? .immediate : .rising, riseTime: rise)
    }

    // MARK: - Helpers

    static func medianOfThree(_ values: [Float]) -> [Float] {
        guard values.count > 2 else { return values }
        var result = values
        for index in 1..<(values.count - 1) {
            let a = values[index - 1], b = values[index], c = values[index + 1]
            result[index] = max(min(a, b), min(max(a, b), c))
        }
        return result
    }

    static func percentile90(_ values: [Float]) -> Float {
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(0.9 * Double(sorted.count - 1) + 0.5))]
    }

    private static func mean(_ values: ArraySlice<Float>) -> Float {
        values.reduce(0, +) / Float(max(1, values.count))
    }

    /// At least 90 % of the 0.5 s bins between the two blocks are no louder
    /// than the bin before them (0.5 dB of tolerance).
    private static func isNonIncreasing(_ level: [Float], from start: Int, to end: Int) -> Bool {
        let binCount = (end - start) / binFrames
        guard binCount >= 2 else { return false }
        let bins = (0..<binCount).map { mean(level[(start + $0 * binFrames)..<(start + ($0 + 1) * binFrames)]) }
        let steady = (1..<binCount).filter { bins[$0] <= bins[$0 - 1] + 0.5 }.count
        return Double(steady) / Double(binCount - 1) >= 0.9
    }
}
