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

/// Hosts the scrollable hero header, responsive docked toolbar, and native AppKit
/// NSTableView (with cell reuse pool, preparedContentRect pre-preparation, and
/// native pinned NSTableHeaderView + column resize/reorder).
struct MacSongNativeTableSurface<HeroChrome: View, StickyChrome: View, EmptyState: View>: View {
    let config: MacSongNativeTableConfig
    let chromeModel: MacSongScrollChromeModel
    @ViewBuilder let heroChrome: HeroChrome
    @ViewBuilder let stickyChrome: StickyChrome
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

                stickyChrome
                    .frame(width: max(0, width), alignment: .leading)
                    .background(PMColor.bg)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        guard abs(chromeModel.stickyBarHeight - height) > 0.5 else { return }
                        chromeModel.stickyBarHeight = height
                    }
                    .overlay { MacSongStickyWheelForwarder(chromeModel: chromeModel) }
                    .modifier(MacSongVerticalDockModifier(chromeModel: chromeModel))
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
    var ratingsBySongID: [String: Int] = [:]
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
    var onDeleteSelection: (@MainActor () -> Bool)? = nil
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
