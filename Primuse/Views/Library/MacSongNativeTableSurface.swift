#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI

struct MacSongNativeLocateRequest: Equatable {
    let requestID: UUID?
    let songID: String
    let rowIndex: Int
}

private struct MacSongHeroCollapseModifier: ViewModifier {
    let chromeModel: MacSongScrollChromeModel

    func body(content: Content) -> some View {
        content.offset(y: -chromeModel.clampedVerticalOffset)
    }
}

private struct MacSongTableTopInsetModifier: ViewModifier {
    let chromeModel: MacSongScrollChromeModel

    func body(content: Content) -> some View {
        content.padding(.top, max(0, chromeModel.heroHeight - chromeModel.clampedVerticalOffset) + chromeModel.stickyBarHeight)
    }
}

/// 「歌曲」页的工具条(查找框在里面)只有这一份,挂在各种版式外面。目录、表格、网格、转圈都在 `surface` 里换,
/// 查找框不跟着重建:焦点、光标和输入法还没上屏的字都留着。各版式只按 `stickyBarHeight` 给它空出位置。
struct MacSongPageChrome<Toolbar: View, Surface: View>: View {
    let chromeModel: MacSongScrollChromeModel
    let showsToolbar: Bool
    /// 目录版式里工具条跟着内容滚走,别的版式里滚到顶就停住。
    let toolbarFollowsContent: Bool
    @ViewBuilder let toolbar: Toolbar
    @ViewBuilder let surface: Surface

    var body: some View {
        // 先装进容器再挂工具条:直接挂在会换分支的内容上,SwiftUI 给每个分支各挂一份,查找框照样重建。
        ZStack { surface }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                if showsToolbar {
                    toolbar
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(PMColor.bg)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            guard abs(chromeModel.stickyBarHeight - height) > 0.5 else { return }
                            chromeModel.stickyBarHeight = height
                        }
                        .overlay { MacSongStickyWheelForwarder(chromeModel: chromeModel) }
                        .modifier(MacSongToolbarPlacementModifier(
                            chromeModel: chromeModel, followsContent: toolbarFollowsContent
                        ))
                }
            }
    }
}

private struct MacSongToolbarPlacementModifier: ViewModifier {
    let chromeModel: MacSongScrollChromeModel
    let followsContent: Bool

    /// 滚出页面顶边的那一段不画。
    private struct VisiblePart: Shape {
        let hiddenTop: CGFloat

        func path(in rect: CGRect) -> Path {
            Path(CGRect(x: rect.minX, y: rect.minY + hiddenTop,
                        width: rect.width, height: max(0, rect.height - hiddenTop)))
        }
    }

    func body(content: Content) -> some View {
        let y = chromeModel.toolbarOffset(followsContent: followsContent)
        content
            .clipShape(VisiblePart(hiddenTop: max(0, -y)))
            .offset(y: y)
    }
}

extension MacSongScrollChromeModel {
    func toolbarOffset(followsContent: Bool) -> CGFloat {
        followsContent ? heroHeight - inlineScrollOffset : max(0, heroHeight - clampedVerticalOffset)
    }

    /// 换上来的这一面从最上面开始。上一面收起过的页头不留着,工具条才不会突然跳到顶上。
    func startAtTop() {
        if clampedVerticalOffset != 0 { clampedVerticalOffset = 0 }
        if inlineScrollOffset != 0 { inlineScrollOffset = 0 }
    }

    func syncInlineScroll() {
        guard let scrollView else { return }
        let offset = scrollView.contentView.bounds.minY + scrollView.contentInsets.top
        guard abs(inlineScrollOffset - offset) > 0.01 else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { inlineScrollOffset = offset }
    }
}

/// 页头,下面空出工具条的位置。目录版式把它放在滚动内容的最上面。
struct MacSongInlineHero<Hero: View>: View {
    let chromeModel: MacSongScrollChromeModel
    @ViewBuilder let hero: Hero

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            hero.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                guard abs(chromeModel.heroHeight - height) > 0.5 else { return }
                chromeModel.heroHeight = height
            }
            Color.clear
                .frame(height: chromeModel.stickyBarHeight)
                .accessibilityHidden(true)
        }
    }
}

/// 列表还没排好。工具条已经在屏幕上时(在目录里打了第一个字、刚清空查找)页头和工具条都不动,
/// 只有结果那一块转圈;第一次打开这一页才整页转圈。
struct MacSongPageLoading<Hero: View>: View {
    let chromeModel: MacSongScrollChromeModel
    @ViewBuilder let hero: Hero

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if chromeModel.stickyBarHeight > 0 {
                MacSongInlineHero(chromeModel: chromeModel) { hero }
            }
            MascotLoadingView(.page)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .pmAppearFade(.contentAppear)
        }
        .onAppear { chromeModel.startAtTop() }
    }
}

/// Hosts the scrollable hero header and the native AppKit NSTableView (with cell
/// reuse pool, preparedContentRect pre-preparation, and native pinned
/// NSTableHeaderView + column resize/reorder). The toolbar docked between them
/// belongs to `MacSongPageChrome`.
struct MacSongNativeTableSurface<HeroChrome: View, EmptyState: View>: View {
    let config: MacSongNativeTableConfig
    let chromeModel: MacSongScrollChromeModel
    @ViewBuilder let heroChrome: HeroChrome
    @ViewBuilder let emptyState: EmptyState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .topLeading) {
                Group {
                    if config.rowCount == 0 {
                        ScrollView(.vertical) {
                            emptyState
                                .frame(width: max(0, width), alignment: .center)
                                .padding(.bottom, 112)
                        }
                        .onAppear {
                            if chromeModel.clampedVerticalOffset != 0 {
                                chromeModel.clampedVerticalOffset = 0
                            }
                        }
                    } else {
                        MacSongNativeTableView(config: config, reduceMotion: reduceMotion)
                    }
                }
                .modifier(MacSongTableTopInsetModifier(chromeModel: chromeModel))

                heroChrome
                    .frame(width: max(0, width), alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        guard abs(chromeModel.heroHeight - height) > 0.5 else { return }
                        chromeModel.heroHeight = height
                    }
                    .overlay { MacSongStickyWheelForwarder(chromeModel: chromeModel) }
                    .modifier(MacSongHeroCollapseModifier(chromeModel: chromeModel))
            }
            .clipped()
        }
    }
}

@MainActor
struct MacSongNativeTableConfig {
    let rowCount: Int
    let rowRevision: Int
    let loadedGeneration: UInt64
    let visualRevision: Int
    let isCompact: Bool
    let rowHeight: CGFloat
    let showsRowNumbers: Bool
    let ordinalWidth: CGFloat
    let showsHeader: Bool
    let columns: [MacSongsColumn]
    let columnWidths: [MacSongsColumn: CGFloat]
    let sortOrder: LibrarySongSortOrder?
    let currentSongID: String?
    let locatedSongID: String?
    let selectionIsActive: Bool
    let selectionRevision: UInt64
    let locale: Locale
    let playCountsBySongID: [String: Int]
    var ratingSortOrder: MacSongRatingSortOrder? = nil
    var onSortByRating: (@MainActor () -> Void)? = nil
    let isSongDownloaded: @MainActor (String) -> Bool
    let sourceLookup: [String: (name: String, color: NSColor)]
    let resetKey: String
    let locateRequest: MacSongNativeLocateRequest?
    let chromeModel: MacSongScrollChromeModel
    let tableLayout: MacSongTableLayout
    let library: MusicLibrary
    let sourceManager: SourceManager
    let selection: SongSelectionModel
    let songAt: @MainActor (Int) -> Song?
    let cachedSongAt: @MainActor (Int) -> Song?
    let orderedSongIDs: @MainActor () -> [String]
    let resolveAllSongIDs: @MainActor (@escaping @MainActor ([String]) -> Void) -> Void
    let resolveRangeSongIDs: @MainActor (ClosedRange<Int>, @escaping @MainActor ([String]) -> Void) -> Void
    let onPrefetchRange: @MainActor (Range<Int>) -> Void
    let onPlay: @MainActor (Song) -> Void
    let onSort: @MainActor (LibrarySongSortCriterion) -> Void
    var enablesMetadataLinks: Bool = false
    var onOpenArtist: (@MainActor (Song) -> Void)? = nil
    var onOpenNamedArtist: (@MainActor (Song, String, Int) -> Void)? = nil
    var onOpenAlbum: (@MainActor (Song) -> Void)? = nil
    let buildContextMenu: @MainActor (Song) -> NSMenu
    let onScrollInteractionChanged: @MainActor (Bool) -> Void
    let onLocateRevealed: @MainActor (String, UUID?) -> Void
}

@MainActor
final class MacSongNativeScrollView: NSScrollView {
    weak var chromeModel: MacSongScrollChromeModel?

    var topRestingOriginY: CGFloat {
        let headerHeight = (documentView as? NSTableView)?.headerView?.frame.height ?? 0
        return -(headerHeight + contentInsets.top)
    }

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) > 0.5 {
            (documentView as? MacSongNativeTableNSView)?.clearHoverForScroll()
        }
        if let chromeModel, chromeModel.heroHeight > 0.5,
           abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX),
           event.scrollingDeltaY != 0 {
            let deltaY = event.hasPreciseScrollingDeltas
                ? event.scrollingDeltaY
                : event.scrollingDeltaY * 12
            let currentCollapse = chromeModel.clampedVerticalOffset
            let maxCollapse = chromeModel.heroHeight
            let atTop = contentView.bounds.minY <= topRestingOriginY + 0.5

            if deltaY < 0, currentCollapse < maxCollapse - 0.5 {
                let next = min(maxCollapse, currentCollapse - deltaY)
                applyHeroCollapse(next, on: chromeModel)
                if next < maxCollapse - 0.5 { return }
            } else if deltaY > 0, atTop, currentCollapse > 0.5 {
                let next = max(0, currentCollapse - deltaY)
                applyHeroCollapse(next, on: chromeModel)
                if next > 0.5 { return }
            }
        }
        super.scrollWheel(with: event)
    }

    private func applyHeroCollapse(_ value: CGFloat, on model: MacSongScrollChromeModel) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            model.clampedVerticalOffset = value
        }
    }
}
#endif
