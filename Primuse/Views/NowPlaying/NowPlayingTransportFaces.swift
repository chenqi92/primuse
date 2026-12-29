import PrimuseKit
import SwiftUI

/// 竖栏装下伴唱和歌词显示时，下面只留播放键；普通手机把两颗工具键放在右下角。
struct NowPlayingMinimalLyricsFooter<Play: View, Tools: View>: View {
    let bottom: CGFloat
    let usesToolColumn: Bool
    @ViewBuilder let play: () -> Play
    @ViewBuilder let tools: () -> Tools

    var body: some View {
        HStack(spacing: 4) {
            play()
            Spacer(minLength: 8)
            if !usesToolColumn { tools() }
        }
        .modifier(NowPlayingControlDragCancellation())
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, max(bottom, 12))
    }
}

#if os(iOS)
struct NowPlayingMinimalLyricsPage<HeaderActions: View, Lyrics: View, Footer: View>: View {
    let appearance: NowPlayingAppearance
    let safeInsets: EdgeInsets
    let onReturn: () -> Void
    @ViewBuilder let headerActions: () -> HeaderActions
    @ViewBuilder let lyrics: () -> Lyrics
    @ViewBuilder let footer: () -> Footer

    @Environment(AudioPlayerService.self) private var player
    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard

    var body: some View {
        VStack(spacing: 0) {
            if let song = player.currentSong {
                HStack(spacing: 10) {
                    Button { tapGuard.perform(onReturn) } label: {
                        NowPlayingCarouselSongRow(song: song, detail: nil, leading: .artwork, isCurrent: true,
                                                  appearance: appearance, horizontalPadding: 0, showsDuration: false)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(Text("player_carousel_back"))
                    HStack(spacing: 4) { headerActions() }.fixedSize()
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 6)
            }
            lyrics().frame(maxWidth: .infinity, maxHeight: .infinity)
            footer()
        }
        .padding(.top, safeInsets.top + 16)
        .padding(.leading, safeInsets.leading)
        .padding(.trailing, safeInsets.trailing)
        .accessibilityIdentifier("nowPlaying.minimalLyrics")
    }
}
#endif

/// 播放状态只改变这一颗键的图案、可用性和读屏名称，避免重新构造两侧的菜单和手势。
struct NowPlayingTransportPlayButton: View {
    @Environment(AudioPlayerService.self) private var player
    let style: NowPlayingPlayButtonStyle
    let diameter: CGFloat
    let minimumTarget: CGFloat?
    let tint: Color

    var body: some View {
        Button {
            guard !player.isLoading else { return }
            PMHaptics.transportTapped()
            player.togglePlayPause()
        } label: {
            face
        }
        .disabled(player.showsLoadingIndicator)
        .accessibilityLabel(player.isPlaying || player.isLoading
            ? String(localized: "a11y_pause")
            : String(localized: "a11y_play"))
    }

    private var face: some View {
        ZStack {
            // Anchor sizing so the button doesn't reflow.
            Image(systemName: "play.circle.fill")
                .font(.system(size: diameter)).opacity(0)
            if player.showsLoadingIndicator {
                ProgressView()
                    .controlSize(.large)
                    .tint(tint)
                    .pmFadeTransition(motion: .control)
            } else {
                NowPlayingPlayPauseFace(
                    style: style,
                    showsPause: player.isPlaying || player.isLoading,
                    diameter: diameter,
                    tint: tint
                )
                // symbolEffect 管不到 ProgressView 这一跳, 用透明度接上。
                .pmFadeTransition(motion: .control)
            }
        }
        .frame(minWidth: minimumTarget, minHeight: minimumTarget)
        .contentShape(Rectangle())
    }
}

/// 播放页的播放 / 暂停键面,按「播放页样式与按钮」里选的样式画。音乐、有声书、播客、电台的播放页
/// 和设置里那张预览共用(#329)。
///
/// `diameter` 是这颗键的边长(竖屏 56、iPad 横屏 60)。实心圆与细圆圈直接用系统符号,和一直以来
/// 同一个大小;不带框的三角按边长的八成多画,比标准的上一首 / 下一首稍大一些;圆角方块里的三角挖空,
/// 露出底下的背景,和实心圆一样。`stops` 为真(电台)时播着显示停止,不是暂停。
struct NowPlayingPlayPauseFace: View {
    let style: NowPlayingPlayButtonStyle
    let showsPause: Bool
    let diameter: CGFloat
    let tint: Color
    var stops = false
    @Environment(\.duoMusicStyle) private var duoStyle

    /// 不带框时符号的字号占边长的比例。0.68 时暂停只有 22.5×32 点,比 28 号的上一首(38×22)还显小(#329)。
    static let plainGlyphScale: CGFloat = 0.82
    /// 「大号无框」撑满整颗键:56 点的键里暂停约 33×47 点,三角约 41×49 点,仍在键的方框里,
    /// 两边的键不用挪位置(#338)。
    static let largePlainGlyphScale: CGFloat = 1

    var body: some View {
        let pause = stops ? "stop" : "pause"
        switch style {
        case .filledCircle:
            if duoStyle == .cinema {
                glyph(showsPause ? "\(pause).fill" : "play.fill", size: diameter * 0.42, weight: .semibold)
                    .frame(width: diameter, height: diameter)
                    .immersiveGlassCircle(tint: .white, isInteractive: false)
            } else if duoStyle == .gallery {
                Image(systemName: showsPause ? "\(pause).circle.fill" : "play.circle.fill")
                    .font(.system(size: diameter)).foregroundStyle(duoStyle.highlight)
                    .contentTransition(.symbolEffect(.replace))
            } else {
                glyph(showsPause ? "\(pause).circle.fill" : "play.circle.fill", size: diameter)
            }
        case .outlinedCircle:
            glyph(showsPause ? "\(pause).circle" : "play.circle", size: diameter, weight: .light)
        case .plain:
            glyph(showsPause ? "\(pause).fill" : "play.fill", size: diameter * Self.plainGlyphScale)
        case .largePlain:
            glyph(showsPause ? "\(pause).fill" : "play.fill", size: diameter * Self.largePlainGlyphScale)
        case .filledSquare:
            let side = diameter * 0.9
            ZStack {
                RoundedRectangle(cornerRadius: side * 0.3, style: .continuous)
                    .fill(tint)
                    .frame(width: side, height: side)
                Image(systemName: showsPause ? "\(pause).fill" : "play.fill")
                    .font(.system(size: diameter * 0.38, weight: .semibold))
                    // 三角的视觉重心偏左,往右挪一点才像居中。
                    .offset(x: showsPause ? 0 : diameter * 0.025)
                    .contentTransition(.symbolEffect(.replace))
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
            .frame(width: diameter, height: diameter)
        }
    }

    private func glyph(_ symbol: String, size: CGFloat, weight: Font.Weight = .regular) -> some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: weight))
            .foregroundStyle(tint)
            .contentTransition(.symbolEffect(.replace))
    }
}

extension NowPlayingSkipButtonStyle {
    /// 播放页上一首 / 下一首的字号。默认那一档就是一直以来的 `.title`。
    var font: Font {
        switch self {
        case .standard, .track: .title
        case .bold, .filledCircle, .outlinedCircle: font(scale: 1)
        }
    }

    /// 电台上一台 / 下一台的字号:比上一首 / 下一首小一号,默认那一档就是一直以来的 `.title3`(#329)。
    var compactFont: Font {
        switch self {
        case .standard, .track: .title3
        case .bold, .filledCircle, .outlinedCircle: font(scale: 0.72)
        }
    }

    /// 播放键选了「大号无框」时上一首 / 下一首放大两成,和它站在一起不显得小(#338)。其余样式照旧。
    static func pairingScale(with playStyle: NowPlayingPlayButtonStyle) -> CGFloat {
        playStyle == .largePlain ? 1.2 : 1
    }

    /// 和播放键配对后的字号(播放页传输键一行、设置里的预览)。`scale` 是这块画布上整行收小的比例
    /// (`NowPlayingTransportRowPolicy.Sizes`),只有 iPhone Duo 的矮窗口不是 1。
    func font(pairedWith playStyle: NowPlayingPlayButtonStyle, scale: Double = 1) -> Font {
        let total = Self.pairingScale(with: playStyle) * CGFloat(scale)
        return total == 1 ? font : font(scale: total)
    }

    /// 电台那一对按同样的比例放大、收小。
    func compactFont(pairedWith playStyle: NowPlayingPlayButtonStyle, scale: Double = 1) -> Font {
        let total = Self.pairingScale(with: playStyle) * CGFloat(scale)
        return total == 1 ? compactFont : font(scale: 0.72 * total)
    }

    /// 同一种字号按比例缩小(设置里的小样)。`.title` 按 28 点算。
    func font(scale: CGFloat) -> Font {
        switch self {
        case .standard, .track: .system(size: 28 * scale)
        case .bold: .system(size: 36 * scale, weight: .heavy)
        case .filledCircle: .system(size: 40 * scale)
        case .outlinedCircle: .system(size: 40 * scale, weight: .light)
        }
    }
}

/// 播放页传输键那一行:把几颗键摆到 `NowPlayingTransportRowPolicy.centers` 算好的位置上,整行宽度都给它。
/// 子视图按先后就是从前侧到后侧,播放键用 `transportPlayKey()` 标出来,它前后紧挨着的是上一首 / 下一首,
/// 再往外是两侧的键;空着的那一格不放子视图。播放页与设置里的预览共用。从右往左的界面由系统整体镜像。
struct NowPlayingTransportRowLayout: Layout {
    /// 这一行放得下两侧的键。手机横屏右栏太窄、两侧让了出来时为假。
    var fitsSides = true
    /// 有值时按全屏歌词底下那一排摆:三颗键按这个间距收在正中,两侧的键贴着两头。
    var dockSpacing: Double?

    fileprivate struct PlayKey: LayoutValueKey {
        static let defaultValue = false
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let height = sizes.map(\.height).max() ?? 0
        if let width = proposal.width, width.isFinite {
            return CGSize(width: width, height: height)
        }
        return CGSize(width: sizes.map(\.width).reduce(0, +), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let play = subviews.firstIndex(where: { $0[PlayKey.self] }),
              play > 0, play + 1 < subviews.count else { return }
        let widths: [Double] = subviews.map { Double($0.sizeThatFits(.unspecified).width) }
        let width = Double(bounds.width)
        let skip = max(widths[play - 1], widths[play + 1])
        let leading = Array(widths[..<(play - 1)])
        let trailing = Array(widths[(play + 2)...])
        let centers = if let dockSpacing {
            NowPlayingTransportRowPolicy.dockCenters(
                width: width, play: widths[play], skip: skip, spacing: dockSpacing, leading: leading, trailing: trailing
            )
        } else {
            NowPlayingTransportRowPolicy.centers(
                width: width, play: widths[play], skip: skip, leading: leading, trailing: trailing, fitsSides: fitsSides
            )
        }
        for (subview, center) in zip(subviews, centers) {
            subview.place(
                at: CGPoint(x: bounds.minX + CGFloat(center), y: bounds.midY),
                anchor: .center,
                proposal: .unspecified
            )
        }
    }
}

extension View {
    /// 标出这一行正中的播放键,挂在最外层(`NowPlayingTransportRowLayout`)。
    func transportPlayKey() -> some View {
        #if os(iOS)
        background { FrameRateHUDClearance(edge: .bottom).frame(minWidth: 44, minHeight: 44) }
            .layoutValue(key: NowPlayingTransportRowLayout.PlayKey.self, value: true)
        #else
        layoutValue(key: NowPlayingTransportRowLayout.PlayKey.self, value: true)
        #endif
    }
}

struct DuoWaveform: View {
    let played: [Color]
    let remaining: Color
    let filledWidth: CGFloat

    var body: some View {
        ZStack(alignment: .leading) {
            remaining
            LinearGradient(colors: played, startPoint: .leading, endPoint: .trailing)
                .frame(width: filledWidth)
        }
        .mask {
            Canvas { context, size in
                var path = Path()
                for x in stride(from: CGFloat(2), to: size.width, by: 4) {
                    let envelope = 0.55 + 0.45 * sin(x * 0.071)
                    let height = 2 + (size.height / 2 - 2) * envelope * abs(cos(x * 0.49))
                    path.move(to: CGPoint(x: x, y: size.height / 2 - height))
                    path.addLine(to: CGPoint(x: x, y: size.height / 2 + height))
                }
                context.stroke(path, with: .color(.white), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
        }
        .accessibilityHidden(true)
    }
}
