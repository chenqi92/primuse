#if os(macOS)
import AppKit
import SwiftUI
import PrimuseKit

enum MacSongsColumn: String, CaseIterable, Hashable, Identifiable {
    case title, artist, album, format, liked, duration, plays, sourcePlays, downloaded
    case source, year, rating, dateAdded, bitRate, bitDepth

    var id: String { rawValue }

    static let defaultVisible: Set<MacSongsColumn> = [
        .title, .artist, .album, .format, .liked, .duration, .plays, .sourcePlays,
        .downloaded, .source, .bitRate, .bitDepth,
    ]

    var title: String {
        switch self {
        case .title: String(localized: "sort_title")
        case .artist: String(localized: "artist_label")
        case .album: String(localized: "album_label")
        case .format: String(localized: "songs_column_format_sample_rate")
        case .liked: String(localized: "smart_field_isFavorite")
        case .duration: String(localized: "duration_label")
        case .plays: String(localized: "stats_play_count")
        case .sourcePlays: String(localized: "server_play_count_label")
        case .downloaded: String(localized: "filter_downloaded")
        case .source: String(localized: "source_label")
        case .year: String(localized: "year_label")
        case .rating: String(localized: "songs_column_rating")
        case .dateAdded: String(localized: "sort_date_added")
        case .bitRate: String(localized: "songs_column_bitrate")
        case .bitDepth: String(localized: "bit_depth_label")
        }
    }

    var sortCriterion: LibrarySongSortCriterion? {
        switch self {
        case .title: .title
        case .artist: .artist
        case .album: .album
        case .format: .format
        case .liked: nil
        case .duration: .duration
        case .plays: .playCount
        case .sourcePlays: .serverPlayCount
        case .downloaded: .downloaded
        case .source: .source
        case .year: .year
        case .rating: nil
        case .dateAdded: .dateAdded
        case .bitRate: .bitRate
        case .bitDepth: .bitDepth
        }
    }

    var alignment: Alignment {
        switch self {
        case .title, .artist, .album, .format, .source: .leading
        case .liked, .downloaded: .center
        default: .trailing
        }
    }

    var defaultWidth: CGFloat {
        switch self {
        case .title: 240
        case .artist: 170
        case .album: 210
        case .format: 110
        case .liked: 64
        case .duration, .plays: 72
        case .sourcePlays, .source: 110
        case .downloaded: 88
        case .year: 60
        case .rating: 76
        case .dateAdded: 100
        case .bitRate: 90
        case .bitDepth: 82
        }
    }

    var minimumWidth: CGFloat {
        switch self {
        case .title: 120
        case .artist, .album: 90
        case .format: 96
        case .liked: 48
        case .sourcePlays: 90
        case .downloaded: 76
        case .source: 72
        case .dateAdded: 84
        case .bitRate, .bitDepth: 70
        case .rating: 64
        default: 54
        }
    }

    func clampedWidth(_ width: CGFloat) -> CGFloat {
        guard width.isFinite else { return defaultWidth }
        return min(max(width, minimumWidth), 520)
    }
}

enum MacSongsRowDensity: String, CaseIterable, Hashable, Identifiable {
    case compact, standard, relaxed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .compact: String(localized: "songs_row_compact")
        case .standard: String(localized: "songs_row_standard")
        case .relaxed: String(localized: "songs_row_relaxed")
        }
    }

    var icon: String {
        switch self {
        case .compact: "chevron.up"
        case .standard: "line.3.horizontal"
        case .relaxed: "chevron.down"
        }
    }

    var verticalPadding: CGFloat {
        switch self {
        case .compact: 3
        case .standard: 6
        case .relaxed: 10
        }
    }

    var rowHeight: CGFloat { 28 + verticalPadding * 2 }
}

@MainActor
@Observable
final class MacSongTableLayout {
    var visibleColumns: Set<MacSongsColumn> {
        didSet { defaults.set(visibleColumns.map(\.rawValue).sorted(), forKey: key("visibleColumns")) }
    }
    var columnOrder: [MacSongsColumn] {
        didSet { defaults.set(columnOrder.map(\.rawValue), forKey: key("columnOrder")) }
    }
    var showsHeader: Bool {
        didSet { defaults.set(showsHeader, forKey: key("showsHeader")) }
    }
    var rowDensity: MacSongsRowDensity {
        didSet { defaults.set(rowDensity.rawValue, forKey: key("rowDensity")) }
    }
    var enablesMetadataLinks: Bool {
        didSet { defaults.set(enablesMetadataLinks, forKey: key("enablesMetadataLinks")) }
    }
    private(set) var columnWidths: [MacSongsColumn: CGFloat]

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let scope: Scope

    init(scope: Scope, defaults: UserDefaults = .standard) {
        self.scope = scope
        self.defaults = defaults
        let prefix = scope.keyPrefix
        let storedVisible = defaults.stringArray(forKey: "\(prefix).visibleColumns.v1")
        visibleColumns = (storedVisible.map { Set($0.compactMap(MacSongsColumn.init(rawValue:))) }
            ?? scope.defaultVisible).union([.title])
        let storedOrder = defaults.stringArray(forKey: "\(prefix).columnOrder.v1") ?? []
        var seen: Set<MacSongsColumn> = []
        var order = storedOrder.compactMap(MacSongsColumn.init(rawValue:)).filter { seen.insert($0).inserted }
        for column in MacSongsColumn.allCases where seen.insert(column).inserted {
            if column == .liked, let formatIndex = order.firstIndex(of: .format) {
                order.insert(.liked, at: formatIndex + 1)
            } else {
                order.append(column)
            }
        }
        columnOrder = order
        let storedWidths = defaults.dictionary(forKey: "\(prefix).columnWidths.v1") ?? [:]
        columnWidths = Dictionary(uniqueKeysWithValues: MacSongsColumn.allCases.map { column in
            let width = (storedWidths[column.rawValue] as? NSNumber).map { CGFloat(truncating: $0) }
                ?? column.defaultWidth
            return (column, column.clampedWidth(width))
        })
        showsHeader = defaults.object(forKey: "\(prefix).showsHeader.v1") as? Bool ?? true
        rowDensity = defaults.string(forKey: "\(prefix).rowDensity.v1")
            .flatMap(MacSongsRowDensity.init(rawValue:)) ?? .standard
        enablesMetadataLinks = defaults.object(forKey: "\(prefix).enablesMetadataLinks.v1") as? Bool ?? false
    }
}

extension MacSongTableLayout {
    enum Scope {
        case library, playlist, album, artist

        var keyPrefix: String {
            switch self {
            case .library: "library.macSongTable"
            case .playlist: "playlist.macSongTable"
            case .album: "album.macSongTable"
            case .artist: "artist.macSongTable"
            }
        }

        var defaultVisible: Set<MacSongsColumn> {
            switch self {
            case .library: MacSongsColumn.defaultVisible
            case .playlist: [.title, .artist, .album, .format, .duration, .plays, .source]
            case .album: [.title, .artist, .format, .duration]
            case .artist: [.title, .artist, .album, .format, .duration]
            }
        }
    }

    static func makeLibrary(defaults: UserDefaults = .standard) -> MacSongTableLayout {
        let layout = MacSongTableLayout(scope: .library, defaults: defaults)
        layout.migrateDefaultLibraryColumnsIfNeeded()
        return layout
    }

    func migrateDefaultLibraryColumnsIfNeeded() {
        guard scope == .library else { return }
        let migrationKey = key("migratedLikedColumn")
        guard !defaults.bool(forKey: migrationKey) else { return }
        defaults.set(true, forKey: migrationKey)
        if defaults.stringArray(forKey: key("visibleColumns")) != nil {
            visibleColumns.insert(.liked)
        }
    }

    static let spacing: CGFloat = 12
    static let artworkWidth: CGFloat = 32
    static let horizontalPadding: CGFloat = 10

    var activeColumns: [MacSongsColumn] { columnOrder.filter(visibleColumns.contains) }

    func width(_ column: MacSongsColumn) -> CGFloat {
        column.clampedWidth(columnWidths[column] ?? column.defaultWidth)
    }

    func contentWidth(ordinalWidth: CGFloat, showsArtwork: Bool = true) -> CGFloat {
        let artworkPortion: CGFloat = showsArtwork ? Self.artworkWidth + Self.spacing : 0
        return ordinalWidth + artworkPortion + activeColumns.reduce(0) { $0 + width($1) }
            + CGFloat(activeColumns.count) * Self.spacing
    }

    func toggle(_ column: MacSongsColumn) {
        guard column != .title else { return }
        if visibleColumns.contains(column) { visibleColumns.remove(column) }
        else { visibleColumns.insert(column) }
    }

    func resize(_ column: MacSongsColumn, to width: CGFloat) {
        columnWidths[column] = column.clampedWidth(width)
    }

    func saveWidths() {
        defaults.set(Dictionary(uniqueKeysWithValues: columnWidths.map { ($0.key.rawValue, Double($0.value)) }),
                     forKey: key("columnWidths"))
    }

    func move(_ column: MacSongsColumn, relativeTo target: MacSongsColumn, after: Bool) {
        guard column != target, let sourceIndex = columnOrder.firstIndex(of: column) else { return }
        var order = columnOrder
        order.remove(at: sourceIndex)
        guard let targetIndex = order.firstIndex(of: target) else { return }
        order.insert(column, at: targetIndex + (after ? 1 : 0))
        columnOrder = order
    }

    func reset() {
        visibleColumns = scope.defaultVisible
        columnOrder = MacSongsColumn.allCases
        columnWidths = Dictionary(uniqueKeysWithValues: MacSongsColumn.allCases.map { ($0, $0.defaultWidth) })
        showsHeader = true
        rowDensity = .standard
        enablesMetadataLinks = false
        saveWidths()
    }

    static func sourceDotColor(for source: MusicSource) -> Color {
        let palette: [Color] = [
            PMColor.flac, PMColor.dsd, PMColor.warn, PMColor.brand,
            Color(red: 0.4, green: 0.7, blue: 0.95),
            Color(red: 0.7, green: 0.6, blue: 0.95),
        ]
        let hash = source.type.rawValue.utf8.reduce(0) { ($0 + Int($1)) % palette.count }
        return palette[hash]
    }

    static func sourceDisplayName(for source: MusicSource) -> String {
        source.name.components(separatedBy: "·").first?
            .trimmingCharacters(in: .whitespaces) ?? source.name
    }

    static func sourceDisplayLookup(for sources: [MusicSource]) -> [String: (name: String, color: NSColor)] {
        Dictionary(sources.map { source in
            (source.id, (name: sourceDisplayName(for: source), color: NSColor(sourceDotColor(for: source))))
        }, uniquingKeysWith: { first, _ in first })
    }

    private func key(_ name: String) -> String { "\(scope.keyPrefix).\(name).v1" }
}

struct MacSongTableHeader: View {
    @AppStorage(LibraryRowNumberPreferences.storageKey)
    private var showsRowNumbers = LibraryRowNumberPreferences.defaultValue
    let layout: MacSongTableLayout
    let ordinalWidth: CGFloat
    var showsArtwork = true
    var isSelectionActive = false
    let sortOrder: LibrarySongSortOrder?
    var sortableCriteria: Set<LibrarySongSortCriterion>?
    let onSort: (LibrarySongSortCriterion) -> Void
    var ratingSortOrder: MacSongRatingSortOrder? = nil
    var onSortByRating: (() -> Void)? = nil

    @State private var isHeaderHovered = false
    @State private var hoveredHandleColumn: MacSongsColumn?
    @State private var resizingColumn: MacSongsColumn?
    @State private var resizingStartWidth: CGFloat = 0
    @State private var dropTarget: MacSongsColumn?

    var body: some View {
        let activeColumns = layout.activeColumns
        let lastColumn = activeColumns.last
        HStack(spacing: 0) {
            Text(isSelectionActive || !showsRowNumbers ? "" : "#").frame(width: ordinalWidth, alignment: .leading)
            Color.clear.frame(width: MacSongTableLayout.spacing, height: 1)
            if showsArtwork {
                Color.clear.frame(width: MacSongTableLayout.artworkWidth + MacSongTableLayout.spacing, height: 1)
            }
            ForEach(activeColumns) { column in
                columnHeader(column)
                columnResizeSlot(column, isTrailingColumn: column == lastColumn)
            }
        }
        .frame(width: layout.contentWidth(ordinalWidth: ordinalWidth, showsArtwork: showsArtwork), alignment: .leading)
        .font(.system(size: 10.5, weight: .semibold))
        .tracking(0.6)
        .textCase(.uppercase)
        .foregroundStyle(PMColor.textFaint)
        .contentShape(Rectangle())
        .onHover { isHeaderHovered = $0 }
        .animation(.easeOut(duration: 0.14), value: isHeaderHovered)
        .animation(.easeOut(duration: 0.12), value: hoveredHandleColumn)
    }

    private func columnHeader(_ column: MacSongsColumn) -> some View {
        Group {
            if column == .rating, let onSortByRating {
                Button(action: onSortByRating) { columnLabel(column) }
                    .buttonStyle(.plain)
                    .accessibilityValue(Text(verbatim: ratingSortDirection))
            } else if let criterion = column.sortCriterion, sortableCriteria?.contains(criterion) ?? true {
                Button { onSort(criterion) } label: { columnLabel(column) }
                    .buttonStyle(.plain)
                    .accessibilityValue(Text(verbatim: sortDirection(for: criterion)))
            } else {
                columnLabel(column)
            }
        }
        .frame(width: layout.width(column), alignment: column.alignment)
        .contentShape(Rectangle())
        .background(dropTarget == column ? PMColor.brand.opacity(0.08) : .clear)
        .draggable(column.rawValue) { Text(verbatim: column.title).padding(8) }
        .dropDestination(for: String.self) { values, location in
            guard let value = values.first, let dragged = MacSongsColumn(rawValue: value) else { return false }
            layout.move(dragged, relativeTo: column, after: location.x >= layout.width(column) / 2)
            return true
        } isTargeted: { dropTarget = $0 ? column : nil }
        .accessibilityIdentifier("songTable.header.\(column.rawValue)")
    }

    private func columnResizeSlot(_ column: MacSongsColumn, isTrailingColumn: Bool) -> some View {
        let state = MacSongHeaderDividerState.resolve(
            isHeaderHovered: isHeaderHovered,
            isHandleHovered: hoveredHandleColumn == column,
            isResizing: resizingColumn == column,
            isTrailingColumn: isTrailingColumn
        )
        return Rectangle()
            .fill(state.color)
            .frame(width: 1, height: state.lineHeight)
            .frame(width: MacSongTableLayout.spacing, height: 28, alignment: .center)
            .contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .onHover { hovered in
                if hovered {
                    hoveredHandleColumn = column
                } else if hoveredHandleColumn == column {
                    hoveredHandleColumn = nil
                }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if resizingColumn != column {
                        resizingColumn = column
                        resizingStartWidth = layout.width(column)
                    }
                    layout.resize(column, to: resizingStartWidth + value.translation.width)
                }
                .onEnded { _ in
                    resizingColumn = nil
                    layout.saveWidths()
                })
            .accessibilityLabel(Text(verbatim: column.title))
    }

    private func columnLabel(_ column: MacSongsColumn) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: column.title).lineLimit(1).truncationMode(.tail)
            if column == .rating, let ratingSortOrder {
                Image(systemName: ratingSortOrder.isAscending ? "arrow.up" : "arrow.down")
                    .font(.system(size: 8.5, weight: .bold))
            } else if ratingSortOrder == nil, let order = sortOrder, column.sortCriterion == order.criterion {
                Image(systemName: order.isAscending ? "arrow.up" : "arrow.down")
                    .font(.system(size: 8.5, weight: .bold))
            }
        }
        .frame(width: layout.width(column), alignment: column.alignment)
    }

    private var ratingSortDirection: String {
        guard let ratingSortOrder else { return "" }
        return String(localized: ratingSortOrder.isAscending ? "smart_sort_ascending" : "smart_sort_descending")
    }

    private func sortDirection(for criterion: LibrarySongSortCriterion) -> String {
        guard ratingSortOrder == nil, let order = sortOrder, order.criterion == criterion else { return "" }
        return String(localized: order.isAscending ? "smart_sort_ascending" : "smart_sort_descending")
    }
}

struct MacSongTableColumnOptions: View {
    @Bindable var layout: MacSongTableLayout

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("songs_show_column_headers", isOn: $layout.showsHeader)
                .toggleStyle(.checkbox)
                .frame(maxWidth: .infinity, alignment: .leading)
            Toggle("songs_clickable_artist_album_links", isOn: $layout.enablesMetadataLinks)
                .toggleStyle(.checkbox)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("songTable.options.metadataLinks")
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Text("songs_display_columns")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(PMColor.textFaint)
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 16, alignment: .topLeading),
                        GridItem(.flexible(), alignment: .topLeading),
                    ],
                    alignment: .leading,
                    spacing: 10
                ) {
                    ForEach(MacSongsColumn.allCases) { column in
                        // 快照绑定:macOS 辅助功能会在后台线程读勾选框的绑定(见 `Binding(snapshot:set:)`)。
                        Toggle(isOn: Binding(snapshot: layout.visibleColumns.contains(column)) { [layout] _ in layout.toggle(column) }) {
                            Text(verbatim: column.title)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .toggleStyle(.checkbox)
                        .frame(maxWidth: .infinity, minHeight: 20, alignment: .topLeading)
                        .disabled(column == .title)
                    }
                }
            }
            Divider()
            Button("reset") { layout.reset() }
                .buttonStyle(.plain)
                .foregroundStyle(PMColor.brand)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.system(size: 11.5))
        .foregroundStyle(PMColor.text)
    }
}

struct MacSongTableViewOptionsPopover: View {
    @Bindable var layout: MacSongTableLayout

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("songs_view_options")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PMColor.text)

            VStack(alignment: .leading, spacing: 6) {
                Text("songs_row_height")
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(0.6)
                    .textCase(.uppercase)
                    .foregroundStyle(PMColor.textFaint)

                HStack(spacing: 2) {
                    ForEach(MacSongsRowDensity.allCases) { density in
                        let isSelected = layout.rowDensity == density
                        Button {
                            layout.rowDensity = density
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: density.icon)
                                    .font(.system(size: 13, weight: .medium))
                                Text(verbatim: density.title)
                                    .font(.system(size: 9, weight: isSelected ? .semibold : .medium))
                            }
                            .foregroundStyle(isSelected ? PMColor.brand : PMColor.textMuted)
                            .frame(maxWidth: .infinity)
                            .frame(height: 30)
                            .background(isSelected ? PMColor.bgElev : .clear, in: .rect(cornerRadius: 6))
                            .shadow(color: isSelected ? .black.opacity(0.12) : .clear, radius: 2, y: 1)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(3)
                .background(PMColor.glassBtn, in: .rect(cornerRadius: 8))
            }

            MacSongTableColumnOptions(layout: layout)
        }
        .padding(16)
        .frame(width: 280)
        .background(PMColor.bg)
    }
}

struct MacSongTableDownloadIndicator: View {
    let song: Song
    @Environment(SourceManager.self) private var sourceManager

    var body: some View {
        let entry = sourceManager.offlineAudioSnapshotEntry(for: song)
        Group {
            if entry.snapshot.isDownloaded {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.green)
                    .accessibilityLabel(Text("filter_downloaded"))
            } else {
                Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
            }
        }
        .task(id: song) { await sourceManager.ensureOfflineAudioSnapshot(for: song) }
    }
}

// MARK: - Song scroll chrome, hover, and on-demand context menu

@MainActor
@Observable
final class MacSongScrollChromeModel {
    var heroHeight: CGFloat = 0
    var stickyBarHeight: CGFloat = 0
    var clampedVerticalOffset: CGFloat = 0
    var horizontalOffset: CGFloat = 0
    /// 目录版式此刻滚了多少。没有截过:顶上回弹时是负的,滚过页头以后接着变大。
    var inlineScrollOffset: CGFloat = 0

    @ObservationIgnored weak var scrollView: NSScrollView?
    @ObservationIgnored var isScrolling = false
    @ObservationIgnored var lastKnownScrollY: CGFloat = 0
    @ObservationIgnored var lastKnownViewportHeight: CGFloat = 0
    @ObservationIgnored var nativeRowVisibilityProvider: (@MainActor (String) -> Bool)?

    init() {}
}

extension MacSongScrollChromeModel {
    var rowsOriginY: CGFloat { heroHeight + stickyBarHeight }

    var currentScrollY: CGFloat {
        if let scrollView { return max(0, scrollView.contentView.bounds.minY) }
        return lastKnownScrollY
    }

    var currentViewportHeight: CGFloat {
        if let scrollView { return max(0, scrollView.contentSize.height) }
        return lastKnownViewportHeight
    }

    var stickyTopCoverage: CGFloat {
        max(0, heroHeight - clampedVerticalOffset) + stickyBarHeight
    }

    func syncFromScrollView(allowsHorizontal: Bool) {
        guard let scrollView else { return }
        let origin = scrollView.contentView.bounds.origin
        let liveY = max(0, origin.y)
        let liveX = allowsHorizontal ? max(0, origin.x) : 0
        lastKnownScrollY = liveY
        let visibleHeight = scrollView.contentSize.height
        if visibleHeight > 0 { lastKnownViewportHeight = visibleHeight }

        let targetClampedY = heroHeight > 0 ? min(liveY, heroHeight).rounded() : 0
        let verticalChanged = abs(clampedVerticalOffset - targetClampedY) > 0.5
        let horizontalChanged = abs(horizontalOffset - liveX) > 0.5
        guard verticalChanged || horizontalChanged else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if verticalChanged { clampedVerticalOffset = targetClampedY }
            if horizontalChanged { horizontalOffset = liveX }
        }
    }

    func isRowVisible(rowIndex: Int, rowCount: Int, rowHeight: CGFloat) -> Bool {
        SongListScrollWindow.isRowVisible(
            rowIndex: rowIndex,
            rowCount: rowCount,
            rowHeight: Double(rowHeight),
            rowsOriginY: Double(rowsOriginY),
            scrollY: Double(currentScrollY),
            viewportHeight: Double(currentViewportHeight),
            pinnedTopInset: Double(stickyBarHeight)
        )
    }

    func centeredScrollOffset(forRow rowIndex: Int, rowCount: Int, rowHeight: CGFloat) -> CGFloat? {
        SongListScrollWindow.centeredScrollOffset(
            forRow: rowIndex,
            rowCount: rowCount,
            rowHeight: Double(rowHeight),
            rowsOriginY: Double(rowsOriginY),
            viewportHeight: Double(currentViewportHeight),
            pinnedTopInset: Double(stickyBarHeight)
        ).map { CGFloat($0) }
    }

    func scrollTo(
        y targetY: CGFloat,
        reduceMotion: Bool,
        allowsHorizontal: Bool,
        onComplete: @escaping @MainActor () -> Void
    ) -> Bool {
        guard let scrollView, let documentView = scrollView.documentView else { return false }
        let maxY = max(0, documentView.frame.height - scrollView.contentSize.height)
        let clampedY = min(max(0, targetY), maxY)
        let currentOrigin = scrollView.contentView.bounds.origin
        let distance = abs(clampedY - currentOrigin.y)
        let viewport = max(1, scrollView.contentSize.height)
        let destination = NSPoint(x: currentOrigin.x, y: clampedY)

        if !reduceMotion && distance > 1 && distance <= viewport * 3 {
            let duration = min(0.30, max(0.16, Double(distance / 3200)))
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                context.allowsImplicitAnimation = true
                scrollView.contentView.animator().setBoundsOrigin(destination)
            } completionHandler: { [weak self, weak scrollView] in
                Task { @MainActor in
                    if let scrollView {
                        scrollView.reflectScrolledClipView(scrollView.contentView)
                    }
                    self?.syncFromScrollView(allowsHorizontal: allowsHorizontal)
                    onComplete()
                }
            }
        } else {
            scrollView.contentView.setBoundsOrigin(destination)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            syncFromScrollView(allowsHorizontal: allowsHorizontal)
            onComplete()
        }
        return true
    }
}

/// On-demand right-click / Control-click menu overlay for individual grid tiles.
struct MacSongTileContextMenuOverlay: NSViewRepresentable {
    let buildMenu: @MainActor () -> NSMenu?

    func makeNSView(context: Context) -> TileMenuNSView {
        let view = TileMenuNSView()
        view.buildMenu = buildMenu
        return view
    }

    func updateNSView(_ nsView: TileMenuNSView, context: Context) {
        nsView.buildMenu = buildMenu
    }

    final class TileMenuNSView: NSView {
        var buildMenu: (@MainActor () -> NSMenu?)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent,
                  event.type == .rightMouseDown
                    || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) else {
                return nil
            }
            return super.hitTest(point)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            buildMenu?()
        }
    }
}

@MainActor
struct MacSongContextMenuActions {
    let play: (Song) -> Void
    let showInfo: (Song) -> Void
    let scrape: (Song) -> Void
    let editTags: (Song) -> Void
    let editLyrics: (Song) -> Void
    let addToPlaylist: (Song) -> Void
    let rereadTags: (Song) -> Void
    let openPlaybackRange: (Song, SongPlaybackRangeEditor.Purpose) -> Void
    let share: (Song) -> Void
}

/// Constructs the native macOS song context menu strictly on invocation so
/// mounting or scrolling song rows never evaluates menu queries or tasks.
@MainActor
enum MacSongContextMenuBuilder {
    @MainActor
    private final class ActionTrampoline: NSObject {
        let handler: @MainActor () -> Void
        init(_ handler: @escaping @MainActor () -> Void) { self.handler = handler }
        @objc func invoke(_ sender: Any?) { handler() }
    }

    static func buildMenu(
        for song: Song,
        library: MusicLibrary,
        player: AudioPlayerService,
        sourceManager: SourceManager,
        sourcesStore: SourcesStore,
        backfill: MetadataBackfillService,
        actions: MacSongContextMenuActions
    ) -> NSMenu {
        let latest = library.song(id: song.id) ?? song
        let menu = NSMenu()
        menu.autoenablesItems = false

        // Section 1: Playback
        menu.addItem(item(String(localized: "play"), symbol: "play.fill", enabled: song.isPlayable) {
            actions.play(song)
        })
        menu.addItem(item(String(localized: "insert_next"), symbol: "text.line.first.and.arrowtriangle.forward", enabled: song.isPlayable) {
            player.insertNextInQueue([song])
        })
        menu.addItem(item(String(localized: "add_to_queue"), symbol: "text.badge.plus", enabled: song.isPlayable) {
            player.appendToQueue([song])
        })

        // Section 2: Metadata, playlist, classification, range, shuffle links
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "song_info"), symbol: "info.circle") { actions.showInfo(song) })
        menu.addItem(item(String(localized: "song_copy_title"), symbol: "doc.on.doc") {
            SongTextPasteboard.copy(library.displayTitle(for: latest))
        })
        menu.addItem(item(String(localized: "scrape_song"), symbol: "wand.and.stars") { actions.scrape(song) })
        menu.addItem(item(String(localized: "tag_editor_menu"), symbol: "tag") { actions.editTags(song) })
        menu.addItem(item(String(localized: "lyrics_editor_menu"), symbol: "quote.bubble") { actions.editLyrics(latest) })
        menu.addItem(MacPlaylistQuickAddMenu.item(
            songs: [latest], library: library, sourcesStore: sourcesStore, sourceManager: sourceManager
        ) { actions.addToPlaylist(song) })

        let currentKind = SpokenWordStore.shared.kind(for: song)
        for kind in ListeningKindMoveButtons.targets(from: currentKind, separatesAmbient: SpokenWordStore.shared.separatesAmbient) {
            let label = ListeningKindMoveButtons.label(for: kind)
            menu.addItem(item(label.title, symbol: label.systemImage) {
                SpokenWordStore.shared.move([library.song(id: song.id) ?? song], to: kind)
                library.refreshContentClassification()
            })
        }

        if backfill.canRereadTags(for: song) {
            let isReading = backfill.isRereadingTags(songID: song.id)
            menu.addItem(item(
                String(localized: isReading ? "reread_song_tags_in_progress" : "reread_song_tags"),
                symbol: "arrow.clockwise",
                enabled: !isReading
            ) { actions.rereadTags(latest) })
        }

        if SongPlaybackRangeAvailability.supports(latest) {
            let store = SongPlaybackRangeStore.shared
            if let range = store.range(for: latest) {
                let toggleItem = item(
                    String(localized: "playback_range_title"),
                    subtitle: SongPlaybackRangePolicy.rangeLabel(range),
                    symbol: "selection.pin.in.out",
                    state: range.isEnabled ? .on : .off
                ) {
                    store.setEnabled(!range.isEnabled, for: latest)
                }
                menu.addItem(toggleItem)
                menu.addItem(item(String(localized: "playback_range_edit"), symbol: "slider.horizontal.3") {
                    actions.openPlaybackRange(latest, .playbackRange)
                })
            } else {
                menu.addItem(item(String(localized: "playback_range_set"), symbol: "selection.pin.in.out") {
                    actions.openPlaybackRange(latest, .playbackRange)
                })
            }
        }
        if SongPlaybackRangeAvailability.supportsClipExport(latest) {
            menu.addItem(item(SongPlaybackRangeEditor.clipMenuTitle, symbol: SongPlaybackRangeEditor.clipSymbol) {
                actions.openPlaybackRange(latest, .clip)
            })
        }

        if let linkState = ShuffleLinkMenuState(songID: song.id, library: library) {
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            submenu.addItem(.sectionHeader(title: String(localized: "shuffle_link_menu_header")))
            if let nextTitle = linkState.nextTitle {
                submenu.addItem(item(
                    String(localized: "shuffle_link_next"),
                    subtitle: nextTitle,
                    symbol: "forward.end",
                    state: linkState.linksNext ? .on : .off
                ) {
                    library.setShuffleLinked(songID: song.id, direction: .next, isLinked: !linkState.linksNext)
                })
            }
            if let previousTitle = linkState.previousTitle {
                submenu.addItem(item(
                    String(localized: "shuffle_link_previous"),
                    subtitle: previousTitle,
                    symbol: "backward.end",
                    state: linkState.linksPrevious ? .on : .off
                ) {
                    library.setShuffleLinked(songID: song.id, direction: .previous, isLinked: !linkState.linksPrevious)
                })
            }
            let parent = NSMenuItem(title: String(localized: "shuffle_link_menu"), action: nil, keyEquivalent: "")
            parent.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
            parent.submenu = submenu
            menu.addItem(parent)
        }

        // Section 3: Offline download / cache actions
        if song.sourceID != AppleMusicLibraryService.systemSourceID {
            let allowsDownload = sourcesStore.allowsOfflineDownload(for: song)
            let initialSnapshot = sourceManager.offlineAudioSnapshotEntry(for: song).snapshot
            let offlineSectionStart = menu.items.count
            let offlineSeparator = NSMenuItem.separator()
            let initialItems = makeOfflineItems(
                song: song,
                snapshot: initialSnapshot,
                allowsDownload: allowsDownload,
                sourceManager: sourceManager
            )
            var insertedCount = 0
            if !initialItems.isEmpty {
                menu.addItem(offlineSeparator)
                initialItems.forEach(menu.addItem)
                insertedCount = 1 + initialItems.count
            }
            Task { @MainActor [weak menu] in
                await sourceManager.ensureOfflineAudioSnapshot(for: song)
                guard let menu else { return }
                let refreshed = sourceManager.offlineAudioSnapshotEntry(for: song).snapshot
                guard refreshed != initialSnapshot else { return }
                let refreshedItems = makeOfflineItems(
                    song: song,
                    snapshot: refreshed,
                    allowsDownload: allowsDownload,
                    sourceManager: sourceManager
                )
                for _ in 0..<insertedCount where offlineSectionStart < menu.items.count {
                    menu.removeItem(at: offlineSectionStart)
                }
                if !refreshedItems.isEmpty {
                    menu.insertItem(.separator(), at: offlineSectionStart)
                    for (offset, menuItem) in refreshedItems.enumerated() {
                        menu.insertItem(menuItem, at: offlineSectionStart + 1 + offset)
                    }
                }
                menu.update()
            }
        }

        // Section 4: Feedback & share
        menu.addItem(.separator())
        let isLiked = library.isLiked(songID: song.id)
        menu.addItem(item(
            String(localized: isLiked ? "a11y_unlike" : "a11y_like"),
            symbol: LikeSymbolStyle.current.symbol(isLiked: isLiked)
        ) {
            PMHaptics.likeToggled(isLiked: !isLiked)
            library.toggleLiked(songID: song.id)
        })
        if !library.nonMusicSongIDs.contains(song.id) {
            let isDisliked = library.isDisliked(songID: song.id)
            menu.addItem(item(
                String(localized: isDisliked ? "song_undislike" : "song_dislike"),
                symbol: isDisliked ? "hand.thumbsdown.fill" : "hand.thumbsdown"
            ) {
                library.toggleDisliked(songID: song.id)
            })
        }
        menu.addItem(item(String(localized: "share"), symbol: "square.and.arrow.up") { actions.share(latest) })
        return menu
    }

    static func popUpMenuForAccessibility(
        _ menu: NSMenu,
        in scrollView: NSScrollView?
    ) {
        let anchorView = scrollView ?? NSApp.keyWindow?.contentView
        guard let anchorView else { return }
        let point = NSPoint(x: anchorView.bounds.midX, y: anchorView.bounds.midY)
        menu.popUp(positioning: nil, at: point, in: anchorView)
    }

    private static func makeOfflineItems(
        song: Song,
        snapshot: OfflineAudioCacheSnapshot,
        allowsDownload: Bool,
        sourceManager: SourceManager
    ) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        switch snapshot.state {
        case .downloading:
            items.append(item(String(localized: "offline_downloading"), symbol: "arrow.down.circle", enabled: false) {})
        case .pinned:
            items.append(item(String(localized: "offline_remove_download"), symbol: "trash") {
                sourceManager.removeOfflineDownload(song: song)
            })
        case .cached:
            if allowsDownload {
                items.append(item(String(localized: "offline_download"), symbol: "arrow.down.circle") {
                    sourceManager.downloadForOffline(song: song)
                })
            }
            items.append(item(String(localized: "offline_remove_cache"), symbol: "trash") {
                sourceManager.removeOfflineDownload(song: song)
            })
        case .failed:
            if allowsDownload {
                items.append(item(String(localized: "offline_retry_download"), symbol: "arrow.clockwise") {
                    sourceManager.downloadForOffline(song: song)
                })
            }
            items.append(item(String(localized: "offline_clear_failed_download"), symbol: "trash") {
                sourceManager.removeOfflineDownload(song: song)
            })
        case .notCached:
            if allowsDownload {
                items.append(item(String(localized: "offline_download"), symbol: "arrow.down.circle") {
                    sourceManager.downloadForOffline(song: song)
                })
            }
        }
        return items
    }

    private static func item(
        _ title: String,
        subtitle: String? = nil,
        symbol: String,
        enabled: Bool = true,
        state: NSControl.StateValue = .off,
        action: @escaping @MainActor () -> Void
    ) -> NSMenuItem {
        let trampoline = ActionTrampoline(action)
        let menuItem = NSMenuItem(
            title: title,
            action: #selector(ActionTrampoline.invoke(_:)),
            keyEquivalent: ""
        )
        menuItem.target = trampoline
        menuItem.representedObject = trampoline
        menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        menuItem.isEnabled = enabled
        menuItem.state = state
        if let subtitle { menuItem.subtitle = subtitle }
        return menuItem
    }
}
#endif
