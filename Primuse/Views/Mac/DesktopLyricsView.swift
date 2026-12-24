#if os(macOS)
import SwiftUI
import PrimuseKit

/// Floating overlay that highlights the active lyric line with the line
/// after it as a smaller hint. Fits inside a borderless transparent NSPanel
/// pinned to the screen — see `DesktopLyricsWindowController`.
///
/// 视觉模式 (DesktopLyricsLayout):
///   - single: 单行,大字号居中
///   - dual: 双行,KTV 卡拉 OK 风格 (当前 + 下一行)
///   - vertical: 纵向,逐字从上往下排,中文古典书写习惯
///
/// hover 才显示工具栏,工具栏分散在 panel 四个边角不挡歌词。字号会
/// 跟着 panel 大小自动放大缩小,用户手动 fontScale 是叠加在自动尺寸
/// 之上的微调。
struct DesktopLyricsView: View {
    var onClose: () -> Void = {}
    /// 由 controller 注入,在 layout 切换 (single/dual ↔ vertical) 时
    /// 把 panel 拉成横宽或竖窄。SwiftUI 内部的 GeometryReader 会跟着
    /// 新尺寸刷新字号。
    var onLayoutChange: ((DesktopLyricsLayout) -> Void)? = nil
    /// 面板拖动回调,由 controller 注入并真正搬动 NSPanel。桌面歌词不能靠
    /// NSWindow 自带的"点背景拖窗口":SwiftUI 承载视图会把背景区域的
    /// mouseDown 吃掉,AppKit 那条路径收不到事件,面板就怎么都拖不动。
    var onWindowDragChanged: (() -> Void)? = nil
    var onWindowDragEnded: (() -> Void)? = nil
    /// 上报"歌词连同背板占了面板里的哪一块"(面板局部坐标)。controller 拿它
    /// 决定鼠标什么时候穿透过去 —— 见 DesktopLyricsInteraction。
    var onContentRectChange: ((CGRect) -> Void)? = nil
    /// 设置里点「歌词上岛」：controller 把桌面歌词收进屏幕顶部的歌词岛。
    var onEnterIsland: (() -> Void)? = nil

    @Environment(AudioPlayerService.self) private var player
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(ThemeService.self) private var theme
    @Environment(\.layoutDirection) private var inheritedLayoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 设置里选的歌词字体(#332);工具条上的按钮与标签照旧是系统字体。
    @Environment(\.lyricsTypeface) private var lyricsTypeface
    @State private var lyricsDocument = PlayerLyricsDocument([])
    private var lyrics: [LyricLine] { lyricsDocument.lines }
    @State private var currentIndex: Int = -1
    @State private var lyricsLoadRevision: UInt = 0
    /// 最近一次真正跑完的歌词加载对应的世代。跟当前世代不一致就说明还在加载(和迷你播放器同一个做法)。
    @State private var settledLyricsIdentity: LyricsLoadTaskIdentity?
    @State private var pendingLyricsOverride: PendingLyricsOverride?
    @State private var colorPaletteShown = false
    @State private var settingsShown = false
    @State private var preferences = MacUIPreferences.shared
    @State private var interaction = DesktopLyricsInteraction.shared
    /// 歌词正文在面板局部坐标里的矩形 (不含外扩的留白)。`.null` = 还没量到。
    @State private var measuredContentRect: CGRect = .null

    @AppStorage("desktopLyricsFontScale") private var fontScale: Double = 1.0
    /// 排版模式:single / dual / vertical。旧版本只有 showNext bool,
    /// 新版本枚举存 raw value,迁移逻辑在 init 里。
    @AppStorage("desktopLyricsLayout") private var layoutRaw: String = DesktopLyricsLayout.dual.rawValue
    @AppStorage("desktopLyricsLocked") private var locked: Bool = false
    @AppStorage(DesktopLyricsInteraction.clickThroughKey) private var clickThrough = false
    /// 是否显示玻璃背景 chrome。关掉后只剩浮动文字,适合极简桌面。
    @AppStorage("desktopLyricsShowBackground") private var showBackground: Bool = true
    /// 歌词主色调 (hex 字符串方便存 AppStorage)。默认白。
    @AppStorage("desktopLyricsColor") private var colorHex: String = "#FFFFFF"
    @AppStorage("desktopLyricsUsesArtworkColor") private var usesArtworkColor = true

    private var layout: DesktopLyricsLayout {
        DesktopLyricsLayout(rawValue: layoutRaw) ?? .dual
    }

    private let minScale: Double = 0.7
    private let maxScale: Double = 1.8

    private var lyricsColor: Color {
        if usesArtworkColor {
            return preferences.coverDrivenAmbient || theme.usesCustomBackdrop ? theme.accentColor : theme.uiAccentColor
        }
        return Color.fromHexString(colorHex) ?? .white
    }

    /// 四边留给 NSPanel 自己做缩放的宽度 —— 从这条边带里起手的拖拽不当成
    /// 移动面板,免得跟"从边缘拖拽改尺寸"抢同一个手势。
    private static let resizeEdgeMargin: CGFloat = 8

    /// 面板拖动 —— minimumDistance 给 2pt,工具栏按钮的点击 (位移 0) 就不会
    /// 被误判成拖动。位移量不在这里算:面板跟着手一起走,局部坐标系里的
    /// translation 会被面板自身的移动抵消掉;controller 那边按屏幕坐标算绝对
    /// 位移,所以这里只负责告诉它"又拖了一帧 / 松手了"。
    private func windowDragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                guard Self.allowsWindowDrag(from: value.startLocation, in: size) else { return }
                onWindowDragChanged?()
            }
            .onEnded { _ in onWindowDragEnded?() }
    }

    private static func allowsWindowDrag(from start: CGPoint, in size: CGSize) -> Bool {
        let m = resizeEdgeMargin
        return start.x > m && start.y > m
            && start.x < size.width - m && start.y < size.height - m
    }

    private var lyricsWritingDirection: LyricWritingDirection {
        LyricWritingDirectionPolicy.resolve(in: lyrics)
    }

    private var lyricLayoutDirection: LayoutDirection {
        switch lyricsWritingDirection {
        case .natural: inheritedLayoutDirection
        case .leftToRight: .leftToRight
        case .rightToLeft: .rightToLeft
        }
    }

    /// 各布局下的最小允许尺寸 —— width 至少 260pt 才能装下顶部工具栏的
    /// 10 个按钮 (220pt + padding);height 至少留 toolbar (38pt) + 一行
    /// 字 (~30pt) + 底部 padding (16pt) = 84pt。
    private var minPanelSize: CGSize {
        switch layout {
        case .single: return CGSize(width: 360, height: 100)
        case .dual: return CGSize(width: 360, height: 140)
        case .vertical: return CGSize(width: 260, height: 220)
        }
    }

    /// 顶部工具栏总高度 (按钮 + 上下 padding)。歌词内容上方要预留这么多
    /// 空白,无论横向 / 纵向都不会被工具栏挡住。
    private static let topToolbarHeight: CGFloat = 38
    private static let cornerRadius: CGFloat = 18

    /// 背板矩形,同时也是"这块要吃鼠标事件"的判定区 —— 歌词本身 (加一圈留白)
    /// 才拦点击,其余部分穿透到后面的窗口。关掉背板只是不画玻璃,这块判定区
    /// 照旧上报:字还在那儿,指针落上去就得能浮出工具栏,不然用户再也够不到
    /// 「显示背板」,也拖不动歌词。
    ///
    /// 留白按文字自身高度取,不写死 pt:字号本来就跟着面板、面板跟着屏幕走,
    /// 所以这样算出来的边距在 1280×800 的笔记本和 6K 显示器上观感一致,
    /// 不会在高分屏上细得像条线、在小屏上又肿一圈。
    private var backdropRect: CGRect? {
        guard !measuredContentRect.isNull, !measuredContentRect.isEmpty else { return nil }
        let h = measuredContentRect.height
        let vertical = min(max(h * 0.18, 10), 28)
        let horizontal = min(max(h * 0.30, 16), 44)
        return measuredContentRect.insetBy(dx: -horizontal, dy: -vertical)
    }

    /// 背板圆角也跟着卡片高度走,矮卡片用 18pt 会圆得发胖。
    private var backdropCornerRadius: CGFloat {
        guard let card = backdropRect else { return Self.cornerRadius }
        return min(Self.cornerRadius, max(10, card.height * 0.26))
    }

    /// 顶部 chrome 显不显示。指针进没进面板由 controller 判定,穿透时 SwiftUI
    /// 压根收不到 hover,所以这里读 controller 的结论而不是自己的 .onHover。
    private var chromeVisible: Bool {
        !clickThrough && (interaction.engaged || settingsShown || colorPaletteShown)
    }

    var body: some View {
        // GeometryReader 拿当前 panel 实际尺寸,把字号绑到尺寸上 ——
        // 用户拖大 panel 字也跟着变大,fontScale 在此基础上再叠加。
        GeometryReader { geo in
            // 面板自己在全局坐标里的原点。量歌词时同样取全局坐标再减掉它,
            // 得到的就是面板局部坐标 —— 不去依赖命名坐标空间能否解析,
            // 这一步错了背板和热区会一起错,不值得赌。
            let panelOrigin = geo.frame(in: .global).origin
            content(in: geo.size)
                // 量的是歌词正文自己的外框:content(in:) 里各排版都不再把自己
                // 撑满,撑满的活交给下面那个 .frame,所以这里拿到的就是"字占了
                // 多大"。背板和鼠标热区都按它算。
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .global)
                } action: { rect in
                    measuredContentRect = rect.offsetBy(dx: -panelOrigin.x, dy: -panelOrigin.y)
                }
                // 顶部留出 toolbar 高度,左右/底部用普通 padding。横向、
                // 纵向都用同一组 padding,工具栏永远在顶部一致位置。
                .padding(.top, Self.topToolbarHeight)
                .padding(.horizontal, 18)
                .padding(.bottom, 16)
                // 纵向排版是"从上往下写",原本靠 maxHeight: .infinity + 顶部
                // 对齐让字从顶边开始排;内容改成只占自己那么大之后,这份对齐
                // 得由这里补回来,否则短句会飘到面板正中间。
                .frame(width: geo.size.width,
                       height: geo.size.height,
                       alignment: layout == .vertical ? .top : .center)
                // 关掉玻璃背景后面板整片透明,没有 contentShape 空白处按不到,
                // 拖动就只能从有字的地方起手。
                .contentShape(Rectangle())
                // 用 .gesture 而不是 .highPriorityGesture:叠在上层的工具栏按钮、
                // popover 有自己的手势,点按钮不会顺手把面板拖走。锁定时只留子
                // 视图手势,悬浮的解锁按钮照样能点,面板本身不动。
                .gesture(windowDragGesture(in: geo.size), including: locked ? .subviews : .all)
        }
        .frame(minWidth: minPanelSize.width, minHeight: minPanelSize.height)
        // 背板只包住歌词本身,不再铺满整块面板 —— 面板宽度是按屏幕算出来的,
        // 铺满会让一行字拖着一大片玻璃,那一大片还会连带吃掉后面窗口的点击。
        // 关掉 showBackground 就只剩浮动文字。
        .background(alignment: .topLeading) {
            if showBackground && !locked, let card = backdropRect {
                Color.clear
                    .pmGlassControl(RoundedRectangle(cornerRadius: backdropCornerRadius), interactive: false)
                    .frame(width: card.width, height: card.height)
                    .offset(x: card.minX, y: card.minY)
                    .pmAnimation(.control, value: card)
            }
        }
        // 工具栏走 .overlay 不进 ZStack —— ZStack 里跟内容竞争 frame
        // 时,长歌词会把按钮挤出可视区。overlay 锚定 panel 自身 frame
        // 顶边,跟内容完全独立,不会被挤压也不会被裁。
        .overlay(alignment: .top) {
            // chrome 只在以下任一情况下显示: 指针进了 panel / 有 popover 撑着
            // (settingsShown / colorPaletteShown / colorSelectorOpen ...).
            // 之前少了 settingsShown, 用户从 chrome 上的 gear 按钮点开 settings
            // popover 后, 鼠标移到 popover 上 → 判成离开 → chrome
            // 隐藏 → 锚在 chrome 上的 popover 跟着一起消失, 永远点不到 popover
            // 里的二级菜单。
            if chromeVisible {
                if locked {
                    lockedHoverOverlay
                } else {
                    topToolbar
                }
            }
        }
        // 内容铺出 panel 时直接裁掉,别越过 panel 边界。
        .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius))
        .pmAnimation(.hover, value: chromeVisible)
        // 热区跟着背板走。歌词以外的地方交给 controller 放行,鼠标直接穿到
        // 后面的窗口上 —— 所以 .onHover 在这里已经不可靠了 (穿透时 SwiftUI
        // 根本收不到事件),chrome 的显隐改由 controller 的指针判定驱动。
        .onChange(of: backdropRect ?? .null, initial: true) { _, rect in
            onContentRectChange?(rect)
        }
        .onChange(of: settingsShown || colorPaletteShown, initial: true) { _, holding in
            interaction.keepsEngaged = holding
        }
        .onChange(of: clickThrough) { _, enabled in
            if enabled {
                settingsShown = false
                colorPaletteShown = false
            }
        }
        .onDisappear {
            interaction.keepsEngaged = false
        }
        .task(id: lyricsLoadTaskIdentity) {
            let identity = lyricsLoadTaskIdentity
            await refreshLyrics()
            // 被换歌顶掉的旧任务恢复执行时不能写回旧世代。
            guard lyricsLoadTaskIdentity == identity else { return }
            settledLyricsIdentity = identity
        }
        .background {
            DesktopLyricsTimeObserver { updateIndex(time: $0) }
        }
        .onCachedLyricsChanged(songID: player.isLiveRadio ? nil : player.currentSong?.id) { songID, lines in
            pendingLyricsOverride = PendingLyricsOverride(songID: songID, lyrics: LyricsTrackSelectionStore.shared.presentingDisplayLines(SpokenWordTranscriptOffsetStore.shared.presenting(lines, for: player.currentSong), forSongID: songID))
            lyricsLoadRevision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseLyricsDidChange)) { note in
            guard let songID = note.object as? String,
                  songID == player.currentSong?.id else { return }
            pendingLyricsOverride = (note.userInfo?["lyrics"] as? [LyricLine]).map {
                PendingLyricsOverride(songID: songID, lyrics: $0)
            }
            lyricsLoadRevision &+= 1
        }
        // 切到/出 vertical 时把 panel 整块改成竖窄/横宽。
        .onChange(of: layoutRaw) { _, _ in
            onLayoutChange?(layout)
        }
    }

    /// 锁定状态下 hover 浮现的解锁按钮 — 显示 lock icon + "已锁定 · ⌘⇧L 解锁" 提示,
    /// 按设计稿的单按钮 wide pill 风格 (rgba(0,0,0,.42) + 20pt blur + 12pt radius)。
    private var lockedHoverOverlay: some View {
        VStack {
            HStack {
                Spacer()
                Button { locked = false } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text("desktop_lyrics_locked_hint")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(.ultraThinMaterial)
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.black.opacity(0.42))
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .pmPointingHand()
                .help(Text("desktop_lyrics_unlocked"))
            }
            Spacer()
        }
        .padding(8)
    }

    // MARK: - Lyrics content

    /// 根据当前 panel 尺寸算出主文字的基准字号 —— 取 panel 的"长边"
    /// 6% 然后 clamp 到 [20, 64]。这样横向 1100×220 跟纵向 220×1100
    /// 调换长宽后字号一致 (均为 64pt 满档),不会出现"切到纵向就变小"
    /// 的情况。用户的 fontScale 在 [0.7, 1.8] 之间叠加微调。
    private func activeFontSize(in size: CGSize) -> CGFloat {
        let longSide: CGFloat
        switch layout {
        case .single, .dual:
            longSide = size.width
        case .vertical:
            longSide = size.height
        }
        let clamped = min(64, max(20, longSide * 0.06))
        return clamped * CGFloat(fontScale)
    }

    private func nextFontSize(in size: CGSize) -> CGFloat {
        activeFontSize(in: size) * 0.55
    }

    @ViewBuilder
    private func content(in size: CGSize) -> some View {
        let active = activeLyricLine
        let next = nextLyricLine
        let placeholder = player.currentSong.map { _ in player.nowPlayingItemText.title }
            ?? String(localized: "desktop_lyrics_no_song")

        // 各排版都只占自己那么大,不再 .frame(maxWidth/maxHeight: .infinity)
        // 撑满面板 —— 撑满的话量出来的矩形永远等于整块面板,背板和鼠标热区
        // 就没法收到歌词这么大。居中由外层那个 .frame(width:height:) 负责。
        switch layout {
        case .single:
            if let active {
                desktopLyricLine(active, size: activeFontSize(in: size), color: lyricsColor)
                    .multilineTextAlignment(.center)
            } else {
                VStack(spacing: 4) {
                    lyricsTypeface.text(placeholder, size: activeFontSize(in: size), weight: .semibold)
                        .foregroundStyle(lyricsColor)
                        .shadow(color: .black.opacity(0.6), radius: 6, y: 2)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    if player.currentSong != nil && lyrics.isEmpty && !isLoadingLyrics {
                        Text("no_lyrics")
                            .font(.system(size: max(12, nextFontSize(in: size) * 0.65), weight: .medium))
                            .foregroundStyle(.white.opacity(0.62))
                            .shadow(color: .black.opacity(0.55), radius: 4, y: 1)
                    }
                }
            }

        case .dual:
            VStack(spacing: 6) {
                if let active {
                    desktopLyricLine(active, size: activeFontSize(in: size), color: lyricsColor)
                        .multilineTextAlignment(.center)
                } else {
                    lyricsTypeface.text(placeholder, size: activeFontSize(in: size), weight: .semibold)
                        .foregroundStyle(lyricsColor)
                        .shadow(color: .black.opacity(0.6), radius: 6, y: 2)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    if player.currentSong != nil && lyrics.isEmpty && !isLoadingLyrics {
                        Text("no_lyrics")
                            .font(.system(size: max(12, nextFontSize(in: size) * 0.65), weight: .medium))
                            .foregroundStyle(.white.opacity(0.62))
                            .shadow(color: .black.opacity(0.55), radius: 4, y: 1)
                    }
                }

                if let next {
                    // 下一行只是提示,保持默认白 — 用户调的颜色只染当前行,
                    // 否则两行同色会让"哪句正在唱"的视觉重点丢失。
                    lyricsTypeface.text(next.text, size: nextFontSize(in: size), weight: .medium)
                        .foregroundStyle(.white.opacity(0.6))
                        .shadow(color: .black.opacity(0.5), radius: 4, y: 1)
                        .lineLimit(1)
                        .multilineTextAlignment(.center)
                        .environment(\.layoutDirection, lyricLayoutDirection)
                }
            }

        case .vertical:
            // 纵向排版 —— 右为当前行 (用户色),左为下一行 (白色提示)。
            // 字号根据行字数 + panel 高度自动收缩,避免超出 panel 高度
            // 顶到工具按钮区域。
            let activeText = active?.text ?? placeholder
            HStack(alignment: .top, spacing: 14) {
                if let next {
                    verticalColumn(next.text,
                                   fontSize: fittedFontSize(text: next.text,
                                                            in: size,
                                                            base: nextFontSize(in: size)),
                                   weight: .medium,
                                   color: .white.opacity(0.6))
                }
                if active != nil {
                    ForEach(activeStructuredBackgroundLines) { background in
                        verticalStructuredLine(
                            background,
                            fontSize: fittedFontSize(
                                text: background.text,
                                in: size,
                                base: activeFontSize(in: size) * 0.58
                            ),
                            weight: .medium,
                            activeColor: lyricsColor.opacity(0.78),
                            inactiveColor: .white.opacity(0.28)
                        )
                    }
                }
                if let active, active.isWordLevel {
                    verticalWordColumn(active,
                                       fontSize: fittedFontSize(text: activeText,
                                                                in: size,
                                                                base: activeFontSize(in: size)),
                                       weight: .semibold,
                                       activeColor: lyricsColor,
                                       inactiveColor: .white.opacity(0.35))
                } else {
                    verticalColumn(activeText,
                                   fontSize: fittedFontSize(text: activeText,
                                                            in: size,
                                                            base: activeFontSize(in: size)),
                                   weight: .semibold,
                                   color: lyricsColor)
                }
            }
        }
    }

    @ViewBuilder
    private func desktopLyricLine(_ line: LyricLine, size: CGFloat, color: Color) -> some View {
        VStack(spacing: 3) {
            desktopSingleLyricLine(line, size: size, weight: .semibold, color: color)
            if !activeStructuredBackgroundLines.isEmpty {
                ForEach(activeStructuredBackgroundLines) { background in
                    desktopSingleLyricLine(
                        background,
                        size: size * 0.65,
                        weight: .medium,
                        color: color.opacity(0.78)
                    )
                }
            }
        }
        .environment(\.layoutDirection, lyricLayoutDirection)
    }

    @ViewBuilder
    private func desktopSingleLyricLine(
        _ line: LyricLine,
        size: CGFloat,
        weight: Font.Weight,
        color: Color
    ) -> some View {
        if line.isWordLevel {
            KaraokeLineView(
                line: line,
                isDuet: lyricsDocument.isDuet,
                fontSize: size,
                weight: weight,
                activeColor: color,
                inactiveColor: .white.opacity(0.35),
                writingDirection: lyricsWritingDirection,
                timeAt: { date in player.interpolatedTime(at: date) },
                fixedTime: player.isPlaying ? nil : player.currentTime,
                isPlaybackActive: player.isPlaying,
                deactivationTime: line.voice == .secondary ? line.endTime : nil
            )
            .shadow(color: .black.opacity(0.6), radius: 6, y: 2)
        } else {
            lyricsTypeface.text(line.text, size: size, weight: weight)
                .foregroundStyle(color)
                .shadow(color: .black.opacity(0.6), radius: 6, y: 2)
                .lineLimit(2)
        }
    }

    @ViewBuilder
    private func verticalStructuredLine(
        _ line: LyricLine,
        fontSize: CGFloat,
        weight: Font.Weight,
        activeColor: Color,
        inactiveColor: Color
    ) -> some View {
        if line.isWordLevel {
            verticalWordColumn(
                line,
                fontSize: fontSize,
                weight: weight,
                activeColor: activeColor,
                inactiveColor: inactiveColor
            )
        } else {
            verticalColumn(
                line.text,
                fontSize: fontSize,
                weight: weight,
                color: activeColor
            )
        }
    }

    /// 算出能塞进 size.height 的字号:可用高度 / (字符数 × 行高系数),
    /// 跟 base (按尺寸算的"理想字号") 取小值。`verticalLineHeightFactor`
    /// 跟 verticalColumn 里 `frame(height:)` 用同一个值 (1.05),否则算
    /// 出来的字号渲染时会被 SwiftUI 的默认行高撑高,不够塞 N 个字符。
    private static let verticalLineHeightFactor: CGFloat = 1.05

    private func fittedFontSize(text: String, in size: CGSize, base: CGFloat) -> CGFloat {
        let count = max(1, text.count)
        let available = size.height - 80  // 上下 toolbar + padding 安全区
        let perChar = available / (CGFloat(count) * Self.verticalLineHeightFactor)
        return max(12, min(base, perChar))
    }

    /// 一列纵向歌词 —— 每个字符锁在 fontSize × 1.05 的固定高度盒子里,
    /// VStack 不留额外 spacing。这样总高 = 字符数 × fontSize × 1.05,
    /// 跟 fittedFontSize 算出来的容量严格匹配,长歌词不会突破 panel
    /// 把底部按钮挤出屏幕。之前用 `spacing: fontSize × 0.18` + Text
    /// 默认 line height (~1.2) 双重叠加,实际每字占用 ~1.4×fontSize,
    /// 30 字会冲到 2640pt 把 panel 撑超出屏。
    private func verticalColumn(_ text: String, fontSize: CGFloat,
                                weight: Font.Weight, color: Color) -> some View {
        let cjkLanguage = LyricsFontLanguage.cjkLanguage(in: text)
        return VStack(spacing: 0) {
            ForEach(Array(text.enumerated()), id: \.offset) { _, char in
                lyricsTypeface.text(String(char), size: fontSize, weight: weight,
                                    cjkLanguage: cjkLanguage)
                    .foregroundStyle(color)
                    .shadow(color: .black.opacity(0.55), radius: 5, y: 2)
                    .frame(height: fontSize * Self.verticalLineHeightFactor)
            }
        }
    }

    @ViewBuilder
    private func verticalWordColumn(_ line: LyricLine,
                                    fontSize: CGFloat,
                                    weight: Font.Weight,
                                    activeColor: Color,
                                    inactiveColor: Color) -> some View {
        // 整句或词组只打一个时间时先拆成单字，不然一整块横着塞进这一列。
        let syllables = LyricSyllableLayoutPolicy.layoutSyllables(line.syllables ?? [])
        let cjkLanguage = LyricsFontLanguage.cjkLanguage(in: line.text)
        if player.isPlaying && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: false)) { context in
                verticalWordSyllableStack(
                    syllables: syllables,
                    now: player.interpolatedTime(at: context.date),
                    fontSize: fontSize,
                    weight: weight,
                    cjkLanguage: cjkLanguage,
                    activeColor: activeColor,
                    inactiveColor: inactiveColor
                )
            }
        } else {
            verticalWordSyllableStack(
                syllables: syllables,
                now: player.currentTime,
                fontSize: fontSize,
                weight: weight,
                cjkLanguage: cjkLanguage,
                activeColor: activeColor,
                inactiveColor: inactiveColor
            )
        }
    }

    private func verticalWordSyllableStack(
        syllables: [LyricSyllable],
        now: TimeInterval,
        fontSize: CGFloat,
        weight: Font.Weight,
        cjkLanguage: LyricsFontLanguage,
        activeColor: Color,
        inactiveColor: Color
    ) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(syllables.enumerated()), id: \.offset) { _, syllable in
                lyricsTypeface.text(syllable.text, size: fontSize, weight: weight,
                                    cjkLanguage: cjkLanguage)
                    .foregroundStyle(verticalSyllableColor(syllable, now: now,
                                                           active: activeColor,
                                                           inactive: inactiveColor))
                    .shadow(color: .black.opacity(0.55), radius: 5, y: 2)
                    .frame(height: fontSize * Self.verticalLineHeightFactor)
                    .animation(.easeOut(duration: 0.12), value: verticalSyllableState(syllable, now: now))
            }
        }
    }

    private func verticalSyllableColor(_ syllable: LyricSyllable,
                                       now: TimeInterval,
                                       active: Color,
                                       inactive: Color) -> Color {
        switch verticalSyllableState(syllable, now: now) {
        case 0:
            return inactive
        case 1:
            return active.opacity(0.78)
        default:
            return active
        }
    }

    private func verticalSyllableState(_ syllable: LyricSyllable, now: TimeInterval) -> Int {
        let lookahead: TimeInterval = 0.10
        if now < syllable.start - lookahead { return 0 }
        if now <= max(syllable.end, syllable.start + 0.18) { return 2 }
        return 1
    }

    // MARK: - Edge toolbar

    /// 设计稿里的 hover chrome 只露出五个控制：上一首 / 播放 / 下一首 /
    /// 锁定 / 设置。其它排版、颜色、字号和关闭动作放进设置 popover，
    /// 避免按钮条压住歌词主体。
    private var topToolbar: some View {
        HStack(spacing: 2) {
            edgeButton("backward.fill", help: "previous_song") {
                Task { await player.previous() }
            }
            let playAction = PlaybackGlyph.Action(
                isPlaying: player.isPlaying, isLive: player.isLiveRadio, isConnecting: player.isLoading)
            edgeButton(playAction.symbol, help: playAction.titleKey) {
                player.togglePlayPause()
            }
            edgeButton("forward.fill", help: "next_song") {
                Task { await player.next() }
            }
            edgeButton("lock.open.fill", help: "lock_desktop_lyrics") {
                locked = true
            }

            Button { settingsShown.toggle() } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pmPointingHand()
            .help(Text("settings_title"))
            .popover(isPresented: $settingsShown, arrowEdge: .bottom) {
                settingsPopover
                    .focusEffectDisabled()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background {
            // 设计稿要求整条工具栏共享一个 rgba(0,0,0,.42) + 20pt blur + 12pt radius 玻璃面板
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(0.42))
        }
        .padding(.top, 6)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var settingsPopover: some View {
        VStack(alignment: .leading, spacing: 4) {
            settingsRow(icon: "rectangle.tophalf.inset.filled", title: "desktop_lyrics_island") {
                settingsShown = false
                onEnterIsland?()
            }
            .help(Text("desktop_lyrics_island_description"))

            Divider().padding(.vertical, 3)

            settingsRow(icon: layoutIconName, title: nextLayoutHelpKey) {
                layoutRaw = layout.next.rawValue
            }

            settingsRow(icon: showBackground ? "rectangle.fill" : "rectangle",
                        title: showBackground ? "hide_lyrics_background" : "show_lyrics_background") {
                showBackground.toggle()
            }

            settingsRow(icon: "cursorarrow", title: "desktop_lyrics_click_through") {
                clickThrough = true
            }

            settingsRow(
                icon: usesArtworkColor ? "checkmark.circle.fill" : "circle",
                title: "cover"
            ) {
                usesArtworkColor.toggle()
            }

            Button { colorPaletteShown.toggle() } label: {
                settingsRowLabel(icon: "paintpalette", title: "lyrics_color")
            }
            .buttonStyle(.plain)
            .pmPointingHand()
            .popover(isPresented: $colorPaletteShown, arrowEdge: .trailing) {
                colorPalette
                    .focusEffectDisabled()
            }

            Divider().padding(.vertical, 3)

            settingsRow(icon: "textformat.size.smaller", title: "lyrics_font_smaller") {
                fontScale = max(minScale, fontScale - 0.15)
            }
            settingsRow(icon: "textformat.size.larger", title: "lyrics_font_larger") {
                fontScale = min(maxScale, fontScale + 0.15)
            }
            // 换哪种字体在设置里(和播放页、歌词岛共用),这里直接打开那一项。
            settingsRow(icon: "textformat", title: "transcript_font") {
                settingsShown = false
                SettingsWindowController.shared.show(settingID: "lyrics.font")
            }

            Divider().padding(.vertical, 3)

            settingsRow(icon: "xmark", title: "hide_desktop_lyrics", role: .destructive) {
                settingsShown = false
                onClose()
            }
        }
        .padding(6)
        .frame(width: 220)
    }

    private func settingsRow(icon: String,
                             title: LocalizedStringKey,
                             role: ButtonRole? = nil,
                             action: @escaping () -> Void) -> some View {
        Button(role: role) {
            action()
        } label: {
            settingsRowLabel(icon: icon, title: title, role: role)
        }
        .buttonStyle(.plain)
        .pmPointingHand()
    }

    private func settingsRowLabel(icon: String,
                                  title: LocalizedStringKey,
                                  role: ButtonRole? = nil) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 16)
            Text(title)
                .font(.system(size: 12.5))
            Spacer(minLength: 0)
        }
        .foregroundStyle(role == .destructive ? Color.red : Color.primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    /// 当前布局对应的图标 (按钮上显示的) + 切换 tooltip 翻译键
    /// (告诉用户点了之后会跳到哪个排版)。
    private var layoutIconName: String {
        switch layout {
        case .single: return "text.alignleft"
        case .dual: return "text.justify"
        case .vertical: return "text.append"
        }
    }

    private var nextLayoutHelpKey: LocalizedStringKey {
        switch layout.next {
        case .single: return "single_line_lyrics"
        case .dual: return "dual_line_lyrics"
        case .vertical: return "vertical_lyrics"
        }
    }

    private func edgeButton(_ symbol: String, help: LocalizedStringKey,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pmPointingHand()
        .help(Text(help))
    }

    // MARK: - Color palette

    /// 9 个预设色,够用而且不让用户陷入色板调色盘。点击立刻应用,
    /// hex 写入 AppStorage 同步到 panel 渲染。
    private static let presetColors: [String] = [
        "#FFFFFF", // white
        "#FFD60A", // yellow
        "#FF453A", // red
        "#FF9F0A", // orange
        "#30D158", // green
        "#64D2FF", // cyan
        "#0A84FF", // blue
        "#BF5AF2", // purple
        "#FF375F"  // pink
    ]

    private var colorPalette: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("lyrics_color").font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(28), spacing: 8), count: 5),
                      spacing: 8) {
                ForEach(Self.presetColors, id: \.self) { hex in
                    Button {
                        colorHex = hex
                        usesArtworkColor = false
                        colorPaletteShown = false
                    } label: {
                        Circle()
                            .fill(Color.fromHexString(hex) ?? .white)
                            .frame(width: 24, height: 24)
                            .overlay {
                                Circle()
                                    .stroke(.primary.opacity(0.2), lineWidth: 1)
                            }
                            .overlay {
                                if !usesArtworkColor && colorHex == hex {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(.black)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .pmPointingHand()
                }
            }
        }
        .padding(12)
        .frame(width: 180)
    }

    // MARK: - Lyrics state

    private var activeLyricLine: LyricLine? {
        guard lyrics.indices.contains(currentIndex) else { return nil }
        return lyrics[currentIndex]
    }

    private var activeStructuredBackgroundLines: [LyricLine] {
        let time = player.currentTime
        // 对唱两人时间重叠时,另一声部还没唱完的那一句也一起显示在当前句下面。
        let partners = LyricConcurrentVoicePolicy.activeRows(in: lyrics, at: time)?.rows
            .filter { $0 != currentIndex && lyrics.indices.contains($0) }
            .map { lyrics[$0] } ?? []
        return partners + lyrics.flatMap { $0.background ?? [] }.filter {
            LyricVoiceTimelinePolicy.isActive($0, at: time)
        }
    }

    private var nextLyricLine: LyricLine? {
        let next = currentIndex + 1
        guard !lyrics.isEmpty, next < lyrics.count else { return nil }
        return lyrics[next]
    }

    private struct LyricsLoadTaskIdentity: Hashable {
        let songID: String?
        let revision: UInt
    }

    private struct PendingLyricsOverride {
        let songID: String
        let lyrics: [LyricLine]
    }

    private var lyricsLoadTaskIdentity: LyricsLoadTaskIdentity {
        LyricsLoadTaskIdentity(
            songID: player.currentSong?.id,
            revision: lyricsLoadRevision &+ LyricsTrackSelectionStore.shared.displayRevision()
        )
    }

    /// 歌词还在加载。换歌时 `reloadLyrics` 先清空歌词, 这段空窗期不写「暂无歌词」。
    private var isLoadingLyrics: Bool {
        settledLyricsIdentity != lyricsLoadTaskIdentity
    }

    private func refreshLyrics() async {
        if let pendingLyricsOverride,
           pendingLyricsOverride.songID == player.currentSong?.id {
            self.pendingLyricsOverride = nil
            lyricsDocument = PlayerLyricsDocument(pendingLyricsOverride.lyrics)
            _ = updateIndex(time: player.currentTime)
            return
        }
        pendingLyricsOverride = nil
        await reloadLyrics()
    }

    private func reloadLyrics() async {
        guard let song = player.currentSong else { lyricsDocument = PlayerLyricsDocument([]); currentIndex = -1; return }
        lyricsDocument = PlayerLyricsDocument([]); currentIndex = -1
        let loaded = await LyricsLoader.loadForDisplay(
            for: song,
            sourceManager: sourceManager,
            sourceType: sourcesStore.source(id: song.sourceID)?.type
        )
        guard !Task.isCancelled, player.currentSong?.id == song.id else { return }
        lyricsDocument = PlayerLyricsDocument(loaded)
        _ = updateIndex(time: player.currentTime)
    }

    @discardableResult
    private func updateIndex(time: TimeInterval) -> Int? {
        guard let index = LyricPlaybackPositionPolicy.activeLineIndex(
            in: lyrics,
            at: time
        ) else {
            if currentIndex != -1 { currentIndex = -1 }
            return nil
        }
        if currentIndex != index { currentIndex = index }
        return index
    }
}

/// 播放时间一变就回调。单独成一个视图，读 currentTime 的依赖只落在它身上，
/// 歌词视图本身不会跟着每次时间跳动整页重算。歌词岛也用它。
struct DesktopLyricsTimeObserver: View {
    @Environment(AudioPlayerService.self) private var player
    let onTimeChange: (TimeInterval) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: player.currentTime) { _, time in onTimeChange(time) }
    }
}

// MARK: - Layout enum

enum DesktopLyricsLayout: String, CaseIterable {
    case single, dual, vertical

    var next: DesktopLyricsLayout {
        switch self {
        case .single: return .dual
        case .dual: return .vertical
        case .vertical: return .single
        }
    }
}

// MARK: - Color hex helper

extension Color {
    /// 接收 #RRGGBB / #RRGGBBAA / RRGGBB 格式,失败返回 nil。
    /// 命名为 fromHexString 避开 SwiftUI 6 自带的 Color(hex:)。
    static func fromHexString(_ hex: String) -> Color? {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6 || s.count == 8, let v = UInt64(s, radix: 16) else { return nil }
        let r, g, b, a: Double
        if s.count == 6 {
            r = Double((v & 0xFF0000) >> 16) / 255
            g = Double((v & 0x00FF00) >> 8) / 255
            b = Double(v & 0x0000FF) / 255
            a = 1
        } else {
            r = Double((v & 0xFF000000) >> 24) / 255
            g = Double((v & 0x00FF0000) >> 16) / 255
            b = Double((v & 0x0000FF00) >> 8) / 255
            a = Double(v & 0x000000FF) / 255
        }
        return Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}
#endif
