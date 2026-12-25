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

/// Non-draggable hit region inside custom title-bar controls (e.g. `PMTitleBar.searchBox`).
/// Returns `mouseDownCanMoveWindow == false` without mutating window-wide `NSWindow.isMovable`.
struct PMWindowMoveSuppression: NSViewRepresentable {
    var isActive: Bool = true

    func makeNSView(context: Context) -> PMWindowMoveSuppressionView {
        PMWindowMoveSuppressionView(frame: .zero)
    }

    func updateNSView(_ nsView: PMWindowMoveSuppressionView, context: Context) {}
}

final class PMWindowMoveSuppressionView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
}

/// Resolves the hosting `NSWindow` via `viewDidMoveToWindow()` and deduplicates notifications
/// so SwiftUI view updates do not re-fire `onResolve` when the window reference is unchanged.
struct PMWindowResolver: NSViewRepresentable {
    var onResolve: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ResolverNSView {
        let view = ResolverNSView(frame: .zero)
        view.onResolve = onResolve
        return view
    }

    func updateNSView(_ nsView: ResolverNSView, context: Context) {
        nsView.onResolve = onResolve
        nsView.reportWindowIfNeeded()
    }

    final class ResolverNSView: NSView {
        var onResolve: ((NSWindow?) -> Void)?
        private weak var lastReportedWindow: NSWindow?
        private var hasReported = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reportWindowIfNeeded()
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        func reportWindowIfNeeded() {
            let current = window
            guard !hasReported || lastReportedWindow !== current else { return }
            hasReported = true
            lastReportedWindow = current
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.onResolve?(self.window)
                }
            }
        }
    }
}

/// Installs an `NSPanGestureRecognizer` on the enclosing horizontal `NSScrollView` for
/// click-drag scrolling and cleanly removes it in `dismantleNSView`.
struct PMHorizontalDragScroll: NSViewRepresentable {
    func makeNSView(context: Context) -> ProbeView {
        let v = ProbeView(frame: .zero)
        v.onAttach = { [weak coordinator = context.coordinator] probe in
            if let coordinator { attach(to: probe, coordinator: coordinator) }
        }
        return v
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        if context.coordinator.scrollView == nil {
            attach(to: nsView, coordinator: context.coordinator)
        }
    }

    static func dismantleNSView(_ nsView: ProbeView, coordinator: Coordinator) {
        nsView.onAttach = nil
        coordinator.detach()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class ProbeView: NSView {
        var onAttach: ((NSView) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    if let self { self.onAttach?(self) }
                }
            }
        }
    }

    nonisolated(unsafe) static var installedKey: UInt8 = 0

    func attach(to view: NSView, coordinator: Coordinator) {
        guard coordinator.scrollView == nil,
              let sv = PMNSScrollerHider.nearestTargetScrollView(from: view, allowEnclosingFallback: false),
              !(sv.documentView is NSTableView) else { return }
        if objc_getAssociatedObject(sv, &Self.installedKey) == nil {
            objc_setAssociatedObject(sv, &Self.installedKey, true, .OBJC_ASSOCIATION_RETAIN)
            let pan = NSPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.handlePan(_:)))
            pan.buttonMask = 0x1
            sv.addGestureRecognizer(pan)
            coordinator.panRecognizer = pan
        }
        coordinator.scrollView = sv
    }

    final class Coordinator: NSObject {
        weak var scrollView: NSScrollView?
        weak var panRecognizer: NSPanGestureRecognizer?

        func detach() {
            if let sv = scrollView {
                if let pan = panRecognizer {
                    sv.removeGestureRecognizer(pan)
                }
                objc_setAssociatedObject(sv, &PMHorizontalDragScroll.installedKey, nil, .OBJC_ASSOCIATION_RETAIN)
            }
            panRecognizer = nil
            scrollView = nil
        }

        @MainActor @objc func handlePan(_ gesture: NSPanGestureRecognizer) {
            guard let sv = scrollView, let doc = sv.documentView else { return }
            let translation = gesture.translation(in: sv)
            let clip = sv.contentView
            var origin = clip.bounds.origin
            origin.x -= translation.x
            let maxX = max(0, doc.frame.width - clip.bounds.width)
            origin.x = min(max(0, origin.x), maxX)
            clip.scroll(to: origin)
            sv.reflectScrolledClipView(clip)
            gesture.setTranslation(.zero, in: sv)
        }
    }
}
#endif
