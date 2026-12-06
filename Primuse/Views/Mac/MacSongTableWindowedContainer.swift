#if os(macOS)
import SwiftUI
import PrimuseKit

struct MacAlbumTableRow: Identifiable {
    enum Kind {
        case discHeader(number: Int, title: String, isFirst: Bool)
        case track(song: Song, indexInDisc: Int, nextSongID: String?)
    }

    let id: String
    let height: CGFloat
    let kind: Kind
}

struct MacAlbumTableRows {
    static let firstDiscHeaderHeight: CGFloat = 34
    static let discHeaderHeight: CGFloat = 48
    static let rowSpacing: CGFloat = 1

    let rows: [MacAlbumTableRow]
    let offsets: SongListScrollRowOffsets
    let minRowHeight: CGFloat
    let largestTrackNumber: Int

    init(discs: [(number: Int, title: String, songs: [Song])], trackRowHeight: CGFloat) {
        let showsDiscHeaders = discs.contains { $0.number > 1 }
        var built: [MacAlbumTableRow] = []
        built.reserveCapacity(discs.reduce(0) { $0 + $1.songs.count + (showsDiscHeaders ? 1 : 0) })
        var largestTrack = 1
        var shortestRow = trackRowHeight

        for (discOffset, disc) in discs.enumerated() {
            largestTrack = max(largestTrack, disc.songs.count)
            if showsDiscHeaders {
                let isFirst = discOffset == 0
                let headerHeight = isFirst ? Self.firstDiscHeaderHeight : Self.discHeaderHeight
                shortestRow = min(shortestRow, headerHeight)
                built.append(MacAlbumTableRow(
                    id: "disc:\(disc.number)",
                    height: headerHeight,
                    kind: .discHeader(number: disc.number, title: disc.title, isFirst: isFirst)
                ))
            }
            for (index, song) in disc.songs.enumerated() {
                if let trackNum = AlbumTrackOrder.trackNumber(for: song) {
                    largestTrack = max(largestTrack, trackNum)
                }
                let nextSongID = index < disc.songs.count - 1 ? disc.songs[index + 1].id : nil
                built.append(MacAlbumTableRow(
                    id: song.id,
                    height: trackRowHeight,
                    kind: .track(song: song, indexInDisc: index, nextSongID: nextSongID)
                ))
            }
        }

        rows = built
        offsets = SongListScrollRowOffsets(
            rowHeights: built.lazy.map { Double($0.height + Self.rowSpacing) }
        )
        minRowHeight = shortestRow
        largestTrackNumber = largestTrack
    }

    func windowRange(firstVisibleRow: Int, viewportHeight: CGFloat) -> Range<Int> {
        SongListScrollWindow.range(
            totalCount: rows.count,
            firstVisibleRow: firstVisibleRow,
            viewportHeight: Double(viewportHeight),
            rowHeight: Double(minRowHeight + Self.rowSpacing)
        )
    }
}

/// 专辑页的行表:分碟分组和各行位置只在曲目、Apple Music 补全或行高变了时重建。
/// 按窗口挂行时每滚过一段 body 就要重算一次,大专辑每次都重新分组建行太费。
@MainActor
final class MacAlbumTableRowsCache {
    struct Key: Equatable {
        let albumID: String
        /// 读到这份曲目时的目录键:目录变了、新的一份读完就换。
        let songs: CatalogSongGroup.ReadKey?
        let songCount: Int
        /// 只有 Apple Music 专辑才有;没重新赋值时两边共用同一份数组,比较不逐首走。
        let completion: AppleMusicAlbumCompletion?
        let rowHeight: CGFloat
    }

    private var key: Key?
    private var rows: MacAlbumTableRows?

    /// 键没变就给上一份;变了才调 `discs` 重新分组建行。
    func rows(
        albumID: String, songs: CatalogSongGroup.ReadKey?, songCount: Int,
        completion: AppleMusicAlbumCompletion?, rowHeight: CGFloat,
        discs: () -> [(number: Int, title: String, songs: [Song])]
    ) -> MacAlbumTableRows {
        let key = Key(albumID: albumID, songs: songs, songCount: songCount, completion: completion, rowHeight: rowHeight)
        if key == self.key, let rows { return rows }
        let made = MacAlbumTableRows(discs: discs(), trackRowHeight: rowHeight)
        self.key = key
        rows = made
        return made
    }
}

/// Windowed horizontal song table for detail pages inside an outer vertical
/// `ScrollView`: mounts only the visible row slice with fixed-height top/bottom
/// spacers instead of nesting a `LazyVStack` inside a horizontal `ScrollView`.
struct MacSongTableWindowedContainer<Row: Identifiable, RowContent: View>: View {
    let layout: MacSongTableLayout
    let ordinalWidth: CGFloat
    var showsArtwork = true
    var isSelectionActive = false
    let viewportWidth: CGFloat
    let viewportHeight: CGFloat
    let rows: [Row]
    let offsets: SongListScrollRowOffsets
    let minRowHeight: CGFloat
    var rowSpacing: CGFloat = 1
    let firstVisibleRow: Int
    let scrollContentSpace: String
    var sortOrder: LibrarySongSortOrder? = nil
    var sortableCriteria: Set<LibrarySongSortCriterion>? = []
    var onSort: (LibrarySongSortCriterion) -> Void = { _ in }
    let onRowsTopChange: (CGFloat) -> Void
    @ViewBuilder let rowContent: (Row, CGFloat) -> RowContent

    var body: some View {
        let tableWidth = layout.contentWidth(ordinalWidth: ordinalWidth, showsArtwork: showsArtwork)
            + MacSongTableLayout.horizontalPadding * 2
        let renderedWidth = viewportWidth > 0 ? max(viewportWidth, tableWidth) : tableWidth
        let showsHorizontalIndicators = viewportWidth > 0 && tableWidth > viewportWidth + 1
        let window = SongListScrollWindow.range(
            totalCount: rows.count,
            firstVisibleRow: firstVisibleRow,
            viewportHeight: Double(viewportHeight),
            rowHeight: Double(minRowHeight + rowSpacing)
        )
        ScrollView(.horizontal, showsIndicators: showsHorizontalIndicators) {
            VStack(alignment: .leading, spacing: 0) {
                if layout.showsHeader {
                    MacSongTableHeader(
                        layout: layout,
                        ordinalWidth: ordinalWidth,
                        showsArtwork: showsArtwork,
                        isSelectionActive: isSelectionActive,
                        sortOrder: sortOrder,
                        sortableCriteria: sortableCriteria,
                        onSort: onSort
                    )
                    .padding(.horizontal, MacSongTableLayout.horizontalPadding)
                    .padding(.vertical, 8)
                    Rectangle().fill(PMColor.divider).frame(height: 0.5)
                }

                VStack(alignment: .leading, spacing: 0) {
                    Color.clear
                        .frame(height: CGFloat(offsets.top(of: window.lowerBound)))
                        .accessibilityHidden(true)

                    ForEach(rows[window]) { row in
                        rowContent(row, renderedWidth)
                            .padding(.bottom, rowSpacing)
                    }

                    Color.clear
                        .frame(height: CGFloat(offsets.totalHeight - offsets.top(of: window.upperBound)))
                        .accessibilityHidden(true)
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.frame(in: .named(scrollContentSpace)).minY
                } action: { top in
                    onRowsTopChange(top)
                }
                .padding(.vertical, 4)
            }
            .frame(width: renderedWidth, alignment: .leading)
        }
        .frame(width: viewportWidth > 0 ? viewportWidth : nil, alignment: .leading)
        .defaultScrollAnchor(.topLeading, for: .alignment)
    }
}

struct MacAlbumDiscHeaderRow: View {
    let title: String
    let isFirst: Bool
    let rowWidth: CGFloat
    let rowHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !isFirst {
                Rectangle().fill(PMColor.divider).frame(height: 0.5)
                    .padding(.top, PMSpace.m)
            }
            Spacer(minLength: 0)
            Text(verbatim: title)
                .font(.system(size: 11, weight: .semibold))
                .textCase(.uppercase)
                .foregroundStyle(PMColor.textMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, MacSongTableLayout.horizontalPadding)
                .padding(.bottom, PMSpace.s8)
                .accessibilityAddTraits(.isHeader)
        }
        .frame(width: rowWidth, height: rowHeight, alignment: .leading)
    }
}

extension View {
    func macAlbumTableScrollTracking(
        table: MacAlbumTableRows,
        rowHeight: CGFloat,
        songLocation: SongListLocation,
        rowsTop: CGFloat,
        onFirstVisibleRowChange: @escaping (Int) -> Void
    ) -> some View {
        songLocationScrollPosition(
            songLocation,
            revision: [AnyHashable(table.rows.map(\.id)), AnyHashable(rowsTop)]
        ) { songID, viewportHeight in
            guard let index = table.rows.firstIndex(where: { $0.id == songID }) else { return nil }
            return rowsTop + CGFloat(table.offsets.top(of: index)) + rowHeight / 2 - viewportHeight / 2
        }
        .onScrollGeometryChange(for: Int.self) { scroll in
            let row = table.offsets.row(at: Double(scroll.visibleRect.minY - rowsTop))
            return row / SongListScrollWindow.rowStride * SongListScrollWindow.rowStride
        } action: { _, row in
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { onFirstVisibleRowChange(row) }
        }
    }
}
#endif
