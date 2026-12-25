#if os(macOS)
import AppKit
import SwiftUI
import PrimuseKit

struct PMWindowDragRegion: NSViewRepresentable {
    var allowsDoubleClickAction: Bool = true

    func makeNSView(context: Context) -> NSView {
        PMWindowDragRegionView(allowsDoubleClickAction: allowsDoubleClickAction)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? PMWindowDragRegionView)?.allowsDoubleClickAction = allowsDoubleClickAction
    }
}

final class PMWindowDragRegionView: NSView {
    var allowsDoubleClickAction: Bool

    init(allowsDoubleClickAction: Bool = true) {
        self.allowsDoubleClickAction = allowsDoubleClickAction
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }

        // `performDrag(with:)` consumes the mouse-down sequence. In a normal
        // AppKit title bar the second click is intercepted first and toggles
        // the window's zoomed state, but our custom drag region previously
        // sent both clicks straight into dragging. Restore native double-click
        // behaviour only when allowed and supported by the window's style mask.
        if event.clickCount == 2 {
            guard allowsDoubleClickAction,
                  PMWindowZoomController.canPerformTitleBarDoubleClick(on: window) else { return }
            PMWindowZoomController.performTitleBarDoubleClick(on: window)
        } else {
            window.performDrag(with: event)
        }
    }
}

/// Deterministic fill/restore handling for hidden-titlebar windows.
///
/// AppKit's `performZoom(_:)` depends on the hidden standard zoom button and
/// `zoom(_:)` can decide that the current content size is already ideal, both
/// of which make a title-bar double-click appear to do nothing. Keep the last
/// regular frame per live window and toggle against the screen's visible frame
/// directly instead.
@MainActor
enum PMWindowZoomController {
    private static let regularFrames = NSMapTable<NSWindow, NSValue>.weakToStrongObjects()

    static func canPerformTitleBarDoubleClick(on window: NSWindow) -> Bool {
        let preference = UserDefaults.standard.persistentDomain(
            forName: UserDefaults.globalDomain
        )?["AppleActionOnDoubleClick"] as? String
        return canPerformTitleBarDoubleClick(
            on: window,
            action: MacTitleBarDoubleClickAction.resolved(preferenceValue: preference)
        )
    }

    static func canPerformTitleBarDoubleClick(
        on window: NSWindow,
        action: MacTitleBarDoubleClickAction
    ) -> Bool {
        switch action {
        case .zoom:
            return window.styleMask.contains(.resizable)
        case .minimize:
            return window.styleMask.contains(.miniaturizable)
        case .none:
            return false
        }
    }

    static func toggle(_ window: NSWindow) {
        // Non-resizable panels (e.g. fixed-width borderless mini player) must
        // never be stretched via `setFrame`, which ignores `minSize`/`maxSize`.
        guard window.styleMask.contains(.resizable) else { return }
        guard let screen = window.screen ?? NSScreen.main else {
            window.zoom(nil)
            return
        }

        let visibleFrame = screen.visibleFrame
        // 开了「减少动态效果」就直接就位, 不做窗口缩放动画。
        let animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if approximatelyEqual(window.frame, visibleFrame) {
            let regularFrame = regularFrames.object(forKey: window)?.rectValue
                ?? defaultRegularFrame(for: window, in: visibleFrame)
            regularFrames.setObject(NSValue(rect: regularFrame), forKey: window)
            window.setFrame(window.constrainFrameRect(regularFrame, to: screen),
                            display: true, animate: animates)
        } else {
            regularFrames.setObject(NSValue(rect: window.frame), forKey: window)
            window.setFrame(visibleFrame, display: true, animate: animates)
        }
    }

    private static func approximatelyEqual(_ lhs: NSRect, _ rhs: NSRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= 2
            && abs(lhs.minY - rhs.minY) <= 2
            && abs(lhs.width - rhs.width) <= 2
            && abs(lhs.height - rhs.height) <= 2
    }

    private static func defaultRegularFrame(for window: NSWindow, in visibleFrame: NSRect) -> NSRect {
        let width = max(window.minSize.width, min(1280, visibleFrame.width * 0.85))
        let height = max(window.minSize.height, min(820, visibleFrame.height * 0.85))
        return NSRect(
            x: visibleFrame.midX - width / 2,
            y: visibleFrame.midY - height / 2,
            width: width,
            height: height
        )
    }
}
#endif
