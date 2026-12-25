#if os(macOS)
import AppKit
import SwiftUI

@MainActor
final class MacSongNativeTableNSView: NSTableView {
    var onPreparedRange: (@MainActor (Range<Int>) -> Void)?
    var onBuildMenuForRow: (@MainActor (Int) -> NSMenu?)?
    /// 点了哪一行、修饰键、点了几下、是不是点在序号那一格(悬停时那里是播放键)。
    var onClickRow: (@MainActor (Int, NSEvent.ModifierFlags, Int, Bool) -> Void)?
    /// 点在最后一行下面的空白处。
    var onClickEmptyArea: (@MainActor () -> Void)?
    var onKeyNavigateRow: (@MainActor (_ previousRow: Int?, _ nextRow: Int, _ modifiers: NSEvent.ModifierFlags) -> Void)?
    var onKeyActivateRow: (@MainActor (_ row: Int, _ isSpace: Bool) -> Void)?
    var onKeyDelete: (@MainActor () -> Bool)?
    var isSelectionActive: (@MainActor () -> Bool)?
    var onSelectAllRows: (@MainActor () -> Void)?
    var onCancelSelection: (@MainActor () -> Void)?
    var onHoverRowChanged: (@MainActor (Int?) -> Void)?
    var onWindowDetaching: (@MainActor () -> Void)?
    /// 按下时先不处理、等松开再算的点按(拖走就不算):「单击就播放」的单击,和点在已选中的几首之一上的单击。
    var shouldDeferClick: (@MainActor (Int, NSEvent.ModifierFlags, Int) -> Bool)?
    /// 从这一行拖出去的歌(`SongDragPayload`);nil 时这一行拖不动。
    var dragSongIDs: (@MainActor (Int) -> [String]?)?
    var isLiveScrolling = false {
        didSet {
            if isLiveScrolling { clearHoverForScroll() }
        }
    }

    private var hoverTrackingArea: NSTrackingArea?
    private var mouseDownEvent: NSEvent?
    private var mouseDownRow: Int?
    private var pendingClick: (row: Int, modifiers: NSEvent.ModifierFlags, clickCount: Int, onOrdinal: Bool)?
    private var dragStarted = false
    private(set) var hoveredRow: Int?
    var focusedRow: Int?

    override class var isCompatibleWithResponsiveScrolling: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, window != nil {
            onWindowDetaching?()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(selectAll(_:)) {
            return numberOfRows > 0
        }
        return super.validateUserInterfaceItem(item)
    }

    override func selectAll(_ sender: Any?) {
        guard numberOfRows > 0 else { return }
        onSelectAllRows?()
    }

    override func cancelOperation(_ sender: Any?) {
        onCancelSelection?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self,
           event.type == .keyDown,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "a",
           numberOfRows > 0 {
            onSelectAllRows?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func clearHoverForScroll() {
        guard hoveredRow != nil else { return }
        hoveredRow = nil
        onHoverRowChanged?(nil)
    }

    override func prepareContent(in rect: NSRect) {
        super.prepareContent(in: rect)
        let nsRange = rows(in: rect)
        if nsRange.location != NSNotFound, nsRange.length > 0 {
            onPreparedRange?(nsRange.location..<(nsRange.location + nsRange.length))
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard !isLiveScrolling else { return }
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        let next = row >= 0 ? row : nil
        if next != hoveredRow {
            hoveredRow = next
            onHoverRowChanged?(next)
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if hoveredRow != nil {
            hoveredRow = nil
            onHoverRowChanged?(nil)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            if let contextMenu = self.menu(for: event) {
                NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
            }
            return
        }
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        let clicked = self.row(at: point)
        guard clicked >= 0 else {
            onClickEmptyArea?()
            super.mouseDown(with: event)
            return
        }
        focusedRow = clicked
        let column = self.column(at: point)
        let onOrdinal = column >= 0 && column < tableColumns.count
            && tableColumns[column].identifier == MacSongNativeColumnID.ordinal
        mouseDownEvent = event
        mouseDownRow = clicked
        dragStarted = false
        if !onOrdinal, shouldDeferClick?(clicked, event.modifierFlags, event.clickCount) == true {
            pendingClick = (clicked, event.modifierFlags, event.clickCount, onOrdinal)
        } else {
            pendingClick = nil
            onClickRow?(clicked, event.modifierFlags, event.clickCount, onOrdinal)
        }
    }

    static func validatedDragPayload(songIDs: [String]?) -> (ids: [String], payload: String)? {
        guard let ids = songIDs, !ids.isEmpty, ids.count <= SongDragPayload.maxSongs,
              let payload = SongDragPayload.encode(ids) else { return nil }
        return (ids, payload)
    }

    /// 按住一行拖开几个点:把这一行(或选中的几首)拖出去,放到侧栏歌单或在歌单里调先后。
    override func mouseDragged(with event: NSEvent) {
        guard !dragStarted, let down = mouseDownEvent, let row = mouseDownRow else {
            super.mouseDragged(with: event)
            return
        }
        let start = convert(down.locationInWindow, from: nil)
        let now = convert(event.locationInWindow, from: nil)
        let dx = now.x - start.x, dy = now.y - start.y
        guard (dx * dx + dy * dy).squareRoot() >= 4,
              let validated = Self.validatedDragPayload(songIDs: dragSongIDs?(row)) else { return }
        let ids = validated.ids
        let payload = validated.payload
        dragStarted = true
        pendingClick = nil
        setDraggingSourceOperationMask(.copy, forLocal: true)
        setDraggingSourceOperationMask([], forLocal: false)
        let item = NSDraggingItem(pasteboardWriter: payload as NSString)
        let image = dragImage(count: ids.count)
        item.setDraggingFrame(NSRect(origin: NSPoint(x: start.x - 12, y: start.y - image.size.height / 2), size: image.size), contents: image)
        beginDraggingSession(with: [item], event: down, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            mouseDownEvent = nil
            mouseDownRow = nil
            pendingClick = nil
        }
        if !dragStarted, let click = pendingClick {
            onClickRow?(click.row, click.modifiers, click.clickCount, click.onOrdinal)
        }
    }

    /// 拖动时跟着指针的那一小块:音符加几首。
    private func dragImage(count: Int) -> NSImage {
        let text = String(format: String(localized: "carplay_playlist_song_count_format"), count) as NSString
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let textSize = text.size(withAttributes: [.font: font])
        let size = NSSize(width: ceil(textSize.width) + 40, height: 26)
        let scale = window?.backingScaleFactor ?? 2
        let image = NSImage(size: size)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return image }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let rect = NSRect(origin: .zero, size: size)
            NSColor.windowBackgroundColor.withAlphaComponent(0.92).setFill()
            NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
            let symbol = NSImage(systemSymbolName: count > 1 ? "music.note.list" : "music.note", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
            symbol?.draw(in: NSRect(x: 10, y: (rect.height - 13) / 2, width: 13, height: 13))
            text.draw(at: NSPoint(x: 28, y: (rect.height - textSize.height) / 2),
                      withAttributes: [.font: font, .foregroundColor: NSColor.labelColor])
        }
        NSGraphicsContext.restoreGraphicsState()
        image.addRepresentation(rep)
        return image
    }

    private func revealRowEnsuringUnobscured(_ row: Int) {
        scrollRowToVisible(row)
        guard let sv = enclosingScrollView else { return }
        let rowRect = rect(ofRow: row)
        let headerHeight = headerView?.frame.height ?? 0
        let clipBounds = sv.contentView.bounds
        let visibleTop = clipBounds.minY + headerHeight + sv.contentInsets.top
        let visibleBottom = clipBounds.maxY - sv.contentInsets.bottom
        var nextY: CGFloat?
        if rowRect.minY < visibleTop {
            nextY = rowRect.minY - headerHeight - sv.contentInsets.top
        } else if visibleBottom > visibleTop, rowRect.maxY > visibleBottom {
            nextY = rowRect.maxY + sv.contentInsets.bottom - clipBounds.height
        }
        if let nextY {
            let minOriginY = -(headerHeight + sv.contentInsets.top)
            sv.contentView.setBoundsOrigin(NSPoint(x: clipBounds.minX, y: max(minOriginY, nextY)))
            sv.reflectScrolledClipView(sv.contentView)
        }
    }

    static func nextRowForDownArrow(previous: Int?, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(count - 1, max(0, (previous ?? -1) + 1))
    }

    static func nextRowForUpArrow(previous: Int?, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(count - 1, max(0, (previous ?? 1) - 1))
    }

    static func nextRowForHome(count: Int) -> Int {
        0
    }

    static func nextRowForEnd(count: Int) -> Int {
        max(0, count - 1)
    }

    override func keyDown(with event: NSEvent) {
        let count = numberOfRows
        guard count > 0 else { super.keyDown(with: event); return }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "a" {
            onSelectAllRows?()
            return
        }
        switch event.keyCode {
        case 125: // Down arrow
            let previous = focusedRow
            let next = Self.nextRowForDownArrow(previous: previous, count: count)
            focusedRow = next
            revealRowEnsuringUnobscured(next)
            onKeyNavigateRow?(previous, next, event.modifierFlags)
        case 126: // Up arrow
            let previous = focusedRow
            let next = Self.nextRowForUpArrow(previous: previous, count: count)
            focusedRow = next
            revealRowEnsuringUnobscured(next)
            onKeyNavigateRow?(previous, next, event.modifierFlags)
        case 115: // Home
            let previous = focusedRow
            let next = Self.nextRowForHome(count: count)
            focusedRow = next
            revealRowEnsuringUnobscured(next)
            onKeyNavigateRow?(previous, next, event.modifierFlags)
        case 119: // End
            let previous = focusedRow
            let next = Self.nextRowForEnd(count: count)
            focusedRow = next
            revealRowEnsuringUnobscured(next)
            onKeyNavigateRow?(previous, next, event.modifierFlags)
        case 51, 117: // Delete / Forward Delete
            if onKeyDelete?() != true {
                super.keyDown(with: event)
            }
        case 53: // Escape
            onCancelSelection?()
        case 49: // Space
            if let focusedRow, (0..<count).contains(focusedRow) {
                onKeyActivateRow?(focusedRow, true)
            } else {
                super.keyDown(with: event)
            }
        case 36, 76: // Return / Enter
            if let focusedRow, (0..<count).contains(focusedRow) {
                onKeyActivateRow?(focusedRow, false)
            } else {
                super.keyDown(with: event)
            }
        default:
            super.keyDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let clicked = self.row(at: point)
        guard clicked >= 0 else { return nil }
        return onBuildMenuForRow?(clicked)
    }
}

extension MacSongNativeTableView.Coordinator {
    @discardableResult
    func syncHeaderAndColumnsIfNeeded(tableView: MacSongNativeTableNSView) -> Bool {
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

    func syncColumnWidthsOnly(tableView: MacSongNativeTableNSView, activeColumns: [MacSongsColumn]) {
        isSyncingColumns = true
        defer { isSyncingColumns = false }
        for column in activeColumns {
            guard let tc = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(column.rawValue)) else { continue }
            let desired = config.columnWidths[column] ?? column.defaultWidth
            if abs(tc.width - desired) > 0.5 { tc.width = desired }
        }
    }

    func layoutCompactColumnWidths() {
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

    func scheduleDebouncedColumnWidthSave() {
        hasUnsavedColumnWidths = true
        columnWidthSaveTask?.cancel()
        let delay = Self.columnWidthSaveDebounce
        columnWidthSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.flushPendingColumnWidthSave()
        }
    }

    func flushPendingColumnWidthSave() {
        columnWidthSaveTask?.cancel()
        columnWidthSaveTask = nil
        guard hasUnsavedColumnWidths else { return }
        hasUnsavedColumnWidths = false
        config.tableLayout.saveWidths()
    }

    func handleKeyDelete() -> Bool {
        if let onDeleteSelection = config.onDeleteSelection, onDeleteSelection() {
            return true
        }
        if config.selection.availableBatchCommands.contains(.removeFromPlaylist) {
            config.selection.performBatchCommand(.removeFromPlaylist)
            return true
        }
        if !config.selection.isActive,
           let row = tableView?.focusedRow,
           (0..<config.rowCount).contains(row),
           let song = config.cachedSongAt(row) ?? config.songAt(row) {
            config.selection.activate(seed: song.id)
            refreshVisibleRowSelectionStates()
            return true
        }
        return false
    }

    func textAlignment(for column: MacSongsColumn) -> NSTextAlignment {
        switch column.alignment {
        case .trailing: .right
        case .center: .center
        default: .left
        }
    }
}

extension MacSongLinkTextCellView {
    func configure(
        segments: [Segment],
        separator: String = " · ",
        font: NSFont,
        help: String?
    ) {
        self.segments = segments
        self.separatorText = separator
        self.displayFont = font
        self.helpText = help
        if let hovered = hoveredSegmentIndex, hovered >= segments.count || segments[hovered].onOpen == nil {
            hoveredSegmentIndex = nil
        }

        while extraButtons.count < max(0, segments.count - 1) {
            let btn = NSButton()
            configureChipButton(btn, tag: extraButtons.count + 1)
            extraButtons.append(btn)
            addSubview(btn)
        }
        while separatorFields.count < max(0, segments.count - 1) {
            let field = NSTextField(labelWithString: separator)
            field.lineBreakMode = .byClipping
            separatorFields.append(field)
            addSubview(field)
        }

        measuredSegmentWidths = segments.map { Self.measuredWidth(for: $0.title, font: font) }
        measuredSeparatorWidth = segments.count > 1 ? Self.measuredWidth(for: separator, font: font, extra: 0) : 0

        let allButtons = [primaryButton] + extraButtons
        for (index, btn) in allButtons.enumerated() {
            guard index < segments.count else {
                btn.isHidden = true
                continue
            }
            let seg = segments[index]
            let interactive = seg.onOpen != nil
            btn.isHidden = false
            btn.tag = index
            btn.toolTip = interactive ? help : nil
            btn.setAccessibilityLabel(seg.title)
            btn.setAccessibilityHelp(interactive ? help : nil)
            btn.setAccessibilityIdentifier(seg.accessibilityIdentifier)
            applyAttributedTitle(to: btn, segmentIndex: index)
        }

        for (index, sep) in separatorFields.enumerated() {
            guard index < max(0, segments.count - 1) else {
                sep.isHidden = true
                continue
            }
            sep.isHidden = false
            sep.stringValue = separator
            sep.font = font
            sep.textColor = NSColor(PMColor.textFaint)
        }

        needsLayout = true
    }

    func button(at index: Int) -> NSButton? {
        guard index >= 0, index < segments.count else { return nil }
        return index == 0 ? primaryButton : extraButtons[index - 1]
    }

    func applyAttributedTitle(to btn: NSButton, segmentIndex: Int) {
        guard segmentIndex < segments.count else { return }
        let seg = segments[segmentIndex]
        let hovered = seg.onOpen != nil && hoveredSegmentIndex == segmentIndex
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = .left
        var attrs: [NSAttributedString.Key: Any] = [
            .font: displayFont,
            .foregroundColor: NSColor(hovered ? PMColor.text : PMColor.textMuted),
            .paragraphStyle: style,
        ]
        if hovered {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        btn.attributedTitle = NSAttributedString(string: seg.title, attributes: attrs)
    }

    func hitTestSegmentButton(_ point: NSPoint) -> NSView? {
        guard !Self.hasBypassModifiers(modifierFlagsProvider()) else { return nil }
        let local = convert(point, from: superview)
        for index in segments.indices {
            guard segments[index].onOpen != nil,
                  let btn = button(at: index),
                  !btn.isHidden,
                  btn.frame.contains(local) else { continue }
            return btn
        }
        return nil
    }

    func rebuildSegmentTrackingAreas() {
        for area in segmentTrackingAreas { removeTrackingArea(area) }
        segmentTrackingAreas.removeAll(keepingCapacity: true)
        for index in segments.indices where segments[index].onOpen != nil {
            guard let btn = button(at: index), !btn.isHidden, btn.frame.width > 0 else { continue }
            let area = NSTrackingArea(
                rect: btn.frame,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .cursorUpdate],
                owner: self,
                userInfo: ["segment": index]
            )
            addTrackingArea(area)
            segmentTrackingAreas.append(area)
        }
    }

    func updateSegmentCursor(with event: NSEvent) -> Bool {
        guard !Self.hasBypassModifiers(modifierFlagsProvider()),
              let index = (event.trackingArea?.userInfo?["segment"] as? Int) ?? hoveredSegmentIndex,
              index < segments.count,
              segments[index].onOpen != nil else { return false }
        NSCursor.pointingHand.set()
        return true
    }

    func handleSegmentMouseEntered(with event: NSEvent) {
        guard !Self.hasBypassModifiers(modifierFlagsProvider()),
              let index = event.trackingArea?.userInfo?["segment"] as? Int,
              index >= 0, index < segments.count,
              segments[index].onOpen != nil else { return }
        let previous = hoveredSegmentIndex
        hoveredSegmentIndex = index
        if let prev = previous, prev != index, let prevBtn = button(at: prev) {
            applyAttributedTitle(to: prevBtn, segmentIndex: prev)
        }
        if let btn = button(at: index) {
            applyAttributedTitle(to: btn, segmentIndex: index)
        }
        NSCursor.pointingHand.set()
    }

    func handleSegmentMouseExited(with event: NSEvent) {
        let exited = event.trackingArea?.userInfo?["segment"] as? Int
        guard let current = hoveredSegmentIndex, exited == nil || exited == current else { return }
        hoveredSegmentIndex = nil
        if let btn = button(at: current) {
            applyAttributedTitle(to: btn, segmentIndex: current)
        }
        NSCursor.arrow.set()
    }

    func layoutSegments() {
        let height: CGFloat = 18
        let y = (bounds.height - height) / 2
        var x: CGFloat = 0
        var framesChanged = false

        for index in segments.indices {
            guard let btn = button(at: index) else { continue }
            if index > 0, index - 1 < separatorFields.count {
                let sep = separatorFields[index - 1]
                if bounds.width - x <= measuredSeparatorWidth + 8 {
                    sep.isHidden = true
                    btn.isHidden = true
                    continue
                }
                sep.isHidden = false
                let sepFrame = NSRect(x: x, y: y, width: measuredSeparatorWidth, height: height)
                if sep.frame != sepFrame { sep.frame = sepFrame }
                x += measuredSeparatorWidth
            }
            let remaining = max(0, bounds.width - x)
            if remaining <= 0 && index > 0 {
                btn.isHidden = true
                continue
            }
            btn.isHidden = false
            let desired = index < measuredSegmentWidths.count ? measuredSegmentWidths[index] : 0
            let width = min(remaining, desired)
            let nextFrame = NSRect(x: x, y: y, width: width, height: height)
            if btn.frame != nextFrame {
                btn.frame = nextFrame
                framesChanged = true
            }
            x += width
        }
        if framesChanged {
            rebuildSegmentTrackingAreas()
        }
    }
}
#endif
