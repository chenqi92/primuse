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
    var isLiveScrolling = false {
        didSet {
            if isLiveScrolling { clearHoverForScroll() }
        }
    }

    private var hoverTrackingArea: NSTrackingArea?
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
        onClickRow?(clicked, event.modifierFlags, event.clickCount, onOrdinal)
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
            let next = min(count - 1, (previous ?? -1) + 1)
            focusedRow = next
            revealRowEnsuringUnobscured(next)
            onKeyNavigateRow?(previous, next, event.modifierFlags)
        case 126: // Up arrow
            let previous = focusedRow
            let next = max(0, (previous ?? 1) - 1)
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
