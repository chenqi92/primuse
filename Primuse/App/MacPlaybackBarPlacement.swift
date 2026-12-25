#if os(macOS)
import AppKit
import SwiftUI
import PrimuseKit

enum MacPlaybackBarMode: Int {
    case docked, floating, desktopLyrics, hidden

    var isInWindow: Bool { self == .docked || self == .floating }
    var isPersistable: Bool { self != .desktopLyrics }
    var windowInset: CGFloat { self == .floating ? 10 : 0 }

    var menuTitle: String {
        switch self {
        case .docked: String(localized: "playback_bar_dock")
        case .floating: String(localized: "playback_bar_float")
        case .desktopLyrics: String(localized: "desktop_lyrics_title")
        case .hidden: String(localized: "playback_bar_hide")
        }
    }
}

enum MacPlaybackBarDrop {
    struct Preview: Equatable {
        let mode: MacPlaybackBarMode
        let bottomInset: CGFloat
    }

    static func preview(
        at point: CGPoint,
        from start: CGPoint,
        mode: MacPlaybackBarMode,
        window: CGRect,
        screens: [CGRect]
    ) -> Preview {
        let depth = mode.windowInset + point.y - start.y
        let dragInset = min(max(depth, 0), max(window.height - PMSize.bottomBar - 12, 0))
        if !window.insetBy(dx: -18, dy: -18).contains(point),
           screens.contains(where: { $0.contains(point) }) {
            return Preview(mode: .desktopLyrics, bottomInset: dragInset)
        }
        let snapDepth: CGFloat = mode == .floating ? 6 : 18
        if depth <= snapDepth { return Preview(mode: .docked, bottomInset: 0) }
        return Preview(mode: .floating, bottomInset: dragInset)
    }

    static func canReattach(at point: CGPoint, in window: CGRect) -> Bool {
        window.contains(point) && point.y <= window.minY + PMSize.bottomBar
    }

    static func screenFrame(size: CGSize, at point: CGPoint, in screen: CGRect) -> CGRect {
        let width = min(size.width, screen.width)
        let height = min(size.height, screen.height)
        return CGRect(
            x: min(max(point.x - width / 2, screen.minX), screen.maxX - width),
            y: min(max(point.y - height / 2, screen.minY), screen.maxY - height),
            width: width,
            height: height
        )
    }

    @MainActor static func contentFrame(of window: NSWindow) -> CGRect {
        guard let content = window.contentView else { return window.frame }
        return window.convertToScreen(content.convert(content.bounds, to: nil))
    }
}

@MainActor
@Observable
final class MacPlaybackBarPlacement {
    private(set) var mode: MacPlaybackBarMode
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var lastInWindowMode: MacPlaybackBarMode
    @ObservationIgnored private weak var desktopLyrics: DesktopLyricsWindowController?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let restored = Self.persistedMode(in: defaults)
        self.mode = restored
        self.lastInWindowMode = restored.isInWindow ? restored : .docked
    }
}

extension MacPlaybackBarPlacement {
    static let shared = MacPlaybackBarPlacement()
    static let modeKey = "macPlaybackBarMode"

    /// 持久化窗口内放置方式（`.docked`/`.floating`/`.hidden`）。
    /// 临时拆离到桌面歌词（`.desktopLyrics`）不落盘，缺失或非法值默认 `.docked`。
    static func persistedMode(in defaults: UserDefaults = .standard) -> MacPlaybackBarMode {
        guard let raw = defaults.object(forKey: modeKey) as? Int,
              let parsed = MacPlaybackBarMode(rawValue: raw),
              parsed.isPersistable else {
            return .docked
        }
        return parsed
    }

    func set(
        _ newMode: MacPlaybackBarMode,
        from window: NSWindow? = nil,
        at point: NSPoint? = nil,
        desktopLyricsController: DesktopLyricsWindowController? = nil
    ) {
        guard newMode != mode else { return }
        if newMode == .desktopLyrics {
            guard let window,
                  let controller = desktopLyricsController ?? PrimuseAppDelegate.shared?.desktopLyrics else { return }
            if mode.isInWindow { lastInWindowMode = mode }
            desktopLyrics = controller
            controller.detachPlaybackBar(from: window, at: point)
        } else if mode == .desktopLyrics {
            desktopLyrics?.reattachPlaybackBar()
            desktopLyrics = nil
        }
        if newMode.isInWindow { lastInWindowMode = newMode }
        if newMode.isPersistable {
            defaults.set(newMode.rawValue, forKey: Self.modeKey)
        }
        pmWithAnimation(.panel) { mode = newMode }
    }

    func desktopLyricsDidClose() {
        guard mode == .desktopLyrics else { return }
        desktopLyrics = nil
        let restored = lastInWindowMode.isInWindow ? lastInWindowMode : .docked
        defaults.set(restored.rawValue, forKey: Self.modeKey)
        pmWithAnimation(.panel) { mode = restored }
    }

    func reloadFromDefaults() {
        guard mode != .desktopLyrics else { return }
        let restored = Self.persistedMode(in: defaults)
        if restored.isInWindow { lastInWindowMode = restored }
        if mode != restored {
            mode = restored
        }
    }
}

final class MacPlaybackBarDragHandleView: NSView {
    var onPreview: (MacPlaybackBarDrop.Preview?) -> Void = { _ in }
    private var start: (point: CGPoint, mode: MacPlaybackBarMode)?
    private var didDrag = false
    private var previewPanel: NSPanel?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let title = String(localized: "playback_bar_position")
        toolTip = title
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidResignActive(_:)),
            name: NSApplication.didResignActiveNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        window.makeFirstResponder(self)
        start = (window.convertPoint(toScreen: event.locationInWindow), MacPlaybackBarPlacement.shared.mode)
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let start else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        guard didDrag || hypot(point.x - start.point.x, point.y - start.point.y) >= 5 else { return }
        didDrag = true
        let preview = drop(at: point, from: start, in: window)
        onPreview(preview)
        updatePreviewPanel(at: preview.mode == .desktopLyrics ? point : nil)
    }

    override func mouseUp(with event: NSEvent) {
        guard let window, let start else { return }
        let dragged = didDrag
        let point = window.convertPoint(toScreen: event.locationInWindow)
        cancelDrag()
        if dragged {
            MacPlaybackBarPlacement.shared.set(drop(at: point, from: start, in: window).mode, from: window, at: point)
        } else if bounds.contains(convert(event.locationInWindow, from: nil)) {
            showMenu()
        }
    }

    func handlesDragCancellation(_ event: NSEvent) -> Bool {
        start != nil && event.keyCode == 53
            && event.modifierFlags.intersection([.command, .control, .option]).isEmpty
    }

    override func keyDown(with event: NSEvent) {
        guard handlesDragCancellation(event) else {
            super.keyDown(with: event)
            return
        }
        cancelDrag()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            start = nil
            previewPanel?.orderOut(nil)
            previewPanel = nil
        }
    }

    override func accessibilityPerformPress() -> Bool {
        showMenu()
        return true
    }

    @objc private func appDidResignActive(_ notification: Notification) {
        cancelDrag()
    }

    private func cancelDrag() {
        guard start != nil else { return }
        start = nil
        didDrag = false
        previewPanel?.orderOut(nil)
        previewPanel = nil
        onPreview(nil)
    }

    private func drop(at point: CGPoint, from start: (point: CGPoint, mode: MacPlaybackBarMode), in window: NSWindow)
        -> MacPlaybackBarDrop.Preview {
        MacPlaybackBarDrop.preview(
            at: point, from: start.point, mode: start.mode,
            window: MacPlaybackBarDrop.contentFrame(of: window), screens: NSScreen.screens.map(\.visibleFrame)
        )
    }

    private func showMenu() {
        let menu = NSMenu()
        let current = MacPlaybackBarPlacement.shared.mode
        for mode in [MacPlaybackBarMode.docked, .floating, .desktopLyrics, .hidden] {
            let item = NSMenuItem(title: mode.menuTitle, action: #selector(selectMode(_:)), keyEquivalent: "")
            item.target = self
            item.tag = mode.rawValue
            item.state = current == mode ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY), in: self)
    }

    @objc private func selectMode(_ item: NSMenuItem) {
        guard let mode = MacPlaybackBarMode(rawValue: item.tag) else { return }
        MacPlaybackBarPlacement.shared.set(mode, from: window)
    }

    private func updatePreviewPanel(at point: CGPoint?) {
        guard let point, let screen = NSScreen.screens.first(where: { $0.visibleFrame.contains(point) }) else {
            previewPanel?.orderOut(nil)
            return
        }
        let frame = MacPlaybackBarDrop.screenFrame(size: CGSize(width: 190, height: 44), at: point, in: screen.visibleFrame)
        if let previewPanel {
            previewPanel.setFrame(frame, display: true)
            if !previewPanel.isVisible { previewPanel.orderFrontRegardless() }
            return
        }
        let panel = NSPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView:
            Label("desktop_lyrics_title", systemImage: "captions.bubble.fill")
                .font(.callout.weight(.semibold))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.regularMaterial, in: Capsule())
        )
        previewPanel = panel
        panel.orderFrontRegardless()
    }
}
#endif
