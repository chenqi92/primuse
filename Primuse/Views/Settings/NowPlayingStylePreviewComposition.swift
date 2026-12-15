#if os(iOS)
import PrimuseKit
import SwiftUI

// 「播放页样式与按钮」预览按构图怎么分这块画布(判定见 Kit `NowPlayingPreviewCanvasPolicy`):
// 一整幅、内屏分栏(左播放器 | 右栏)、iPad 横屏两栏、手机横屏骨架、桌面半折,外加 iPhone Duo 竖栏里那一列按钮。
// 普通 iPhone 只有一整幅,和改之前同一棵树。

/// 预览的一整块屏:按构图把各页的预览摆进去。
struct NowPlayingPreviewComposition: View {
    let context: NowPlayingPreviewContext
    let surface: NowPlayingPreviewSurface

    @AppStorage(NowPlayingBarToolColumnPolicy.storageKey)
    private var toolColumnEnabled = NowPlayingBarToolColumnPolicy.enabledByDefault

    var body: some View {
        let canvas = context.canvas
        if canvas.policy.shape == .phonePortrait {
            NowPlayingPreviewSurfaceScreen(context: context, surface: surface)
        } else {
            let layout = NowPlayingPreviewCanvasPolicy.layout(
                for: canvas.policy,
                surface: surface.policySurface,
                toolColumnEnabled: toolColumnEnabled
            )
            ZStack(alignment: .topLeading) {
                content(layout)
                if let side = layout.toolColumn {
                    PreviewToolColumn(
                        context: context,
                        surface: surface,
                        side: side,
                        offersLock: layout.composition == .landscapeSkeleton,
                        drawsTitleRow: layout.composition != .landscapeSkeleton
                    )
                }
            }
            .frame(width: canvas.size.width, height: canvas.size.height)
        }
    }

    @ViewBuilder
    private func content(_ layout: NowPlayingPreviewCanvasPolicy.Layout) -> some View {
        let canvas = context.canvas
        switch layout.composition {
        case .landscapeSkeleton:
            LandscapeSkeletonPreviewScreen(context: context, surface: surface, layout: layout)
        case .tabletop where surface == .cover || surface == .lyrics:
            TabletopPreviewScreen(context: context, showsLyrics: surface == .lyrics)
        case .single, .split, .wideColumns, .tabletop:
            // 分栏时歌词在右栏,左栏一直是封面那一面(按钮跟着歌词页那组)。
            let column = canvas.column(layout, lyricsInline: layout.sidePane == nil)
            ZStack(alignment: .topLeading) {
                NowPlayingPreviewSurfaceScreen(context: context.with(canvas: column), surface: surface)
                    .padding(.leading, CGFloat(layout.playerMinX))
                if let pane = layout.sidePane {
                    PreviewSidePane(
                        pane: pane,
                        canvas: canvas,
                        showsTabs: layout.composition == .split
                    )
                    .padding(.trailing, CGFloat(layout.sidePaneTrailing))
                    .frame(width: canvas.size.width / 2)
                    .padding(.leading, canvas.size.width / 2)
                }
            }
        }
    }
}

extension NowPlayingPreviewContext {
    /// 同一份设置,换一块画布(分栏的左栏、竖栏旁的整幅)。
    func with(canvas: NowPlayingPreviewCanvas) -> NowPlayingPreviewContext {
        NowPlayingPreviewContext(
            canvas: canvas,
            selectedSlot: selectedSlot,
            slotMode: slotMode,
            strokeScale: strokeScale,
            animatesStage: animatesStage,
            onSelect: onSelect
        )
    }
}

/// 某一种播放页在一块画布上的预览。
struct NowPlayingPreviewSurfaceScreen: View {
    let context: NowPlayingPreviewContext
    let surface: NowPlayingPreviewSurface

    var body: some View {
        switch surface {
        case .cover: MusicPortraitPreviewScreen(context: context, showsLyrics: false)
        case .lyrics: MusicPortraitPreviewScreen(context: context, showsLyrics: true)
        case .immersiveLyrics: ImmersiveLyricsPreviewScreen(context: context)
        case .effect: EffectPlayerPreviewScreen(context: context)
        case .audiobook: AudiobookPreviewScreen(context: context)
        case .podcast: PodcastPreviewScreen(context: context)
        case .radio: RadioPreviewScreen(context: context)
        }
    }
}

extension View {
    /// 背景伸出这一块两侧(分栏时铺满整屏)。普通 iPhone 上两边都是 0,原样不动。
    func previewBackdropBleed(_ canvas: NowPlayingPreviewCanvas) -> some View {
        padding(EdgeInsets(top: 0, leading: -canvas.backdropOuterLeading, bottom: 0, trailing: -canvas.backdropOuterTrailing))
    }

    /// 播放器内容两侧让开竖栏(普通 iPhone 上是 0)。
    func previewContentInsets(_ canvas: NowPlayingPreviewCanvas) -> some View {
        padding(EdgeInsets(top: 0, leading: canvas.contentLeading, bottom: 0, trailing: canvas.contentTrailing))
    }
}

// MARK: - 右栏

/// 分栏 / iPad 横屏的右栏:顶上「歌词 / 接下来播放」页签与收起键(分栏才有),下面是歌词、队列或目录的样子。
private struct PreviewSidePane: View {
    let pane: NowPlayingPreviewCanvasPolicy.SidePane
    let canvas: NowPlayingPreviewCanvas
    let showsTabs: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var appearance: NowPlayingAppearance {
        NowPlayingAppearance(colorScheme: colorScheme, contrast: colorSchemeContrast)
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsTabs, pane != .contents {
                HStack(spacing: 12) {
                    PlayerPaneTabBar(
                        items: NowPlayingSidePaneTab.paneItems(offersComments: false),
                        selection: .constant(pane == .lyrics ? NowPlayingSidePaneTab.lyrics : .queue),
                        primary: appearance.primary,
                        secondary: appearance.secondary,
                        accent: appearance.primary,
                        leadingInset: 0
                    )
                    Spacer(minLength: 0)
                    Image(systemName: "sidebar.trailing")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(appearance.secondary)
                        .frame(width: 44, height: 44)
                }
                .padding(.top, canvas.topSafeArea + 12)
                .padding(.horizontal, 24)
            } else {
                Color.clear.frame(height: canvas.topSafeArea + 21)
            }
            switch pane {
            case .lyrics:
                PreviewLyricLines(
                    tint: appearance.primary,
                    pastOpacity: appearance.pastLyricOpacity,
                    futureOpacity: appearance.futureLyricOpacity,
                    anchor: 0.3
                )
                .padding(.bottom, 24)
            case .queue, .contents:
                PreviewListRows(appearance: appearance, showsArtwork: pane == .queue)
            }
        }
        .padding(.bottom, canvas.bottomSafeArea)
        .frame(maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(appearance.divider)
                .frame(width: 1)
                .padding(.vertical, 40)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 接下来播放(左边小封面)或目录(左边序号)那几行的样子。
private struct PreviewListRows: View {
    let appearance: NowPlayingAppearance
    let showsArtwork: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(0..<9, id: \.self) { row in
                HStack(spacing: 12) {
                    if showsArtwork {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(appearance.primary.opacity(0.12))
                            .frame(width: 44, height: 44)
                    } else {
                        Text(verbatim: "\(row + 1)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(appearance.tertiary)
                            .frame(width: 24)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Capsule()
                            .fill(appearance.primary.opacity(row == 0 ? 0.7 : 0.4))
                            .frame(width: CGFloat(120 + (row * 37) % 70), height: 8)
                        Capsule()
                            .fill(appearance.secondary.opacity(0.35))
                            .frame(width: CGFloat(70 + (row * 23) % 50), height: 6)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }
}

// MARK: - 竖栏那一列

/// iPhone Duo 竖栏里播放页那一列按钮(照 `NowPlayingView.barToolColumn`,位置与颗数用同一份 Kit 判定):
/// 收起 · 搜索 · 设置 / 底栏那一串(去掉投放) / 歌名旁那一格、投放、全屏效果、更多。音乐那几格能点着换按钮。
private struct PreviewToolColumn: View {
    let context: NowPlayingPreviewContext
    let surface: NowPlayingPreviewSurface
    let side: NowPlayingBarToolColumnPolicy.Side
    /// 手机横屏骨架的锁也排在这一列。
    let offersLock: Bool
    /// 歌名那一行画着「侧边竖栏时歌名旁」那两格(竖版播放器;手机横屏骨架没有),那几颗不进这一列。
    let drawsTitleRow: Bool

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @AppStorage(NowPlayingControlLayout.musicStorageKey) private var storage = ""
    @AppStorage(NowPlayingLyricsPageControls.storageKey) private var lyricsStorage = ""
    @AppStorage(NowPlayingToolColumnTitleControls.storageKey) private var toolColumnTitleStorage = ""

    private var appearance: NowPlayingAppearance {
        NowPlayingAppearance(colorScheme: colorScheme, contrast: colorSchemeContrast)
    }

    /// 上面一组:收起、搜索、设置(从 App 里打开的播放页都有后两颗)。
    private static let navigationSymbols = ["chevron.down", "magnifyingglass", "gearshape"]

    var body: some View {
        let canvas = context.canvas
        let safe = canvas.policy.safeArea
        let columnFrame = NowPlayingBarToolColumnPolicy.columnFrame(
            isRight: (side == .trailing) == (layoutDirection == .leftToRight),
            barWidth: side == .trailing ? safe.trailing : safe.leading,
            width: Double(canvas.size.width),
            height: Double(canvas.size.height),
            occlusions: canvas.occlusions,
            topInset: Double(canvas.topSafeArea),
            bottomInset: Double(canvas.bottomSafeArea)
        )
        let segment = columnFrame.segment
        let groups = surface.isMusic ? musicGroups(segmentLength: segment.length) : spokenGroups
        let fit = OcclusionAvoidancePolicy.columnFit(
            length: segment.length,
            groups: groups.map(\.count),
            droppable: (offersLock ? 1 : 0) + (surface.isMusic ? 1 : 0)
                + (groups.last?.contains { $0.isHeader } == true ? 1 : 0),
            spacing: NowPlayingBarToolColumnPolicy.groupSpacing,
            capsulePadding: NowPlayingBarToolColumnPolicy.capsulePadding
        )
        let itemSize = CGFloat(fit.itemSize)
        let shown = Self.dropping(fit.overflowCount, from: groups)
        VStack(spacing: CGFloat(NowPlayingBarToolColumnPolicy.groupSpacing)) {
            ForEach(shown.indices, id: \.self) { group in
                VStack(spacing: 0) {
                    ForEach(shown[group]) { item in
                        cell(item, itemSize: itemSize)
                    }
                }
                .modifier(NowPlayingToolCapsule(appearance: appearance, isInteractive: false))
            }
        }
        .frame(height: CGFloat(segment.length), alignment: segment.alignsToBottom ? .bottom : .top)
        .frame(width: itemSize + CGFloat(NowPlayingBarToolColumnPolicy.capsulePadding) * 2 + 8)
        .position(x: CGFloat(columnFrame.centerX), y: CGFloat(segment.minY + segment.length / 2))
        .frame(width: canvas.size.width, height: canvas.size.height)
    }

    /// 放不下时从下面一组依次收进「更多」:锁、全屏效果、歌名旁那一格(和播放页的先后一样)。
    private static func dropping(_ count: Int, from groups: [[PreviewToolColumnItem]]) -> [[PreviewToolColumnItem]] {
        guard count > 0, var last = groups.last else { return groups }
        var remaining = count
        for kind in [PreviewToolColumnItem.Kind.lock, .effect] where remaining > 0 {
            if let index = last.firstIndex(where: { $0.kind == kind }) {
                last.remove(at: index)
                remaining -= 1
            }
        }
        if remaining > 0, let index = last.firstIndex(where: \.isHeader) {
            last.remove(at: index)
        }
        return groups.dropLast() + [last]
    }

    private func musicGroups(segmentLength: Double) -> [[PreviewToolColumnItem]] {
        let showsLyrics = surface == .lyrics
        let lyrics = NowPlayingLyricsPageControls.decode(lyricsStorage)
        let cover = NowPlayingControlLayout.decode(storage)
        let layout = showsLyrics ? lyrics.resolvedLayout(cover: cover) : cover
        let editable = !showsLyrics || lyrics.usesOwnButtons
        let target: (NowPlayingControlPosition) -> NowPlayingPreviewSlot = { showsLyrics ? .lyrics($0) : .cover($0) }
        let showsAirPlay = layout.placedActions.contains(.airPlay)
        let middleLimit = NowPlayingBarToolColumnPolicy.musicMiddleLimit(
            segmentLength: segmentLength,
            navigationCount: Self.navigationSymbols.count,
            showsAirPlay: showsAirPlay
        )
        let titleActions = drawsTitleRow
            ? Set(NowPlayingToolColumnTitleControls.decode(toolColumnTitleStorage).actions(in: layout).values)
            : []
        let columnGroups = layout.toolColumnGroups(middleLimit: middleLimit, excluding: titleActions)
        var middle = columnGroups.middle.map { action in
            PreviewToolColumnItem(
                kind: .action(action),
                target: layout.bar.firstIndex(of: action).map { target(.bar($0)) },
                isEditable: editable
            )
        }
        // 编辑时底栏还没加满,中间一组最后多一个加号(和竖版底排一样)。
        let capacity = context.canvas.barCapacity
        if editable, layout.bar.count < capacity, middle.count < middleLimit,
           context.showsPlaceholder(for: target(.bar(layout.bar.count))) {
            middle.append(PreviewToolColumnItem(kind: .placeholder, target: target(.bar(layout.bar.count)), isEditable: true))
        }
        var bottom: [PreviewToolColumnItem] = []
        if let header = columnGroups.header {
            bottom.append(PreviewToolColumnItem(kind: .action(header), target: target(.slot(.header)), isEditable: editable,
                                                isHeader: true))
        } else if layout.action(in: .header) == nil, editable, context.showsPlaceholder(for: target(.slot(.header))) {
            bottom.append(PreviewToolColumnItem(kind: .placeholder, target: target(.slot(.header)), isEditable: true,
                                                isHeader: true))
        }
        if showsAirPlay {
            bottom.append(PreviewToolColumnItem(kind: .action(.airPlay), target: position(of: .airPlay, in: layout).map(target),
                                                isEditable: editable))
        }
        bottom.append(PreviewToolColumnItem(kind: .effect))
        if offersLock {
            bottom.append(PreviewToolColumnItem(kind: .lock))
        }
        bottom.append(PreviewToolColumnItem(kind: .symbol("ellipsis")))
        return [Self.navigationSymbols.map { PreviewToolColumnItem(kind: .symbol($0)) }]
            + (middle.isEmpty ? [] : [middle])
            + [bottom]
    }

    /// 有声内容:中间一组是文字稿与目录,下面一组投放与更多(按钮只画样子)。
    private var spokenGroups: [[PreviewToolColumnItem]] {
        [
            Self.navigationSymbols.map { PreviewToolColumnItem(kind: .symbol($0)) },
            [PreviewToolColumnItem(kind: .symbol("text.bubble")), PreviewToolColumnItem(kind: .symbol("list.bullet"))],
            [PreviewToolColumnItem(kind: .symbol("airplayaudio"))]
                + (offersLock ? [PreviewToolColumnItem(kind: .lock)] : [])
                + [PreviewToolColumnItem(kind: .symbol("ellipsis"))],
        ]
    }

    private func position(of action: NowPlayingControlAction, in layout: NowPlayingControlLayout) -> NowPlayingControlPosition? {
        if let index = layout.bar.firstIndex(of: action) { return .bar(index) }
        for slot in [NowPlayingControlSlot.header, .leadingEdge, .trailingEdge] where layout.action(in: slot) == action {
            return .slot(slot)
        }
        return nil
    }

    @ViewBuilder
    private func cell(_ item: PreviewToolColumnItem, itemSize: CGFloat) -> some View {
        let face = NowPlayingBarColumnIcon(symbol: item.symbol, appearance: appearance, size: itemSize)
            .opacity(item.kind == .placeholder ? 0.6 : 1)
        if let target = item.target {
            PreviewSlotCell(target: target, context: context, isEditable: item.isEditable, cornerRadius: itemSize / 2) {
                face
            }
        } else {
            face.accessibilityHidden(true)
        }
    }
}

/// 竖栏那一列里的一颗。
private struct PreviewToolColumnItem: Identifiable {
    enum Kind: Equatable {
        case action(NowPlayingControlAction)
        case symbol(String)
        case effect
        case lock
        case placeholder
    }

    let kind: Kind
    var target: NowPlayingPreviewSlot?
    var isEditable = false
    var isHeader = false

    var id: String {
        switch kind {
        case .action(let action): "action.\(action.rawValue)"
        case .symbol(let symbol): "symbol.\(symbol)"
        case .effect: "effect"
        case .lock: "lock"
        case .placeholder: "placeholder.\(target?.id ?? "")"
        }
    }

    var symbol: String {
        switch kind {
        case .action(let action): action == .airPlay ? "airplayaudio" : action.editorSymbol
        case .symbol(let symbol): symbol
        case .effect: "viewfinder.rectangular"
        case .lock: "lock"
        case .placeholder: "plus"
        }
    }
}

struct PreviewTitleToolGroup: View {
    let context: NowPlayingPreviewContext
    let appearance: NowPlayingAppearance
    let layout: NowPlayingControlLayout
    let lyrics: NowPlayingLyricsPageControls?
    let titleStorage: String

    private struct Slot: Identifiable {
        let id: NowPlayingPreviewSlot
        let action: NowPlayingControlAction?
    }

    var body: some View {
        let titleActions = NowPlayingToolColumnTitleControls.decode(titleStorage).actions(in: layout)
        var slots = NowPlayingToolColumnTitleSlot.allCases.map {
            Slot(id: .toolColumnTitle($0), action: titleActions[$0])
        }
        if let lyrics {
            let surface = NowPlayingControlSurface.toolColumn(
                showsTransportEdges: true, headerOverflows: false, titleActions: Set(titleActions.values)
            )
            let extra = lyrics.headerExtra.flatMap { layout.visibleActions(on: surface).contains($0) ? nil : $0 }
            slots.insert(Slot(id: .lyricsExtra, action: extra), at: 0)
        }
        let shown = slots.filter { $0.action != nil || context.showsPlaceholder(for: $0.id) }
        return NowPlayingTitleToolGroup(items: shown, appearance: appearance, isInteractive: false) { slot, size in
            PreviewSlotCell(target: slot.id, context: context, cornerRadius: size / 2) {
                NowPlayingBarColumnIcon(symbol: slot.action?.editorSymbol ?? "plus", appearance: appearance, size: size)
                    .opacity(slot.action == nil ? 0.6 : 1)
            }
        }
    }
}

// MARK: - 桌面半折

/// 桌面半折(照 `NowPlayingView.tabletopPlayerLayout`):上半屏左封面(站在折痕上)、右歌词;下半屏左歌名、
/// 进度与控件,右边接下来播放(收起了就控件占满)。折痕按在屏幕正中画。看歌词时上半屏整幅是歌词。
private struct TabletopPreviewScreen: View {
    let context: NowPlayingPreviewContext
    let showsLyrics: Bool

    @Environment(AudioPlayerService.self) private var player
    @Environment(ThemeService.self) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @AppStorage(PlayerAppearancePreferences.controlTintKey)
    private var controlTintRawValue = NowPlayingControlTint.theme.rawValue
    @AppStorage(PlayerAppearancePreferences.showsVolumeBarKey)
    private var showsVolumeBar = PlayerAppearancePreferences.showsVolumeBarByDefault
    @AppStorage(NowPlayingArtworkCardSize.musicKey) private var cardScale = NowPlayingArtworkCardSize.defaultScale
    @AppStorage(PlayerAppearancePreferences.artworkStyleKey)
    private var artworkStyleRawValue = NowPlayingArtworkStyle.card.rawValue
    @AppStorage(TabletopPanePolicy.hiddenStorageKey) private var paneHidden = false

    private var appearance: NowPlayingAppearance {
        NowPlayingAppearance(colorScheme: colorScheme, contrast: colorSchemeContrast)
    }

    /// 折痕宽 20,在正中间(和取证页模拟的一样)。
    private static let foldHeight: CGFloat = 20

    var body: some View {
        let canvas = context.canvas
        let width = Double(canvas.size.width)
        let topHeight = canvas.size.height / 2 - Self.foldHeight / 2
        let top = TabletopColumnsPolicy.topHalf(
            width: width,
            height: Double(topHeight - canvas.topSafeArea - 44),
            wantsTextColumn: true,
            artworkCardScale: PlayerAppearancePreferences.artworkCardScale(cardScale, style: artworkStyleRawValue)
        )
        let bottom = TabletopColumnsPolicy.bottomHalf(width: width, wantsList: !paneHidden)
        let standing = TabletopColumnsPolicy.standingInset(
            contentHeight: Double(topHeight - canvas.topSafeArea - 21), side: top.artworkSide
        ).map { CGFloat($0) }
        let accent = nowPlayingPreviewAccent(appearance: appearance, theme: theme, controlTintRawValue: controlTintRawValue)

        ZStack {
            PreviewPlayerBackdrop(song: player.isLiveRadio ? nil : player.currentSong)
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    Capsule()
                        .fill(appearance.tertiary)
                        .frame(width: 48, height: 5)
                        .playerGrabberVisibility()
                        .padding(.top, canvas.topSafeArea + 6)
                        .padding(.bottom, 10)
                    HStack(alignment: standing == nil || showsLyrics ? .center : .bottom, spacing: CGFloat(TabletopColumnsPolicy.columnGap)) {
                        if !showsLyrics {
                            LandscapePreviewArtworkCard(side: CGFloat(top.artworkSide))
                                .padding(.bottom, standing ?? 0)
                        }
                        if showsLyrics || top.hasTextColumn {
                            PreviewLyricLines(
                                tint: appearance.primary,
                                pastOpacity: appearance.pastLyricOpacity,
                                futureOpacity: appearance.futureLyricOpacity,
                                anchor: 0.3,
                                baseSize: 22
                            )
                            .frame(width: showsLyrics ? nil : top.textColumnWidth.map { CGFloat($0) })
                            .padding(.bottom, showsLyrics ? 0 : (standing ?? 0))
                        }
                    }
                    .padding(.horizontal, showsLyrics ? 24 : 0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: standing == nil || showsLyrics ? .center : .bottom)
                    .padding(.bottom, standing == nil || showsLyrics ? 12 : 0)
                }
                .frame(height: topHeight)

                Color.clear.frame(height: Self.foldHeight)

                HStack(spacing: 0) {
                    TabletopPreviewControls(context: context, showsLyrics: showsLyrics, accent: accent,
                                            showsVolume: showsVolumeBar, padding: bottom.hasListColumn ? 24 : 36)
                        .frame(width: bottom.listWidth == nil ? nil : CGFloat(bottom.controlsWidth))
                    if bottom.listWidth != nil {
                        PreviewListRows(appearance: appearance, showsArtwork: true)
                            .padding(.bottom, canvas.bottomSafeArea)
                            .overlay(alignment: .leading) {
                                Rectangle()
                                    .fill(appearance.divider)
                                    .frame(width: 1)
                                    .padding(.vertical, 24)
                            }
                            .accessibilityHidden(true)
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .frame(width: canvas.size.width, height: canvas.size.height)
    }
}

/// 半折上半屏的封面卡片。
private struct LandscapePreviewArtworkCard: View {
    let side: CGFloat

    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        let song = player.isLiveRadio ? nil : player.currentSong
        CachedArtworkView(
            coverRef: song?.coverArtFileName,
            songID: song?.id,
            size: side,
            cornerRadius: 16,
            sourceID: song?.sourceID,
            filePath: song?.filePath,
            fileFormat: song?.fileFormat,
            revisionToken: player.coverRevision
        )
        .frame(width: side, height: side)
        .shadow(color: .black.opacity(0.3), radius: 24, y: 10)
        .accessibilityHidden(true)
    }
}

/// 半折下半屏左栏:歌名、进度、传输键(两端那两格)、音量、底排(能点着换)。
private struct TabletopPreviewControls: View {
    let context: NowPlayingPreviewContext
    let showsLyrics: Bool
    let accent: Color
    let showsVolume: Bool
    let padding: CGFloat

    @Environment(AudioPlayerService.self) private var player
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @AppStorage(NowPlayingControlLayout.musicStorageKey) private var storage = ""
    @AppStorage(NowPlayingLyricsPageControls.storageKey) private var lyricsStorage = ""

    private var appearance: NowPlayingAppearance {
        NowPlayingAppearance(colorScheme: colorScheme, contrast: colorSchemeContrast)
    }

    var body: some View {
        let lyrics = NowPlayingLyricsPageControls.decode(lyricsStorage)
        let cover = NowPlayingControlLayout.decode(storage)
        let layout = showsLyrics ? lyrics.resolvedLayout(cover: cover) : cover
        let editable = !showsLyrics || lyrics.usesOwnButtons
        let target: (NowPlayingControlPosition) -> NowPlayingPreviewSlot = { showsLyrics ? .lyrics($0) : .cover($0) }
        VStack(spacing: 0) {
            Text(verbatim: (player.isLiveRadio ? nil : player.currentSong)?.title ?? NowPlayingPreviewDemo.title)
                .font(.title2.weight(.bold))
                .foregroundStyle(appearance.primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, padding)
                .padding(.top, 18)
            PreviewProgressBar(fillTint: accent, timeTint: appearance.tertiary)
                .padding(.horizontal, padding)
                .padding(.top, 10)
            HStack(spacing: 0) {
                edge(.leadingEdge, layout: layout, editable: editable, target: target)
                Spacer(minLength: 0)
                PreviewSkipGlyph(forward: false, tint: appearance.primary)
                Spacer(minLength: 0)
                PreviewPlayGlyph(tint: appearance.primary)
                Spacer(minLength: 0)
                PreviewSkipGlyph(forward: true, tint: appearance.primary)
                Spacer(minLength: 0)
                edge(.trailingEdge, layout: layout, editable: editable, target: target)
            }
            .padding(.horizontal, padding - 12)
            .padding(.top, 10)
            if showsVolume {
                PreviewVolumeRow(primary: appearance.primary, iconTint: appearance.tertiary, fillTint: accent)
                    .padding(.horizontal, padding)
                    .padding(.top, 10)
            }
            Spacer(minLength: 0)
            NowPlayingBarRowLayout {
                ForEach(layout.bar.indices, id: \.self) { index in
                    PreviewSlotCell(target: target(.bar(index)), context: context, isEditable: editable) {
                        PreviewActionGlyph(action: layout.bar[index], showsPlaceholder: false, appearance: appearance)
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            // 底下那一行状态的高度(`NowPlayingView.statusBandMinimumHeight` 是 20)。
            Color.clear.frame(height: max(context.canvas.bottomSafeArea, 20))
        }
    }

    private func edge(
        _ slot: NowPlayingControlSlot,
        layout: NowPlayingControlLayout,
        editable: Bool,
        target: (NowPlayingControlPosition) -> NowPlayingPreviewSlot
    ) -> some View {
        let slotTarget = target(.slot(slot))
        return PreviewSlotCell(target: slotTarget, context: context, isEditable: editable) {
            PreviewActionGlyph(
                action: layout.action(in: slot),
                showsPlaceholder: context.showsPlaceholder(for: slotTarget),
                appearance: appearance
            )
        }
    }
}
#endif
