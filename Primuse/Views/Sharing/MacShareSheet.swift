#if os(macOS)
import AppKit
import SwiftUI

protocol MacSharingServicePickerControlling: AnyObject {
    var delegate: (any NSSharingServicePickerDelegate)? { get set }
    func show(relativeTo rect: NSRect, of view: NSView, preferredEdge: NSRectEdge)
    func close()
}

extension NSSharingServicePicker: MacSharingServicePickerControlling {}

struct MacShareSheetAnchor {
    let view: NSView
    let rect: NSRect
    let sourceWindow: NSWindow?
}

/// macOS 系统分享面板容器：挂在真实可见的 `NSView` 宿主上，等视图进入窗口后的下一帧
/// 再就近在鼠标位置或窗口中心弹出 `NSSharingServicePicker`，并仅在 delegate 回调
/// `sharingServicePicker(_:didChoose:)`（选中服务或取消）后才关闭 sheet，绝不在展示当帧同步 dismiss。
struct ShareSheet: View {
    let items: [Any]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: PMSpace.s10) {
            Image(systemName: "square.and.arrow.up")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PMColor.textMuted)
            Text("share")
                .font(PMFont.bodyM)
                .foregroundStyle(PMColor.text)
            Spacer(minLength: PMSpace.m)
            Button("cancel") {
                dismiss()
            }
            .buttonStyle(.plain)
            .font(PMFont.bodyM)
            .foregroundStyle(PMColor.textMuted)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, PMSpace.m16)
        .padding(.vertical, PMSpace.m)
        .frame(width: 240, height: 52)
        .background(PMColor.bg)
        .background {
            MacShareSheetPresenter(items: items) {
                dismiss()
            }
        }
    }
}

@MainActor
final class MacShareSheetCoordinator: NSObject, NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    private let items: [Any]
    private var onDismiss: () -> Void
    private let pickerFactory: ([Any]) -> any MacSharingServicePickerControlling
    private let mouseLocationProvider: () -> NSPoint
    private let schedulePresent: (@escaping @MainActor () -> Void) -> Void

    private(set) var hasScheduledPresentation = false
    private(set) var hasPresented = false
    private(set) var didDismiss = false
    private(set) var activePicker: (any MacSharingServicePickerControlling)?
    private(set) weak var sourceWindow: NSWindow?

    init(
        items: [Any],
        onDismiss: @escaping () -> Void,
        pickerFactory: @escaping ([Any]) -> any MacSharingServicePickerControlling = {
            NSSharingServicePicker(items: $0)
        },
        mouseLocationProvider: @escaping () -> NSPoint = { NSEvent.mouseLocation },
        schedulePresent: @escaping (@escaping @MainActor () -> Void) -> Void = { block in
            DispatchQueue.main.async(execute: block)
        }
    ) {
        self.items = items
        self.onDismiss = onDismiss
        self.pickerFactory = pickerFactory
        self.mouseLocationProvider = mouseLocationProvider
        self.schedulePresent = schedulePresent
        super.init()
    }

    func updateOnDismiss(_ onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
    }

    func presentIfNeeded(from anchorView: NSView) {
        guard !hasScheduledPresentation, !hasPresented, !didDismiss, anchorView.window != nil else {
            return
        }
        hasScheduledPresentation = true
        schedulePresent { [weak self, weak anchorView] in
            guard let self, !self.hasPresented, !self.didDismiss else { return }
            guard let anchorView, anchorView.window != nil else { return }
            guard !self.items.isEmpty else {
                self.completeDismissal()
                return
            }
            self.hasPresented = true
            let anchor = Self.resolveAnchor(
                for: anchorView,
                mouseScreenLocation: self.mouseLocationProvider()
            )
            self.sourceWindow = anchor.sourceWindow
            let picker = self.pickerFactory(self.items)
            picker.delegate = self
            self.activePicker = picker
            picker.show(relativeTo: anchor.rect, of: anchor.view, preferredEdge: .minY)
        }
    }

    func cancelIfNeeded() {
        let picker = activePicker
        activePicker = nil
        didDismiss = true
        picker?.delegate = nil
        picker?.close()
    }

    private func completeDismissal() {
        guard !didDismiss else { return }
        didDismiss = true
        activePicker = nil
        onDismiss()
    }

    /// 优先锚定在父窗口内容区（无父窗口时用宿主可见视图），并在窗口内优先贴近当前鼠标点，
    /// 否则落在目标视图中心，避免 `.zero` 左下角错位或随 sheet 提前销毁。
    static func resolveAnchor(
        for anchorView: NSView,
        mouseScreenLocation: NSPoint
    ) -> MacShareSheetAnchor {
        let hostWindow = anchorView.window
        let parentWindow = hostWindow?.sheetParent
        let targetWindow = parentWindow ?? hostWindow
        let targetView: NSView
        if let contentView = targetWindow?.contentView, !contentView.bounds.isEmpty {
            targetView = contentView
        } else {
            targetView = anchorView
        }
        let rect = anchorRect(in: targetView, mouseScreenLocation: mouseScreenLocation)
        return MacShareSheetAnchor(view: targetView, rect: rect, sourceWindow: targetWindow)
    }

    static func anchorRect(in view: NSView, mouseScreenLocation: NSPoint) -> NSRect {
        let bounds = view.bounds
        guard !bounds.isEmpty else {
            return NSRect(x: 1, y: 1, width: 2, height: 2)
        }
        if let window = view.window {
            let windowPoint = window.convertPoint(fromScreen: mouseScreenLocation)
            let localPoint = view.convert(windowPoint, from: nil)
            if bounds.contains(localPoint) {
                let insetX = min(8, bounds.width / 4)
                let insetY = min(8, bounds.height / 4)
                let clampedX = min(max(localPoint.x, bounds.minX + insetX), bounds.maxX - insetX)
                let clampedY = min(max(localPoint.y, bounds.minY + insetY), bounds.maxY - insetY)
                return NSRect(x: clampedX - 1, y: clampedY - 1, width: 2, height: 2)
            }
        }
        return NSRect(x: bounds.midX - 1, y: bounds.midY - 1, width: 2, height: 2)
    }

    // MARK: - NSSharingServicePickerDelegate

    nonisolated func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        didChoose service: NSSharingService?
    ) {
        MainActor.assumeIsolated {
            completeDismissal()
        }
    }

    nonisolated func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        delegateFor sharingService: NSSharingService
    ) -> (any NSSharingServiceDelegate)? {
        self
    }

    // MARK: - NSSharingServiceDelegate

    func sharingService(
        _ sharingService: NSSharingService,
        sourceWindowForShareItems items: [Any],
        sharingContentScope: UnsafeMutablePointer<NSSharingService.SharingContentScope>
    ) -> NSWindow? {
        sourceWindow
    }
}

private struct MacShareSheetPresenter: NSViewRepresentable {
    let items: [Any]
    let onDismiss: () -> Void

    func makeCoordinator() -> MacShareSheetCoordinator {
        MacShareSheetCoordinator(items: items, onDismiss: onDismiss)
    }

    func makeNSView(context: Context) -> MacShareAnchorNSView {
        let view = MacShareAnchorNSView(frame: NSRect(x: 0, y: 0, width: 240, height: 52))
        let coordinator = context.coordinator
        view.onWindowAttached = { [weak coordinator] attachedView in
            coordinator?.presentIfNeeded(from: attachedView)
        }
        return view
    }

    func updateNSView(_ nsView: MacShareAnchorNSView, context: Context) {
        context.coordinator.updateOnDismiss(onDismiss)
        if nsView.window != nil {
            context.coordinator.presentIfNeeded(from: nsView)
        }
    }

    static func dismantleNSView(_ nsView: MacShareAnchorNSView, coordinator: MacShareSheetCoordinator) {
        nsView.onWindowAttached = nil
        coordinator.cancelIfNeeded()
    }
}

private final class MacShareAnchorNSView: NSView {
    var onWindowAttached: ((NSView) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        onWindowAttached?(self)
    }
}
#endif
