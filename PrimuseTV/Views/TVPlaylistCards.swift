#if os(tvOS)
import PrimuseKit
import SwiftUI
import UIKit

// MARK: - 样式、颜色和尺寸

extension TVPlaylistCardStyle {
    var title: String {
        switch self {
        case .sleeve: String(localized: "playlist_card_style_sleeve")
        case .disc: String(localized: "playlist_card_style_disc")
        case .mosaic: String(localized: "playlist_card_style_mosaic")
        }
    }

    var systemImage: String {
        switch self {
        case .sleeve: "square.stack"
        case .disc: "opticaldisc"
        case .mosaic: "square.grid.2x2"
        }
    }
}

extension TVPlaylist {
    /// 封套、碟片的底色：「我喜欢」和三档星级各有固定的一种，别的按 id 取。不看封面的颜色。
    var cardTone: TVPlaylistCardTone {
        switch kind {
        case .liked: .liked
        case .disliked: .disliked
        case .rated: .stars(id == "rating:5" ? 5 : id == "rating:4" ? 4 : 3)
        case .normal, .smart: .tone(forPlaylistID: id)
        }
    }
}

/// 画在卡片上的那张歌单。
///
/// `TVPlaylist` 只按 id 判等，SwiftUI 也拿它判断视图变没变：改了名、换了歌都看不出来，卡片就停在旧的样子。
/// 存着一张歌单又要画它的视图用这个存，名字、首数和拼封面的几首也一起比。不比 `artworkSignature`：动了别的歌单它也变。
@propertyWrapper
struct TVDrawnPlaylist: Equatable {
    let wrappedValue: TVPlaylist

    init(wrappedValue: TVPlaylist) {
        self.wrappedValue = wrappedValue
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        let old = lhs.wrappedValue, new = rhs.wrappedValue
        return old.id == new.id && old.name == new.name && old.count == new.count
            && old.artworkCandidates == new.artworkCandidates
    }
}

/// 封套的样子，长度都按封套边长的比例。
enum TVPlaylistSleeveLook {
    /// 平时绕左边的书脊转开的角度。
    static let angle: Double = 15
    /// 透视压得浅：远的那条边只矮一成，转开的封套始终在自己的位置里，不盖住旁边那张。
    static let perspective: CGFloat = 0.45
    /// 唱片从右边露出来多少：平时，转正以后。
    static let peek: CGFloat = 0.25
    static let slideOut: CGFloat = 0.42
    static let record: CGFloat = 0.945
    /// 圆标占唱片的比例。
    static let label: CGFloat = 0.39
    static let focusScale: CGFloat = 1.045

    static func nameBox(_ art: CGFloat) -> PlaylistNameFit.Box {
        let side = Double(art)
        return PlaylistNameFit.Box(width: (side * 0.79).rounded(), height: (side * 0.7).rounded(), maximumLines: 3,
                                   maximumFontSize: side * 0.2, minimumFontSize: 22)
    }
}

/// 碟片的样子，长度都按碟片直径的比例。
enum TVPlaylistDiscLook {
    /// 得到焦点时盘面转过的角度：反光跟着走，字不动。
    static let turn: Double = 70
    static let focusScale: CGFloat = 1.06
    /// 名字那一块的上沿、首数的上沿：一个在中间那圈透明塑料上面，一个在下面。
    static let nameTop: CGFloat = 0.13
    static let countTop: CGFloat = 0.655

    static func nameBox(_ art: CGFloat) -> PlaylistNameFit.Box {
        let side = Double(art)
        return PlaylistNameFit.Box(width: (side * 0.66).rounded(), height: (side * 0.225).rounded(), maximumLines: 2,
                                   maximumFontSize: side * 0.165, minimumFontSize: 20)
    }
}

/// 一张歌单卡片占多大。各排的高度在卡片建出来之前就定得下来（见 `TVPlaylistsView`）。
struct TVPlaylistCardMetrics: Equatable {
    let style: TVPlaylistCardStyle
    /// 卡片占的宽度，焦点框也这么宽。封套右边给滑出来的唱片留了位置。
    let width: CGFloat
    /// 封套、碟片、封面方块的边长。
    let art: CGFloat
    /// 图下面那一段的高度：拼贴是标题栏，封套和碟片是一行小字。
    let footer: CGFloat

    var height: CGFloat { art + footer }

    init(style: TVPlaylistCardStyle, width: CGFloat) {
        // 页面刚建出来、还没量到宽度时传进来的可能是负数。
        let width = max(0, width)
        self.style = style
        self.width = width
        switch style {
        case .sleeve:
            art = (width / (1 + TVPlaylistSleeveLook.slideOut)).rounded(.down)
            footer = 48
        case .disc:
            art = min(width, 272).rounded(.down)
            footer = 54
        case .mosaic:
            art = width
            footer = 96
        }
    }

    /// 一级页横排里的一张。1920 宽的屏上一屏露出五六张，看得出还能往右翻。
    init(shelf style: TVPlaylistCardStyle) {
        switch style {
        case .sleeve: self.init(style: style, width: 324)
        case .disc: self.init(style: style, width: 272)
        case .mosaic: self.init(style: style, width: 260)
        }
    }

    /// 横排里相邻两张隔多远：放得下得到焦点时放大的那一点。
    var shelfSpacing: CGFloat {
        switch style {
        case .sleeve: 24
        case .disc: 34
        case .mosaic: 32
        }
    }
}

// MARK: - 名字

/// 歌单名在封套、碟片上怎么排。分词、量字在后台做，排过的记着：卡片转动、滚回来时不再算。
@MainActor
enum TVPlaylistNameSetting {
    struct Key: Hashable, Sendable {
        let name: String
        let box: PlaylistNameFit.Box
    }

    /// 记满这么多就清空重来：一台电视上看得到的歌单没有几张，不会反复清。
    private static let capacity = 600
    private static var known: [Key: PlaylistNameFit] = [:]

    static func settled(_ key: Key) -> PlaylistNameFit? { known[key] }

    static func fit(_ key: Key) async -> PlaylistNameFit {
        if let fit = known[key] { return fit }
        let fit = await Task.detached(priority: .userInitiated) { TVPlaylistNameSetting.measured(key) }.value
        if known.count >= capacity { known.removeAll(keepingCapacity: true) }
        known[key] = fit
        return fit
    }

    /// 系统的衬线字小的时候比大的时候松一点：先按最大的字量，定下来小得多就按那个大小再量一遍。
    nonisolated static func measured(_ key: Key) -> PlaylistNameFit {
        let fit = measured(key, at: key.box.maximumFontSize)
        guard fit.fontSize < key.box.maximumFontSize * 0.9 else { return fit }
        return measured(key, at: fit.fontSize)
    }

    /// 量字用的和界面上写的（`TVPlaylistNameLines`）是同一种字。
    private nonisolated static func measured(_ key: Key, at size: Double) -> PlaylistNameFit {
        let system = UIFont.systemFont(ofSize: CGFloat(size), weight: .heavy)
        let font = system.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: CGFloat(size)) } ?? system
        let segments = PlaylistNameFit.segments(of: key.name, widest: key.box.width / key.box.minimumFontSize) { text in
            Double((text as NSString).size(withAttributes: [.font: font]).width) / size
        }
        return PlaylistNameFit.fitting(segments, in: key.box)
    }
}

/// 印在封套、碟片上的歌单名：深色大字，占 `box` 那么大一块。
struct TVPlaylistNameLines: View {
    let name: String
    let box: PlaylistNameFit.Box
    let alignment: Alignment
    @State private var fitted: (key: TVPlaylistNameSetting.Key, fit: PlaylistNameFit)?

    var body: some View {
        let key = TVPlaylistNameSetting.Key(name: name, box: box)
        let fit: PlaylistNameFit? = fitted?.key == key ? fitted?.fit : TVPlaylistNameSetting.settled(key)
        VStack(alignment: alignment.horizontal, spacing: 0) {
            if let fit {
                ForEach(Array(fit.lines.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line)
                        // 字的大小由封套的大小定，排不下时才变小，不跟着系统文字大小走。
                        .font(.system(size: CGFloat(fit.fontSize), weight: .heavy, design: .serif))
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)
                        .frame(height: CGFloat(fit.fontSize * PlaylistNameFit.lineHeight))
                }
            }
        }
        .foregroundStyle(TVPlaylistCardTone.inkColor)
        .frame(width: CGFloat(box.width), height: CGFloat(box.height), alignment: alignment)
        .task(id: key) {
            guard fitted?.key != key else { return }
            let fit = await TVPlaylistNameSetting.fit(key)
            guard !Task.isCancelled else { return }
            fitted = (key, fit)
        }
    }
}

// MARK: - 三种卡片

/// 卡片上的小字：首数，听到一半的再写一句「继续听」。
struct TVPlaylistCardCaption: Equatable {
    /// 智能歌单、「不喜欢的歌」前面有一个小图标，别的没有。
    let symbol: String?
    let count: String
    let isInProgress: Bool

    static var inProgress: String { String(localized: "playlist_page_continue_eyebrow") }
    var text: String { isInProgress ? count + " · " + Self.inProgress : count }
}

private struct TVPlaylistCaptionLine: View {
    let symbol: String?
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 18, weight: .semibold))
            }
            Text(verbatim: text)
                .tvFont(.caption)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
    }
}

/// 唱片封套：一块浅色纸板，上面只有歌单的名字，黑胶从右边露出一截；首数写在下面。
///
/// 平时像插在架子上那样绕左边的书脊转开一点，得到焦点时转正、唱片再滑出来一些。图都是画好的
/// （`TVPlaylistCardArtwork`），动的只有位置和角度。「减弱动态效果」打开时两种样子直接淡入淡出，不转也不放大。
struct TVPlaylistSleeveCard: View {
    let name: String
    let tone: TVPlaylistCardTone
    let caption: TVPlaylistCardCaption
    let metrics: TVPlaylistCardMetrics
    let focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection

    var body: some View {
        // 封套和唱片是一件东西，从右往左排的语言里也不左右对调；只有字靠右。
        let readsLeftToRight = layoutDirection == .leftToRight
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                if reduceMotion {
                    pose(open: focused, nameAlignment: readsLeftToRight ? .topLeading : .topTrailing)
                        .id(focused)
                        .transition(.opacity)
                } else {
                    pose(open: focused, nameAlignment: readsLeftToRight ? .topLeading : .topTrailing)
                }
            }
            .frame(width: metrics.width, height: metrics.art)
            .animation(motion, value: focused)
            TVPlaylistCaptionLine(symbol: caption.symbol, text: caption.text)
                .foregroundStyle(focused ? TVColor.text : TVColor.textMuted)
                .frame(width: readsLeftToRight ? metrics.width : metrics.art, height: metrics.footer,
                       alignment: readsLeftToRight ? .bottomLeading : .bottomTrailing)
        }
        .frame(width: metrics.width, height: metrics.height, alignment: .topLeading)
        .environment(\.layoutDirection, .leftToRight)
        .contentShape(Rectangle())
    }

    private var motion: Animation {
        if reduceMotion { return .easeInOut(duration: 0.2) }
        return focused ? .spring(response: 0.42, dampingFraction: 0.8) : .spring(response: 0.36, dampingFraction: 0.95)
    }

    private func pose(open: Bool, nameAlignment: Alignment) -> some View {
        let art = metrics.art
        let record = (art * TVPlaylistSleeveLook.record).rounded()
        let out = open ? TVPlaylistSleeveLook.slideOut : TVPlaylistSleeveLook.peek
        return ZStack(alignment: .topLeading) {
            ZStack {
                TVPlaylistCardPieceView(piece: .record, side: record)
                TVPlaylistCardPieceView(piece: .label(tone), side: (record * TVPlaylistSleeveLook.label).rounded())
            }
            .offset(x: art * (1 + out) - record, y: (art - record) / 2)
            TVPlaylistCardPieceView(piece: .sleeve(tone), side: art)
            TVPlaylistNameLines(name: name, box: TVPlaylistSleeveLook.nameBox(art), alignment: nameAlignment)
                .padding(.leading, art * 0.105)
                .padding(.top, art * 0.09)
            // 平时稍微压暗，转正的那张最亮。往里缩一点：斜着的时候这一层的边落在纸面里，不出锯齿。
            Rectangle()
                .fill(.black.opacity(0.1))
                .padding(1)
                .frame(width: art, height: art)
                .opacity(open ? 0 : 1)
        }
        .frame(width: metrics.width, height: art, alignment: .topLeading)
        .rotation3DEffect(.degrees(open ? 0 : TVPlaylistSleeveLook.angle), axis: (x: 0, y: 1, z: 0),
                          anchor: .leading, perspective: TVPlaylistSleeveLook.perspective)
        .scaleEffect(open && !reduceMotion ? TVPlaylistSleeveLook.focusScale : 1)
    }
}

/// 印刷碟片：浅色盘面上印着名字和首数。得到焦点时放大一点、盘面转过一个角度，字一直是正的。
struct TVPlaylistDiscCard: View {
    let name: String
    let tone: TVPlaylistCardTone
    let caption: TVPlaylistCardCaption
    let metrics: TVPlaylistCardMetrics
    let focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let side = metrics.art
        let lifted = focused && !reduceMotion
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                TVPlaylistCardPieceView(piece: .disc(tone), side: side)
                    .rotationEffect(.degrees(lifted ? TVPlaylistDiscLook.turn : 0))
                TVPlaylistNameLines(name: name, box: TVPlaylistDiscLook.nameBox(side), alignment: .bottom)
                    .padding(.top, side * TVPlaylistDiscLook.nameTop)
                TVPlaylistCaptionLine(symbol: caption.symbol, text: caption.count)
                    .foregroundStyle(TVPlaylistCardTone.inkColor.opacity(0.76))
                    .frame(width: side * 0.6)
                    .padding(.top, side * TVPlaylistDiscLook.countTop)
                Circle()
                    .fill(.black.opacity(0.1))
                    .padding(1)
                    .opacity(focused ? 0 : 1)
                Circle()
                    .strokeBorder(TVColor.focusRing, lineWidth: 3.5)
                    .padding(-9)
                    .opacity(focused ? 1 : 0)
            }
            .frame(width: side, height: side)
            .scaleEffect(lifted ? TVPlaylistDiscLook.focusScale : 1)
            .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.42, dampingFraction: 0.82), value: focused)
            // 首数已经印在盘上，下面只写「继续听」；没听到一半的空着，一排的高度不变。
            TVPlaylistCaptionLine(symbol: nil, text: TVPlaylistCardCaption.inProgress)
                .foregroundStyle(focused ? TVColor.text : TVColor.textMuted)
                .opacity(caption.isInProgress ? 1 : 0)
                .frame(width: side, height: metrics.footer, alignment: .bottom)
        }
        .frame(width: metrics.width, height: metrics.height, alignment: .topLeading)
        .contentShape(Rectangle())
    }
}

/// 封面拼贴：上面是这张歌单里四张专辑的封面拼成的方块（自选封面、服务端封面或不到四张时就是那一张），
/// 下面一条标题栏写名字和首数。标题栏一律是半透明的中性底，不从封面里取色。
struct TVPlaylistMosaicCard: View {
    @TVDrawnPlaylist var playlist: TVPlaylist
    let caption: TVPlaylistCardCaption
    let metrics: TVPlaylistCardMetrics

    var body: some View {
        let width = metrics.width
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                TVPlaylistMosaic(playlist: playlist, side: width)
                if playlist.kind == .smart {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles").font(.system(size: 20))
                        Text(PMString("ext.tv.playlists.smart")).tvFont(.meta, weight: .medium)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.black.opacity(0.5), in: Capsule())
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
                if playlist.kind == .disliked {
                    LinearGradient(colors: [Color.gray.opacity(0.75), .clear],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "hand.thumbsdown.fill").font(.system(size: 64))
                        .foregroundStyle(.white.opacity(0.92))
                }
            }
            .frame(width: width, height: width)
            .clipped()
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: playlist.name)
                    .tvFont(size: 26, weight: .heavy, design: .serif, relativeTo: .headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(verbatim: caption.text)
                    .tvFont(.caption)
                    .monospacedDigit()
                    .foregroundStyle(TVColor.textMuted)
                    .lineLimit(1)
            }
            .foregroundStyle(TVColor.text)
            .padding(.horizontal, 18)
            .frame(width: width, height: metrics.footer, alignment: .leading)
            .background(TVColor.surface)
            .background(TVColor.bgElev.opacity(0.72))
        }
        .frame(width: width, alignment: .leading)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// 虚线框的位置：一张歌单都还没有时的「新建歌单」、星级没打开时的「评分与评论」。和这一排的封套、碟片一样大。
struct TVPlaylistDashedCard: View {
    let title: String
    let systemImage: String
    let caption: String
    let metrics: TVPlaylistCardMetrics
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 14) {
                Image(systemName: systemImage).font(.system(size: 52, weight: .medium))
                Text(verbatim: title).tvFont(.cardTitle).multilineTextAlignment(.center).lineLimit(2)
                    .minimumScaleFactor(0.8)
                Text(verbatim: caption).tvFont(.caption).foregroundStyle(TVColor.textFaint).lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 18)
            .foregroundStyle(TVColor.textMuted)
            .frame(width: metrics.art, height: metrics.style == .mosaic ? metrics.height : metrics.art)
            .background(TVColor.surface)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(TVColor.textFaint.opacity(0.45), style: StrokeStyle(lineWidth: 2, dash: [8, 7]))
            }
        }
        .buttonStyle(.card)
    }
}

// MARK: - 选样式

/// 「卡片样式」：一颗按钮，按下从菜单里选封套、碟片还是拼贴。一级页和「查看全部」都有，选了两边一起换。
struct TVPlaylistCardStyleMenu: View {
    /// 一级页页头用药丸按钮的大小，「查看全部」的筛选行用胶囊的大小。
    enum Look { case pill, chip }

    let look: Look
    var focusBinding: FocusState<String?>.Binding? = nil
    var focusID: String? = nil
    @AppStorage(TVPlaylistCardStyle.storageKey) private var storedStyle = TVPlaylistCardStyle.default.rawValue
    @FocusState private var focused: Bool

    var body: some View {
        let style = TVPlaylistCardStyle.resolved(storedStyle)
        Menu {
            Section(String(localized: "playlist_card_style")) {
                ForEach(TVPlaylistCardStyle.allCases, id: \.self) { option in
                    Toggle(isOn: Binding(get: { option == style }, set: { _ in storedStyle = option.rawValue })) {
                        Label(option.title, systemImage: option.systemImage)
                    }
                }
            }
        } label: {
            switch look {
            case .pill: pill
            case .chip:
                TVFilterChipLabel(title: String(localized: "playlist_card_style"), systemImage: "paintbrush",
                                  isFocused: focused)
            }
        }
        .menuStyle(.button)
        .buttonStyle(TVBareButtonStyle())
        .focused($focused)
        .modifier(TVExternalFocusModifier(binding: focusBinding, id: focusID))
        .focusEffectDisabled()
        .accessibilityLabel(Text("playlist_card_style"))
        .accessibilityValue(Text(verbatim: style.title))
        .accessibilityIdentifier("tv.playlists.cardStyle")
    }

    /// 和旁边的 `TVPillButton` 一样大、一样的颜色。
    private var pill: some View {
        HStack(spacing: 12) {
            Image(systemName: "paintbrush").font(.system(size: 22, weight: .semibold))
            Text("playlist_card_style").tvFont(.button, weight: .semibold)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 18)
        .foregroundStyle(focused ? TVColor.onFocusFill : TVColor.text)
        .background(focused ? TVColor.focusFill : TVColor.surfaceStrong)
        .tvFocusRing(focused, radius: 14, scale: 1.04, lift: 6)
    }
}
#endif
