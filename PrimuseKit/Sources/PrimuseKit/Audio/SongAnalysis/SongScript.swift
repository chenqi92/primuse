import Foundation

// 一首歌的「剧本」：播放前（或刚开始播时）把整首歌离线分析一遍得到的结构，给全屏效果、以后也给触感用。
// 时间一律是「歌曲时间」：CUE 分轨从分轨起点算 0，设了播放时间段的歌照样按整首的时间轴（和播放器、歌词同一个口径）。
// 存盘时拍时间压成 UInt32 毫秒、每拍响度压成 UInt8，一首 4 分钟的歌约 4–6 KB。

/// 段落类型。判断规则见 `SongScriptSectionLabeler`。
public enum SongScriptSectionKind: String, Codable, Sendable, CaseIterable {
    case intro
    case verse
    case chorus
    case bridge
    /// 安静段：前后都更响，起音也稀。
    case breakdown
    /// 蓄力之后能量突然跳高、低频很重的那种副歌。
    case drop
    case outro

    /// 副歌一类（副歌与 drop）。
    public var isHook: Bool { self == .chorus || self == .drop }
}

/// 调式。可信度低时不给。
public enum SongScriptMode: String, Codable, Sendable {
    case major
    case minor
}

/// 一个段落。起点一定是强拍（第一段除外，它从第一拍开始）。
public struct SongScriptSegment: Codable, Sendable, Equatable {
    public var startBeat: Int
    /// 不含。
    public var endBeat: Int
    /// 重复组，按首次出现的顺序编号；同一组的段落听起来是同一段音乐。
    public var group: Int
    public var kind: SongScriptSectionKind
    /// 段内每拍响度分位的平均（0…255）。
    public var energy: UInt8
    /// 按能量从高到低排第几，0 是最响的一段。
    public var energyRank: Int
    /// 频谱重心在整首各拍里的分位（0…255）。
    public var brightness: UInt8
    /// 每拍几个起音 × 32，封顶 255。
    public var onsetDensity: UInt8
    /// 拍点上的起音比全段平均强多少（0…255）：鼓点清楚的段高，散板、铺底的段低。
    public var pulseClarity: UInt8
    public var mode: SongScriptMode?

    public init(
        startBeat: Int,
        endBeat: Int,
        group: Int,
        kind: SongScriptSectionKind,
        energy: UInt8,
        energyRank: Int,
        brightness: UInt8,
        onsetDensity: UInt8,
        pulseClarity: UInt8,
        mode: SongScriptMode? = nil
    ) {
        self.startBeat = startBeat
        self.endBeat = endBeat
        self.group = group
        self.kind = kind
        self.energy = energy
        self.energyRank = energyRank
        self.brightness = brightness
        self.onsetDensity = onsetDensity
        self.pulseClarity = pulseClarity
        self.mode = mode
    }

    public var beatCount: Int { max(0, endBeat - startBeat) }
    public var energyLevel: Double { Double(energy) / 255 }
    public var brightnessLevel: Double { Double(brightness) / 255 }
    public var clarityLevel: Double { Double(pulseClarity) / 255 }
    /// 每拍几个起音。
    public var onsetsPerBeat: Double { Double(onsetDensity) / 32 }
}

/// 一次高潮：哪一段，蓄力从哪一拍开始。
public struct SongScriptClimax: Codable, Sendable, Equatable {
    public var segment: Int
    public var buildStartBeat: Int

    public init(segment: Int, buildStartBeat: Int) {
        self.segment = segment
        self.buildStartBeat = buildStartBeat
    }
}

public struct SongScript: Codable, Sendable, Equatable {
    /// 格式或算法一变就加一，旧缓存整个作废。
    public static let formatVersion = 1

    public var version: Int
    /// 分析的区间（歌曲时间）。没设播放时间段时从 0 开始。
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    /// 整首的拍速（每分钟几拍）。
    public var tempo: Double
    /// 拍间隔有多整齐，0…1。
    public var tempoStability: Double
    /// 拍子清不清楚：散板、氛围乐为 false，这时拍子交回实时节拍钟，只用段落与响度。
    public var beatsReliable: Bool
    /// 4，少数是 3。
    public var beatsPerBar: Int
    /// 第几拍是第一个强拍（0…beatsPerBar-1）。
    public var downbeatPhase: Int
    /// 每拍的时间，UInt32 毫秒，小端。
    public var beats: Data
    /// 每拍响度在整首里的分位，UInt8。
    public var loudness: Data
    public var segments: [SongScriptSegment]
    public var climaxes: [SongScriptClimax]
    /// 声音标签的类别表版本；0 表示没有标签。
    public var cueVersion: Int
    /// 段数 × `SongScriptSoundCue.allCases.count` 个 UInt8 置信度。识别不可用时为 nil。
    public var cues: Data?

    public init(
        startTime: TimeInterval,
        endTime: TimeInterval,
        tempo: Double,
        tempoStability: Double,
        beatsReliable: Bool,
        beatsPerBar: Int,
        downbeatPhase: Int,
        beatTimes: [Double],
        loudness: [UInt8],
        segments: [SongScriptSegment],
        climaxes: [SongScriptClimax]
    ) {
        version = Self.formatVersion
        self.startTime = startTime
        self.endTime = endTime
        self.tempo = tempo
        self.tempoStability = tempoStability
        self.beatsReliable = beatsReliable
        self.beatsPerBar = beatsPerBar
        self.downbeatPhase = downbeatPhase
        beats = Self.pack(milliseconds: beatTimes)
        self.loudness = Data(loudness)
        self.segments = segments
        self.climaxes = climaxes
        cueVersion = 0
        cues = nil
    }

    public var beatCount: Int { beats.count / 4 }

    /// 解包出的每拍时间（秒）。
    public var beatTimes: [Double] {
        var result: [Double] = []
        result.reserveCapacity(beatCount)
        beats.withUnsafeBytes { raw in
            for index in 0..<(raw.count / 4) {
                let value = raw.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)
                result.append(Double(UInt32(littleEndian: value)) / 1000)
            }
        }
        return result
    }

    /// 每拍响度分位（0…1）。
    public var beatLoudness: [Float] {
        loudness.map { Float($0) / 255 }
    }

    /// 某一段的某个声音标签（0…1）；没有标签时为 nil。
    public func cue(_ cue: SongScriptSoundCue, segment: Int) -> Double? {
        guard cueVersion == SongScriptSoundCue.version, let cues else { return nil }
        let width = SongScriptSoundCue.allCases.count
        let offset = segment * width + cue.rawValue
        guard segment >= 0, segment < segments.count, offset < cues.count else { return nil }
        return Double(cues[cues.startIndex + offset]) / 255
    }

    /// 写进缓存用的二进制属性表。
    public func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    /// 读缓存：版本不对、内容自相矛盾都当作没有。
    public static func decoded(from data: Data) -> SongScript? {
        guard let script = try? PropertyListDecoder().decode(SongScript.self, from: data),
              script.version == formatVersion, script.isConsistent else { return nil }
        return script
    }

    var isConsistent: Bool {
        let count = beatCount
        guard beats.count % 4 == 0, loudness.count == count, count >= 2,
              beatsPerBar == 3 || beatsPerBar == 4, (0..<beatsPerBar).contains(downbeatPhase),
              tempo.isFinite, tempo > 0, !segments.isEmpty else { return false }
        var expected = 0
        for segment in segments {
            guard segment.startBeat == expected, segment.endBeat > segment.startBeat else { return false }
            expected = segment.endBeat
        }
        guard expected == count else { return false }
        return climaxes.allSatisfy { climax in
            segments.indices.contains(climax.segment) && climax.buildStartBeat <= segments[climax.segment].startBeat
                && climax.buildStartBeat >= 0
        }
    }

    static func pack(milliseconds times: [Double]) -> Data {
        var data = Data(capacity: times.count * 4)
        for time in times {
            let clamped = min(max(time, 0), Double(UInt32.max) / 1000)
            var value = UInt32((clamped * 1000).rounded()).littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        return data
    }
}
