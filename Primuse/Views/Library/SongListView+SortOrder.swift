import Foundation
import PrimuseKit
#if os(macOS)
import AppKit
import SwiftUI
#endif

// 歌曲页的排序选项与各维度的名字(从 `SongListView.swift` 搬出,内容不变)。

extension SongListView {
    enum SongSortOrder: String, CaseIterable, Sendable {
        case title, titleDescending
        case fileName, fileNameDescending
        case artist, artistDescending
        case album, albumDescending
        case genre, genreDescending
        case dateAdded, dateAddedOldest
        case sourceDate, sourceDateOldest
        case format, formatDescending
        case duration, durationDescending
        case playCount, playCountDescending
        case serverPlayCount, serverPlayCountDescending
        case source, sourceDescending
        case year, yearDescending
        case bitRate, bitRateDescending
        case bitDepth, bitDepthDescending
        case downloaded, downloadedFirst

        var libraryOrder: LibrarySongSortOrder {
            switch self {
            case .title: return .title
            case .titleDescending: return .titleDescending
            case .fileName: return .fileName
            case .fileNameDescending: return .fileNameDescending
            case .artist: return .artist
            case .artistDescending: return .artistDescending
            case .album: return .album
            case .albumDescending: return .albumDescending
            case .genre: return .genre
            case .genreDescending: return .genreDescending
            case .dateAdded: return .dateAdded
            case .dateAddedOldest: return .dateAddedOldest
            case .sourceDate: return .sourceDate
            case .sourceDateOldest: return .sourceDateOldest
            case .format: return .format
            case .formatDescending: return .formatDescending
            case .duration: return .duration
            case .durationDescending: return .durationDescending
            case .playCount: return .playCount
            case .playCountDescending: return .playCountDescending
            case .serverPlayCount: return .serverPlayCount
            case .serverPlayCountDescending: return .serverPlayCountDescending
            case .source: return .source
            case .sourceDescending: return .sourceDescending
            case .year: return .year
            case .yearDescending: return .yearDescending
            case .bitRate: return .bitRate
            case .bitRateDescending: return .bitRateDescending
            case .bitDepth: return .bitDepth
            case .bitDepthDescending: return .bitDepthDescending
            case .downloaded: return .downloaded
            case .downloadedFirst: return .downloadedFirst
            }
        }

        init(libraryOrder: LibrarySongSortOrder) {
            switch libraryOrder {
            case .title: self = .title
            case .titleDescending: self = .titleDescending
            case .fileName: self = .fileName
            case .fileNameDescending: self = .fileNameDescending
            case .artist: self = .artist
            case .artistDescending: self = .artistDescending
            case .album: self = .album
            case .albumDescending: self = .albumDescending
            case .genre: self = .genre
            case .genreDescending: self = .genreDescending
            case .dateAdded: self = .dateAdded
            case .dateAddedOldest: self = .dateAddedOldest
            case .sourceDate: self = .sourceDate
            case .sourceDateOldest: self = .sourceDateOldest
            case .format: self = .format
            case .formatDescending: self = .formatDescending
            case .duration: self = .duration
            case .durationDescending: self = .durationDescending
            case .playCount: self = .playCount
            case .playCountDescending: self = .playCountDescending
            case .serverPlayCount: self = .serverPlayCount
            case .serverPlayCountDescending: self = .serverPlayCountDescending
            case .source: self = .source
            case .sourceDescending: self = .sourceDescending
            case .year: self = .year
            case .yearDescending: self = .yearDescending
            case .bitRate: self = .bitRate
            case .bitRateDescending: self = .bitRateDescending
            case .bitDepth: self = .bitDepth
            case .bitDepthDescending: self = .bitDepthDescending
            case .downloaded: self = .downloaded
            case .downloadedFirst: self = .downloadedFirst
            }
        }

        var criterion: LibrarySongSortCriterion { libraryOrder.criterion }

        var isAscending: Bool { libraryOrder.isAscending }

        var directionIcon: String { isAscending ? "arrow.up" : "arrow.down" }

        var directionLabel: String { String(localized: directionKey) }

        func selecting(_ criterion: LibrarySongSortCriterion) -> SongSortOrder {
            SongSortOrder(libraryOrder: libraryOrder.selecting(criterion))
        }

        var label: String {
            criterion.label
        }

        private var directionKey: String.LocalizationValue {
            isAscending ? "smart_sort_ascending" : "smart_sort_descending"
        }
    }
}

// 歌单详情页也要按同一套维度名给排序菜单打标签,所以这里不再是 private。
extension LibrarySongSortCriterion {
    var label: String {
        switch self {
        case .title: return String(localized: "sort_title")
        case .fileName: return String(localized: "sort_file_name")
        case .artist: return String(localized: "sort_artist")
        case .album: return String(localized: "sort_album")
        case .genre: return String(localized: "smart_field_genre")
        case .dateAdded: return String(localized: "sort_date_added")
        case .sourceDate: return String(localized: "sort_source_date")
        case .format: return String(localized: "sort_format")
        case .duration: return String(localized: "duration_label")
        case .playCount: return String(localized: "stats_play_count")
        case .serverPlayCount: return String(localized: "server_play_count_label")
        case .source: return String(localized: "source_label")
        case .year: return String(localized: "year_label")
        case .bitRate: return String(localized: "songs_column_bitrate")
        case .bitDepth: return String(localized: "bit_depth_label")
        case .downloaded: return String(localized: "filter_downloaded")
        }
    }

    /// Compact/mobile sort menus keep their established choices. Additional
    /// technical and device-state criteria are exposed by the macOS headers.
    #if os(macOS)
    static let menuCases: [LibrarySongSortCriterion] = [
        .title, .fileName, .artist, .album, .dateAdded, .sourceDate, .format,
    ]
    #else
    static let menuCases: [LibrarySongSortCriterion] = [
        .title, .artist, .album, .dateAdded, .sourceDate, .format,
    ]
    #endif
}

#if os(macOS)
enum MacSongNativeColumnID {
    static let leadingPad = NSUserInterfaceItemIdentifier("pm.col.leadingPad")
    static let ordinal = NSUserInterfaceItemIdentifier("pm.col.ordinal")
    static let artwork = NSUserInterfaceItemIdentifier("pm.col.artwork")
    static let trailingPad = NSUserInterfaceItemIdentifier("pm.col.trailingPad")
    static let rowView = NSUserInterfaceItemIdentifier("pm.song.row")
    static let compactColumns: [MacSongsColumn] = [.title, .artist, .format, .duration]
}

struct MacSongNativeTableView: NSViewRepresentable {
    let config: MacSongNativeTableConfig
    let reduceMotion: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(config: config)
    }

    func makeNSView(context: Context) -> MacSongNativeScrollView {
        let scrollView = MacSongNativeScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = !config.isCompact
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 112, right: 0)
        // 底部留白只给列表末尾用;滚动条贴着表格底边,不悬在列表中间压住歌曲行。
        scrollView.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: -scrollView.contentInsets.bottom, right: 0)
        scrollView.chromeModel = config.chromeModel

        let tableView = MacSongNativeTableNSView()
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.usesAutomaticRowHeights = false
        tableView.rowHeight = config.rowHeight
        tableView.intercellSpacing = NSSize(width: MacSongTableLayout.spacing, height: 0)
        tableView.selectionHighlightStyle = .none
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.allowsColumnSelection = false
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.gridStyleMask = []
        tableView.setAccessibilityIdentifier("songList.nativeTable")

        scrollView.documentView = tableView
        context.coordinator.attach(scrollView: scrollView, tableView: tableView)
        context.coordinator.apply(config: config, reduceMotion: reduceMotion)
        return scrollView
    }

    func updateNSView(_ nsView: MacSongNativeScrollView, context: Context) {
        nsView.chromeModel = config.chromeModel
        context.coordinator.apply(config: config, reduceMotion: reduceMotion)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var config: MacSongNativeTableConfig
        weak var scrollView: MacSongNativeScrollView?
        weak var tableView: MacSongNativeTableNSView?

        private var isSyncingColumns = false
        private var lastRowCount = -1
        private var lastRowRevision = -1
        private var lastLoadedGeneration: UInt64 = 0
        private var lastVisualRevision = -1
        private var lastIsCompact: Bool?
        private var lastRowHeight: CGFloat = 0
        private var lastResetKey: String?
        var lastLocateRequestID: UUID?
        private var lastColumns: [MacSongsColumn] = []
        private var lastShowsHeader: Bool?
        private var lastSortOrder: LibrarySongSortOrder?
        private var lastRatingSortOrder: MacSongRatingSortOrder?
        private var lastShowsRowNumbers: Bool?
        private var lastOrdinalWidth: CGFloat = 0
        private var lastCurrentSongID: String?
        private var lastLocatedSongID: String?
        private var lastSelectionActive = false
        private var lastSelectionRevision: UInt64 = 0
        private var lastEnablesMetadataLinks = false
        private var lastHoveredRow: Int?
        var selectionAnchorRow: Int?
        var selectionAnchorSongID: String?
        var rangeSelectionGeneration: UInt64 = 0
        private var lastPreparedRange: Range<Int> = 0..<0

        private let ordinalFormatter = NumberFormatter()
        private let dateFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            return formatter
        }()

        nonisolated(unsafe) private var liveScrollStartObserver: NSObjectProtocol?
        nonisolated(unsafe) private var liveScrollEndObserver: NSObjectProtocol?
        nonisolated(unsafe) private var boundsChangeObserver: NSObjectProtocol?
        nonisolated(unsafe) private var artworkInvalidationObserver: NSObjectProtocol?
        nonisolated(unsafe) private var artworkCacheObserver: NSObjectProtocol?
        nonisolated(unsafe) private var frameChangeObserver: NSObjectProtocol?

        private static let mutedRegularFont = NSFont.systemFont(ofSize: 12.5)
        private static let compactMutedFont = NSFont.systemFont(ofSize: 12)
        private static let mono115Font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        private static let mono11Font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        private static let date11Font = NSFont.systemFont(ofSize: 11)

        init(config: MacSongNativeTableConfig) {
            self.config = config
            ordinalFormatter.numberStyle = .decimal
            super.init()
        }

        deinit {
            for observer in [
                liveScrollStartObserver,
                liveScrollEndObserver,
                boundsChangeObserver,
                artworkInvalidationObserver,
                artworkCacheObserver,
                frameChangeObserver,
            ].compactMap({ $0 }) {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        func attach(scrollView: MacSongNativeScrollView, tableView: MacSongNativeTableNSView) {
            self.scrollView = scrollView
            self.tableView = tableView
            tableView.dataSource = self
            tableView.delegate = self

            tableView.onPreparedRange = { [weak self] range in
                guard let self, range != self.lastPreparedRange else { return }
                self.lastPreparedRange = range
                self.config.onPrefetchRange(range)
            }
            tableView.onBuildMenuForRow = { [weak self] row in
                guard let self, let song = self.config.cachedSongAt(row) ?? self.config.songAt(row) else { return nil }
                self.selectRowForContextMenu(row, song: song)
                // 多选中右键点在选中的行上:菜单作用于全部选中的歌(`SongSelectionBatchMenu`)。
                if self.config.selection.batchMenuApplies(to: song.id) {
                    return SongSelectionBatchMenu.make(selection: self.config.selection)
                }
                return self.config.buildContextMenu(song)
            }
            tableView.onClickRow = { [weak self] row, modifiers, clickCount, onOrdinal in
                self?.handleRowClick(row: row, modifiers: modifiers, clickCount: clickCount, onPlayButton: onOrdinal)
            }
            tableView.onClickEmptyArea = { [weak self] in self?.handleEmptyAreaClick() }
            tableView.shouldDeferClick = { [weak self] row, modifiers, clickCount in
                self?.shouldDeferRowClick(row: row, modifiers: modifiers, clickCount: clickCount) == true
            }
            tableView.dragSongIDs = { [weak self] row in self?.dragSongIDs(forRow: row) }
            tableView.onKeyNavigateRow = { [weak self] previousRow, nextRow, modifiers in
                self?.handleKeyNavigate(previousRow: previousRow, nextRow: nextRow, modifiers: modifiers)
            }
            tableView.onKeyActivateRow = { [weak self] row, isSpace in
                self?.handleKeyActivate(row: row, isSpace: isSpace)
            }
            tableView.isSelectionActive = { [weak self] in
                self?.config.selection.isActive == true
            }
            tableView.onSelectAllRows = { [weak self] in
                self?.handleSelectAll()
            }
            tableView.onCancelSelection = { [weak self] in
                self?.handleCancelSelection()
            }
            tableView.onHoverRowChanged = { [weak self] nextRow in
                self?.updateHoveredRow(nextRow)
            }

            let center = NotificationCenter.default
            liveScrollStartObserver = center.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification, object: scrollView, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.tableView?.isLiveScrolling = true
                    self?.config.chromeModel.isScrolling = true
                    self?.config.onScrollInteractionChanged(true)
                }
            }
            liveScrollEndObserver = center.addObserver(
                forName: NSScrollView.didEndLiveScrollNotification, object: scrollView, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.tableView?.isLiveScrolling = false
                    self?.config.chromeModel.isScrolling = false
                    self?.config.onScrollInteractionChanged(false)
                }
            }
            scrollView.contentView.postsBoundsChangedNotifications = true
            boundsChangeObserver = center.addObserver(
                forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let sv = self.scrollView else { return }
                    let chrome = self.config.chromeModel
                    if sv.contentView.bounds.minY > sv.topRestingOriginY + 0.5,
                       chrome.heroHeight > 0.5,
                       chrome.clampedVerticalOffset < chrome.heroHeight - 0.5 {
                        var tx = Transaction(animation: nil)
                        tx.disablesAnimations = true
                        withTransaction(tx) { chrome.clampedVerticalOffset = chrome.heroHeight }
                    }
                }
            }
            scrollView.postsFrameChangedNotifications = true
            frameChangeObserver = center.addObserver(
                forName: NSView.frameDidChangeNotification, object: scrollView, queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.config.isCompact else { return }
                    self.layoutCompactColumnWidths()
                }
            }
            artworkInvalidationObserver = center.addObserver(
                forName: .primuseArtworkDidInvalidate, object: nil, queue: .main
            ) { [weak self] note in
                let songID = note.object as? String
                MainActor.assumeIsolated { self?.reloadVisibleArtworkCells(matching: songID) }
            }
            artworkCacheObserver = center.addObserver(
                forName: .primuseArtworkDidCache, object: nil, queue: .main
            ) { [weak self] note in
                let songID = note.object as? String
                MainActor.assumeIsolated { self?.reloadVisibleArtworkCells(matching: songID) }
            }
        }

        func apply(config: MacSongNativeTableConfig, reduceMotion: Bool) {
            self.config = config
            ordinalFormatter.locale = config.locale
            dateFormatter.locale = config.locale
            guard let scrollView, let tableView else { return }

            config.chromeModel.scrollView = scrollView
            config.chromeModel.nativeRowVisibilityProvider = { [weak self] songID in
                self?.isSongVisible(songID) ?? false
            }

            let modeChanged = lastIsCompact != nil && lastIsCompact != config.isCompact
            scrollView.hasHorizontalScroller = !config.isCompact
            tableView.allowsColumnResizing = !config.isCompact
            tableView.allowsColumnReordering = !config.isCompact
            tableView.columnAutoresizingStyle = .noColumnAutoresizing
            if modeChanged, scrollView.contentView.bounds.origin.x != 0 {
                scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: scrollView.contentView.bounds.origin.y))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }

            if abs(lastRowHeight - config.rowHeight) > 0.5 {
                lastRowHeight = config.rowHeight
                tableView.rowHeight = config.rowHeight
                if tableView.numberOfRows > 0 {
                    tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<tableView.numberOfRows))
                }
            }

            let columnsRebuilt = syncHeaderAndColumnsIfNeeded(tableView: tableView)

            let structureChanged = lastRowCount != config.rowCount
                || lastRowRevision != config.rowRevision
                || lastIsCompact != config.isCompact

            let visualChanged = lastCurrentSongID != config.currentSongID
                || lastLocatedSongID != config.locatedSongID
                || lastSelectionActive != config.selectionIsActive
                || lastSelectionRevision != config.selectionRevision
                || lastShowsRowNumbers != config.showsRowNumbers
                || lastEnablesMetadataLinks != config.enablesMetadataLinks
                || lastVisualRevision != config.visualRevision

            let pageLanded = lastLoadedGeneration != config.loadedGeneration

            let selectionActivated = !lastSelectionActive && config.selectionIsActive
            if structureChanged || (lastSelectionActive && !config.selectionIsActive) {
                selectionAnchorRow = nil
                selectionAnchorSongID = nil
                rangeSelectionGeneration &+= 1
            }
            lastRowCount = config.rowCount
            lastRowRevision = config.rowRevision
            lastLoadedGeneration = config.loadedGeneration
            lastVisualRevision = config.visualRevision
            lastIsCompact = config.isCompact
            lastCurrentSongID = config.currentSongID
            lastLocatedSongID = config.locatedSongID
            lastSelectionActive = config.selectionIsActive
            lastSelectionRevision = config.selectionRevision
            lastShowsRowNumbers = config.showsRowNumbers
            lastEnablesMetadataLinks = config.enablesMetadataLinks

            if selectionActivated, !(tableView.window?.firstResponder is NSTextView) {
                tableView.window?.makeFirstResponder(tableView)
            }

            if structureChanged {
                tableView.clearHoverForScroll()
                tableView.focusedRow = nil
                lastHoveredRow = nil
                lastPreparedRange = 0..<0
                tableView.reloadData()
            } else if columnsRebuilt || visualChanged || pageLanded {
                reloadPreparedRows(in: tableView)
            }

            if lastResetKey != config.resetKey {
                let hadPrevious = lastResetKey != nil
                lastResetKey = config.resetKey
                if hadPrevious && config.locateRequest == nil {
                    scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: scrollView.topRestingOriginY))
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                    config.chromeModel.clampedVerticalOffset = 0
                }
            }

            if let locate = config.locateRequest, locate.requestID != lastLocateRequestID {
                lastLocateRequestID = locate.requestID
                performLocate(locate, reduceMotion: reduceMotion)
            } else if config.locateRequest == nil {
                lastLocateRequestID = nil
            }
        }

        @discardableResult
        private func syncHeaderAndColumnsIfNeeded(tableView: MacSongNativeTableNSView) -> Bool {
            let activeColumns = config.isCompact ? MacSongNativeColumnID.compactColumns : config.columns
            let wantsHeader = !config.isCompact && config.showsHeader
            if lastShowsHeader != wantsHeader {
                let wasAtTop = scrollView.map { $0.contentView.bounds.minY <= $0.topRestingOriginY + 0.5 } ?? false
                lastShowsHeader = wantsHeader
                if wantsHeader {
                    let header = MacSongNativeHeaderView(frame: NSRect(x: 0, y: 0, width: tableView.bounds.width, height: 30))
                    tableView.headerView = header
                } else {
                    tableView.headerView = nil
                }
                scrollView?.tile()
                if wasAtTop, let sv = scrollView {
                    sv.contentView.setBoundsOrigin(NSPoint(x: sv.contentView.bounds.origin.x, y: sv.topRestingOriginY))
                    sv.reflectScrolledClipView(sv.contentView)
                }
            }

            let columnsChanged = lastColumns != activeColumns || lastIsCompact != config.isCompact
            let widthsOrOrderChanged = abs(lastOrdinalWidth - config.ordinalWidth) > 0.5
                || lastSortOrder != config.sortOrder
                || lastRatingSortOrder != config.ratingSortOrder
                || lastShowsRowNumbers != config.showsRowNumbers

            guard columnsChanged || widthsOrOrderChanged else {
                if config.isCompact { layoutCompactColumnWidths() }
                else { syncColumnWidthsOnly(tableView: tableView, activeColumns: activeColumns) }
                tableView.headerView?.needsDisplay = true
                return false
            }

            isSyncingColumns = true
            defer { isSyncingColumns = false }

            if columnsChanged {
                while let existing = tableView.tableColumns.last {
                    tableView.removeTableColumn(existing)
                }

                let leadingPad = NSTableColumn(identifier: MacSongNativeColumnID.leadingPad)
                leadingPad.width = max(0, PMSpace.xxxl - MacSongTableLayout.spacing)
                leadingPad.minWidth = leadingPad.width
                leadingPad.maxWidth = leadingPad.width
                leadingPad.resizingMask = []
                leadingPad.headerCell = MacSongNativeHeaderCell(textCell: "")
                tableView.addTableColumn(leadingPad)

                let ordinalCol = NSTableColumn(identifier: MacSongNativeColumnID.ordinal)
                ordinalCol.width = config.ordinalWidth + 10
                ordinalCol.minWidth = ordinalCol.width
                ordinalCol.maxWidth = ordinalCol.width
                ordinalCol.resizingMask = []
                let ordHeader = MacSongNativeHeaderCell(textCell: config.showsRowNumbers ? "#" : "")
                ordHeader.columnAlignment = .left
                ordHeader.leadingContentOffset = MacSongNativeHeaderCell.ordinalLeadingOffset
                ordinalCol.headerCell = ordHeader
                tableView.addTableColumn(ordinalCol)

                if !config.isCompact {
                    let artworkCol = NSTableColumn(identifier: MacSongNativeColumnID.artwork)
                    artworkCol.width = MacSongTableLayout.artworkWidth
                    artworkCol.minWidth = MacSongTableLayout.artworkWidth
                    artworkCol.maxWidth = MacSongTableLayout.artworkWidth
                    artworkCol.resizingMask = []
                    artworkCol.headerCell = MacSongNativeHeaderCell(textCell: "")
                    tableView.addTableColumn(artworkCol)
                }

                for column in activeColumns {
                    let tc = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
                    let header = MacSongNativeHeaderCell(textCell: column.title)
                    header.columnAlignment = textAlignment(for: column)
                    header.showsDivider = !config.isCompact
                    tc.headerCell = header
                    if config.isCompact {
                        tc.resizingMask = (column == .title || column == .artist) ? .autoresizingMask : []
                        tc.width = column == .format ? 100 : (column == .duration ? 70 : 200)
                        tc.minWidth = column == .format ? 100 : (column == .duration ? 70 : 80)
                    } else {
                        tc.minWidth = column.minimumWidth
                        tc.maxWidth = 520
                        tc.width = config.columnWidths[column] ?? column.defaultWidth
                        tc.resizingMask = .userResizingMask
                    }
                    tableView.addTableColumn(tc)
                }

                let trailingPad = NSTableColumn(identifier: MacSongNativeColumnID.trailingPad)
                trailingPad.width = max(0, PMSpace.xxxl - MacSongTableLayout.spacing)
                trailingPad.minWidth = trailingPad.width
                trailingPad.maxWidth = trailingPad.width
                trailingPad.resizingMask = []
                trailingPad.headerCell = MacSongNativeHeaderCell(textCell: "")
                tableView.addTableColumn(trailingPad)

                lastColumns = activeColumns
            }

            if let ordCol = tableView.tableColumn(withIdentifier: MacSongNativeColumnID.ordinal) {
                let targetWidth = config.ordinalWidth + 10
                ordCol.minWidth = targetWidth
                ordCol.maxWidth = targetWidth
                ordCol.width = targetWidth
                if let cell = ordCol.headerCell as? MacSongNativeHeaderCell {
                    cell.stringValue = config.showsRowNumbers ? "#" : ""
                }
            }

            for column in activeColumns {
                guard let tc = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(column.rawValue)) else { continue }
                if let header = tc.headerCell as? MacSongNativeHeaderCell {
                    header.stringValue = column.title
                    header.columnAlignment = textAlignment(for: column)
                    header.showsDivider = !config.isCompact
                    header.sortAscending = column == .rating
                        ? config.ratingSortOrder?.isAscending
                        : (config.ratingSortOrder == nil
                            ? config.sortOrder.flatMap { column.sortCriterion == $0.criterion ? $0.isAscending : nil }
                            : nil)
                }
            }

            if config.isCompact {
                layoutCompactColumnWidths()
            } else {
                syncColumnWidthsOnly(tableView: tableView, activeColumns: activeColumns)
            }

            tableView.headerView?.needsDisplay = true
            lastOrdinalWidth = config.ordinalWidth
            lastSortOrder = config.sortOrder
            lastRatingSortOrder = config.ratingSortOrder
            return columnsChanged
        }

        private func syncColumnWidthsOnly(tableView: MacSongNativeTableNSView, activeColumns: [MacSongsColumn]) {
            isSyncingColumns = true
            defer { isSyncingColumns = false }
            for column in activeColumns {
                guard let tc = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(column.rawValue)) else { continue }
                let desired = config.columnWidths[column] ?? column.defaultWidth
                if abs(tc.width - desired) > 0.5 { tc.width = desired }
            }
        }

        private func layoutCompactColumnWidths() {
            guard let scrollView, let tableView, config.isCompact else { return }
            let viewportWidth = scrollView.contentSize.width
            guard viewportWidth > 0 else { return }
            isSyncingColumns = true
            defer { isSyncingColumns = false }
            let fixedSum = tableView.tableColumns
                .filter { $0.identifier != NSUserInterfaceItemIdentifier(MacSongsColumn.title.rawValue)
                    && $0.identifier != NSUserInterfaceItemIdentifier(MacSongsColumn.artist.rawValue) }
                .reduce(CGFloat(0)) { $0 + $1.width }
            let spacing = CGFloat(tableView.tableColumns.count) * tableView.intercellSpacing.width
            let flex = max(80, floor((viewportWidth - fixedSum - spacing) / 2))
            for id in [MacSongsColumn.title.rawValue, MacSongsColumn.artist.rawValue] {
                if let col = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(id)), abs(col.width - flex) > 0.5 {
                    col.width = flex
                }
            }
        }

        // MARK: - NSTableViewDataSource & Delegate

        func numberOfRows(in tableView: NSTableView) -> Int {
            config.rowCount
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let rowView = (tableView.makeView(withIdentifier: MacSongNativeColumnID.rowView, owner: nil) as? MacSongNativeRowView)
                ?? {
                    let created = MacSongNativeRowView()
                    created.identifier = MacSongNativeColumnID.rowView
                    return created
                }()
            configureRowView(rowView, forRow: row)
            return rowView
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let identifier = tableColumn?.identifier else { return nil }
            if identifier == MacSongNativeColumnID.leadingPad || identifier == MacSongNativeColumnID.trailingPad {
                return nil
            }
            guard let song = config.songAt(row) else {
                let placeholder = dequeueTextCell(in: tableView)
                placeholder.configure(text: "", font: Self.mutedRegularFont, color: NSColor(PMColor.textFaint), alignment: .left)
                return placeholder
            }

            let isCurrent = config.currentSongID == song.id
            let isLocated = config.locatedSongID == song.id
            let isEmphasized = isCurrent || isLocated

            if identifier == MacSongNativeColumnID.ordinal {
                let cell = (tableView.makeView(withIdentifier: MacSongTableCellID.ordinal, owner: nil) as? MacSongOrdinalCellView)
                    ?? { let v = MacSongOrdinalCellView(); v.identifier = MacSongTableCellID.ordinal; return v }()
                let ordText = config.showsRowNumbers ? ordinalFormatter.string(from: NSNumber(value: row + 1)) : nil
                cell.configure(ordinalText: ordText, isCurrent: isCurrent, isCompact: config.isCompact,
                               showsPlayButton: row == lastHoveredRow && showsHoverPlayButton)
                return cell
            }

            if identifier == MacSongNativeColumnID.artwork {
                let cell = (tableView.makeView(withIdentifier: MacSongTableCellID.artwork, owner: nil) as? MacSongArtworkCellView)
                    ?? { let v = MacSongArtworkCellView(); v.identifier = MacSongTableCellID.artwork; return v }()
                cell.configure(song: song, sourceManager: config.sourceManager)
                return cell
            }

            guard let column = MacSongsColumn(rawValue: identifier.rawValue) else { return nil }
            switch column {
            case .title:
                let cell = (tableView.makeView(withIdentifier: MacSongTableCellID.title, owner: nil) as? MacSongTitleCellView)
                    ?? { let v = MacSongTitleCellView(); v.identifier = MacSongTableCellID.title; return v }()
                cell.configure(
                    title: song.title,
                    isEmphasized: isEmphasized,
                    isExplicit: song.contentMetadata?.isExplicit == true,
                    isLiked: (config.isCompact || !config.columns.contains(.liked))
                        && config.library.isLiked(songID: song.id),
                    isCompact: config.isCompact, isDisliked: config.library.isDisliked(songID: song.id)
                )
                return cell

            case .artist:
                let artistText = config.library.artistDisplayName(for: song)
                let trimmed = artistText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let font = config.isCompact ? Self.compactMutedFont : Self.mutedRegularFont
                if config.enablesMetadataLinks,
                   !config.selectionIsActive,
                   !trimmed.isEmpty,
                   MacSongTableNavigation.hasArtistID(for: song),
                   let onOpenArtist = config.onOpenArtist {
                    let cell = (tableView.makeView(withIdentifier: MacSongTableCellID.linkText, owner: nil) as? MacSongLinkTextCellView)
                        ?? { let v = MacSongLinkTextCellView(); v.identifier = MacSongTableCellID.linkText; return v }()
                    cell.configure(
                        text: trimmed,
                        font: font,
                        help: String(localized: "go_to_artist"),
                        accessibilityIdentifier: "songTable.artist.\(song.id)"
                    ) {
                        onOpenArtist(song)
                    }
                    return cell
                }
                let cell = dequeueTextCell(in: tableView)
                cell.configure(text: trimmed.isEmpty ? "—" : trimmed, font: font, color: NSColor(PMColor.textMuted), alignment: .left)
                return cell

            case .album:
                let trimmed = song.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if config.enablesMetadataLinks,
                   !config.selectionIsActive,
                   !trimmed.isEmpty,
                   MacSongTableNavigation.hasAlbumID(for: song),
                   let onOpenAlbum = config.onOpenAlbum {
                    let cell = (tableView.makeView(withIdentifier: MacSongTableCellID.linkText, owner: nil) as? MacSongLinkTextCellView)
                        ?? { let v = MacSongLinkTextCellView(); v.identifier = MacSongTableCellID.linkText; return v }()
                    cell.configure(
                        text: trimmed,
                        font: Self.mutedRegularFont,
                        help: String(localized: "go_to_album"),
                        accessibilityIdentifier: "songTable.album.\(song.id)"
                    ) {
                        onOpenAlbum(song)
                    }
                    return cell
                }
                let cell = dequeueTextCell(in: tableView)
                cell.configure(text: trimmed.isEmpty ? "—" : trimmed, font: Self.mutedRegularFont, color: NSColor(PMColor.textMuted), alignment: .left)
                return cell

            case .format:
                let cell = (tableView.makeView(withIdentifier: MacSongTableCellID.format, owner: nil) as? MacSongFormatCellView)
                    ?? { let v = MacSongFormatCellView(); v.identifier = MacSongTableCellID.format; return v }()
                cell.configure(
                    format: song.codecFormat.displayName,
                    sampleRate: song.formattedSampleRate,
                    isCompact: config.isCompact
                )
                return cell

            case .liked:
                let cell = (tableView.makeView(withIdentifier: MacSongTableCellID.liked, owner: nil) as? MacSongLikedCellView)
                    ?? { let v = MacSongLikedCellView(); v.identifier = MacSongTableCellID.liked; return v }()
                let songID = song.id
                let library = config.library
                cell.configure(
                    songID: songID,
                    isLiked: library.isLiked(songID: songID),
                    isInteractive: !config.selectionIsActive,
                    isRowHovered: row == lastHoveredRow
                ) {
                    let nextLiked = !library.isLiked(songID: songID)
                    PMHaptics.likeToggled(isLiked: nextLiked)
                    library.toggleLiked(songID: songID)
                }
                return cell

            case .duration:
                let cell = dequeueTextCell(in: tableView)
                cell.configure(
                    text: song.duration.formattedDuration,
                    font: config.isCompact ? Self.mono11Font : Self.mono115Font,
                    color: NSColor(PMColor.textMuted),
                    alignment: .right
                )
                return cell

            case .plays:
                let count = config.playCountsBySongID[song.id] ?? 0
                let cell = dequeueTextCell(in: tableView)
                cell.configure(
                    text: count > 0 ? "\(count)" : "—",
                    font: Self.mono115Font,
                    color: NSColor(count > 0 ? PMColor.textMuted : PMColor.textFaint),
                    alignment: .right
                )
                return cell

            case .sourcePlays:
                let count = song.serverPlayCount ?? 0
                let cell = dequeueTextCell(in: tableView)
                cell.configure(
                    text: count > 0 ? "\(count)" : "—",
                    font: Self.mono115Font,
                    color: NSColor(count > 0 ? PMColor.textMuted : PMColor.textFaint),
                    alignment: .right
                )
                return cell

            case .downloaded:
                let cell = (tableView.makeView(withIdentifier: MacSongTableCellID.downloaded, owner: nil) as? MacSongDownloadedCellView)
                    ?? { let v = MacSongDownloadedCellView(); v.identifier = MacSongTableCellID.downloaded; return v }()
                cell.configure(isDownloaded: config.isSongDownloaded(song.id))
                return cell

            case .source:
                let cell = (tableView.makeView(withIdentifier: MacSongTableCellID.source, owner: nil) as? MacSongSourceCellView)
                    ?? { let v = MacSongSourceCellView(); v.identifier = MacSongTableCellID.source; return v }()
                let info = config.sourceLookup[song.sourceID]
                cell.configure(name: info?.name, dotColor: info?.color)
                return cell

            case .year:
                let cell = dequeueTextCell(in: tableView)
                cell.configure(text: song.year.map(String.init) ?? "—", font: Self.mono115Font, color: NSColor(PMColor.textMuted), alignment: .right)
                return cell

            case .rating:
                let rating = MacSongRatingLookup.rating(for: song, in: config.library, cached: config.ratingsBySongID)
                let cell = dequeueTextCell(in: tableView)
                cell.configure(text: MacSongRatingLookup.starText(for: rating), font: rating != nil ? Self.date11Font : Self.mono115Font,
                               color: rating != nil ? .systemOrange : NSColor(PMColor.textFaint), alignment: .right)
                return cell

            case .dateAdded:
                let cell = dequeueTextCell(in: tableView)
                cell.configure(text: dateFormatter.string(from: song.dateAdded), font: Self.date11Font, color: NSColor(PMColor.textMuted), alignment: .right)
                return cell

            case .bitRate:
                let cell = dequeueTextCell(in: tableView)
                cell.configure(text: song.formattedBitRate ?? "—", font: Self.mono115Font, color: NSColor(PMColor.textMuted), alignment: .right)
                return cell

            case .bitDepth:
                let cell = dequeueTextCell(in: tableView)
                cell.configure(text: song.formattedBitDepth ?? "—", font: Self.mono115Font, color: NSColor(PMColor.textMuted), alignment: .right)
                return cell
            }
        }

        func tableView(_ tableView: NSTableView, shouldReorderColumn columnIndex: Int, toColumn newColumnIndex: Int) -> Bool {
            guard !config.isCompact else { return false }
            let lockedPrefix = 3
            let lastDataIndex = tableView.numberOfColumns - 2
            return columnIndex >= lockedPrefix && columnIndex <= lastDataIndex
                && newColumnIndex >= lockedPrefix && newColumnIndex <= lastDataIndex
        }

        func tableViewColumnDidMove(_ notification: Notification) {
            guard !isSyncingColumns, !config.isCompact, let tableView,
                  let oldIdx = notification.userInfo?["NSOldColumn"] as? Int,
                  let newIdx = notification.userInfo?["NSNewColumn"] as? Int,
                  oldIdx != newIdx else { return }
            let movedID = tableView.tableColumns[newIdx].identifier.rawValue
            guard let moved = MacSongsColumn(rawValue: movedID) else { return }
            let neighborIdx = newIdx > 3 ? newIdx - 1 : newIdx + 1
            let after = newIdx > 3
            guard tableView.tableColumns.indices.contains(neighborIdx),
                  let target = MacSongsColumn(rawValue: tableView.tableColumns[neighborIdx].identifier.rawValue) else { return }
            lastColumns = tableView.tableColumns.compactMap { MacSongsColumn(rawValue: $0.identifier.rawValue) }
            config.tableLayout.move(moved, relativeTo: target, after: after)
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            guard !isSyncingColumns, !config.isCompact,
                  let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn,
                  let songColumn = MacSongsColumn(rawValue: column.identifier.rawValue) else { return }
            config.tableLayout.resize(songColumn, to: column.width)
            config.tableLayout.saveWidths()
        }

        func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
            guard !config.isCompact, let column = MacSongsColumn(rawValue: tableColumn.identifier.rawValue) else { return }
            if column == .rating { config.onSortByRating?(); return }
            if let criterion = column.sortCriterion { config.onSort(criterion) }
        }

        // MARK: - Helpers

        private func dequeueTextCell(in tableView: NSTableView) -> MacSongTextCellView {
            (tableView.makeView(withIdentifier: MacSongTableCellID.text, owner: nil) as? MacSongTextCellView)
                ?? { let v = MacSongTextCellView(); v.identifier = MacSongTableCellID.text; return v }()
        }

        private func configureRowView(_ rowView: MacSongNativeRowView, forRow row: Int) {
            let song = config.cachedSongAt(row)
            let songID = song?.id
            let isCurrent = songID != nil && songID == config.currentSongID
            let isLocated = songID != nil && songID == config.locatedSongID
            rowView.isEmphasizedRow = isCurrent || isLocated
            rowView.isLocatedRow = isLocated
            rowView.isBatchSelectedRow = songID.map { config.selection.contains($0) } == true
            rowView.isHoveredRow = row == lastHoveredRow
            rowView.isCompactStyle = config.isCompact
            if rowView.isEmphasizedRow || rowView.isBatchSelectedRow || rowView.isLocatedRow {
                rowView.needsDisplay = true
            }
        }

        func refreshVisibleRowSelectionStates() {
            guard let tableView else { return }
            let nsRange = tableView.rows(in: tableView.preparedContentRect)
            guard nsRange.location != NSNotFound, nsRange.length > 0 else { return }
            for row in nsRange.location..<(nsRange.location + nsRange.length) {
                if let rowView = tableView.rowView(atRow: row, makeIfNecessary: false) as? MacSongNativeRowView {
                    configureRowView(rowView, forRow: row)
                }
            }
        }

        func updateHoveredRow(_ nextRow: Int?) {
            let previous = lastHoveredRow
            lastHoveredRow = nextRow
            guard let tableView else { return }
            let likedColIdx = tableView.column(withIdentifier: .init(MacSongsColumn.liked.rawValue))
            let ordinalColIdx = tableView.column(withIdentifier: MacSongNativeColumnID.ordinal)
            let showsPlayButton = nextRow != nil && showsHoverPlayButton
            for row in [previous, nextRow].compactMap({ $0 }) where row >= 0 && row < tableView.numberOfRows {
                let hovered = row == nextRow
                if let rowView = tableView.rowView(atRow: row, makeIfNecessary: false) as? MacSongNativeRowView {
                    rowView.isHoveredRow = hovered
                }
                if ordinalColIdx >= 0,
                   let ordinalCell = tableView.view(atColumn: ordinalColIdx, row: row, makeIfNecessary: false) as? MacSongOrdinalCellView {
                    ordinalCell.setPlayButtonShown(hovered && showsPlayButton)
                }
                if likedColIdx >= 0,
                   let likedCell = tableView.view(atColumn: likedColIdx, row: row, makeIfNecessary: false) as? MacSongLikedCellView {
                    likedCell.setRowHovered(hovered)
                }
            }
        }

        private func reloadPreparedRows(in tableView: MacSongNativeTableNSView) {
            let nsRange = tableView.rows(in: tableView.preparedContentRect)
            guard nsRange.location != NSNotFound, nsRange.length > 0 else { return }
            let rowIndexes = IndexSet(integersIn: nsRange.location..<(nsRange.location + nsRange.length))
            let colIndexes = IndexSet(integersIn: 0..<tableView.numberOfColumns)
            tableView.reloadData(forRowIndexes: rowIndexes, columnIndexes: colIndexes)
            for row in rowIndexes {
                if let rowView = tableView.rowView(atRow: row, makeIfNecessary: false) as? MacSongNativeRowView {
                    configureRowView(rowView, forRow: row)
                }
            }
        }

        private func reloadVisibleArtworkCells(matching songID: String?) {
            guard let tableView, !config.isCompact else { return }
            let colIdx = tableView.column(withIdentifier: MacSongNativeColumnID.artwork)
            guard colIdx >= 0 else { return }
            let visible = tableView.rows(in: tableView.visibleRect)
            guard visible.location != NSNotFound, visible.length > 0 else { return }
            for row in visible.location..<(visible.location + visible.length) {
                guard let cell = tableView.view(atColumn: colIdx, row: row, makeIfNecessary: false) as? MacSongArtworkCellView else { continue }
                if let songID, cell.representedSongID != songID { continue }
                if let song = config.cachedSongAt(row) {
                    cell.prepareForReuse()
                    cell.configure(song: song, sourceManager: config.sourceManager)
                }
            }
        }

        private func textAlignment(for column: MacSongsColumn) -> NSTextAlignment {
            switch column.alignment {
            case .trailing: .right
            case .center: .center
            default: .left
            }
        }
    }
}
#endif
