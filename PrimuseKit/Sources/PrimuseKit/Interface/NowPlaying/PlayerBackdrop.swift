import Foundation

/// 原生播放页的背景用什么。全屏效果打开时以全屏效果为准，这里只管原生播放页。
public enum PlayerBackdropSource: String, CaseIterable, Codable, Sendable {
    /// 封面代表色组成的色场，默认来源。
    case coverAmbient
    /// 封面里挑出来的几个颜色化成几团柔和的光，随播放缓缓流动（#189）。只换色场的画法，不铺图片。
    /// 不认识这一档的旧版本按解码规则退回封面取色。
    case liquid
    /// 当前封面做一次模糊铺满。
    case coverBlur
    /// 专辑文件夹里 back / rear / inside 开头的图片。
    case albumBack
    /// 用户自己选的图片（iPhone 从相册选，Mac 从文件选，Apple TV 由扫码直传带过来）。
    case customImages
    /// 跟着正在播的声音动（#312）：在封面取色的色场上画一层频谱、波形或星尘。声音数据来自 App 自己的
    /// 音频引擎，Apple Music、电台和 MV 不经过它，这时只剩色场。不认识这一档的旧版本按解码规则退回封面取色。
    case visualizer

    public static let defaultValue = PlayerBackdropSource.coverAmbient

    /// 这一档会在色场上面再铺一张图。
    public var showsImage: Bool {
        switch self {
        case .coverAmbient, .liquid, .visualizer: return false
        case .coverBlur, .albumBack, .customImages: return true
        }
    }

    /// 轮播只对可能有多张图的来源有意义。
    public var supportsRotation: Bool {
        switch self {
        case .albumBack, .customImages: return true
        case .coverAmbient, .liquid, .coverBlur, .visualizer: return false
        }
    }
}

/// 「声音律动」背景画哪一种（#312）。
public enum PlayerVisualizerStyle: String, CaseIterable, Codable, Sendable {
    /// 底部一排频谱柱，低频在中间、高频往两边，带一道淡淡的倒影。
    case spectrum
    /// 横贯画面的几道波形线，起伏跟着各个频段。
    case waveform
    /// 从下往上飘的星尘，低频推大颗粒，整体响度定亮度。
    case stardust

    public static let defaultValue = PlayerVisualizerStyle.spectrum
}

/// 有多张图时怎么换。
public enum PlayerBackdropRotation: String, CaseIterable, Codable, Sendable {
    /// 一直用第一张。
    case fixed
    /// 每换一首歌换下一张。
    case perSong
    /// 按间隔定时换。
    case timed

    public static let defaultValue = PlayerBackdropRotation.fixed
}

public enum PlayerAmbientStyle: String, CaseIterable, Codable, Sendable {
    case mesh
    case classic

    public static let defaultValue = PlayerAmbientStyle.mesh
}

public enum PlayerBackdropMode: String, CaseIterable, Codable, Sendable {
    case music, audiobook, podcast, radio
}

public enum PlayerBackdropMotion: String, CaseIterable, Codable, Sendable {
    case flowing, bassPulse, flowingAndBass, still

    public var flows: Bool { self == .flowing || self == .flowingAndBass }
    public var pulses: Bool { self == .bassPulse || self == .flowingAndBass }
    public var titleKey: String { "player_backdrop_motion_" + rawValue }
}

/// 三端同步的那部分播放背景设置：来源、取色样式、轮播方式与间隔。自选图片本身和它们的列表
/// 都只留在本机（`customImagesStorageKey`），不同设备各选各的；没有图片的设备选了
/// 「我的图片」就照旧显示封面取色。
public struct PlayerBackdropSettings: Codable, Equatable, Sendable {
    public static let storageKey = "primuse.player.backdrop.v1"
    /// 本机自选图片的 id 列表（不进 iCloud）。
    public static let customImagesStorageKey = "primuse.player.backdrop.customImages.v1"
    /// 定时轮播的间隔档位。5/8/10 秒是后加的：旧版本读到这几档按 `normalizedInterval` 落到 15 秒，
    /// 只在它自己内存里，不回写。
    public static let intervalChoices = [5, 8, 10, 15, 30, 60, 300, 600]
    public static let defaultIntervalSeconds = 60
    public static let maximumCustomImages = 20

    public static let `default` = PlayerBackdropSettings()

    public var source: PlayerBackdropSource
    public var rotation: PlayerBackdropRotation
    public var intervalSeconds: Int
    /// 有声书深色(墨黑)版面也铺这个背景(#283)。默认关:有声书用自己的纯色底。
    public var appliesToAudiobooks: Bool
    /// 「声音律动」画哪一种。只在选了这一档时起作用,换回别的来源也记着。
    public var visualizerStyle: PlayerVisualizerStyle
    public var ambientStyle: PlayerAmbientStyle
    /// nil 时沿用旧版单独保存的鲜明 Mesh 开关。
    public var vividMesh: Bool?
    public var motion: PlayerBackdropMotion
    public var bassSensitivity: Double
    public var modeOverrides: [String: PlayerBackdropSettings]

    public init(
        source: PlayerBackdropSource = .defaultValue,
        rotation: PlayerBackdropRotation = .defaultValue,
        intervalSeconds: Int = PlayerBackdropSettings.defaultIntervalSeconds,
        appliesToAudiobooks: Bool = false,
        visualizerStyle: PlayerVisualizerStyle = .defaultValue,
        ambientStyle: PlayerAmbientStyle = .defaultValue,
        vividMesh: Bool? = nil,
        motion: PlayerBackdropMotion = .flowing,
        bassSensitivity: Double = 0.5,
        modeOverrides: [String: PlayerBackdropSettings] = [:]
    ) {
        self.source = source
        self.rotation = rotation
        self.intervalSeconds = Self.normalizedInterval(intervalSeconds)
        self.appliesToAudiobooks = appliesToAudiobooks
        self.visualizerStyle = visualizerStyle
        self.ambientStyle = ambientStyle
        self.vividMesh = vividMesh
        self.motion = motion
        self.bassSensitivity = Self.normalizedBassSensitivity(bassSensitivity)
        self.modeOverrides = modeOverrides.filter { PlayerBackdropMode(rawValue: $0.key) != nil }
            .mapValues { value in
                var value = value
                value.modeOverrides = [:]
                return value
            }
    }

    private enum CodingKeys: String, CodingKey {
        case source, rotation, intervalSeconds, appliesToAudiobooks, visualizerStyle, ambientStyle
        case vividMesh, motion, bassSensitivity, modeOverrides
    }

    /// 解码从不失败：不认识的取值（更新版本多出来的来源等）按默认处理，免得一台旧设备
    /// 读到新值就把整份设置当坏数据。
    public init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        let rawSource = (try? container?.decodeIfPresent(String.self, forKey: .source)) ?? nil
        let rawRotation = (try? container?.decodeIfPresent(String.self, forKey: .rotation)) ?? nil
        let interval = (try? container?.decodeIfPresent(Int.self, forKey: .intervalSeconds)) ?? nil
        let audiobooks = (try? container?.decodeIfPresent(Bool.self, forKey: .appliesToAudiobooks)) ?? nil
        let rawVisualizerStyle = (try? container?.decodeIfPresent(String.self, forKey: .visualizerStyle)) ?? nil
        let rawAmbientStyle = (try? container?.decodeIfPresent(String.self, forKey: .ambientStyle)) ?? nil
        self.init(
            source: rawSource.flatMap(PlayerBackdropSource.init(rawValue:)) ?? .defaultValue,
            rotation: rawRotation.flatMap(PlayerBackdropRotation.init(rawValue:)) ?? .defaultValue,
            intervalSeconds: interval ?? Self.defaultIntervalSeconds,
            appliesToAudiobooks: audiobooks ?? false,
            visualizerStyle: rawVisualizerStyle.flatMap(PlayerVisualizerStyle.init(rawValue:)) ?? .defaultValue,
            ambientStyle: rawAmbientStyle.flatMap(PlayerAmbientStyle.init(rawValue:)) ?? .defaultValue,
            vividMesh: (try? container?.decodeIfPresent(Bool.self, forKey: .vividMesh)) ?? nil,
            motion: ((try? container?.decodeIfPresent(String.self, forKey: .motion)) ?? nil)
                .flatMap(PlayerBackdropMotion.init(rawValue:)) ?? .flowing,
            bassSensitivity: (try? container?.decodeIfPresent(Double.self, forKey: .bassSensitivity)) ?? 0.5,
            modeOverrides: (try? container?.decodeIfPresent([String: PlayerBackdropSettings].self, forKey: .modeOverrides)) ?? [:]
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(source.rawValue, forKey: .source)
        try container.encode(rotation.rawValue, forKey: .rotation)
        try container.encode(intervalSeconds, forKey: .intervalSeconds)
        // 关着时不写这一项:没碰过它的设置编码出来和以前一样。
        if appliesToAudiobooks { try container.encode(true, forKey: .appliesToAudiobooks) }
        if visualizerStyle != .defaultValue {
            try container.encode(visualizerStyle.rawValue, forKey: .visualizerStyle)
        }
        try container.encode(ambientStyle.rawValue, forKey: .ambientStyle)
        try container.encodeIfPresent(vividMesh, forKey: .vividMesh)
        if motion != .flowing { try container.encode(motion.rawValue, forKey: .motion) }
        if bassSensitivity != 0.5 { try container.encode(bassSensitivity, forKey: .bassSensitivity) }
        if !modeOverrides.isEmpty { try container.encode(modeOverrides, forKey: .modeOverrides) }
    }

    public func resolved(for mode: PlayerBackdropMode?) -> PlayerBackdropSettings {
        var value = mode.flatMap { modeOverrides[$0.rawValue] } ?? self
        value.modeOverrides = [:]
        return value
    }

    public mutating func update(for mode: PlayerBackdropMode?, _ change: (inout PlayerBackdropSettings) -> Void) {
        guard let mode else { change(&self); return }
        var value = resolved(for: mode)
        change(&value)
        value.modeOverrides = [:]
        modeOverrides[mode.rawValue] = value
    }

    public static func normalizedBassSensitivity(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : 0.5
    }

    public static func decode(_ data: Data?) -> PlayerBackdropSettings {
        guard let data, !data.isEmpty,
              let settings = try? JSONDecoder().decode(PlayerBackdropSettings.self, from: data) else {
            return .default
        }
        return settings
    }

    public func encodedData() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(self)
    }

    /// 间隔只取几个固定档，别的值落到最近的一档（同样近取较短的）。
    public static func normalizedInterval(_ value: Int) -> Int {
        guard !intervalChoices.contains(value) else { return value }
        return intervalChoices.min { lhs, rhs in
            let left = abs(lhs - value)
            let right = abs(rhs - value)
            return left == right ? lhs < rhs : left < right
        } ?? defaultIntervalSeconds
    }

    /// 自选图片 id：64 位小写十六进制（内容哈希），去重、保序、限量。
    public static func sanitizedCustomImageIDs(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for id in ids where LibraryArtworkContentIDPolicy.isValid(id) && seen.insert(id).inserted {
            result.append(id)
            if result.count == maximumCustomImages { break }
        }
        return result
    }

    /// 实际生效的来源：选了「我的图片」而这台设备上一张都没有时，退回封面取色。
    public func effectiveSource(hasCustomImages: Bool) -> PlayerBackdropSource {
        source == .customImages && !hasCustomImages ? .coverAmbient : source
    }
}

/// 轮播走到第几张。换歌与定时器只推进计数，挑哪一张由图片张数决定，这样图片列表
/// 增删之后不会越界，也不用重置。
public struct PlayerBackdropRotationState: Equatable, Sendable {
    public private(set) var step: Int
    public private(set) var songKey: String?

    public init(step: Int = 0, songKey: String? = nil) {
        self.step = step
        self.songKey = songKey
    }

    /// 当前在播的歌（播放页没打开时由预备背景图的那层记下）。第一次记下时不算换歌；返回值表示要不要换图。
    public mutating func observeSong(_ key: String?, rotation: PlayerBackdropRotation) -> Bool {
        guard key != songKey else { return false }
        let hadSong = songKey != nil
        songKey = key
        guard rotation == .perSong, hadSong, key != nil else { return false }
        step &+= 1
        return true
    }

    /// 定时轮播到点。
    public mutating func timerFired(rotation: PlayerBackdropRotation) -> Bool {
        guard rotation == .timed else { return false }
        step &+= 1
        return true
    }

    public func index(count: Int, rotation: PlayerBackdropRotation) -> Int? {
        guard count > 0 else { return nil }
        guard rotation != .fixed else { return 0 }
        let wrapped = step % count
        return wrapped < 0 ? wrapped + count : wrapped
    }
}

/// 定时轮播到点时换不换。下一张还在准备（列封底目录、读原图、缩放解码）就先不换：换了会把
/// 正在取的那张作废，间隔调短以后，慢的音乐源上每张都取不完，画面一直停在旧图上。准备卡住
/// 太久（读取挂住）就不再等，照常往下换。计时本身从新图换上那一刻重新算（视图把当前图的
/// 编号放进计时任务的 id），每张图都能完整停够一个间隔。
/// 背景图换图(定时轮播、换歌)时的交叉溶解: 新图连同它自己的保护渐变整层淡入, 盖在上一张(连同
/// 上一张的渐变)上面, 淡完才拿掉上一张。不再两张一起半透明、中途露出底下的色场, 保护渐变也不会在
/// 一帧里跳到新图的深浅 —— 从亮图换到暗图时, 旧图失去压暗那一下很刺眼。
public enum PlayerBackdropTransitionPolicy {
    public static let dissolveSeconds: TimeInterval = 1.2
    /// 上一张解码图留多久: 淡入期间垫在下面, 淡完稍等再放, 平时只多占这一会儿。
    public static let previousFrameLifetimeSeconds: TimeInterval = dissolveSeconds + 0.8
}

public enum PlayerBackdropTimerPolicy {
    public static let maximumHoldSeconds: TimeInterval = 60

    /// `elapsed` 是当前这次准备已经用了多久，没有在准备时是 nil。
    public static func shouldAdvance(preparingFor elapsed: TimeInterval?) -> Bool {
        guard let elapsed else { return true }
        return elapsed >= maximumHoldSeconds
    }
}

/// 专辑封底认哪些文件：文件名以 back / rear / inside 开头的图片（`back.jpg`、
/// `Back Cover.png`、`rear-1.jpg`、`inside_2.jpg`），按 back、rear、inside 的顺序，
/// 同组按主文件名（数字按大小）排。`background.jpg`、`backup.png` 这类只是碰巧同前缀的
/// 不算：前缀后面紧跟字母时，只认 cover / side（`backcover`、`backside`）。
public enum AlbumBackArtworkPolicy {
    public static let namePrefixes = ["back", "rear", "inside"]
    private static let joinedSuffixes = ["cover", "side"]

    public static func isCandidate(_ fileName: String) -> Bool {
        prefixRank(of: fileName) != nil
    }

    /// 候选文件在 `names` 里的下标，好的在前；重复的文件名（大小写不同也算）只留第一个。
    public static func orderedCandidateIndices(names: [String]) -> [Int] {
        var seen = Set<String>()
        var ranked: [(index: Int, rank: Int, name: String)] = []
        for (index, name) in names.enumerated() {
            guard let rank = prefixRank(of: name),
                  seen.insert(name.lowercased()).inserted else { continue }
            ranked.append((index, rank, name))
        }
        func base(_ name: String) -> String {
            ((name as NSString).lastPathComponent as NSString).deletingPathExtension
        }
        ranked.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            // 比主名不比整名：`back.jpg` 排在 `back 2.jpg` 前面。
            let order = base(lhs.name).compare(base(rhs.name), options: [.caseInsensitive, .numeric])
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.index < rhs.index
        }
        return ranked.map(\.index)
    }

    /// 歌在分碟子文件夹（`CD1`、`Disc 2`、`disk-3`、`第2张`）里时，封底常放在上一层的
    /// 专辑文件夹，这时两层都找；返回要列的目录，先近后远。
    public static func searchDirectories(forSongDirectory directory: String) -> [String] {
        let trimmed = trimmedTrailingSlashes(directory)
        guard !trimmed.isEmpty else { return ["/"] }
        let name = (trimmed as NSString).lastPathComponent
        guard isDiscFolderName(name) else { return [trimmed] }
        let parent = (trimmed as NSString).deletingLastPathComponent
        guard !parent.isEmpty, parent != trimmed else { return [trimmed] }
        return [trimmed, parent]
    }

    public static func isDiscFolderName(_ name: String) -> Bool {
        DiscFolderPolicy.isDiscFolderName(name)
    }

    private static func prefixRank(of fileName: String) -> Int? {
        let name = (fileName as NSString).lastPathComponent
        let fileExtension = (name as NSString).pathExtension.lowercased()
        guard PrimuseConstants.supportedCoverExtensions.contains(fileExtension) else { return nil }
        let base = (name as NSString).deletingPathExtension
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        for (rank, prefix) in namePrefixes.enumerated() where base.hasPrefix(prefix) {
            let rest = base.dropFirst(prefix.count)
            guard let first = rest.first else { return rank }
            if !first.isLetter { return rank }
            if joinedSuffixes.contains(where: { rest.hasPrefix($0) }) { return rank }
        }
        return nil
    }

    private static func trimmedTrailingSlashes(_ path: String) -> String {
        var value = path
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }
}

/// 图上叠的那层保护色：深色外观压黑、浅色外观提白，让文字和控件始终看得清。
/// 「氛围强度」越高，图露得越多。
public struct PlayerBackdropScrim: Equatable, Sendable {
    public let topOpacity: Double
    public let middleOpacity: Double
    public let bottomOpacity: Double

    public init(topOpacity: Double, middleOpacity: Double, bottomOpacity: Double) {
        self.topOpacity = topOpacity
        self.middleOpacity = middleOpacity
        self.bottomOpacity = bottomOpacity
    }
}

public enum PlayerBackdropScrimPolicy {
    public static func scrim(
        isLight: Bool,
        strength: Double,
        usesIncreasedContrast: Bool,
        imageLuminance: Double? = nil
    ) -> PlayerBackdropScrim {
        let value = min(max(strength.isFinite ? strength : 0.7, 0), 1)
        let faint: PlayerBackdropScrim
        let vivid: PlayerBackdropScrim
        if isLight {
            faint = PlayerBackdropScrim(topOpacity: 0.66, middleOpacity: 0.72, bottomOpacity: 0.84)
            vivid = PlayerBackdropScrim(topOpacity: 0.30, middleOpacity: 0.38, bottomOpacity: 0.58)
        } else {
            faint = PlayerBackdropScrim(topOpacity: 0.58, middleOpacity: 0.64, bottomOpacity: 0.80)
            vivid = PlayerBackdropScrim(topOpacity: 0.20, middleOpacity: 0.28, bottomOpacity: 0.54)
        }
        let boost = usesIncreasedContrast ? 0.14 : 0
        func mix(_ a: Double, _ b: Double) -> Double {
            min(0.92, a + (b - a) * value + boost)
        }
        var top = mix(faint.topOpacity, vivid.topOpacity)
        var middle = mix(faint.middleOpacity, vivid.middleOpacity)
        var bottom = mix(faint.bottomOpacity, vivid.bottomOpacity)

        // 拿到背景图实际相对亮度时按明暗自适应:
        // 深色外观下,暗封面少叠黑罩避免一片漆黑,亮封面在底部控件区加强保护而保持中上部通透;
        // 浅色外观下相反,亮封面少叠白罩,暗封面加强白罩护深色字。
        if let rawLuminance = imageLuminance, rawLuminance.isFinite {
            let luma = min(max(rawLuminance, 0), 1)
            let floorTop = usesIncreasedContrast ? 0.16 : 0.06
            let floorMiddle = usesIncreasedContrast ? 0.22 : 0.10
            let floorBottom = usesIncreasedContrast ? 0.34 : 0.16
            if isLight {
                // luma 越低(暗封面)越需要白罩;luma 很高(亮封面)时减薄。
                let darkness = 1 - luma
                let factor = 0.52 + 0.62 * darkness
                let darkBoost = max(0, 0.42 - luma) * 0.45
                top = min(0.92, max(floorTop, top * factor + darkBoost * 0.5))
                middle = min(0.92, max(floorMiddle, middle * factor + darkBoost * 0.7))
                bottom = min(0.92, max(floorBottom, bottom * factor + darkBoost))
            } else {
                // 深色外观:基准点约 0.26;暗封面(luma < 0.12)大幅减薄黑罩,保留深邃原色;
                // 亮封面(luma > 0.35)重点保护底部控件和白字,顶部和中部保留柔和光感。
                let topFactor = 0.28 + 0.88 * pow(luma, 0.65)
                let midFactor = 0.32 + 0.88 * pow(luma, 0.62)
                let botFactor = 0.42 + 0.85 * pow(luma, 0.55)
                let brightBottomGuard = max(0, luma - 0.32) * 0.38
                top = min(0.92, max(floorTop, top * topFactor))
                middle = min(0.92, max(floorMiddle, middle * midFactor + brightBottomGuard * 0.4))
                bottom = min(0.92, max(floorBottom, bottom * botFactor + brightBottomGuard))
            }
        }

        return PlayerBackdropScrim(
            topOpacity: top,
            middleOpacity: middle,
            bottomOpacity: bottom
        )
    }
}

/// 播放页进度条、音量条与 AirPlay 图标的不透明度规范。
/// 保留安全下限与无障碍「增强对比度」保护，拖动时临时提亮以保持精确交互反馈。
public enum PlayerTrackOpacityPolicy {
    public static let minimumOpacity: Double = 0.35
    public static let increasedContrastMinimumOpacity: Double = 0.65
    public static let defaultOpacity: Double = 1.0
    public static let airPlayMinimumOpacity: Double = 0.40
    public static let airPlayDefaultOpacity: Double = 0.72

    public static func normalized(_ value: Double, minimum: Double = minimumOpacity, fallback: Double = defaultOpacity) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, minimum), 1)
    }

    public static func restingOpacity(stored: Double, usesIncreasedContrast: Bool) -> Double {
        let floor = usesIncreasedContrast ? increasedContrastMinimumOpacity : minimumOpacity
        return max(floor, normalized(stored))
    }

    public static func activeOpacity(stored: Double, usesIncreasedContrast: Bool) -> Double {
        let resting = restingOpacity(stored: stored, usesIncreasedContrast: usesIncreasedContrast)
        return min(1, max(resting + 0.28, 0.85))
    }

    /// 填充条调淡时，未播底轨也温和收淡一点，保持“已播段明显高于底轨”的层次。
    public static func trackOpacity(baseTrackOpacity: Double, fillOpacity: Double, usesIncreasedContrast: Bool) -> Double {
        guard !usesIncreasedContrast else { return baseTrackOpacity }
        let normalizedFill = normalized(fillOpacity)
        guard normalizedFill < 0.75 else { return baseTrackOpacity }
        let t = (normalizedFill - minimumOpacity) / (0.75 - minimumOpacity)
        let scale = 0.68 + 0.32 * min(max(t, 0), 1)
        return baseTrackOpacity * scale
    }

    public static func airPlayOpacity(stored: Double, usesIncreasedContrast: Bool) -> Double {
        let floor = usesIncreasedContrast ? increasedContrastMinimumOpacity : airPlayMinimumOpacity
        return max(floor, normalized(stored, minimum: airPlayMinimumOpacity, fallback: airPlayDefaultOpacity))
    }
}

/// 预缩与解码的像素上限。自选图片导入时缩到屏幕长边，显示时不再按原图解码。
public enum PlayerBackdropPixelPolicy {
    public static let minimumPixel = 1_280
    public static let maximumPixel = 3_200
    /// Apple TV 与扫码直传带过去的图：1080p 电视画面的长边。
    public static let televisionPixel = 1_920
    /// 封面模糊只需要很小的底图，放大后看不出差别。
    public static let blurSourcePixel = 480

    /// 屏幕（或窗口）像素长边，夹在上下限之间，再向上取到 256 的整数倍，免得窗口尺寸
    /// 每变一点就重做一次。
    public static func storagePixel(forDisplayLongSide pixels: Double) -> Int {
        guard pixels.isFinite, pixels > 0 else { return 2_880 }
        let clamped = min(max(pixels.rounded(.up).finiteInt(or: maximumPixel), minimumPixel), maximumPixel)
        let bucketed = (clamped + 255) / 256 * 256
        return min(bucketed, maximumPixel)
    }
}

/// 「声音律动」背景（#312）的几何：频段怎么摊到一排柱子上、波形线怎么起伏、星尘飘在哪。
/// 只算数，画法在 App 里（iPhone、iPad、Mac 共用）。频段都是 0…1，低频在前。
public enum PlayerVisualizerGeometry {
    /// 低、中、高三段的平均响度，0…1。
    public struct Registers: Equatable, Sendable {
        public var low: Double
        public var mid: Double
        public var high: Double

        public init(low: Double, mid: Double, high: Double) {
            self.low = low
            self.mid = mid
            self.high = high
        }

        public static let silent = Registers(low: 0, mid: 0, high: 0)

        /// 整体响度：低频分量重一些，鼓点更看得出来。
        public var energy: Double { clamp(low * 0.45 + mid * 0.35 + high * 0.20) }
    }

    /// 星尘里的一颗：位置 0…1（y 从上往下，可以略出画面上下沿），大小倍数，透明度倍数 0…1。
    public struct Mote: Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var size: Double
        public var alpha: Double
    }

    /// 一排柱子的根数：大约每 16pt 一根，窄屏至少 24 根，宽窗口最多 64 根。
    public static func barCount(forWidth width: Double) -> Int {
        guard width.isFinite, width > 0 else { return 24 }
        return min(max((width / 16).finiteInt(or: 64), 24), 64)
    }

    /// 把频段摊到 `count` 根柱子上：低频在中间，往两边是高频，左右对称；保留高潮与安静段落之间的真实动态对比。
    public static func barLevels(bands: [Double], count: Int) -> [Double] {
        guard count > 0 else { return [] }
        guard !bands.isEmpty else { return Array(repeating: 0, count: count) }
        return (0..<count).map { index in
            let x = count == 1 ? 0.5 : Double(index) / Double(count - 1)
            let folded = abs(x - 0.5) * 2
            let value = sample(bands, at: pow(folded, 1.08))
            return clamp(value * (0.95 + folded * 0.12))
        }
    }

    public static func registers(_ bands: [Double]) -> Registers {
        guard !bands.isEmpty else { return .silent }
        let lowEnd = max(1, bands.count / 6)
        let midEnd = max(lowEnd + 1, bands.count / 2)
        return Registers(
            low: mean(bands, 0..<min(lowEnd, bands.count)),
            mid: mean(bands, min(lowEnd, bands.count)..<min(midEnd, bands.count)),
            high: mean(bands, min(midEnd, bands.count)..<bands.count)
        )
    }

    /// 第 `line` 条波形线在横向位置 `x`（0…1）、时刻 `time`（秒）的纵向偏移，-1…1。低频推一层又宽又慢的起伏，
    /// 中频是中等的波，高频是细碎的抖动；安静时只剩一点呼吸。两端收拢到零，像从画面两边牵过来的一根弦。
    public static func waveOffset(x: Double, time: Double, line: Int, registers: Registers) -> Double {
        let position = clamp(x)
        let envelope = pow(sin(.pi * position), 0.8)
        let seed = Double(line)
        let twoPi = 2 * Double.pi
        let breathing = sin(twoPi * 1.5 * position + time * 0.5 + seed) * 0.05
        let low = sin(twoPi * (1.0 + 0.35 * seed) * position + time * (0.9 + 0.2 * seed) + seed * 1.7)
        let mid = sin(twoPi * (3.0 + 0.8 * seed) * position - time * (1.6 + 0.3 * seed) + seed * 2.9)
        let high = sin(twoPi * (9.0 + 2.0 * seed) * position + time * (3.1 + 0.5 * seed) + seed * 0.6)
        let value = breathing
            + low * clamp(registers.low) * 0.55
            + mid * clamp(registers.mid) * 0.32
            + high * clamp(registers.high) * 0.16
        return max(-1, min(1, envelope * value))
    }

    /// 星尘第 `index` 颗在时刻 `time`（秒）的样子：从画面底下往上飘，十来秒一趟，左右轻轻摆；
    /// 刚冒头和快到顶时淡掉。低频把颗粒推大。同一 index 每帧算出来一样，重画不闪。
    public static func mote(index: Int, time: Double, low: Double) -> Mote {
        let a = unit(index, salt: 41)
        let b = unit(index, salt: 42)
        let c = unit(index, salt: 43)
        let period = 9 + a * 10
        let phase = wrapped(time / period + b)
        let fadeIn = min(1, phase / 0.12)
        let fadeOut = min(1, (1 - phase) / 0.25)
        return Mote(
            x: c + 0.035 * sin(time * (0.4 + a * 0.5) + b * 2 * .pi),
            y: 1.05 - phase * 1.15,
            size: (0.6 + b * 1.6) * (1 + clamp(low) * 1.1),
            alpha: max(0, min(fadeIn, fadeOut))
        )
    }

    private static func sample(_ values: [Double], at position: Double) -> Double {
        guard values.count > 1 else { return clamp(values.first ?? 0) }
        let scaled = clamp(position) * Double(values.count - 1)
        let lower = min(Int(scaled.rounded(.down)), values.count - 1)
        let upper = min(lower + 1, values.count - 1)
        let fraction = scaled - Double(lower)
        return clamp(values[lower] + (values[upper] - values[lower]) * fraction)
    }

    private static func mean(_ values: [Double], _ range: Range<Int>) -> Double {
        guard !range.isEmpty else { return 0 }
        return clamp(values[range].reduce(0, +) / Double(range.count))
    }

    private static func unit(_ index: Int, salt: Int) -> Double {
        let value = sin(Double(index) * 12.9898 + Double(salt) * 78.233) * 43_758.5453
        return value - value.rounded(.down)
    }

    private static func wrapped(_ value: Double) -> Double {
        let result = value.truncatingRemainder(dividingBy: 1)
        return result < 0 ? result + 1 : result
    }

    private static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }
}
