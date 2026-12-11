import Foundation
@testable import PrimuseKit

/// 剧本测试用的合成信号（22050 Hz 单声道，确定性）和直接搭出来的剧本。
struct SongScriptSynthesizer {
    static let rate = 22_050.0
    private(set) var samples: [Float]
    private var noiseState: UInt64 = 0x9E37_79B9_7F4A_7C15
    private static let sineTable: [Float] = (0..<4096).map { Float(sin(2 * Double.pi * Double($0) / 4096)) }

    init(seconds: Double) {
        samples = [Float](repeating: 0, count: Int(seconds * Self.rate))
    }

    var duration: Double { Double(samples.count) / Self.rate }

    private mutating func noise() -> Float {
        noiseState ^= noiseState >> 12
        noiseState ^= noiseState << 25
        noiseState ^= noiseState >> 27
        let value = noiseState &* 0x2545_F491_4F6C_DD1D
        return Float(Double(value >> 11) / 9_007_199_254_740_992.0 * 2 - 1)
    }

    private mutating func add(_ shot: [Float], at time: Double, gain: Float) {
        let start = Int(time * Self.rate)
        guard start >= 0 else { return }
        for index in shot.indices where start + index < samples.count {
            samples[start + index] += shot[index] * gain
        }
    }

    /// 底鼓：从 110 Hz 滑到 50 Hz 的正弦，0.12 秒衰减，开头一个短促的点击。
    mutating func kick(at time: Double, gain: Float = 0.9) {
        var shot: [Float] = []
        var phase = 0.0
        for index in 0..<Int(0.18 * Self.rate) {
            let t = Double(index) / Self.rate
            let frequency = 50 + 60 * exp(-t / 0.03)
            phase += frequency / Self.rate
            let envelope = Float(exp(-t / 0.12))
            let click: Float = index < 40 ? 0.6 * Float(1 - Double(index) / 40) : 0
            shot.append(Self.sine(phase) * envelope + click)
        }
        add(shot, at: time, gain: gain)
    }

    /// 军鼓：200 Hz 的鼓身加白噪声，0.09 秒衰减。
    mutating func snare(at time: Double, gain: Float = 0.6) {
        var shot: [Float] = []
        for index in 0..<Int(0.15 * Self.rate) {
            let t = Double(index) / Self.rate
            let envelope = Float(exp(-t / 0.09))
            shot.append((0.5 * Self.sine(200 * t) + 0.8 * noise()) * envelope)
        }
        add(shot, at: time, gain: gain)
    }

    /// 踩镲：一阶差分的白噪声（只剩高频），0.03 秒衰减。
    mutating func hat(at time: Double, gain: Float = 0.25) {
        var shot: [Float] = []
        var previous: Float = 0
        for index in 0..<Int(0.05 * Self.rate) {
            let t = Double(index) / Self.rate
            let value = noise()
            shot.append((value - previous) * 0.5 * Float(exp(-t / 0.03)))
            previous = value
        }
        add(shot, at: time, gain: gain)
    }

    /// 持续的音（和弦、低音、铺底）：一组 MIDI 音高，`harmonics` 个泛音按 1/n 衰减。
    mutating func tone(_ notes: [Double], from start: Double, to end: Double, gain: Float, harmonics: Int = 1) {
        let first = max(0, Int(start * Self.rate))
        let last = min(samples.count, Int(end * Self.rate))
        guard first < last else { return }
        let frequencies = notes.map { 440 * pow(2, ($0 - 69) / 12) }
        let fade = Int(0.01 * Self.rate)
        for index in first..<last {
            let t = Double(index) / Self.rate
            var value: Float = 0
            for frequency in frequencies {
                for harmonic in 1...max(1, harmonics) {
                    value += Self.sine(frequency * Double(harmonic) * t) / Float(harmonic)
                }
            }
            let edge = Float(min(1, Double(min(index - first, last - index)) / Double(fade)))
            samples[index] += value * gain * edge / Float(frequencies.count)
        }
    }

    /// 一整段鼓：`beats` 拍、拍速 `bpm`，按节型放底鼓、军鼓（拍内位置，0 是拍头）和八分踩镲。
    mutating func drums(
        from start: Double,
        bpm: Double,
        bars: Int,
        kicks: [Double],
        snares: [Double],
        hats: Bool,
        gain: Float = 1
    ) {
        let period = 60 / bpm
        for bar in 0..<bars {
            let barStart = start + Double(bar * 4) * period
            for position in kicks { kick(at: barStart + position * period, gain: 0.9 * gain) }
            for position in snares { snare(at: barStart + position * period, gain: 0.6 * gain) }
            if hats {
                for eighth in 0..<8 { hat(at: barStart + Double(eighth) * period / 2, gain: 0.25 * gain) }
            }
        }
    }

    mutating func append(_ other: SongScriptSynthesizer) {
        samples += other.samples
    }

    private static func sine(_ cycles: Double) -> Float {
        let fraction = cycles - cycles.rounded(.down)
        return sineTable[min(Int(fraction * 4096), 4095)]
    }

    // MARK: 现成的曲子

    /// A-B-A-B：120 拍，每段 8 小节（16 秒），开头留 0.5 秒静音。A 是轻的纯音和弦加底鼓军鼓，
    /// B 是另一组和弦、亮音色、加踩镲、更响。
    static func verseChorusSong(sections: Int = 4) -> SongScriptSynthesizer {
        let bpm = 120.0
        let lead = 0.5
        let sectionSeconds = 16.0
        var song = SongScriptSynthesizer(seconds: lead + sectionSeconds * Double(sections) + 1)
        let verseChords: [[Double]] = [[60, 64, 67], [57, 60, 64], [53, 57, 60], [55, 59, 62]]
        let chorusChords: [[Double]] = [[65, 69, 72], [67, 71, 74], [64, 67, 71], [69, 72, 76]]
        for section in 0..<sections {
            let start = lead + Double(section) * sectionSeconds
            let isChorus = section % 2 == 1
            for bar in 0..<8 {
                let chords = isChorus ? chorusChords : verseChords
                let barStart = start + Double(bar) * 2
                song.tone(chords[bar % 4], from: barStart, to: barStart + 2, gain: isChorus ? 0.35 : 0.12,
                          harmonics: isChorus ? 6 : 1)
                song.tone([chords[bar % 4][0] - 24], from: barStart, to: barStart + 2, gain: isChorus ? 0.3 : 0.12)
            }
            song.drums(from: start, bpm: bpm, bars: 8, kicks: [0, 2], snares: [1, 3], hats: isChorus,
                       gain: isChorus ? 1 : 0.5)
        }
        return song
    }

    /// 174 拍鼓打贝斯：底鼓在 1 和 3（或 two-step 的 1 和 3 的后半拍），军鼓在 2 和 4，八分踩镲，
    /// 再垫上持续的 Reese 低音和铺底和弦。开头留 0.5 秒静音。
    static func drumAndBass(seconds: Double = 60, twoStep: Bool = false) -> SongScriptSynthesizer {
        let bpm = 174.0
        let lead = 0.5
        var song = SongScriptSynthesizer(seconds: lead + seconds)
        let bars = Int(seconds / (4 * 60 / bpm))
        song.drums(from: lead, bpm: bpm, bars: bars, kicks: twoStep ? [0, 2.5] : [0, 2], snares: [1, 3], hats: true)
        song.tone([33, 33.15, 32.9], from: lead, to: lead + seconds, gain: 0.25, harmonics: 4)
        song.tone([69, 72, 76], from: lead, to: lead + seconds, gain: 0.08, harmonics: 3)
        return song
    }

    /// 87 拍嘻哈：底鼓在 1、3 和 3 的后半拍，军鼓在 2 和 4，八分踩镲。
    static func hipHop(seconds: Double = 60) -> SongScriptSynthesizer {
        let bpm = 87.0
        let lead = 0.5
        var song = SongScriptSynthesizer(seconds: lead + seconds)
        let bars = Int(seconds / (4 * 60 / bpm))
        song.drums(from: lead, bpm: bpm, bars: bars, kicks: [0, 2, 2.5], snares: [1, 3], hats: true)
        song.tone([45, 48, 52], from: lead, to: lead + seconds, gain: 0.08, harmonics: 2)
        return song
    }

    /// 124 拍四踩：每拍底鼓，2、4 拍拍手（军鼓），反拍踩镲。
    static func fourOnTheFloor(seconds: Double = 60) -> SongScriptSynthesizer {
        let bpm = 124.0
        let lead = 0.5
        var song = SongScriptSynthesizer(seconds: lead + seconds)
        let bars = Int(seconds / (4 * 60 / bpm))
        song.drums(from: lead, bpm: bpm, bars: bars, kicks: [0, 1, 2, 3], snares: [1, 3], hats: true)
        song.tone([57, 60, 64], from: lead, to: lead + seconds, gain: 0.08, harmonics: 2)
        return song
    }
}

/// 直接搭出来的剧本：拍子从 `start` 起按 `bpm` 均匀排，段落按给的拍数一段接一段。
enum SongScriptFixtures {
    struct Section {
        var beats: Int
        var group: Int
        var kind: SongScriptSectionKind
        var energy: Double = 0.5
    }

    static func script(
        bpm: Double = 120,
        start: Double = 0,
        sections: [Section],
        climaxes: [SongScriptClimax] = [],
        cues: [[SongScriptSoundCue: Double]]? = nil
    ) -> SongScript {
        let total = sections.reduce(0) { $0 + $1.beats }
        let period = 60 / bpm
        let times = (0..<total).map { start + Double($0) * period }
        var segments: [SongScriptSegment] = []
        var cursor = 0
        var loudness: [UInt8] = []
        for (index, section) in sections.enumerated() {
            segments.append(SongScriptSegment(
                startBeat: cursor, endBeat: cursor + section.beats, group: section.group, kind: section.kind,
                energy: UInt8(section.energy * 255), energyRank: index, brightness: 128, onsetDensity: 64,
                pulseClarity: 200
            ))
            loudness += [UInt8](repeating: UInt8(section.energy * 255), count: section.beats)
            cursor += section.beats
        }
        var script = SongScript(
            startTime: start, endTime: start + Double(total) * period, tempo: bpm, tempoStability: 1,
            beatsReliable: true, beatsPerBar: 4, downbeatPhase: 0, beatTimes: times, loudness: loudness,
            segments: segments, climaxes: climaxes
        )
        if let cues {
            let width = SongScriptSoundCue.allCases.count
            var data = Data(count: sections.count * width)
            for (segment, values) in cues.enumerated() where segment < sections.count {
                for (cue, value) in values { data[segment * width + cue.rawValue] = UInt8(value * 255) }
            }
            script.cues = data
            script.cueVersion = SongScriptSoundCue.version
        }
        return script
    }

    static func timeline(_ script: SongScript, identity: String = "fixture") -> SongScriptTimeline {
        SongScriptTimeline(script: script, identity: identity)!
    }

    /// 前奏、主歌、副歌（高潮）、主歌、副歌（高潮）、尾奏，各 8 小节，120 拍。
    static func popSong(cues: [[SongScriptSoundCue: Double]]? = nil) -> SongScript {
        script(
            sections: [
                Section(beats: 32, group: 0, kind: .intro, energy: 0.2),
                Section(beats: 32, group: 1, kind: .verse, energy: 0.45),
                Section(beats: 32, group: 2, kind: .chorus, energy: 0.85),
                Section(beats: 32, group: 1, kind: .verse, energy: 0.45),
                Section(beats: 32, group: 2, kind: .chorus, energy: 0.9),
                Section(beats: 32, group: 3, kind: .outro, energy: 0.2),
            ],
            climaxes: [SongScriptClimax(segment: 2, buildStartBeat: 56), SongScriptClimax(segment: 4, buildStartBeat: 120)],
            cues: cues
        )
    }
}
