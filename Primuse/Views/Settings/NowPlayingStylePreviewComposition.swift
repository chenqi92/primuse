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
    @AppStorage(NowPlayingLyricsPageControls.storageKey) private var lyricsStorage = ""
    @AppStorage(DuoMusicStyle.storageKey) private var storedStyle = DuoMusicStyle.defaultStyle.rawValue
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let canvas = context.canvas
        if canvas.policy.shape == .phonePortrait {
            NowPlayingPreviewSurfaceScreen(context: context, surface: surface)
        } else {
            let style = DuoMusicStyle.resolve(storedStyle, isDuo: canvas.policy.shape == .foldable,
                                              isMusic: surface == .cover || surface == .lyrics)
            let prefersMinimalLyrics = NowPlayingLyricsPageControls.decode(lyricsStorage).minimal
            let layout = NowPlayingPreviewCanvasPolicy.layout(
                for: canvas.policy,
                surface: surface.policySurface,
                toolColumnEnabled: toolColumnEnabled,
                prefersCollapsedMinimalLyrics: prefersMinimalLyrics
            )
            ZStack(alignment: .topLeading) {
                content(layout)
                if let side = layout.toolColumn {
                    let splitAvailable = canvas.policy.shape == .foldable && canvas.policy.arrangementAvailable
                        && canvas.policy.isRegularWidth && !canvas.policy.isCompactHeight && canvas.policy.isLandscape
                        && !canvas.policy.hasHorizontalFold
                    PreviewToolColumn(
                        context: context,
                        surface: surface,
                        side: side,
                        singleColumn: layout.composition == .single,
                        isExpandedCanvas: layout.isExpandedCanvas,
                        offersPaneToggle: (layout.composition == .split || (layout.composition == .landscapeSkeleton && splitAvailable))
                            && !canvas.policy.hasVerticalFold,
                        sidePaneShowing: layout.composition == .split,
                        offersLock: layout.composition == .landscapeSkeleton,
                        drawsTitleRow: layout.composition != .landscapeSkeleton
                    )
                }
            }
            .frame(width: canvas.size.width, height: canvas.size.height)
            .environment(\.duoMusicStyle, style)
            .environment(\.colorScheme, style.scheme(scheme))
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
                        showsTabs: layout.composition == .split,
                        showsPaneToggle: layout.composition == .split && layout.toolColumn == nil && !canvas.policy.hasVerticalFold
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
    let showsPaneToggle: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var appearance: NowPlayingAppearance {
        NowPlayingAppearance(colorScheme: colorScheme, contrast: colorSchemeContrast)
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsTabs, pane != .contents || showsPaneToggle {
                HStack(spacing: 12) {
                    if pane != .contents {
                        PlayerPaneTabBar(
                            items: NowPlayingSidePaneTab.paneItems(offersComments: false),
                            selection: .constant(pane == .lyrics ? NowPlayingSidePaneTab.lyrics : .queue),
                            primary: appearance.primary, secondary: appearance.secondary,
                            accent: appearance.primary, leadingInset: 0
                        )
                    } else { Spacer(minLength: 0) }
                    if showsPaneToggle {
                        PlayerPaneToggle.glyph(isShowing: true, appearance: appearance)
                    }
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
    let singleColumn: Bool
    var isExpandedCanvas = false
    let offersPaneToggle: Bool
    var sidePaneShowing = true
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

    private var navigationItems: [PreviewToolColumnItem] {
        var items = [PreviewToolColumnItem(kind: .symbol("chevron.down"))]
        if offersPaneToggle { items.append(.init(kind: .pane)) }
        items.append(.init(kind: .symbol("magnifyingglass")))
        items.append(.init(kind: .symbol("gearshape")))
        return items
    }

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
        let lyrics = NowPlayingLyricsPageControls.decode(lyricsStorage)
        let wideLyrics = offersLock && isExpandedCanvas && surface == .lyrics && lyrics.minimal
        let minimal = wideLyrics || (surface == .lyrics && singleColumn && lyrics.minimal)
        let groups: [[PreviewToolColumnItem]] = minimal
            ? minimalGroups(lyrics: lyrics, wideLyrics: wideLyrics)
            : surface.isMusic ? musicGroups(segmentLength: segment.length) : spokenGroups
        let fit = OcclusionAvoidancePolicy.columnFit(
            length: segment.length,
            groups: groups.map(\.count),
            droppable: minimal ? 0 : (offersLock ? 1 : 0) + (surface.isMusic ? 1 : 0)
                + (groups.last?.contains { $0.isHeader } == true ? 1 : 0),
            spacing: NowPlayingBarToolColumnPolicy.groupSpacing,
            capsulePadding: NowPlayingBarToolColumnPolicy.capsulePadding
        )
        let itemSize = CGFloat(fit.itemSize)
        let shown = Self.dropping(fit.overflowCount, from: groups)
        VStack(spacing: CGFloat(NowPlayingBarToolColumnPolicy.groupSpacing)) {
            ForEach(shown.indices, id: \.self) { group in
                if minimal && group == 1 { Spacer(minLength: 0) }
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
            navigationCount: navigationItems.count,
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
        return [navigationItems]
            + (middle.isEmpty ? [] : [middle])
            + [bottom]
    }

    /// 有声内容:中间一组是文字稿与目录,下面一组投放与更多(按钮只画样子)。
    private var spokenGroups: [[PreviewToolColumnItem]] {
        [
            navigationItems,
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

    private func minimalGroups(lyrics: NowPlayingLyricsPageControls, wideLyrics: Bool) -> [[PreviewToolColumnItem]] {
        let cover = NowPlayingControlLayout.decode(storage)
        let actions = lyrics.minimalActions(header: cover.action(in: .header))
        func slotItem(_ slot: NowPlayingMinimalLyricsSlot) -> PreviewToolColumnItem? {
            let target = NowPlayingPreviewSlot.minimalLyrics(slot)
            if let action = actions[slot] {
                return PreviewToolColumnItem(kind: .action(action), target: target, isEditable: true)
            }
            guard context.showsPlaceholder(for: target) else { return nil }
            return PreviewToolColumnItem(kind: .placeholder, target: target, isEditable: true)
        }
        var top: [PreviewToolColumnItem] = [.init(kind: .symbol("chevron.down"))]
        if offersPaneToggle { top.append(.init(kind: .pane)) }
        if wideLyrics { top.append(.init(kind: .selectedSymbol("quote.bubble"))) }
        if let topSecondary = slotItem(.topSecondary) { top.append(topSecondary) }

        let bottomSlots: [NowPlayingMinimalLyricsSlot] = wideLyrics
            ? [.topPrimary, .bottomPrimary, .bottomSecondary]
            : [.bottomPrimary, .bottomSecondary]
        var bottom: [PreviewToolColumnItem] = wideLyrics ? [.init(kind: .play)] : []
        bottom.append(contentsOf: bottomSlots.compactMap(slotItem))
        bottom.append(.init(kind: .symbol("text.bubble")))
        return [top, bottom]
    }

    @ViewBuilder
    private func cell(_ item: PreviewToolColumnItem, itemSize: CGFloat) -> some View {
        let isSelected: Bool = {
            if case .selectedSymbol = item.kind { return true }
            return false
        }()
        let face = NowPlayingBarColumnIcon(symbol: item.symbol, appearance: appearance, size: itemSize, isSelected: isSelected)
            .opacity(item.kind == .placeholder ? 0.6 : 1)
        if item.kind == .pane {
            PlayerPaneToggle.glyph(isShowing: sidePaneShowing, appearance: appearance, size: itemSize, inToolColumn: true)
        } else if item.kind == .play {
            NowPlayingBarColumnPlayIcon(action: .pause, isLoading: false, appearance: appearance, size: itemSize)
        } else if let target = item.target {
            PreviewSlotCell(target: target, context: context, isEditable: item.isEditable, cornerRadius: itemSize / 2) {
                face
            }
        } else {
            face.accessibilityHidden(true)
        }
    }
}

struct PreviewMinimalLyricsFooter: View {
    let context: NowPlayingPreviewContext
    let appearance: NowPlayingAppearance
    let canvas: NowPlayingPreviewCanvas

    @AppStorage(NowPlayingControlLayout.musicStorageKey) private var storage = ""
    @AppStorage(NowPlayingLyricsPageControls.storageKey) private var lyricsStorage = ""

    var body: some View {
        let cover = NowPlayingControlLayout.decode(storage)
        let actions = NowPlayingLyricsPageControls.decode(lyricsStorage).minimalActions(header: cover.action(in: .header))
        let slots = [NowPlayingMinimalLyricsSlot.bottomPrimary, .bottomSecondary].filter {
            actions[$0] != nil || context.showsPlaceholder(for: .minimalLyrics($0))
        }
        NowPlayingMinimalLyricsFooter(bottom: canvas.bottomSafeArea, usesToolColumn: canvas.usesToolColumn) {
            PreviewPlayGlyph(tint: appearance.primary, diameter: 44)
        } tools: {
            ForEach(slots) { slot in
                let target = NowPlayingPreviewSlot.minimalLyrics(slot)
                let action = actions[slot]
                PreviewSlotCell(target: target, context: context, cornerRadius: 22) {
                    NowPlayingBarColumnIcon(
                        symbol: action.map { $0 == .airPlay ? "airplayaudio" : $0.editorSymbol } ?? "plus",
                        appearance: appearance, size: 44
                    )
                    .opacity(action == nil ? 0.6 : 1)
                }
            }
            NowPlayingBarColumnIcon(symbol: "text.bubble", appearance: appearance, size: 44)
        }
    }
}

/// 竖栏那一列里的一颗。
private struct PreviewToolColumnItem: Identifiable {
    enum Kind: Equatable {
        case action(NowPlayingControlAction)
        case symbol(String)
        case selectedSymbol(String)
        case play
        case pane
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
        case .selectedSymbol(let symbol): "selected.\(symbol)"
        case .play: "play"
        case .pane: "pane"
        case .effect: "effect"
        case .lock: "lock"
        case .placeholder: "placeholder.\(target?.id ?? "")"
        }
    }

    var symbol: String {
        switch kind {
        case .action(let action): action == .airPlay ? "airplayaudio" : action.editorSymbol
        case .symbol(let symbol), .selectedSymbol(let symbol): symbol
        case .play: "pause.fill"
        case .pane: "sidebar.trailing"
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
    @AppStorage(DuoMusicStyle.cinemaPaneHiddenKey) private var cinemaPaneHidden = true
    @Environment(\.duoMusicStyle) private var style
    @AppStorage(NowPlayingControlLayout.musicStorageKey) private var storage = ""
    @AppStorage(NowPlayingLyricsPageControls.storageKey) private var lyricsStorage = ""
    @State private var motion = NowPlayingFoldMotion()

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
            artworkCardScale: PlayerAppearancePreferences.artworkCardScale(cardScale, style: style.artwork(artworkStyleRawValue))
        )
        let bottom = TabletopPanePolicy.bottomHalf(
            width: width, hiddenByUser: style == .cinema ? cinemaPaneHidden : paneHidden, opensEmpty: false,
            in: .init(content: .music, queueCount: 5, offersComments: false, isDormant: false)
        )
        let geometry = NowPlayingTabletopGeometry(
            size: canvas.size, foldMinY: topHeight, foldMaxY: topHeight + Self.foldHeight,
            topSafeArea: canvas.topSafeArea, bottomSafeArea: canvas.bottomSafeArea, leading: 0, trailing: 0
        )
        let accent = nowPlayingPreviewAccent(appearance: appearance, theme: theme, controlTintRawValue: controlTintRawValue)
        let side = CGFloat(top.artworkSide)
        let gallery = style.showsGallery(tab: .queue, hasUpcoming: true, showsPane: bottom.showsPane,
                                         height: Double(geometry.bottomHeight - canvas.bottomSafeArea))
        ZStack {
            PreviewPlayerBackdrop(song: player.isLiveRadio ? nil : player.currentSong)
            DuoMusicWash(style: style)
            NowPlayingTabletopLayout(
                geometry: geometry, nearSize: CGSize(width: side, height: side),
                textColumnWidth: top.textColumnWidth.map { CGFloat($0) }, showsFullText: showsLyrics,
                drawsNear: false, bottom: bottom, appearance: appearance, motion: motion,
                onTogglePane: {}, onPaneOfferChange: { _ in }, style: style,
                dock: style == .standard ? nil : AnyView(dock(bottom)),
                gallery: gallery ? AnyView(coverRow) : nil
            ) {
                if style == .cinema {
                    DuoMusicArtwork(side: canvas.size.width)
                } else {
                    LandscapePreviewArtworkCard(side: CGFloat(style.jacketSide(in: top.artworkSide)))
                        .modifier(DuoRecordSleeve(style: style, width: side))
                }
            } textColumn: {
                PreviewLyricLines(tint: appearance.primary, pastOpacity: appearance.pastLyricOpacity,
                                  futureOpacity: appearance.futureLyricOpacity, anchor: 0.3, baseSize: 22)
            } controls: { padding in
                TabletopPreviewControls(context: context, showsLyrics: showsLyrics, accent: accent,
                                        showsVolume: showsVolumeBar, bottom: bottom, padding: padding, compact: gallery)
            } pane: {
                VStack(spacing: 0) {
                    Text("up_next").fontWeight(.semibold).lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(.leading, 24).padding(.top, 8)
                    PreviewListRows(appearance: appearance, showsArtwork: true)
                }
                .accessibilityHidden(true)
            }
        }
        .frame(width: canvas.size.width, height: canvas.size.height)
    }

    private func dock(_ bottom: TabletopPanePolicy.BottomHalf) -> some View {
        let lyrics = NowPlayingLyricsPageControls.decode(lyricsStorage)
        let cover = NowPlayingControlLayout.decode(storage)
        let layout = showsLyrics ? lyrics.resolvedLayout(cover: cover) : cover
        return DuoMusicDock(actions: layout.bar, active: bottom.showsPane ? .queue : nil,
                            fallback: bottom.showsToggle && !layout.placedActions.contains(.queue),
                            appearance: appearance, toggle: {}) { index, action in
            let target: NowPlayingPreviewSlot = showsLyrics ? .lyrics(.bar(index)) : .cover(.bar(index))
            PreviewSlotCell(target: target, context: context, isEditable: !showsLyrics || lyrics.usesOwnButtons) {
                PreviewActionGlyph(action: action, showsPlaceholder: false, appearance: appearance)
            }
        }
        .padding(.bottom, max(context.canvas.bottomSafeArea, 20))
    }

    private var coverRow: some View {
        HStack(spacing: 14) {
            ForEach(0..<4, id: \.self) { _ in
                DuoMusicArtwork(side: 136, corner: 10).frame(maxHeight: 86).clipped()
            }
            Image(systemName: "list.bullet").frame(width: 44)
        }
        .padding(.horizontal, 36)
        .frame(minHeight: 48, maxHeight: 100).padding(.vertical, 4)
        .accessibilityHidden(true)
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
    let bottom: TabletopPanePolicy.BottomHalf
    let padding: CGFloat
    let compact: Bool
    @Environment(\.duoMusicStyle) private var style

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
            HStack(spacing: 4) {
                if style == .cinema && !bottom.showsPane {
                    DuoMusicArtwork(side: 62, corner: 10).frame(width: 62, height: 62)
                }
                Text(verbatim: (player.isLiveRadio ? nil : player.currentSong)?.title ?? NowPlayingPreviewDemo.title)
                    .font((bottom.showsPane ? Font.title2 : .title).weight(.bold))
                    .foregroundStyle(appearance.primary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let video = NowPlayingVideoToggle(player: player) {
                    NowPlayingBarColumnIcon(symbol: video.symbol, appearance: appearance, size: 44, isSelected: video.isEnabled)
                        .accessibilityHidden(true)
                }
                let header = target(.slot(.header))
                let action = layout.action(in: .header)
                if action != nil || context.showsPlaceholder(for: header) {
                    PreviewSlotCell(target: header, context: context, isEditable: editable) {
                        NowPlayingBarColumnIcon(symbol: action?.editorSymbol ?? "plus", appearance: appearance, size: 44)
                    }
                }
                NowPlayingBarColumnIcon(symbol: "ellipsis", appearance: appearance, size: 44).accessibilityHidden(true)
            }
            .padding(.horizontal, padding)
            .padding(.top, compact ? 6 : 18)
            Spacer(minLength: 0)
            PreviewProgressBar(fillTint: accent, timeTint: appearance.tertiary)
                .padding(.horizontal, padding)
                .padding(.top, compact ? 2 : 10)
            Spacer(minLength: 0)
            let sizes = compact ? NowPlayingTransportRowPolicy.foldableShort : context.canvas.transportSizes
            NowPlayingTransportRowLayout {
                edge(.leadingEdge, layout: layout, editable: editable, target: target)
                PreviewSkipGlyph(forward: false, tint: appearance.primary, scale: sizes.scale)
                PreviewPlayGlyph(tint: appearance.primary, diameter: CGFloat(sizes.playDiameter)).transportPlayKey()
                PreviewSkipGlyph(forward: true, tint: appearance.primary, scale: sizes.scale)
                edge(.trailingEdge, layout: layout, editable: editable, target: target)
            }
            .padding(.horizontal, padding - 12)
            .padding(.top, compact ? 2 : 10)
            if showsVolume {
                Spacer(minLength: 0)
                PreviewVolumeRow(primary: appearance.primary, iconTint: appearance.tertiary, fillTint: accent)
                    .padding(.horizontal, padding)
                    .padding(.top, compact ? 2 : 10)
            }
            Spacer(minLength: 0)
            if style == .standard {
                NowPlayingBarRowLayout {
                    ForEach(layout.bar.indices, id: \.self) { index in
                        PreviewSlotCell(target: target(.bar(index)), context: context, isEditable: editable) {
                            PreviewActionGlyph(action: layout.bar[index], showsPlaceholder: false, appearance: appearance)
                        }
                    }
                    if bottom.needsOpenButton(spoken: nil, music: layout) {
                        PlayerPaneToggle.glyph(isShowing: false, appearance: appearance)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                // 底下那一行状态的高度(`NowPlayingView.statusBandMinimumHeight` 是 20)。
                Color.clear.frame(height: max(context.canvas.bottomSafeArea, 20))
            }
        }
    }

    @ViewBuilder
    private func edge(
        _ slot: NowPlayingControlSlot,
        layout: NowPlayingControlLayout,
        editable: Bool,
        target: (NowPlayingControlPosition) -> NowPlayingPreviewSlot
    ) -> some View {
        let slotTarget = target(.slot(slot))
        let action = layout.action(in: slot)
        if action != nil || context.showsPlaceholder(for: slotTarget) {
            PreviewSlotCell(target: slotTarget, context: context, isEditable: editable) {
                PreviewActionGlyph(
                    action: action,
                    showsPlaceholder: context.showsPlaceholder(for: slotTarget),
                    appearance: appearance
                )
            }
        }
    }
}

struct PreviewArtworkLyricRows: View {
    let lines: NowPlayingArtworkLyricsLines
    let appearance: NowPlayingAppearance

    @AppStorage(PlayerAppearancePreferences.artworkLyricsFontScaleKey)
    private var fontScale = PlayerAppearancePreferences.artworkLyricsFontScaleByDefault
    @ScaledMetric(relativeTo: .callout) private var baseFontSize: CGFloat = 16
    @Environment(\.lyricsTypeface) private var lyricsTypeface

    var body: some View {
        let fontSize = NowPlayingView.artworkLyricFontSize(base: baseFontSize, scale: fontScale)
        let lineHeight = NowPlayingView.artworkLyricLineHeight(fontSize: fontSize)
        if let count = lines.fixedCount {
            rows(count: count, fontSize: fontSize, lineHeight: lineHeight)
        } else {
            GeometryReader { proxy in
                let height = proxy.size.height + lineHeight
                rows(
                    count: NowPlayingView.artworkLyricRowCount(fitting: height, lineHeight: lineHeight),
                    fontSize: fontSize,
                    lineHeight: lineHeight
                )
                .frame(width: proxy.size.width, height: height, alignment: .bottom)
                .offset(y: NowPlayingView.artworkLyricHeadingGap)
            }
        }
    }

    private func rows(count: Int, fontSize: CGFloat, lineHeight: CGFloat) -> some View {
        let demo = NowPlayingPreviewDemo.lyrics
        let anchor = NowPlayingLyricPreviewPolicy.anchorRow(rowCount: count)
        let first = max(1, anchor) - anchor
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<count, id: \.self) { row in
                let index = first + row
                lyricsTypeface.text(demo.indices.contains(index) ? demo[index] : "", size: fontSize, weight: .semibold)
                    .foregroundStyle(appearance.primary)
                    .opacity(row == anchor ? 1 : (row < anchor ? appearance.pastLyricOpacity : appearance.futureLyricOpacity))
                    .lineLimit(1)
                    .frame(height: lineHeight, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
#endif
