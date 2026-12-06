import CoreGraphics
import Foundation
import PrimuseKit
import SwiftUI

// 各类沉浸场景共用的色彩、封面、控制与声音响应组件。
//
// iOS / macOS / tvOS 共用 Nocturne 色彩、颗粒、封面与基础控件；布局和控件
// 组合由每种效果单独决定。
// 本文件只依赖 SwiftUI,不碰任何 app 模型,因此可以同时编进
// Primuse(iOS)、PrimuseMac 和 PrimuseTV 三个 target(见 project.yml)。

extension EnvironmentValues {
    /// 全屏效果的重绘帧率档位，由 `ImmersiveStageView` 按设置注入；
    /// 舞台外复用这些层（设置页预览等）时保持默认档。
    @Entry var immersiveFrameRate: ImmersiveFrameRateMode = .defaultValue
    /// 全屏效果的动效强度，同样由 `ImmersiveStageView` 注入；设置页预览跟着设置走，取证页保持「标准」。
    @Entry var immersiveMotionIntensity: ImmersiveMotionIntensity = .defaultValue
    /// 浅色画面（`FullscreenPlayerEffect.prefersLightContent`）上的浮动控件：玻璃换成亮的，配深色图标。
    /// 由全屏页注入给控件层，别处保持深色玻璃。
    @Entry var immersiveLightChrome = false
}

extension ImmersiveMotionIntensity {
    /// 按这一档重塑一组频段；「标准」原样返回，不多拷一份数组。
    func shaped(_ levels: [CGFloat]) -> [CGFloat] {
        guard self != .standard else { return levels }
        return levels.map { CGFloat(shapedLevel(Double($0))) }
    }
}

extension ImmersiveFrameRateMode {
    /// 电视上整屏装饰层的最小间隔：按档位取值，但不快过 `televisionFloor`。
    /// 这些层动得很慢（极光起伏、封面流的呼吸与高光、频谱环自转），60 帧档在 Apple TV 上
    /// 只会让整屏模糊与叠加多画几遍，主线程等在 RenderBox 里，回调反而掉到 35–40 次。
    func minimumInterval(base: TimeInterval, televisionFloor: TimeInterval) -> TimeInterval? {
        let interval = minimumInterval(base: base)
        #if os(tvOS)
        return max(interval ?? 0, televisionFloor)
        #else
        return interval
        #endif
    }

    /// 按六十帧起步的层（动得快，三十帧下一格一格跳）：三十帧档——自己选的，或低电量、发热时压回来的——对它
    /// 也是上限，不会因为「固定档只让层变快」反而跑到六十帧。默认的均衡档本来不受降档管（降档只压 60 帧、跟随
    /// 屏幕那两档），手机一热这几层照样六十帧：均衡档下只要有点热或开着低电量模式，这几层也压到三十帧。
    @MainActor
    func minimumInterval(fastBase base: TimeInterval, televisionFloor: TimeInterval) -> TimeInterval? {
        let interval = minimumInterval(base: base, televisionFloor: televisionFloor)
        let isWarm = self == .balanced && ImmersiveDeviceConditions.shared.capsFastLayers
        guard self == .fps30 || isWarm else { return interval }
        return max(interval ?? 0, 1.0 / 30)
    }
}

// MARK: - 顶部说明

/// 全屏页顶部那条说明里的一项。
struct ImmersiveStageNoticeItem: Identifiable, Equatable {
    /// 内容一变 id 也跟着变，提示会重新亮一次。
    let id: String
    let symbol: String
    let title: String
    let detail: String
}

/// 全屏页顶部那条说明（这首没有实时频谱、因低电量或发热临时降档）。条目一变先亮几秒，
/// 之后跟着控件一起出现、一起隐去。手机和 Mac 上只写一句是什么情况，为什么、会怎样收在
/// 圈问号里，点这条说明才看；电视遥控器点不到，整段照写。
struct ImmersiveStageNotice: View {
    let items: [ImmersiveStageNoticeItem]
    let isChromeVisible: Bool
    /// 休憩、选择器开着、播放出错提示占着这块地方时不出现。
    var isSuppressed = false
    var isTelevision = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var flashingKey: String?
    @State private var showsDetail = false

    /// 刚出现或内容变了之后亮着的秒数。
    private static let flashDuration: Duration = .seconds(6)

    private var key: String {
        items.map(\.id).joined(separator: "|")
    }

    private var isVisible: Bool {
        !items.isEmpty && !isSuppressed && (isChromeVisible || flashingKey == key)
    }

    var body: some View {
        let visible = isVisible
        notice
            .frame(maxWidth: isTelevision ? 860 : 380)
            .opacity(visible ? 1 : 0)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: visible)
            // 隐去时不挡舞台上的点按。
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
            .task(id: key) {
                guard !items.isEmpty else {
                    flashingKey = nil
                    showsDetail = false
                    return
                }
                flashingKey = key
                try? await Task.sleep(for: Self.flashDuration)
                guard !Task.isCancelled else { return }
                flashingKey = nil
            }
    }

    @ViewBuilder
    private var notice: some View {
        #if os(tvOS)
        plate {
            VStack(alignment: .leading, spacing: isTelevision ? 16 : 9) {
                ForEach(items) { item in
                    row(item)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        #else
        Button {
            showsDetail = true
        } label: {
            plate {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(items) { item in
                            titleRow(item)
                        }
                    }
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.74))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text(verbatim: items.map(\.detail).joined(separator: "\n")))
        .popover(isPresented: $showsDetail) {
            detailBubble
                .presentationCompactAdaptation(.popover)
                // 「播放页始终用深色」时气泡连同底一起深色,字不会白在浅底上。
                .playerPresentationColorScheme()
        }
        #endif
    }

    private func plate<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.horizontal, isTelevision ? 30 : 14)
            .padding(.vertical, isTelevision ? 20 : 10)
            .background(
                Color.black.opacity(0.46),
                in: RoundedRectangle(cornerRadius: isTelevision ? 24 : 14, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: isTelevision ? 24 : 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
            }
    }

    private func titleRow(_ item: ImmersiveStageNoticeItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: item.symbol)
                .font(.system(size: 13, weight: .semibold))
                .accessibilityHidden(true)
            Text(verbatim: item.title)
                .font(.system(size: 13, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Color.white)
    }

    /// 点开说明后的气泡：每一项的标题和为什么、会怎样。
    private var detailBubble: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: item.title)
                        .font(.subheadline.weight(.semibold))
                    Text(verbatim: item.detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(width: 320, alignment: .leading)
    }

    private func row(_ item: ImmersiveStageNoticeItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: isTelevision ? 14 : 8) {
            Image(systemName: item.symbol)
                .font(.system(size: isTelevision ? 26 : 13, weight: .semibold))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: isTelevision ? 4 : 2) {
                Text(verbatim: item.title)
                    .font(.system(size: isTelevision ? 26 : 13, weight: .semibold))
                Text(verbatim: item.detail)
                    .font(.system(size: isTelevision ? 22 : 12))
                    .foregroundStyle(Color.white.opacity(0.74))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(Color.white)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 调色板

/// Nocturne 语义色,取值对应设计稿 `_ds` 里的 CSS 变量。改这里等于改全端。
enum ImmersiveStagePalette {
    /// #f7f6fb — 标题与主要文字
    static let ink = Color(red: 0.969, green: 0.965, blue: 0.984)
    /// #e9e9ed — 次级文字基色,使用时再叠 opacity
    static let text = Color(red: 0.914, green: 0.914, blue: 0.929)
    /// #d2cefd — accent-200
    static let accent200 = Color(red: 0.824, green: 0.808, blue: 0.992)
    /// #b5abfc — accent-300,进度条与强调线
    static let accent300 = Color(red: 0.710, green: 0.671, blue: 0.988)
    /// #9184d9 — accent
    static let accent = Color(red: 0.569, green: 0.518, blue: 0.851)
    /// #7a67dd — accent-600
    static let accent600 = Color(red: 0.478, green: 0.404, blue: 0.867)
    /// #5b4fb0 — accent-700
    static let accent700 = Color(red: 0.357, green: 0.310, blue: 0.690)
    /// #c3b2f7
    static let lilac = Color(red: 0.765, green: 0.698, blue: 0.969)
    /// #8f7fe8
    static let violet = Color(red: 0.561, green: 0.498, blue: 0.910)
    /// #2c3aa0
    static let indigo = Color(red: 0.173, green: 0.227, blue: 0.627)
    /// #8149b0
    static let orchid = Color(red: 0.506, green: 0.286, blue: 0.690)
    /// #241f3d
    static let plum = Color(red: 0.141, green: 0.122, blue: 0.239)
    /// #161826 — Nocturne 主背景
    static let night = Color(red: 0.086, green: 0.094, blue: 0.149)
    /// 封面组使用略深一档，但保持同一蓝黑色相。
    static let obsidian = Color(red: 0.063, green: 0.071, blue: 0.118)
    /// 排印组使用略冷一档。
    static let slate = Color(red: 0.075, green: 0.082, blue: 0.133)
}

/// 当前封面提取出的双色场景主题。primary 用于高亮，secondary 用于深背景。
struct ImmersiveArtworkPalette {
    var primary: Color
    var secondary: Color

    static let fallback = ImmersiveArtworkPalette(
        primary: Color(red: 0.078, green: 0.490, blue: 0.541),
        secondary: Color(red: 0.043, green: 0.267, blue: 0.294)
    )
}

// MARK: - 版式尺度

/// 沉浸画面的三种视口。设计稿分别画到 393×852 / 852×393 / 1920×1080。
enum ImmersiveStageLayout {
    case phonePortrait
    case phoneLandscape
    /// macOS 全屏、tvOS,以及 iPad 这类大画布
    case wide
}

/// A–E 只共享语义，构图由平台决定。
enum ImmersiveStagePlatform {
    case iOS
    case macOS
    case tvOS
}

/// 把设计稿上的绝对像素换算成当前视口的实际点数。
///
/// 每个视口在设计稿里都有固定基准尺寸,按比例缩放即可保持构图关系;
/// 上下限用来防止超宽屏(比如 21:9 的外接显示器)把字号顶到荒谬的大小。
struct ImmersiveStageMetrics {
    let layout: ImmersiveStageLayout
    let size: CGSize
    let safeArea: EdgeInsets
    let scale: CGFloat
    /// 手持的大画布:iPhone 上短边也有五六百点的视口(iPhone Duo 展开的内屏),以及竖着的 iPad
    /// (含分屏后竖长的窗口)。它照手机的构图与比例放大,不按电视那套 1920×1080 缩小;
    /// 顶部内容另外让开全屏页的圆钮排。
    let isHandheldCanvas: Bool
    /// iPad 上的全屏页。竖着走手持竖屏的构图(`isHandheldCanvas`),横着仍是大画布,但按平板的基准缩放。
    let isTabletCanvas: Bool

    /// - Parameters:
    ///   - isHandheld: 这是不是 iPhone 上的全屏页。iPad、Mac、电视恒为 false。
    ///   - isTablet: 这是不是 iPad 上的全屏页。iPhone、Mac、电视、外接屏恒为 false。
    init(
        size: CGSize,
        safeArea: EdgeInsets = EdgeInsets(),
        prefersWide: Bool = false,
        isHandheld: Bool = false,
        isTablet: Bool = false
    ) {
        self.size = size
        self.safeArea = safeArea

        let isLandscape = size.width > size.height
        // 大画布判定看短边:iPhone 横屏短边不到 500pt,iPad / Mac / TV 都远超。
        let shortSide = min(size.width, size.height)
        let tablet = isTablet && !prefersWide
        // 竖着的 iPad 原来也按 1920×1080 的横版构图缩放:宽度只有基准的四成多,字号跟着缩到四成
        // (歌手、专辑只剩四五号字),画面还只占中间一条。它和 Duo 内屏竖握差不多方正,沿用那套构图。
        let handheldCanvas = !prefersWide && shortSide >= 500
            && (isHandheld || (tablet && !isLandscape))
        isTabletCanvas = tablet
        isHandheldCanvas = handheldCanvas
        if prefersWide || (shortSide >= 500 && !handheldCanvas) {
            layout = .wide
        } else {
            layout = isLandscape ? .phoneLandscape : .phonePortrait
        }

        switch layout {
        case .wide:
            if tablet {
                // 平板横着拿在手上看,按 1920×1080 缩下来字太小(11 寸只有 0.62 倍),4:3 的屏上下还空出
                // 一大截。改按 1366×1024(13 寸 iPad 横屏)取值,宽高同时约束。
                scale = min(max(min(size.width / 1366, size.height / 1024), 0.6), 1.35)
            } else {
                // 1920×1080 基准。宽高同时约束,窗口变矮时字号跟着收,不会顶出画面。
                scale = min(max(min(size.width / 1920, size.height / 1080), 0.42), 1.35)
            }
        case .phoneLandscape:
            // 手机横屏的设计稿是 852×393。比它方正的画布(iPhone SE、Duo 外屏横握、Duo 内屏)只按宽度取值时,
            // 字和控件偏小、上下空出一大截:取宽高两个比例的几何平均,但不超过宽度比例的 1.15 倍
            // (横向的固定间距不至于挤)、也不超过高度比例。一般 iPhone 宽高比例几乎相等,取值不变。
            let widthRatio = size.width / 852
            let heightRatio = size.height / 393
            let balanced = min((widthRatio * heightRatio).squareRoot(), widthRatio * 1.15, heightRatio)
            scale = min(max(balanced, 0.78), 1.25)
        case .phonePortrait:
            // 竖屏同样受高度约束。699 = 393 × 667 / 375,即 iPhone SE 按宽度缩放时
            // 每个设计单位分到的高度;现有 iPhone 都比它瘦长,照旧按宽度取值。
            // iPhone Duo 外屏(约 466×678)和内屏分屏后的半幅窗口宽而矮,只按宽度
            // 放大会把控件和歌词顶出底边。竖着的 iPad 放大到 2 倍为止。
            scale = min(max(min(size.width / 393, size.height / 699), 0.82), tablet ? 2 : 1.35)
        }
    }

    var isWide: Bool { layout == .wide }
    var isPortrait: Bool { layout == .phonePortrait }

    /// iPhone Duo 内屏横握 / 竖握。手机的构图是照 852×393 / 393×852(约 2.17:1)排的,内屏方正得多
    /// (约 1.42:1):封面、唱片、声谱环这些按长边取值的元素只占画面中间一条,短边那头空出一大截。
    /// 各效果在这两种画布上把按长边取的比例放宽,让主体吃到多出来的那截。
    var isHandheldLandscape: Bool { isHandheldCanvas && layout == .phoneLandscape }
    var isHandheldPortrait: Bool { isHandheldCanvas && layout == .phonePortrait }

    /// 各效果共用的舞台内容上沿。全屏页也按它判断内容会不会落进遮挡区那段高度。
    /// 手持的大画布上至少让开全屏页的圆钮排(`handheldChromeClearance`),手机上为 0,取值不变。
    func stageContentTopInset(isTV: Bool) -> CGFloat {
        // 平板竖着没有灵动岛、状态栏那一截(设计稿上的 54 就是给它留的):内容紧接着圆钮排往下排。
        // iPad 侧拉、分屏 1/3 这类不到 500 宽的窗口不算手持大画布,照手机的上沿排。
        if isTabletCanvas && isHandheldCanvas && layout == .phonePortrait { return handheldChromeClearance }
        let base: CGFloat = switch layout {
        case .phonePortrait:
            max(safeArea.top, s(54)) + stageContentTopExtra(isTV: isTV)
        case .phoneLandscape:
            max(safeArea.top, s(20)) + stageContentTopExtra(isTV: isTV)
        case .wide:
            max(safeArea.top, s(isTV ? 76 : 48)) + stageContentTopExtra(isTV: isTV)
        }
        return max(base, handheldChromeClearance)
    }

    /// 上沿里安全区(或保底值)之外再多留的那一段。
    func stageContentTopExtra(isTV: Bool) -> CGFloat {
        switch layout {
        case .phonePortrait: s(30)
        case .phoneLandscape: s(18)
        case .wide: 0
        }
    }

    /// 全屏页顶部那排 44pt 圆钮(收起、效果、队列)的下沿再留一点。手机上舞台内容照旧按原来的上沿排,
    /// 手持的大画布上舞台内容的上沿至少落在这里,左上角的歌名 / 小封面不会被收起键压住。
    var handheldChromeClearance: CGFloat {
        guard isHandheldCanvas else { return 0 }
        return chromeTopInset + 44 + s(14)
    }

    /// iOS 全屏页顶部那排 44pt 圆钮(左上收起,右上效果与队列)的下沿再留一点。贴着左上角、右上角放的
    /// 舞台内容(小封面、靠边的歌词)从这里往下排,控件唤出来时不被圆钮压住;舞台其余内容照
    /// `stageContentTopInset` 排,横屏高度紧,不整体往下挪。
    var cornerContentTopInset: CGFloat {
        max(stageContentTopInset(isTV: false), chromeTopInset + 44 + s(8))
    }

    /// 全屏页顶部圆钮排的上沿。手机竖屏按设计稿让开灵动岛 / 状态栏那一截;平板没有那一截,
    /// 按设计稿放大后的 55 会在顶上空出近百点,改成和横屏一样贴着安全区。
    var chromeTopInset: CGFloat {
        if layout == .phonePortrait && !isTabletCanvas {
            return max(safeArea.top + 10, s(55))
        }
        return max(safeArea.top + 10, 18)
    }

    /// 设计稿像素 → 当前视口点数(取整,用于间距与字号)
    func s(_ value: CGFloat) -> CGFloat { (value * scale).rounded() }

    /// 字号:按画布缩放,但不小于 `minimum`。小画布(Mac 小窗口、iPad 分屏、iPhone SE 横屏)
    /// 按比例缩下去时,歌手、专辑、规格这些本来就小的字会缩到看不清。
    func font(_ value: CGFloat, minimum: CGFloat) -> CGFloat { max(s(value), minimum) }

    /// 同上但不取整,用于半径、线宽这类需要连续变化的量
    func f(_ value: CGFloat) -> CGFloat { value * scale }
}

// MARK: - 曲目上下文

/// 展示屏要显示的全部文字信息。三端各自从自己的播放模型组装成这一份值。
struct ImmersiveStageTrack: Equatable {
    var title: String
    var artist: String
    var album: String
    /// "柳川 · 夜航 · Deluxe" —— 艺人与专辑合并成一行
    var subtitle: String
    /// "hi-res 96/24 flac" —— 已排好的规格串,展示时统一转大写并拉开字距
    var format: String
    var isPlaying: Bool
    /// 0...1
    var progress: Double
    var trackNumber: Int?
    var trackCount: Int?
    var elapsed: TimeInterval
    var duration: TimeInterval
    var source: String
    var nextTitle: String
    var queueSummary: String
    var genre: String
    var year: Int?

    var positionLabel: String {
        guard let trackNumber, trackNumber > 0 else {
            return String(localized: "immersive_now_playing")
        }
        if let trackCount,
           trackCount > 0,
           trackCount <= 99,
           trackNumber <= trackCount {
            return String(
                format: String(localized: "immersive_track_position_total_format"),
                trackNumber,
                trackCount
            )
        }
        return String(
            format: String(localized: "immersive_track_position_format"),
            trackNumber
        )
    }

    init(
        title: String,
        artist: String,
        album: String,
        format: String,
        isPlaying: Bool,
        progress: Double,
        trackNumber: Int? = nil,
        trackCount: Int? = nil,
        elapsed: TimeInterval = 0,
        duration: TimeInterval = 0,
        source: String = "",
        nextTitle: String = "",
        queueSummary: String = "",
        genre: String = "",
        year: Int? = nil
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.format = format
        self.isPlaying = isPlaying
        self.progress = progress.isFinite ? min(max(progress, 0), 1) : 0
        self.trackNumber = trackNumber
        self.trackCount = trackCount
        self.elapsed = elapsed.isFinite ? max(0, elapsed) : 0
        self.duration = duration.isFinite ? max(0, duration) : 0
        self.source = source
        self.nextTitle = nextTitle
        self.queueSummary = queueSummary
        self.genre = genre
        self.year = year
        // 缺哪个就不写哪个，免得只有专辑时开头挂一个「 · 」。
        subtitle = [artist, album == "—" ? "" : album]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}

/// 设置预览和无曲目状态使用固定品牌内容，避免把演示曲目误认为真实歌曲。
enum ImmersiveDemoContent {
    static var title: String { String(localized: "immersive_demo_title") }
    static var artist: String { String(localized: "immersive_demo_artist") }
    static var album: String { String(localized: "immersive_demo_album") }
    static let format = "HI-RES 96/24 FLAC"
    static var lyrics: [String] {
        [
            String(localized: "immersive_demo_lyric_01"),
            String(localized: "immersive_demo_lyric_02"),
            String(localized: "immersive_demo_lyric_03"),
            String(localized: "immersive_demo_lyric_04"),
            String(localized: "immersive_demo_lyric_05"),
            String(localized: "immersive_demo_lyric_06"),
            String(localized: "immersive_demo_lyric_07"),
            String(localized: "immersive_demo_lyric_08"),
            String(localized: "immersive_demo_lyric_09"),
            String(localized: "immersive_demo_lyric_10"),
            String(localized: "immersive_demo_lyric_11"),
            String(localized: "immersive_demo_lyric_12"),
            String(localized: "immersive_demo_lyric_13"),
            String(localized: "immersive_demo_lyric_14"),
            String(localized: "immersive_demo_lyric_15"),
            String(localized: "immersive_demo_lyric_16"),
        ]
    }

    #if DEBUG
    static let evidenceLyrics: [LyricLine] = lyrics.enumerated().map { index, text in
        let syllables: [LyricSyllable]?
        if index == 0 {
            let characters = text.map(String.init)
            let duration = 2.2 / Double(max(characters.count, 1))
            syllables = characters.enumerated().map { characterIndex, character in
                let start = -0.95 + Double(characterIndex) * duration
                return LyricSyllable(
                    text: character,
                    start: start,
                    end: start + duration,
                    endTiming: .explicit
                )
            }
        } else {
            syllables = nil
        }
        return LyricLine(
            id: "immersive-evidence-\(index)",
            timestamp: Double(index) * 5,
            text: text,
            isSynchronized: true,
            syllables: syllables
        )
    }
    #endif

    static var track: ImmersiveStageTrack { track(showing: nil) }

    /// 曲序、时长、队列照旧是演示的，歌名、艺人、专辑和规格换成 `song` 的。
    static func track(showing song: ImmersivePreviewSong?) -> ImmersiveStageTrack {
        ImmersiveStageTrack(
            title: song?.title ?? title,
            artist: song?.artist ?? artist,
            album: song?.album ?? album,
            format: song?.format ?? format,
            isPlaying: true,
            progress: 0.43,
            trackNumber: 3,
            trackCount: 9,
            elapsed: 108,
            duration: 252,
            source: PMString("ext.tv.nav.library"),
            nextTitle: "Primuse",
            queueSummary: PMString("ext.tv.songsCount", 9),
            genre: "electronic",
            year: 2024
        )
    }
}

/// 预览里换上的正在放的歌。没在放、或在听电台时不传，预览照旧用演示内容。
/// 封面由各端按自己的取图视图给；歌词仍是演示的那几句。
struct ImmersivePreviewSong {
    var id: String
    var title: String
    var artist: String
    var album: String
    var format: String
    var artwork: (CGFloat) -> AnyView

    /// 卡片按值比较时用：同一首歌、显示的字也没变就不用重画。
    func showsSameContent(as other: ImmersivePreviewSong) -> Bool {
        id == other.id && title == other.title && artist == other.artist
            && album == other.album && format == other.format
    }
}

#if !os(tvOS)
extension ImmersivePreviewSong {
    /// 和播放页样式预览同一个取法：电台不算，艺人按资料库的显示名。
    @MainActor
    static func current(player: AudioPlayerService, library: MusicLibrary) -> ImmersivePreviewSong? {
        guard !player.isLiveRadio, let song = player.currentSong else { return nil }
        return ImmersivePreviewSong(
            id: song.id,
            title: song.title,
            artist: library.artistDisplayName(for: song) ?? "",
            album: song.albumTitle ?? "",
            format: ImmersiveAudioSpec.line(
                format: song.codecFormat.displayName,
                sampleRate: song.sampleRate,
                bitDepth: song.qualityBitDepth,
                audioVariants: song.audioVariants,
                transcodePlan: player.activeTranscodePlan
            ),
            artwork: { side in
                // 没有封面时什么也不画，露出底下按调色板画的占位，和全屏舞台一样。
                AnyView(
                    CachedArtworkView(
                        coverRef: song.coverArtFileName,
                        songID: song.id,
                        size: side,
                        cornerRadius: 0,
                        sourceID: song.sourceID,
                        filePath: song.filePath,
                        fileFormat: song.fileFormat,
                        showsPlaceholder: false
                    )
                    .frame(width: side, height: side)
                )
            }
        )
    }
}
#endif

// MARK: - 设置页真实效果预览

/// 设置页与效果选择器共用的真实舞台缩略图。这里直接缩放正式的
/// `ImmersiveStageView`，避免设置页展示的示意图与最终全屏效果不一致。
/// 只有选中或聚焦的卡片才会运行动画；其余卡片停在真实静态帧。
/// 传了 `song` 就放正在听的这首，没传用演示内容。
struct ImmersiveEffectPreview: View {
    var effect: FullscreenPlayerEffect
    var isActive = false
    var palette: ImmersiveArtworkPalette = .fallback
    var song: ImmersivePreviewSong? = nil

    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    /// 预览跟着设置里的动效强度走，调完马上看得出差别。
    @AppStorage(ImmersiveMotionIntensity.storageKey)
    private var motionIntensityRawValue = ImmersiveMotionIntensity.defaultValue.rawValue
    @State private var isRenderingVisible = false

    private let canvasSize = CGSize(width: 960, height: 540)

    private var animates: Bool {
        isActive && isRenderingVisible && !accessibilityReduceMotion
    }

    var body: some View {
        GeometryReader { geometry in
            let scale = min(
                geometry.size.width / canvasSize.width,
                geometry.size.height / canvasSize.height
            )

            ZStack {
                previewContent
                    .frame(width: canvasSize.width, height: canvasSize.height)
                    .scaleEffect(scale)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .background(ImmersiveStagePalette.obsidian)
        .onRenderingVisibilityChange { isRenderingVisible = $0 }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var previewContent: some View {
        if effect.isNative {
            ImmersiveNativeEffectPreview(
                isAnimating: animates,
                palette: palette,
                song: song
            )
        } else if effect.usesRealtimeSpectrum {
            TimelineView(.animation(minimumInterval: 1 / 12, paused: !animates)) { context in
                immersiveStage(
                    levels: animatedLevels(at: animates ? context.date.timeIntervalSinceReferenceDate : 0),
                    elapsed: previewElapsed(at: animates ? context.date.timeIntervalSinceReferenceDate : 0)
                )
            }
        } else {
            immersiveStage(levels: ImmersiveDemoStage.baseLevels, elapsed: 108)
        }
    }

    private func immersiveStage(levels: [CGFloat], elapsed: TimeInterval) -> some View {
        ImmersiveDemoStage.make(
            effect: effect,
            metrics: ImmersiveStageMetrics(size: canvasSize, prefersWide: true),
            palette: palette,
            levels: levels,
            elapsed: elapsed,
            animates: animates,
            motionIntensity: ImmersiveMotionIntensity(storedValue: motionIntensityRawValue),
            song: song
        )
    }

    private func previewElapsed(at time: TimeInterval) -> TimeInterval {
        guard animates else { return 108 }
        return 36 + time.truncatingRemainder(dividingBy: 176)
    }

    private func animatedLevels(at time: TimeInterval) -> [CGFloat] {
        guard animates else { return ImmersiveDemoStage.baseLevels }
        return ImmersiveDemoStage.baseLevels.enumerated().map { index, value in
            let primary = sin(time * 3.1 + Double(index) * 0.73)
            let secondary = sin(time * 1.7 - Double(index) * 0.41)
            let pulse = CGFloat(0.76 + primary * 0.17 + secondary * 0.07)
            return min(max(value * pulse + 0.035, 0), 1)
        }
    }
}

/// 设置页预览、效果抽屉缩略图与调试取证页共用的演示舞台：同一套演示曲目、
/// 歌词与占位封面（传了正在听的歌就换上它的歌名与封面），只有视口度量和控件占位由调用方决定。
#if DEBUG
/// 取证用的演示时钟：从 `PRIMUSE_EVIDENCE_TIME`（秒，默认 0）起，按 `PRIMUSE_EVIDENCE_CLOCK` 倍速走（默认 0 停着；
/// 0.1 是十倍慢动作，0.3 秒的甩镜拉成 3 秒，连拍几张就能拍到半路）。
enum ImmersiveEvidenceClock {
    private static let launch = Date()

    static var now: TimeInterval {
        let environment = ProcessInfo.processInfo.environment
        let start = environment["PRIMUSE_EVIDENCE_TIME"].flatMap(Double.init) ?? 0
        let rate = environment["PRIMUSE_EVIDENCE_CLOCK"].flatMap(Double.init) ?? 0
        return start + rate * Date().timeIntervalSince(launch)
    }

    /// 时钟在走：演示播放页这时按播放中轮询歌词、喂合成的鼓点频谱。
    static var isRunning: Bool {
        (ProcessInfo.processInfo.environment["PRIMUSE_EVIDENCE_CLOCK"].flatMap(Double.init) ?? 0) > 0
    }
}
#endif

enum ImmersiveDemoStage {
    static var platform: ImmersiveStagePlatform {
        #if os(tvOS)
        .tvOS
        #elseif os(macOS)
        .macOS
        #else
        .iOS
        #endif
    }

    static let baseLevels: [CGFloat] = [
        0.18, 0.31, 0.46, 0.38, 0.62, 0.74, 0.54, 0.82,
        0.66, 0.43, 0.57, 0.91, 0.70, 0.48, 0.79, 0.60,
        0.36, 0.52, 0.68, 0.44, 0.73, 0.58, 0.39, 0.63,
        0.47, 0.34, 0.51, 0.41, 0.29, 0.38, 0.24, 0.17,
    ]

    static var lyrics: [ImmersiveStageLyric] {
        lyrics(sungFraction: nil, at: 0)
    }

    /// `sungFraction` 不为 nil 时当前句按字配上时间，`time` 时刻正好唱到这句的这个比例，
    /// 用来在取证页看逐字浪尖；设置页预览不传，整句保持亮着。
    /// 配了字的时间时前后两句也带上行时间（上一句唱到这句开头、下一句紧接着这句），动态歌词的取证帧
    /// 里看得到上一句退场、这一句入场。
    static func lyrics(sungFraction: Double?, at time: TimeInterval) -> [ImmersiveStageLyric] {
        let texts = Array(ImmersiveDemoContent.lyrics.prefix(3))
        let current = texts.count > 1
            ? sungFraction.map { wordTimedSyllables(for: texts[1], sungFraction: $0, at: time) }
            : nil
        let currentStart = current?.first?.start
        let currentEnd = current?.last?.end
        return texts.enumerated().map { index, text in
            let window: (start: TimeInterval, end: TimeInterval)?
            switch index {
            case 0: window = currentStart.map { ($0 - 4, $0) }
            case 1: window = currentStart.flatMap { start in currentEnd.map { (start, $0) } }
            default: window = currentEnd.map { ($0 + 0.4, $0 + 4.4) }
            }
            return ImmersiveStageLyric(
                id: index,
                text: text,
                isActive: index == 1,
                offset: index - 1,
                syllables: index == 1 ? current : nil,
                startTime: window?.start,
                endTime: window?.end
            )
        }
    }

    /// 汉字、假名一个字一段，其余按词分段，空白跟在前一段后面；每段 0.32 秒，倒数第三段拖成长音。
    private static func wordTimedSyllables(
        for text: String,
        sungFraction: Double,
        at time: TimeInterval
    ) -> [LyricSyllable] {
        var units: [String] = []
        for character in text {
            guard let last = units.last else {
                units.append(String(character))
                continue
            }
            let continuesWord = !character.isWhitespace
                && !isIdeographic(character)
                && last.last?.isWhitespace == false
                && !last.contains(where: isIdeographic)
            if character.isWhitespace || continuesWord {
                units[units.count - 1].append(character)
            } else {
                units.append(String(character))
            }
        }
        let longIndex = max(0, units.count - 3)
        let durations = units.indices.map { $0 == longIndex ? 1.6 : 0.32 }
        let total = durations.reduce(0, +)
        // 小于 0 时这句还没开唱（整句镜头在第一个字之前就开始进场，取证帧要能停在进场途中）。
        var start = time - min(max(sungFraction, -0.5), 1) * total
        return units.indices.map { index in
            defer { start += durations[index] }
            return LyricSyllable(text: units[index], start: start, end: start + durations[index])
        }
    }

    private static func isIdeographic(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            (0x3040...0x30FF).contains(scalar.value) || (0x3400...0x9FFF).contains(scalar.value)
        }
    }

    /// 取证页「播放中」用的合成频谱：每分钟 120 拍的底鼓、反拍上的镲和缓慢起伏的旋律，
    /// 会找鼓点的效果（克拉尼沙画、萤火同步、神经共鸣）在静止的演示频谱下看不出反应。
    static func beatLevels(at time: TimeInterval) -> [CGFloat] {
        let phase: Double = time.truncatingRemainder(dividingBy: 0.5)
        let kick: Double = phase < 0.05 ? 1 : max(0, 1 - phase / 0.22)
        let offbeat: Double = abs(phase - 0.25) < 0.04 ? 1 : 0
        let melody: Double = 0.5 + 0.25 * sin(time * 1.3)
        let last = Double(max(baseLevels.count - 1, 1))
        return baseLevels.enumerated().map { index, base in
            let position: Double = Double(index) / last
            var value: Double = Double(base) * 0.55
            if position < 0.18 {
                value += 0.5 * kick
            } else if position < 0.6 {
                let weight: Double = 1 - abs(position - 0.35) * 2
                value += 0.3 * melody * weight
            } else {
                value += 0.35 * offbeat
            }
            return CGFloat(min(max(value, 0), 1))
        }
    }

    /// 放在主线程上：传进来的 `song` 带着封面闭包，不能再跨隔离区交给舞台视图。
    @MainActor
    static func make(
        effect: FullscreenPlayerEffect,
        metrics: ImmersiveStageMetrics,
        palette: ImmersiveArtworkPalette,
        levels: [CGFloat],
        levelsProvider: (@MainActor () -> [CGFloat])? = nil,
        elapsed: TimeInterval,
        animates: Bool,
        controlsInset: CGFloat = 0,
        isResting: Bool = false,
        sungFraction: Double? = nil,
        motionIntensity: ImmersiveMotionIntensity = .defaultValue,
        song: ImmersivePreviewSong? = nil
    ) -> some View {
        var track = ImmersiveDemoContent.track(showing: song)
        track.isPlaying = animates
        track.elapsed = elapsed
        track.progress = track.duration > 0 ? elapsed / track.duration : 0
        // 看逐字浪尖的静态帧也要画出浮起与光。
        let showsLyricMotion = animates || sungFraction != nil

        return ImmersiveStageView(
            style: effect,
            platform: platform,
            metrics: metrics,
            track: track,
            palette: palette,
            lyricWindow: lyrics(sungFraction: sungFraction, at: elapsed),
            currentLyric: ImmersiveDemoContent.lyrics[1],
            nextLyric: ImmersiveDemoContent.lyrics[2],
            levels: levels,
            levelsProvider: levelsProvider,
            galleryArtworkCount: 8,
            galleryArtwork: { index, side in
                AnyView(
                    ImmersivePreviewArtwork(
                        variant: index + 1,
                        palette: palette
                    )
                    .frame(width: side, height: side)
                )
            },
            // 封面流的预览两边各插几张示意唱片；0 是抽出来的那张垫底的静态封面。
            flowBeforeCount: 4,
            flowAfterCount: 4,
            flowArtwork: { offset, side in
                if offset == 0, let song {
                    return AnyView(heroArtwork(song, palette: palette, side: side))
                }
                return AnyView(
                    ImmersivePreviewArtwork(
                        variant: offset == 0 ? 0 : (offset < 0 ? -offset : offset + 4),
                        palette: palette
                    )
                    .frame(width: side, height: side)
                )
            },
            // 示意书脊借演示歌词当歌名，颜色在专辑两色之间交替。
            flowCardInfo: { [title = track.title] offset in
                let lyrics = ImmersiveDemoContent.lyrics
                guard !lyrics.isEmpty else { return nil }
                return ImmersiveAlbumFlowCardInfo(
                    title: offset == 0 ? title : lyrics[(offset + lyrics.count * 2) % lyrics.count],
                    tint: offset.isMultiple(of: 2) ? palette.primary : palette.secondary
                )
            },
            reduceMotion: !showsLyricMotion,
            lyricsMotionEnabled: showsLyricMotion,
            motionIntensity: motionIntensity,
            lyricInterlude: false,
            lyricsPlaceholder: ImmersiveDemoContent.lyrics[1],
            controlsInset: controlsInset,
            showsClock: false,
            isResting: isResting
        ) { side in
            if let song {
                heroArtwork(song, palette: palette, side: side)
            } else {
                ImmersivePreviewArtwork(variant: 0, palette: palette)
                    .frame(width: side, height: side)
            }
        }
    }

    /// 正在听的这首的封面，取到之前和没有封面时露出占位。
    static func heroArtwork(_ song: ImmersivePreviewSong, palette: ImmersiveArtworkPalette, side: CGFloat) -> some View {
        ZStack {
            ImmersiveArtworkFallback(palette: palette)
            song.artwork(side)
        }
        .frame(width: side, height: side)
    }
}

#if DEBUG && os(iOS)
/// 调试构建的舞台取证页，`PRIMUSE_VISUAL_EVIDENCE=immersiveStage` 启动时替换根视图。
/// `PRIMUSE_EVIDENCE_EFFECT`（rawValue，逗号分隔，默认 radialPulse）指定效果，
/// `PRIMUSE_EVIDENCE_LAYOUTS`（phoneLandscape / phonePortrait / wide，默认这三种；另有 iPhone Duo 内屏的
/// innerLandscape 951×669 / innerLandscapeSmall 890×626 / innerPortrait 669×951，以及对照用的 iPad 11 英寸
/// padLandscape 1210×834 / padPortrait 834×1210）指定视口；
/// `PRIMUSE_EVIDENCE_RESTING`（lyric / title）按休憩态渲染：舞台文字淡出、压暗，叠上带歌词或只有歌名的休憩层；
/// `PRIMUSE_EVIDENCE_ANIMATE=1` 让各帧按播放中运行动画，并喂每分钟 120 拍的合成频谱（流星这类间歇出现的元素要连拍才截得到）；
/// `PRIMUSE_EVIDENCE_WORDS=0.55` 让当前句按字配上时间、停在唱到这句 55% 的那一刻，看逐字浪尖。
/// 每个视口按真实尺寸、安全区与控件占位渲染一帧静态舞台，缩放到屏宽后纵向排开，
/// 直接用模拟器截图就能看到三种排版。手机上的各帧另外按全屏播放的真实位置叠上顶部圆钮与底部控件胶囊
/// （半透明占位），看舞台文字会不会被它们压住。
struct ImmersiveStageEvidenceHost: View {
    private enum RestingVariant: String {
        case lyric, title
    }

    private struct Frame: Identifiable {
        let effect: FullscreenPlayerEffect
        let layout: String
        let size: CGSize
        let safeArea: EdgeInsets
        let prefersWide: Bool
        /// 设计稿单位的控件占位，与 `ImmersivePlayerView.controlsInset` 的 showcase 取值一致。
        let controlsInsetDesignValue: CGFloat
        /// 叠上 iOS 全屏播放的控件占位（宽画布那一帧代表 Mac / 电视，不叠）。
        var showsIOSChrome = true
        /// 按 iPhone 上的全屏页算度量（iPhone Duo 内屏那几帧）。
        var isHandheld = false

        var id: String { "\(effect.rawValue)-\(layout)" }
    }

    private let frames: [Frame]
    private let resting: RestingVariant?
    private let animates: Bool
    private let sungFraction: Double?

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        resting = RestingVariant(rawValue: environment["PRIMUSE_EVIDENCE_RESTING"] ?? "")
        animates = environment["PRIMUSE_EVIDENCE_ANIMATE"] == "1"
        sungFraction = environment["PRIMUSE_EVIDENCE_WORDS"].flatMap(Double.init)
        let effects = (environment["PRIMUSE_EVIDENCE_EFFECT"] ?? "radialPulse")
            .split(separator: ",")
            .compactMap { FullscreenPlayerEffect(rawValue: $0.trimmingCharacters(in: .whitespaces)) }
        let layouts = (environment["PRIMUSE_EVIDENCE_LAYOUTS"] ?? "phoneLandscape,phonePortrait,wide")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var frames: [Frame] = []
        for effect in effects.isEmpty ? [.radialPulse] : effects {
            for layout in layouts {
                switch layout {
                case "phoneLandscape":
                    frames.append(Frame(
                        effect: effect, layout: layout,
                        size: CGSize(width: 852, height: 393),
                        safeArea: EdgeInsets(top: 0, leading: 59, bottom: 21, trailing: 59),
                        prefersWide: false, controlsInsetDesignValue: 76
                    ))
                case "phonePortrait":
                    frames.append(Frame(
                        effect: effect, layout: layout,
                        size: CGSize(width: 393, height: 852),
                        safeArea: EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0),
                        prefersWide: false, controlsInsetDesignValue: 106
                    ))
                case "wide":
                    frames.append(Frame(
                        effect: effect, layout: layout,
                        size: CGSize(width: 960, height: 540),
                        safeArea: EdgeInsets(),
                        prefersWide: true, controlsInsetDesignValue: 112,
                        showsIOSChrome: false
                    ))
                case "padLandscape", "padPortrait":
                    // iPad 11 英寸的全屏页，拿来和 iPhone Duo 内屏对照。
                    let isLandscape = layout == "padLandscape"
                    frames.append(Frame(
                        effect: effect, layout: layout,
                        size: isLandscape ? CGSize(width: 1210, height: 834) : CGSize(width: 834, height: 1210),
                        safeArea: EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0),
                        prefersWide: false, controlsInsetDesignValue: 0
                    ))
                case "innerLandscape", "innerLandscapeSmall", "innerPortrait":
                    // iPhone Duo 内屏：状态栏收起，全屏页自己量到的左右安全区是 0，底部留 home 指示条。
                    let size = switch layout {
                    case "innerLandscape": CGSize(width: 951, height: 669)
                    case "innerLandscapeSmall": CGSize(width: 890, height: 626)
                    default: CGSize(width: 669, height: 951)
                    }
                    frames.append(Frame(
                        effect: effect, layout: layout,
                        size: size,
                        safeArea: EdgeInsets(top: 0, leading: 0, bottom: 20, trailing: 0),
                        prefersWide: false, controlsInsetDesignValue: 0,
                        isHandheld: true
                    ))
                default:
                    continue
                }
            }
        }
        self.frames = frames
    }

    /// 播放中的取证帧喂带鼓点的合成频谱；静止帧沿用固定的演示频谱。
    private var evidenceLevelsProvider: (@MainActor () -> [CGFloat])? {
        guard animates else { return nil }
        return { ImmersiveDemoStage.beatLevels(at: Date().timeIntervalSinceReferenceDate) }
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(frames) { frame in
                        let metrics = ImmersiveStageMetrics(
                            size: frame.size,
                            safeArea: frame.safeArea,
                            prefersWide: frame.prefersWide,
                            isHandheld: frame.isHandheld
                        )
                        let controlsInset = ImmersivePlayerView.controlsBand(
                            design: frame.controlsInsetDesignValue > 0
                                ? frame.controlsInsetDesignValue
                                : Self.showcaseControlsInsetDesignValue(metrics.layout),
                            metrics: metrics
                        )
                        let scale = geometry.size.width / frame.size.width
                        Text(verbatim: "\(frame.effect.rawValue) · \(frame.layout) · \(Int(frame.size.width))×\(Int(frame.size.height))\(resting.map { " · resting:\($0.rawValue)" } ?? "")")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.72))
                            .padding(.horizontal, 8)
                        ZStack {
                            ImmersiveDemoStage.make(
                                effect: frame.effect,
                                metrics: metrics,
                                palette: .fallback,
                                levels: ImmersiveDemoStage.baseLevels,
                                levelsProvider: evidenceLevelsProvider,
                                elapsed: 108,
                                animates: animates,
                                controlsInset: controlsInset,
                                isResting: resting != nil,
                                sungFraction: sungFraction
                            )
                            if frame.showsIOSChrome, resting == nil {
                                ImmersiveEvidenceChromeOverlay(effect: frame.effect, metrics: metrics)
                            }
                            if let resting {
                                Color.black.opacity(0.60)
                                ImmersiveAmbientRestOverlay(
                                    metrics: metrics,
                                    lyric: resting == .lyric ? ImmersiveDemoContent.lyrics[1] : nil,
                                    title: ImmersiveDemoContent.track.title,
                                    subtitle: ImmersiveDemoContent.track.subtitle
                                )
                            }
                        }
                        .frame(width: frame.size.width, height: frame.size.height)
                        .clipped()
                        .scaleEffect(scale, anchor: .topLeading)
                        .frame(width: geometry.size.width, height: frame.size.height * scale, alignment: .topLeading)
                        .accessibilityIdentifier("evidence.\(frame.id)")
                    }
                }
                .padding(.vertical, 8)
            }
            .background(Color.black.ignoresSafeArea())
        }
        .preferredColorScheme(.dark)
    }

    /// 与 `ImmersivePlayerView.controlsInset` 的 showcase 取值一致。
    private static func showcaseControlsInsetDesignValue(_ layout: ImmersiveStageLayout) -> CGFloat {
        switch layout {
        case .wide: 112
        case .phoneLandscape: 76
        case .phonePortrait: 106
        }
    }
}

/// iOS 全屏播放的控件占位：左上收起键、右上效果与队列两个圆钮（44pt），底部上一首 / 播放 / 下一首的胶囊。
/// 位置照 `ImmersivePlayerView.chrome` 的排法算，半透明画出来，只用来看舞台文字会不会被压住。
private struct ImmersiveEvidenceChromeOverlay: View {
    let effect: FullscreenPlayerEffect
    let metrics: ImmersiveStageMetrics

    var body: some View {
        let safe = metrics.safeArea
        let topInset = ImmersivePlayerView.topChromeInset(metrics)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                dot(44)
                Spacer()
                dot(44)
                dot(44)
            }
            .padding(.leading, max(safe.leading + 16, 20))
            .padding(.trailing, max(safe.trailing + 16, 20))
            .padding(.top, topInset)
            Spacer()
            HStack(spacing: metrics.s(18)) {
                dot(38)
                dot(48)
                dot(38)
            }
            .padding(.horizontal, metrics.s(18))
            .padding(.vertical, metrics.s(8))
            .background(Capsule().fill(.white.opacity(0.16)))
            .overlay(Capsule().strokeBorder(.white.opacity(0.5), lineWidth: 1))
            .frame(
                maxWidth: .infinity,
                alignment: ImmersivePlayerView.showcaseControlAlignment(effect: effect, metrics: metrics)
            )
            .padding(.leading, safe.leading + 20)
            .padding(.trailing, safe.trailing + 20)
            .padding(.bottom, max(safe.bottom + 10, 18))
        }
        .allowsHitTesting(false)
    }

    private func dot(_ diameter: CGFloat) -> some View {
        Circle()
            .fill(.white.opacity(0.22))
            .overlay(Circle().strokeBorder(.white.opacity(0.6), lineWidth: 1))
            .frame(width: diameter, height: diameter)
    }
}
#endif

private struct ImmersiveNativeEffectPreview: View {
    var isAnimating: Bool
    var palette: ImmersiveArtworkPalette
    var song: ImmersivePreviewSong?

    var body: some View {
        let track = ImmersiveDemoContent.track(showing: song)
        TimelineView(.animation(minimumInterval: 1 / 12, paused: !isAnimating)) { context in
            let progress = isAnimating
                ? context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 48) / 48
                : 0.43

            ZStack {
                LinearGradient(
                    colors: [
                        palette.secondary.opacity(0.96),
                        ImmersiveStagePalette.obsidian,
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                HStack(spacing: 54) {
                    Group {
                        if let song {
                            ImmersiveDemoStage.heroArtwork(song, palette: palette, side: 286)
                        } else {
                            ImmersivePreviewArtwork(variant: 0, palette: palette)
                                .frame(width: 286, height: 286)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .shadow(color: palette.primary.opacity(0.32), radius: 34, y: 18)

                    VStack(alignment: .leading, spacing: 18) {
                        Text(verbatim: track.title)
                            .font(.system(size: 48, weight: .semibold))
                            .foregroundStyle(ImmersiveStagePalette.ink)
                            .lineLimit(1)
                        Text(verbatim: track.subtitle)
                            .font(.system(size: 20, weight: .regular))
                            .foregroundStyle(ImmersiveStagePalette.text.opacity(0.62))
                            .lineLimit(1)

                        ImmersiveHairlineProgress(
                            fraction: progress,
                            height: 5,
                            accent: palette.primary,
                            trackOpacity: 0.18
                        )
                        .frame(width: 420)

                        HStack(spacing: 34) {
                            Image(systemName: "backward.fill")
                            Image(systemName: "pause.fill")
                                .font(.system(size: 29, weight: .semibold))
                                .frame(width: 68, height: 68)
                                .background(.white.opacity(0.11), in: Circle())
                            Image(systemName: "forward.fill")
                        }
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(ImmersiveStagePalette.ink.opacity(0.92))
                    }
                }
                .padding(.horizontal, 66)
            }
            .overlay(alignment: .bottom) {
                ImmersiveHairlineProgress(
                    fraction: progress,
                    height: 3,
                    accent: palette.primary
                )
            }
        }
    }
}

private struct ImmersivePreviewArtwork: View {
    var variant: Int
    var palette: ImmersiveArtworkPalette

    private var accent: Color {
        variant.isMultiple(of: 2) ? palette.primary : palette.secondary
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [accent.opacity(0.92), palette.secondary, ImmersiveStagePalette.obsidian],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            applicationIcon
                .scaledToFill()
                .scaleEffect(variant == 0 ? 1 : 1.025)
                .overlay {
                    LinearGradient(
                        colors: [
                            .clear,
                            accent.opacity(variant == 0 ? 0.02 : 0.12),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }

            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(.white.opacity(0.16), lineWidth: 2)
                .padding(20)
        }
        .clipped()
    }

    @ViewBuilder
    private var applicationIcon: some View {
        #if os(tvOS)
        Image("BrandMark")
            .resizable()
        #else
        Image("AppIconPreview")
            .resizable()
        #endif
    }
}

struct ImmersiveArtworkFallback: View {
    var palette: ImmersiveArtworkPalette = .fallback

    var body: some View {
        #if os(macOS)
        MacDefaultArtwork()
        #else
        ZStack {
            LinearGradient(
                colors: [palette.primary.opacity(0.72), palette.secondary.opacity(0.92)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "music.note")
                .font(.system(size: 44, weight: .medium))
                .foregroundStyle(.white.opacity(0.72))
                .symbolRenderingMode(.hierarchical)
        }
        #endif
    }
}

// MARK: - 胶片颗粒

/// 满幅胶片颗粒。设计稿用 feTurbulence 噪声图平铺 + overlay 混合,这里换成
/// 一次性生成的 128×128 灰度噪点位图平铺,观感一致而运行时开销为零。
struct ImmersiveGrain: View {
    var opacity: Double = 0.07

    var body: some View {
        if let texture = ImmersiveGrainTexture.image {
            texture
                .resizable(resizingMode: .tile)
                .opacity(opacity)
                .blendMode(.overlay)
                .allowsHitTesting(false)
        }
    }
}

private enum ImmersiveGrainTexture {
    static let image: Image? = make()

    private static func make() -> Image? {
        let side = 128
        let bytesPerRow = side * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * side)

        // 固定种子的线性同余:每次启动噪点分布一致,否则前后两次进入沉浸播放
        // 颗粒会整体跳一下。
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for index in stride(from: 0, to: pixels.count, by: 4) {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let value = UInt8(truncatingIfNeeded: state >> 33)
            pixels[index] = value
            pixels[index + 1] = value
            pixels[index + 2] = value
            pixels[index + 3] = 255
        }

        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                  width: side,
                  height: side,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              )
        else { return nil }

        return Image(decorative: cgImage, scale: 1)
    }
}

// MARK: - 暗角

/// 满幅暗角。半径取对角线的 0.62 倍,画面四角正好落在最深的一档,
/// 边缘中点则更浅——这与设计稿椭圆渐变的观感一致,且不需要各向异性缩放。
struct ImmersiveVignette: View {
    var color: Color
    var center: UnitPoint = UnitPoint(x: 0.5, y: 0.46)
    /// 中心多大比例内完全透明
    var clearStop: Double = 0.34
    var strength: Double = 0.72

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let height = max(geometry.size.height, 1)
            let diagonal = (width * width + height * height).squareRoot()

            RadialGradient(
                stops: [
                    .init(color: color.opacity(0), location: clearStop),
                    .init(color: color.opacity(strength), location: 0.84),
                    .init(color: color, location: 1),
                ],
                center: center,
                startRadius: 0,
                endRadius: diagonal * 0.62
            )
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 休憩层

/// 全屏播放闲置后的休憩层：左下角是时钟、当前歌词、歌名与「艺人 · 专辑」。
/// 休憩时舞台自己的文字已经淡出（`ImmersiveStageView.isResting`），画面上只剩这一组可读文字，
/// 不会再和各效果排在底部的标题、歌词叠在一起。
struct ImmersiveAmbientRestOverlay: View {
    var metrics: ImmersiveStageMetrics
    /// 当前歌词行；没有可用歌词时为 nil，歌名顶上这一行。
    var lyric: String?
    var title: String
    var subtitle: String

    @Environment(\.lyricsTypeface) private var lyricsTypeface

    var body: some View {
        let hasLyric = lyric != nil
        // 大画布按 1920 宽缩放,Mac 小窗口里歌词会缩到九号字:几样都设下限。
        let clockSize = metrics.font(metrics.isPortrait ? 62 : 54, minimum: 34)
        let lineSize = metrics.font(metrics.isPortrait ? 24 : 22, minimum: 17)
        let titleSize = hasLyric ? metrics.font(16, minimum: 13) : lineSize

        TimelineView(.everyMinute) { context in
            VStack(alignment: .leading, spacing: metrics.s(12)) {
                Text(context.date.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: clockSize, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(ImmersiveStagePalette.ink)
                if let lyric {
                    lyricsTypeface.text(lyric, size: lineSize, weight: .medium)
                        .foregroundStyle(ImmersiveStagePalette.text.opacity(0.78))
                        .lineLimit(2)
                }
                VStack(alignment: .leading, spacing: metrics.s(4)) {
                    Text(title)
                        .font(.system(size: titleSize, weight: hasLyric ? .semibold : .medium))
                        .foregroundStyle(ImmersiveStagePalette.text.opacity(hasLyric ? 0.62 : 0.78))
                        .lineLimit(2)
                    Text(subtitle)
                        .font(.system(size: metrics.font(14, minimum: 12)))
                        .foregroundStyle(ImmersiveStagePalette.text.opacity(0.42))
                        .lineLimit(1)
                }
            }
            // 两侧各按自己的安全区让位(折叠屏的系统竖栏只在一侧)。
            .padding(.leading, max(metrics.safeArea.leading + 28, metrics.s(30)))
            .padding(.trailing, max(metrics.safeArea.trailing + 28, metrics.s(30)))
            .padding(.bottom, max(metrics.safeArea.bottom + 38, metrics.s(54)))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 右上角时钟

/// 展示屏右上角的时钟。大屏带星期与日期,手机横屏待机只留时间。
struct ImmersiveStageClock: View {
    var showsDate: Bool
    var timeSize: CGFloat
    var dateSize: CGFloat
    var tint: Color = ImmersiveStagePalette.text

    var body: some View {
        TimelineView(.everyMinute) { context in
            VStack(alignment: .trailing, spacing: dateSize * 0.35) {
                Text(context.date.formatted(.dateTime.hour().minute()))
                    .font(.system(size: timeSize, weight: .regular))
                    .monospacedDigit()
                    .tracking(-timeSize * 0.02)
                    .foregroundStyle(tint.opacity(0.90))

                if showsDate {
                    Text(dateLine(for: context.date))
                        .font(.system(size: dateSize, weight: .regular))
                        .tracking(dateSize * 0.14)
                        .textCase(.uppercase)
                        .foregroundStyle(tint.opacity(0.42))
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func dateLine(for date: Date) -> String {
        let weekday = date.formatted(.dateTime.weekday(.wide))
        let day = date.formatted(.dateTime.month().day())
        return "\(weekday) · \(day)"
    }
}

// MARK: - 底边发丝进度条

/// 贴着屏幕最下缘的一条发丝进度。五种风格共用同一根,且不参与控件的空闲
/// 淡出——画面再安静也能一眼看出播到哪儿。
struct ImmersiveHairlineProgress: View {
    var fraction: Double
    var height: CGFloat
    var accent: Color = ImmersiveStagePalette.accent300
    var trackOpacity: Double = 0.12

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(ImmersiveStagePalette.text.opacity(trackOpacity))
                Rectangle()
                    .fill(accent)
                    .frame(width: geometry.size.width * clamped)
            }
        }
        .frame(height: height)
        .allowsHitTesting(false)
    }

    private var clamped: Double {
        fraction.isFinite ? min(max(fraction, 0), 1) : 0
    }
}

// MARK: - 玻璃药丸

/// 浮在画面上的控件底座：26+ 用高透 Liquid Glass，低版本与 tvOS 退回轻透材质。
struct ImmersiveGlassPill<Content: View>: View {
    var horizontalPadding: CGFloat
    var verticalPadding: CGFloat
    var isLight: Bool = false
    /// tvOS 焦点层需要越过胶囊边界，避免放大、上抬后的描边被裁切。
    var clipsContent: Bool = true
    @ViewBuilder var content: () -> Content
    @Environment(\.immersiveLightChrome) private var lightChrome
    private var usesLightGlass: Bool { isLight || lightChrome }

    @ViewBuilder
    var body: some View {
        let darkTint = Color(red: 0.071, green: 0.075, blue: 0.122)
        let padded = content().padding(.horizontal, horizontalPadding).padding(.vertical, verticalPadding)
        #if !os(tvOS)
        if clipsContent, #available(iOS 26.0, macOS 26.0, *) {
            let tint: Color = usesLightGlass ? .white.opacity(0.14) : darkTint.opacity(0.24)
            padded.glassEffect(.clear.tint(tint), in: Capsule(style: .continuous))
        } else {
            fallbackPill(padded, darkTint: darkTint)
        }
        #else
        fallbackPill(padded, darkTint: darkTint)
        #endif
    }

    @ViewBuilder
    private func fallbackPill(_ content: some View, darkTint: Color) -> some View {
        let surface = content
            .background {
                Capsule(style: .continuous).fill(.ultraThinMaterial)
                    .environment(\.colorScheme, usesLightGlass ? .light : .dark)
                Capsule(style: .continuous).fill(usesLightGlass ? Color.white.opacity(0.12) : darkTint.opacity(0.42))
            }
            .overlay {
                let colors: [Color] = [.white.opacity(usesLightGlass ? 0.55 : 0.20), usesLightGlass ? .black.opacity(0.08) : .white.opacity(0.04)]
                Capsule(style: .continuous).strokeBorder(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom), lineWidth: 0.8)
            }
        if clipsContent { surface.clipShape(Capsule(style: .continuous)) } else { surface }
    }
}

private struct ImmersiveGlassCircle: ViewModifier {
    let tint: Color
    var isSelected = false
    var isInteractive = true
    @Environment(\.immersiveLightChrome) private var lightChrome

    func body(content: Content) -> some View {
        #if !os(tvOS)
        if #available(iOS 26.0, macOS 26.0, *) {
            let fill: Color = isSelected ? tint.opacity(lightChrome ? 0.16 : 0.20) : (lightChrome ? .white.opacity(0.12) : .black.opacity(0.18))
            content.glassEffect(.clear.tint(fill).interactive(isInteractive), in: Circle())
                .overlay { if isSelected { Circle().strokeBorder(tint.opacity(lightChrome ? 0.50 : 0.62), lineWidth: 1.0) } }
                .contentShape(Circle())
        } else {
            legacy(content)
        }
        #else
        legacy(content)
        #endif
    }

    private func legacy(_ content: Content) -> some View {
        let stroke: Color = isSelected ? tint.opacity(0.62) : (lightChrome ? .black.opacity(0.10) : .white.opacity(0.20))
        return content
            .background {
                Circle().fill(.ultraThinMaterial).environment(\.colorScheme, lightChrome ? .light : .dark)
                Circle().fill(isSelected ? tint.opacity(0.18) : (lightChrome ? .white.opacity(0.10) : .black.opacity(0.16)))
            }
            .overlay { Circle().strokeBorder(stroke, lineWidth: isSelected ? 1.1 : 0.8) }
            .contentShape(Circle())
    }
}

extension View {
    func immersiveGlassCircle(tint: Color = ImmersiveStagePalette.ink, isSelected: Bool = false, isInteractive: Bool = true) -> some View {
        modifier(ImmersiveGlassCircle(tint: tint, isSelected: isSelected, isInteractive: isInteractive))
    }
}

/// 同一层级的圆形玻璃动作外观。Button 与 Menu 共用这一个 label。
struct ImmersiveGlassActionLabel: View {
    var symbol: String
    var tint: Color = ImmersiveStagePalette.ink
    var diameter: CGFloat = 44
    var isSelected = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: diameter * 0.34, weight: .semibold))
            .foregroundStyle(isSelected ? tint : tint.opacity(0.88))
            .frame(width: diameter, height: diameter)
            .immersiveGlassCircle(tint: tint, isSelected: isSelected)
    }
}

/// 同一层级的圆形动作按钮。只有设计指定为浮动玻璃动作时才使用。
struct ImmersiveGlassActionButton: View {
    var symbol: String
    var label: LocalizedStringKey
    var tint: Color = ImmersiveStagePalette.ink
    var diameter: CGFloat = 44
    var isSelected = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            ImmersiveGlassActionLabel(symbol: symbol, tint: tint, diameter: diameter, isSelected: isSelected)
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .pmPointingHand()
        #endif
        .accessibilityLabel(Text(label))
    }
}

// MARK: - 跳动的均衡器小条

/// 规格串前面那一小簇跳动竖条。对应设计稿 CSS 的 `omEq` 关键帧
/// (scaleY .28 → 1,相邻条错开 0.22s)。
struct ImmersiveEqualizerTicks: View {
    @Environment(\.immersiveFrameRate) private var frameRate
    @Environment(\.immersiveMotionIntensity) private var motion
    var isAnimating: Bool
    var color: Color
    var barWidth: CGFloat
    var barHeight: CGFloat
    var spacing: CGFloat
    var count: Int = 4

    var body: some View {
        TimelineView(.animation(minimumInterval: frameRate.minimumInterval(base: 1 / 20), paused: !isAnimating)) { context in
            let time = isAnimating ? context.date.timeIntervalSinceReferenceDate * motion.speed : 0
            HStack(alignment: .bottom, spacing: spacing) {
                ForEach(0..<count, id: \.self) { index in
                    Capsule()
                        .fill(color)
                        .frame(width: barWidth, height: barHeight)
                        .scaleEffect(y: level(at: index, time: time), anchor: .bottom)
                }
            }
            .frame(height: barHeight, alignment: .bottom)
        }
        .allowsHitTesting(false)
    }

    private func level(at index: Int, time: TimeInterval) -> CGFloat {
        guard isAnimating else { return 0.55 }
        let phase = (time / 0.9 + Double(index) * 0.244) * .pi
        return CGFloat(0.28 + (sin(phase) + 1) / 2 * 0.72)
    }
}

/// 规格徽标:跳动小条 + 大写、拉开字距的格式串。
struct ImmersiveFormatBadge: View {
    var text: String
    var isAnimating: Bool
    var fontSize: CGFloat
    var tint: Color = ImmersiveStagePalette.accent200

    var body: some View {
        HStack(spacing: fontSize * 0.78) {
            ImmersiveEqualizerTicks(
                isAnimating: isAnimating,
                color: tint,
                barWidth: max(1.5, fontSize * 0.17),
                barHeight: fontSize * 0.9,
                spacing: max(1.5, fontSize * 0.17)
            )

            Text(text)
                .font(.system(size: fontSize, weight: .regular))
                .tracking(fontSize * 0.18)
                .textCase(.uppercase)
                .lineLimit(1)
        }
        .foregroundStyle(tint)
    }
}

// MARK: - 光雾 Aurora Drift

/// 三层光雾以不同速度漂移(26s / 34s / 19s)。
///
/// 设计稿写的是 `radial-gradient` + `blur(96px)`;这里改成落点更软的多档
/// RadialGradient 直接出图,省掉整屏实时高斯模糊——Apple TV 的 GPU 扛不住
/// 1080p 每帧一次 96pt 模糊,而两者观感几乎没有差别。
struct ImmersiveAuroraBackdrop: View {
    @Environment(\.immersiveFrameRate) private var frameRate
    @Environment(\.immersiveMotionIntensity) private var motion
    var isAnimating: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: frameRate.minimumInterval(base: 1 / 15), paused: !isAnimating)) { context in
            let time = isAnimating ? context.date.timeIntervalSinceReferenceDate * motion.speed : 0

            GeometryReader { geometry in
                let side = max(geometry.size.width, geometry.size.height)
                ZStack {
                    ImmersiveStagePalette.night

                    softGlow(ImmersiveStagePalette.violet, radius: side * 0.52, opacity: 0.92)
                        .frame(width: side * 1.5, height: side * 1.5)
                        .position(
                            x: geometry.size.width * 0.30 + drift(time, period: 26, amplitude: side * 0.06),
                            y: geometry.size.height * 0.34 + drift(time, period: 31, amplitude: side * 0.04)
                        )

                    softGlow(ImmersiveStagePalette.indigo, radius: side * 0.48, opacity: 0.88)
                        .frame(width: side * 1.4, height: side * 1.4)
                        .position(
                            x: geometry.size.width * 0.70 - drift(time, period: 34, amplitude: side * 0.07),
                            y: geometry.size.height * 0.62 - drift(time, period: 29, amplitude: side * 0.05)
                        )

                    softGlow(ImmersiveStagePalette.lilac, radius: side * 0.33, opacity: 0.55)
                        .frame(width: side, height: side)
                        .position(
                            x: geometry.size.width * 0.58 + drift(time, period: 19, amplitude: side * 0.05),
                            y: geometry.size.height * 0.24 + drift(time, period: 23, amplitude: side * 0.04)
                        )
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
            }
        }
        .allowsHitTesting(false)
    }

    private func drift(_ time: TimeInterval, period: Double, amplitude: CGFloat) -> CGFloat {
        guard isAnimating else { return 0 }
        return CGFloat(sin(time / period * 2 * .pi)) * amplitude
    }

    private func softGlow(_ color: Color, radius: CGFloat, opacity: Double) -> some View {
        RadialGradient(
            stops: [
                .init(color: color.opacity(opacity), location: 0),
                .init(color: color.opacity(opacity * 0.52), location: 0.30),
                .init(color: color.opacity(opacity * 0.16), location: 0.58),
                .init(color: color.opacity(0), location: 1),
            ],
            center: .center,
            startRadius: 0,
            endRadius: radius
        )
    }
}

// MARK: - 液态铬 Liquid Chrome

/// 两层锥形渐变反向自转(90s / 60s)并重度虚化,形成缓慢流动的虹彩金属。
struct ImmersiveLiquidChromeBackdrop: View {
    @Environment(\.immersiveFrameRate) private var frameRate
    @Environment(\.immersiveMotionIntensity) private var motion
    var isAnimating: Bool
    /// 模糊半径。整屏只此一处模糊,tvOS 传更小的值以降低填充率压力。
    var blurRadius: CGFloat = 90

    var body: some View {
        TimelineView(.animation(minimumInterval: frameRate.minimumInterval(base: 1 / 15), paused: !isAnimating)) { context in
            let time = isAnimating ? context.date.timeIntervalSinceReferenceDate * motion.speed : 0

            GeometryReader { geometry in
                // 渐变层远大于视口,模糊在边缘取样到的仍是渐变本身,不会透出空白。
                let side = max(geometry.size.width, geometry.size.height) * 1.9
                ZStack {
                    ImmersiveStagePalette.obsidian

                    ZStack {
                        AngularGradient(
                            colors: [
                                ImmersiveStagePalette.lilac,
                                ImmersiveStagePalette.indigo,
                                ImmersiveStagePalette.orchid,
                                ImmersiveStagePalette.accent600,
                                ImmersiveStagePalette.accent700,
                                ImmersiveStagePalette.lilac,
                            ],
                            center: .center
                        )
                        .frame(width: side, height: side)
                        .rotationEffect(.degrees(angle(time, period: 90)))
                        .saturation(1.25)
                        .opacity(0.9)

                        AngularGradient(
                            stops: [
                                .init(color: ImmersiveStagePalette.lilac.opacity(0.7), location: 0),
                                .init(color: ImmersiveStagePalette.plum.opacity(0.2), location: 0.30),
                                .init(color: ImmersiveStagePalette.orchid.opacity(0.6), location: 0.58),
                                .init(color: ImmersiveStagePalette.plum.opacity(0.2), location: 0.78),
                                .init(color: ImmersiveStagePalette.lilac.opacity(0.7), location: 1),
                            ],
                            center: .center,
                            angle: .degrees(180)
                        )
                        .frame(width: side * 0.8, height: side * 0.8)
                        .rotationEffect(.degrees(-angle(time, period: 60)))
                        .opacity(0.5)
                    }
                    .blur(radius: blurRadius)
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
            }
        }
        .allowsHitTesting(false)
    }

    private func angle(_ time: TimeInterval, period: Double) -> Double {
        guard isAnimating else { return 0 }
        return time.truncatingRemainder(dividingBy: period) / period * 360
    }
}

// MARK: - 环形频谱 Radial Spectrum

/// 一圈频谱柱绕着圆形封面,整环缓慢自转,柱体向内渐隐。
///
/// 72 根柱子合成一条 Path 一次填充,渐变用以环心为中心的 RadialGradient——
/// 柱子本来就沿半径方向排布,所以一个径向渐变等价于给每根柱子各画一遍纵向渐变。
struct ImmersiveSpectrumRing: View {
    @Environment(\.immersiveFrameRate) private var frameRate
    @Environment(\.immersiveMotionIntensity) private var motion
    /// 0...1 的真实频段强度。少于 barCount 时镜像插值；为空时保持静止基线。
    var levels: [CGFloat]
    var barCount: Int = 72
    /// 环内侧留给封面的半径占比
    var innerRatio: CGFloat = 0.60
    var barWidth: CGFloat
    var isAnimating: Bool
    var tint: Color = ImmersiveStagePalette.accent200
    /// 播放状态只控制真实数据到来后的整体旋转，不生成替代波形。
    var isPlaying: Bool = true
    /// 整环自转周期(秒)
    var spinPeriod: Double = 120

    var body: some View {
        // 柱高跟着频谱发布重画；这条时间表只管自转（两分钟一圈），电视上不必比 24 次更勤，
        // 否则和频谱发布错开，两层频谱环（其中一层整块模糊）一帧里可能画两遍。
        TimelineView(.animation(minimumInterval: frameRate.minimumInterval(base: 1 / 24, televisionFloor: 1 / 24), paused: !isAnimating)) { context in
            let time = context.date.timeIntervalSinceReferenceDate * motion.speed
            let hasSignal = levels.contains { $0 > 0.002 }
            let spin = isAnimating && hasSignal
                ? time.truncatingRemainder(dividingBy: spinPeriod) / spinPeriod * 360
                : 0

            Canvas(rendersAsynchronously: true) { canvas, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let outer = min(size.width, size.height) / 2
                let inner = outer * innerRatio
                let span = outer - inner
                guard span > 1, barCount > 0 else { return }

                var path = Path()
                for index in 0..<barCount {
                    let level = levels.isEmpty
                        ? 0
                        : mirroredLevel(at: index, outputCount: barCount, source: levels)
                    let length = span * (0.08 + level * 0.92)
                    let bar = Path(
                        roundedRect: CGRect(
                            x: -barWidth / 2,
                            y: -outer,
                            width: barWidth,
                            height: length
                        ),
                        cornerRadius: barWidth / 2
                    )
                    let radians = Double(index) / Double(barCount) * 2 * .pi
                    path.addPath(
                        bar,
                        transform: CGAffineTransform(rotationAngle: radians)
                            .concatenating(CGAffineTransform(translationX: center.x, y: center.y))
                    )
                }

                canvas.fill(
                    path,
                    with: .radialGradient(
                        Gradient(colors: [
                            tint.opacity(0.14),
                            tint.opacity(0.98),
                        ]),
                        center: center,
                        startRadius: inner,
                        endRadius: outer
                    )
                )
            }
            .rotationEffect(.degrees(spin))
        }
        .allowsHitTesting(false)
    }

    /// 频谱从顶部沿左右两侧低频→高频镜像展开。直接把低到高频绕一整圈会
    /// 让低频全部堆在单侧，看起来像一半在跳、另一半没有声音。
    private func mirroredLevel(at index: Int, outputCount: Int, source: [CGFloat]) -> CGFloat {
        guard !source.isEmpty, outputCount > 0 else { return 0 }
        guard source.count > 1 else { return min(max(source[0], 0), 1) }
        let phase = Double(index) / Double(outputCount)
        let folded = phase <= 0.5 ? phase * 2 : (1 - phase) * 2
        let position = folded * Double(source.count - 1)
        let lower = min(Int(floor(position)), source.count - 1)
        let upper = min(lower + 1, source.count - 1)
        let fraction = CGFloat(position - floor(position))
        let value = source[lower] + (source[upper] - source[lower]) * fraction
        return min(max(value, 0), 1)
    }
}

// MARK: - 封面卡片

/// 展示屏中央那块封面:玻璃描边 + 彩色投影 + 斜向镜面高光。
/// `chrome` 打开时换成液态铬那一版更亮的描边与更强的高光。
struct ImmersiveArtworkPlate<Artwork: View>: View {
    var side: CGFloat
    var cornerRadius: CGFloat
    var chrome: Bool = false
    var glowColor: Color = ImmersiveStagePalette.accent700
    @ViewBuilder var artwork: (CGFloat) -> Artwork

    var body: some View {
        artwork(side)
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: .white.opacity(chrome ? 0.34 : 0.17), location: 0),
                                .init(color: .white.opacity(chrome ? 0.06 : 0.03), location: 0.16),
                                .init(color: .white.opacity(0), location: 0.34),
                                .init(color: .white.opacity(0), location: 0.68),
                                .init(color: .white.opacity(chrome ? 0.12 : 0), location: 1),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .allowsHitTesting(false)
            }
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.white.opacity(chrome ? 0.30 : 0.13), lineWidth: 1)
            }
            .shadow(
                color: chrome ? .black.opacity(0.80) : glowColor.opacity(0.85),
                radius: side * 0.16,
                y: side * 0.10
            )
    }
}

/// 封面下方那一片倒影:同色渐变 + 竖向渐隐遮罩。
struct ImmersiveArtworkReflection: View {
    var width: CGFloat
    var height: CGFloat
    var cornerRadius: CGFloat
    var tint: Color = ImmersiveStagePalette.lilac

    var body: some View {
        LinearGradient(
            colors: [tint.opacity(0.5), ImmersiveStagePalette.plum.opacity(0.3), .clear],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(width: width, height: height)
        .clipShape(
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: cornerRadius,
                bottomTrailingRadius: cornerRadius,
                topTrailingRadius: 0,
                style: .continuous
            )
        )
        .opacity(0.26)
        .blur(radius: 5)
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.8), location: 0),
                    .init(color: .clear, location: 0.8),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 星场 Star Field

/// 三层确定性星点分别以 32 / 46 / 62 秒漂移；没有随机状态，也不会在重绘时闪烁。
struct ImmersiveStarFieldBackdrop: View {
    @Environment(\.immersiveFrameRate) private var frameRate
    @Environment(\.immersiveMotionIntensity) private var motion
    var isAnimating: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: frameRate.minimumInterval(base: 1 / 15), paused: !isAnimating)) { context in
            let time = isAnimating ? context.date.timeIntervalSinceReferenceDate * motion.speed : 0
            Canvas(rendersAsynchronously: true) { canvas, size in
                canvas.fill(Path(CGRect(origin: .zero, size: size)), with: .color(ImmersiveStagePalette.obsidian))
                for layer in 0..<3 {
                    let count = [150, 92, 48][layer]
                    let period = [46.0, 32.0, 62.0][layer]
                    let radius = [0.7, 1.1, 1.7][layer]
                    let opacity = [0.28, 0.44, 0.66][layer]
                    let phase = time / period
                    for index in 0..<count {
                        let seed = Double(index + layer * 317)
                        let x = wrapped(fract(sin(seed * 12.9898) * 43_758.5453) + phase * (layer.isMultiple(of: 2) ? 0.016 : -0.012))
                        let y = wrapped(fract(sin(seed * 78.233) * 12_345.6789) + phase * (layer == 1 ? 0.010 : -0.008))
                        let rect = CGRect(
                            x: x * size.width,
                            y: y * size.height,
                            width: radius * 2,
                            height: radius * 2
                        )
                        canvas.fill(Path(ellipseIn: rect), with: .color(.white.opacity(opacity)))
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func fract(_ value: Double) -> Double { value - floor(value) }
    private func wrapped(_ value: Double) -> Double {
        let result = value.truncatingRemainder(dividingBy: 1)
        return result < 0 ? result + 1 : result
    }
}

// MARK: - 声纹地形 Contour

/// 两组椭圆轮廓以 44 / 66 秒反向旋转，并用 12 秒周期轻微呼吸。
struct ImmersiveContourBackdrop: View {
    @Environment(\.immersiveFrameRate) private var frameRate
    @Environment(\.immersiveMotionIntensity) private var motion
    var isAnimating: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: frameRate.minimumInterval(base: 1 / 15), paused: !isAnimating)) { context in
            let time = isAnimating ? context.date.timeIntervalSinceReferenceDate * motion.speed : 0
            GeometryReader { geometry in
                let pulse = isAnimating ? 1 + CGFloat(sin(time / 12 * 2 * .pi)) * 0.035 : 1
                ZStack {
                    contourSet(size: geometry.size, rotation: angle(time, 44), opacity: 0.33)
                    contourSet(size: geometry.size, rotation: -angle(time, 66), opacity: 0.17)
                        .scaleEffect(1.08)
                }
                .scaleEffect(pulse)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
            }
        }
        .allowsHitTesting(false)
    }

    private func contourSet(size: CGSize, rotation: Double, opacity: Double) -> some View {
        Canvas(rendersAsynchronously: true) { canvas, canvasSize in
            let center = CGPoint(x: canvasSize.width * 0.66, y: canvasSize.height * 0.56)
            let maxRadius = max(canvasSize.width, canvasSize.height) * 0.82
            for index in 0..<30 {
                let ratio = CGFloat(index + 1) / 30
                let width = maxRadius * ratio * 2
                let height = width * (0.48 + CGFloat(index % 5) * 0.018)
                var path = Path(ellipseIn: CGRect(
                    x: center.x - width / 2,
                    y: center.y - height / 2,
                    width: width,
                    height: height
                ))
                path = path.applying(CGAffineTransform(translationX: CGFloat(index % 4) * 4, y: CGFloat(index % 3) * -3))
                canvas.stroke(
                    path,
                    with: .color(ImmersiveStagePalette.accent300.opacity(opacity * (0.46 + Double(ratio) * 0.54))),
                    lineWidth: max(0.6, 1.25 - ratio * 0.45)
                )
            }
        }
        .rotationEffect(.degrees(rotation))
    }

    private func angle(_ time: TimeInterval, _ period: Double) -> Double {
        guard isAnimating else { return 0 }
        return time.truncatingRemainder(dividingBy: period) / period * 360
    }
}

@MainActor
@Observable
final class ImmersiveDiscPosition {
    private(set) var value: CGPoint
    private(set) var isDragging = false
    private var dragOrigin: CGPoint?
    private let defaults: UserDefaults
    private static let xKey = "immersiveDiscPositionX"
    private static let yKey = "immersiveDiscPositionY"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        value = ImmersiveDiscLayout.clamped(CGPoint(
            x: defaults.object(forKey: Self.xKey) as? Double ?? 0.5,
            y: defaults.object(forKey: Self.yKey) as? Double ?? 0.5
        ))
    }

    func drag(start: CGPoint, translation: CGSize, layout: ImmersiveDiscLayout) -> Bool {
        if dragOrigin == nil {
            guard layout.containsDisc(start, at: value) else { return false }
            dragOrigin = value
            isDragging = true
        }
        value = layout.translated(dragOrigin ?? value, by: translation)
        return true
    }

    func endDrag() {
        guard isDragging else { return }
        dragOrigin = nil
        isDragging = false
        persist()
    }

    func move(x: CGFloat, y: CGFloat) {
        value = ImmersiveDiscLayout.clamped(CGPoint(x: value.x + x, y: value.y + y))
        persist()
    }

    func reset() {
        value = CGPoint(x: 0.5, y: 0.5)
        persist()
    }

    private func persist() {
        defaults.set(Double(value.x), forKey: Self.xKey)
        defaults.set(Double(value.y), forKey: Self.yKey)
    }
}

enum ImmersiveDiscGeometry {
    static func layout(metrics: ImmersiveStageMetrics, platform: ImmersiveStagePlatform,
                       controlsInset: CGFloat, hasTonearm: Bool) -> ImmersiveDiscLayout {
        let horizontal: CGFloat = switch metrics.layout {
        case .phonePortrait: metrics.s(24)
        case .phoneLandscape: metrics.s(36)
        case .wide: metrics.s(platform == .tvOS ? 118 : 76)
        }
        let left = max(metrics.safeArea.leading, horizontal)
        let right = max(metrics.safeArea.trailing, horizontal)
        let top = metrics.stageContentTopInset(isTV: platform == .tvOS)
        let bottom = max(metrics.safeArea.bottom, metrics.s(14)) + controlsInset
        return ImmersiveDiscLayout(
            content: CGRect(x: left, y: top, width: max(0, metrics.size.width - left - right),
                            height: max(0, metrics.size.height - top - bottom)),
            portrait: metrics.isPortrait, hasTonearm: hasTonearm,
            spacing: metrics.s(metrics.isPortrait ? 24 : (platform == .tvOS ? 90 : 52)),
            // Duo 内屏上唱片按宽(横握)或按高(竖握)封顶,另一头空着;多分一些给唱片。
            artworkShare: metrics.isHandheldCanvas ? (metrics.isPortrait ? 0.64 : 0.62) : nil
        )
    }
}

struct ImmersiveDiscPositionActions: View {
    var position: ImmersiveDiscPosition

    var body: some View {
        Button { position.move(x: -0.15, y: 0) } label: {
            Label("immersive_disc_move_left", systemImage: "arrow.left")
        }
        Button { position.move(x: 0.15, y: 0) } label: {
            Label("immersive_disc_move_right", systemImage: "arrow.right")
        }
        Button { position.move(x: 0, y: -0.15) } label: {
            Label("immersive_disc_move_up", systemImage: "arrow.up")
        }
        Button { position.move(x: 0, y: 0.15) } label: {
            Label("immersive_disc_move_down", systemImage: "arrow.down")
        }
        Button { position.reset() } label: {
            Label("reset", systemImage: "arrow.counterclockwise")
        }
    }
}


struct ImmersiveDiscMenu: View {
    @Binding var style: ImmersiveDiscStyle
    var position: ImmersiveDiscPosition

    var body: some View {
        Picker("immersive_disc_style", selection: $style) {
            ForEach(ImmersiveDiscStyle.allCases) { style in
                Label(LocalizedStringKey(style.titleKey), systemImage: style.symbol).tag(style)
            }
        }
        .pickerStyle(.inline)
        Section("immersive_disc_position") {
            ImmersiveDiscPositionActions(position: position)
        }
    }
}
