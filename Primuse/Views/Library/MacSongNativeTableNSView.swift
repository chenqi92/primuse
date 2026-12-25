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
    var isSelectionActive: (@MainActor () -> Bool)?
    var onSelectAllRows: (@MainActor () -> Void)?
    var onCancelSelection: (@MainActor () -> Void)?
    var onHoverRowChanged: (@MainActor (Int?) -> Void)?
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
              let ids = dragSongIDs?(row), let payload = SongDragPayload.encode(ids) else { return }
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
        case 53: // Escape
            onCancelSelection?()
        case 49: // Space
            if let focusedRow, (0..<count).contains(focusedRow) {
                onKeyActivateRow?(focusedRow, true)
            }
        case 36, 76: // Return / Enter
            if let focusedRow, (0..<count).contains(focusedRow) {
                onKeyActivateRow?(focusedRow, false)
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
#endif
