import Foundation
import PrimuseKit

/// Mac 播放器「相似歌曲」浮层(`MacSimilarSongsPopover`)的数据与合并规则(U13)。
/// 不包平台条件,让 iOS 测试目标直接覆盖三态一致性与「目录答不了时走一次占用、仍答不了不显示成没有相似歌」。
enum MacSimilarSongsPopoverRows {
    /// 合并去重后的展示行。`affinity` 统一到 0~1,本地分按 120 软上限折算。
    struct Row: Identifiable, Equatable {
        let song: Song
        let affinity: Double
        var id: String { song.id }
        var score: Int { min(99, max(1, (affinity * 100).rounded().finiteInt(or: 1))) }
    }

    /// 本地特征相似候选(至多 30 首)。歌曲模型不在内存里时在曲库目录特征表上算,答不了才走一次 `.userAction` 占用;
    /// 连占用也等不到时返回 nil(调用方保持加载态,不把答不了当成「没有相似的歌」)。
    @MainActor
    static func localRows(
        for seed: Song,
        in library: MusicLibrary,
        history: PlayHistoryStore = .shared
    ) async -> [Row]? {
        guard let results = await MusicDiscoveryEngine.similarSongsAnswer(
            to: seed,
            in: library,
            history: history,
            limit: 30,
            fallback: .hold(.userAction)
        ) else {
            return nil
        }
        return results.map { result in
            Row(song: result.song, affinity: min(1.0, max(0.0, result.score / 120.0)))
        }
    }

    /// Last.fm 对回曲库用的候选池:歌曲模型不在内存里时流式读目录(`SimilarTrackLibrary.answering`),
    /// 目录答不了才走一次 `.userAction` 占用。
    @MainActor
    static func similarPool(in library: MusicLibrary) async -> SimilarTrackLibrary? {
        await SimilarTrackLibrary.answering(library, fallback: .hold(.userAction))
    }

    /// 合并本地特征相似与 Last.fm 听众重叠候选(同 id 取较高匹配度,同分按标题本地化升序)。
    static func mergedRows(
        localRows: [Row],
        lastFmCandidates: [SimilarTracksCandidate]
    ) -> [Row] {
        var byID: [String: Row] = [:]
        for row in localRows {
            if row.affinity >= (byID[row.song.id]?.affinity ?? -1) {
                byID[row.song.id] = row
            }
        }
        for candidate in lastFmCandidates {
            guard let song = candidate.librarySong else { continue }
            let affinity = min(1.0, max(0.0, candidate.match))
            if affinity >= (byID[song.id]?.affinity ?? -1) {
                byID[song.id] = Row(song: song, affinity: affinity)
            }
        }
        return byID.values.sorted {
            $0.affinity != $1.affinity
                ? $0.affinity > $1.affinity
                : $0.song.title.localizedCompare($1.song.title) == .orderedAscending
        }
    }
}

#if os(macOS)
import AppKit
import SwiftUI

private final class MacCascadingPanelCleanupBox: @unchecked Sendable {
    let panels: [MacCascadingSubmenuPanel]

    init(_ panels: [MacCascadingSubmenuPanel]) {
        self.panels = panels
    }

    @MainActor
    func tearDown() {
        for panel in panels {
            panel.onFittingSizeChange = nil
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.contentViewController = nil
        }
    }
}

private final class MacCascadingMenuResources {
    var localMouseMonitor: Any?
    var localKeyMonitor: Any?
    var resignObserver: NSObjectProtocol?
    var recordsByLevel: [Int: MacCascadingMenuCoordinator.PanelRecord] = [:]
    var pendingTimersByLevel: [Int: DispatchWorkItem] = [:]

    init() {}

    deinit {
        for (_, timer) in pendingTimersByLevel {
            timer.cancel()
        }
        pendingTimersByLevel.removeAll()
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        if !recordsByLevel.isEmpty {
            let panels = recordsByLevel.keys.sorted(by: >).compactMap { recordsByLevel[$0]?.panel }
            recordsByLevel.removeAll()
            let box = MacCascadingPanelCleanupBox(panels)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    box.tearDown()
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        box.tearDown()
                    }
                }
            }
        }
    }
}

/// 管理 Mac 自定义浮层菜单的级联悬停子菜单(支持一级 → 二级 → 三级)。
/// 子菜单使用无边框非激活 `NSPanel` 挂载为父菜单窗口的 `childWindow`,
/// 悬停进入带短暂防抖与斜向移动保护,移到同级普通行或离开菜单区域时自动收起。
@MainActor
@Observable
final class MacCascadingMenuCoordinator {
    var openIDsByLevel: [Int: String] = [:]
    @ObservationIgnored private weak var rootWindow: NSWindow?
    @ObservationIgnored private var onDismissRoot: (() -> Void)?
    @ObservationIgnored private let resources = MacCascadingMenuResources()
    @ObservationIgnored var hoverOpenDelay: TimeInterval = 0.065
    @ObservationIgnored var hoverSwitchDelay: TimeInterval = 0.13
    @ObservationIgnored var hoverCloseDelay: TimeInterval = 0.15

    init(onDismissRoot: (() -> Void)? = nil) {
        self.onDismissRoot = onDismissRoot
    }
}

extension MacCascadingMenuCoordinator {
    enum HorizontalDirection: Equatable {
        case trailing
        case leading
    }

    fileprivate struct PanelRecord {
        let id: String
        let panel: MacCascadingSubmenuPanel
        let direction: HorizontalDirection
        weak var anchorView: NSView?
    }

    func isOpen(id: String, at level: Int) -> Bool {
        openIDsByLevel[level] == id
    }

    var openLevelCount: Int {
        resources.recordsByLevel.count
    }

    var hasInstalledMonitors: Bool {
        resources.localMouseMonitor != nil
            || resources.localKeyMonitor != nil
            || resources.resignObserver != nil
    }

    func submenuPanel(at level: Int) -> NSPanel? {
        resources.recordsByLevel[level]?.panel
    }

    func attachRoot(window: NSWindow?, onDismissRoot: (() -> Void)?) {
        if let window {
            self.rootWindow = window
        }
        if let onDismissRoot {
            self.onDismissRoot = onDismissRoot
        }
    }

    func dismissEntireMenu() {
        closeAll()
        onDismissRoot?()
    }

    func closeAll() {
        for (_, timer) in resources.pendingTimersByLevel {
            timer.cancel()
        }
        resources.pendingTimersByLevel.removeAll()
        closeSubmenus(from: 0)
        uninstallMonitors()
    }

    func closeSubmenus(from startLevel: Int) {
        for level in resources.pendingTimersByLevel.keys where level >= startLevel {
            resources.pendingTimersByLevel[level]?.cancel()
            resources.pendingTimersByLevel.removeValue(forKey: level)
        }
        let levels = resources.recordsByLevel.keys.filter { $0 >= startLevel }.sorted(by: >)
        for level in levels {
            if let record = resources.recordsByLevel.removeValue(forKey: level) {
                record.panel.onFittingSizeChange = nil
                record.panel.parent?.removeChildWindow(record.panel)
                record.panel.orderOut(nil)
                record.panel.contentViewController = nil
            }
            openIDsByLevel.removeValue(forKey: level)
        }
        if resources.recordsByLevel.isEmpty {
            uninstallMonitors()
        }
    }

    func hoverNonSubmenuRow(at level: Int) {
        cancelTimer(at: level)
        guard resources.recordsByLevel[level] != nil else { return }
        scheduleClose(from: level, delay: effectiveCloseDelay(for: level))
    }

    func scheduleCloseIfOutside(from level: Int) {
        guard resources.recordsByLevel[level] != nil else { return }
        scheduleClose(from: level, delay: effectiveCloseDelay(for: level))
    }

    func scheduleOpenSubmenu<Content: View>(
        id: String,
        level: Int,
        anchorView: NSView?,
        colorScheme: ColorScheme,
        @ViewBuilder content: @escaping () -> Content
    ) {
        cancelTimer(at: level)
        if openIDsByLevel[level] == id, resources.recordsByLevel[level] != nil {
            closeSubmenus(from: level + 1)
            return
        }
        let hasSiblingOpen = resources.recordsByLevel[level] != nil
        let delay = hasSiblingOpen ? effectiveCloseDelay(for: level, base: hoverSwitchDelay) : hoverOpenDelay
        let work = DispatchWorkItem { [weak self, weak anchorView] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.resources.pendingTimersByLevel.removeValue(forKey: level)
                let mouse = NSEvent.mouseLocation
                if hasSiblingOpen, self.isMouseInsideOpenPanels(from: level, point: mouse) {
                    return
                }
                if let rect = Self.screenRect(of: anchorView),
                   !rect.insetBy(dx: -4, dy: -4).contains(mouse) {
                    return
                }
                self.presentSubmenu(
                    id: id,
                    level: level,
                    anchorView: anchorView,
                    colorScheme: colorScheme,
                    content: content
                )
            }
        }
        resources.pendingTimersByLevel[level] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func openSubmenuImmediately<Content: View>(
        id: String,
        level: Int,
        anchorView: NSView?,
        colorScheme: ColorScheme,
        @ViewBuilder content: @escaping () -> Content
    ) {
        cancelTimer(at: level)
        presentSubmenu(
            id: id,
            level: level,
            anchorView: anchorView,
            colorScheme: colorScheme,
            content: content
        )
    }

    private func presentSubmenu<Content: View>(
        id: String,
        level: Int,
        anchorView: NSView?,
        colorScheme: ColorScheme,
        @ViewBuilder content: @escaping () -> Content
    ) {
        guard let anchorView,
              let parentWindow = anchorView.window ?? (level == 0 ? rootWindow : resources.recordsByLevel[level - 1]?.panel),
              let rowScreenRect = Self.screenRect(of: anchorView) else {
            return
        }
        if level == 0, rootWindow == nil {
            rootWindow = parentWindow
        }
        if openIDsByLevel[level] == id, let existing = resources.recordsByLevel[level] {
            closeSubmenus(from: level + 1)
            reposition(record: existing, parentWindow: parentWindow, rowScreenRect: rowScreenRect)
            return
        }

        closeSubmenus(from: level)

        let inheritedDirection: HorizontalDirection = level > 0
            ? (resources.recordsByLevel[level - 1]?.direction ?? .trailing)
            : .trailing

        let panel = MacCascadingSubmenuPanel(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = NSWindow.Level(rawValue: max(parentWindow.level.rawValue + 1, NSWindow.Level.popUpMenu.rawValue))
        panel.appearance = parentWindow.effectiveAppearance

        let wrapped = MacCascadingSubmenuShell(
            coordinator: self,
            level: level + 1,
            colorScheme: colorScheme,
            content: content
        )
        .applyPrimuseEnvironments()

        let host = MacSizingHostingController(rootView: wrapped)
        panel.contentViewController = host
        host.view.layoutSubtreeIfNeeded()
        let fitting = host.view.fittingSize
        let visibleFrame = (parentWindow.screen ?? NSScreen.main)?.visibleFrame.insetBy(dx: 8, dy: 8)
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let placement = Self.computePanelFrame(
            size: fitting,
            rowScreenRect: rowScreenRect,
            parentWindowFrame: parentWindow.frame,
            visibleFrame: visibleFrame,
            preferredDirection: inheritedDirection
        )
        panel.setFrame(placement.frame, display: true)

        let record = PanelRecord(id: id, panel: panel, direction: placement.direction, anchorView: anchorView)
        resources.recordsByLevel[level] = record
        openIDsByLevel[level] = id

        let direction = placement.direction
        panel.onFittingSizeChange = { [weak self, weak panel, weak parentWindow, weak anchorView] newSize in
            guard let self,
                  let panel,
                  let parentWindow,
                  self.resources.recordsByLevel[level]?.panel === panel else { return }
            let rowRect = Self.screenRect(of: anchorView) ?? rowScreenRect
            let screenFrame = (parentWindow.screen ?? NSScreen.main)?.visibleFrame.insetBy(dx: 8, dy: 8)
                ?? visibleFrame
            let updated = Self.computePanelFrame(
                size: newSize,
                rowScreenRect: rowRect,
                parentWindowFrame: parentWindow.frame,
                visibleFrame: screenFrame,
                preferredDirection: direction
            )
            if abs(panel.frame.width - updated.frame.width) > 0.5
                || abs(panel.frame.height - updated.frame.height) > 0.5
                || abs(panel.frame.origin.x - updated.frame.origin.x) > 0.5
                || abs(panel.frame.origin.y - updated.frame.origin.y) > 0.5 {
                panel.setFrame(updated.frame, display: true)
            }
        }

        parentWindow.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        installMonitorsIfNeeded()
    }

    private func reposition(record: PanelRecord, parentWindow: NSWindow, rowScreenRect: NSRect) {
        guard let view = record.panel.contentViewController?.view else { return }
        view.layoutSubtreeIfNeeded()
        let visibleFrame = (parentWindow.screen ?? NSScreen.main)?.visibleFrame.insetBy(dx: 8, dy: 8)
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let placement = Self.computePanelFrame(
            size: view.fittingSize,
            rowScreenRect: rowScreenRect,
            parentWindowFrame: parentWindow.frame,
            visibleFrame: visibleFrame,
            preferredDirection: record.direction
        )
        record.panel.setFrame(placement.frame, display: true)
    }

    static func computePanelFrame(
        size: NSSize,
        rowScreenRect: NSRect,
        parentWindowFrame: NSRect,
        visibleFrame: NSRect,
        preferredDirection: HorizontalDirection = .trailing
    ) -> (frame: NSRect, direction: HorizontalDirection) {
        let gap: CGFloat = 4
        let width = max(140, min(size.width.rounded(.up), visibleFrame.width))
        let height = max(32, min(size.height.rounded(.up), visibleFrame.height))

        let trailingX = parentWindowFrame.maxX + gap
        let leadingX = parentWindowFrame.minX - gap - width
        let fitsTrailing = trailingX + width <= visibleFrame.maxX
        let fitsLeading = leadingX >= visibleFrame.minX

        let resolvedDirection: HorizontalDirection
        let rawX: CGFloat
        switch preferredDirection {
        case .trailing:
            if fitsTrailing || !fitsLeading {
                resolvedDirection = .trailing
                rawX = trailingX
            } else {
                resolvedDirection = .leading
                rawX = leadingX
            }
        case .leading:
            if fitsLeading || !fitsTrailing {
                resolvedDirection = .leading
                rawX = leadingX
            } else {
                resolvedDirection = .trailing
                rawX = trailingX
            }
        }

        let x = min(max(rawX, visibleFrame.minX), max(visibleFrame.minX, visibleFrame.maxX - width))
        let idealTopY = rowScreenRect.maxY + 6
        let rawY = idealTopY - height
        let y = min(max(rawY, visibleFrame.minY), max(visibleFrame.minY, visibleFrame.maxY - height))
        return (NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height), resolvedDirection)
    }

    private func scheduleClose(from level: Int, delay: TimeInterval) {
        cancelTimer(at: level)
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.resources.pendingTimersByLevel.removeValue(forKey: level)
                let mouse = NSEvent.mouseLocation
                if self.isMouseInsideOpenPanels(from: level, point: mouse) {
                    return
                }
                if let anchor = self.resources.recordsByLevel[level]?.anchorView,
                   let rect = Self.screenRect(of: anchor),
                   rect.insetBy(dx: -2, dy: -2).contains(mouse) {
                    return
                }
                self.closeSubmenus(from: level)
            }
        }
        resources.pendingTimersByLevel[level] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func effectiveCloseDelay(for level: Int, base: TimeInterval? = nil) -> TimeInterval {
        let baseDelay = base ?? hoverCloseDelay
        guard let record = resources.recordsByLevel[level] else { return baseDelay }
        let mouse = NSEvent.mouseLocation
        let panelFrame = record.panel.frame
        if mouse.y >= panelFrame.minY - 24 && mouse.y <= panelFrame.maxY + 24 {
            return max(baseDelay, 0.20)
        }
        return baseDelay
    }

    private func isMouseInsideOpenPanels(from startLevel: Int, point: NSPoint) -> Bool {
        for (level, record) in resources.recordsByLevel where level >= startLevel {
            if record.panel.frame.insetBy(dx: -3, dy: -3).contains(point) {
                return true
            }
        }
        return false
    }

    private func cancelTimer(at level: Int) {
        resources.pendingTimersByLevel[level]?.cancel()
        resources.pendingTimersByLevel.removeValue(forKey: level)
    }

    static func screenRect(of view: NSView?) -> NSRect? {
        guard let view, let window = view.window else { return nil }
        let rectInWindow = view.convert(view.bounds, to: nil)
        return window.convertToScreen(rectInWindow)
    }

    func handleMouseDown(in targetWindow: NSWindow?) {
        guard !resources.recordsByLevel.isEmpty else { return }
        if !belongsToMenuHierarchy(window: targetWindow) {
            dismissEntireMenu()
        }
    }

    private func installMonitorsIfNeeded() {
        if resources.localMouseMonitor == nil {
            resources.localMouseMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] event in
                let windowNumber = event.windowNumber
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let targetWindow = NSApp.window(withWindowNumber: windowNumber)
                    self.handleMouseDown(in: targetWindow)
                }
                return event
            }
        }
        if resources.localKeyMonitor == nil {
            resources.localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
                let keyCode = event.keyCode
                let eventWindow = event.window
                let consumed = MainActor.assumeIsolated { () -> Bool in
                    guard let self else { return false }
                    return self.handleKeyDown(
                        keyCode: keyCode,
                        keyWindowFirstResponder: NSApp.keyWindow?.firstResponder,
                        eventWindowFirstResponder: eventWindow?.firstResponder
                    )
                }
                return consumed ? nil : event
            }
        }
        if resources.resignObserver == nil {
            resources.resignObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.closeAll()
                }
            }
        }
    }

    static func shouldPassEscapeThrough(
        keyWindowFirstResponder: NSResponder? = NSApp.keyWindow?.firstResponder,
        eventWindowFirstResponder: NSResponder? = nil
    ) -> Bool {
        keyWindowFirstResponder is NSTextView || eventWindowFirstResponder is NSTextView
    }

    func handleKeyDown(
        keyCode: UInt16,
        keyWindowFirstResponder: NSResponder? = NSApp.keyWindow?.firstResponder,
        eventWindowFirstResponder: NSResponder? = nil
    ) -> Bool {
        guard !resources.recordsByLevel.isEmpty, keyCode == 53 else { return false }
        if Self.shouldPassEscapeThrough(
            keyWindowFirstResponder: keyWindowFirstResponder,
            eventWindowFirstResponder: eventWindowFirstResponder
        ) {
            return false
        }
        if let deepest = resources.recordsByLevel.keys.max() {
            closeSubmenus(from: deepest)
            return true
        }
        return false
    }

    private func uninstallMonitors() {
        if let localMouseMonitor = resources.localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            resources.localMouseMonitor = nil
        }
        if let localKeyMonitor = resources.localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            resources.localKeyMonitor = nil
        }
        if let resignObserver = resources.resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            resources.resignObserver = nil
        }
    }

    private func belongsToMenuHierarchy(window: NSWindow?) -> Bool {
        guard let window else { return true }
        if window === rootWindow { return true }
        for record in resources.recordsByLevel.values where record.panel === window {
            return true
        }
        let className = NSStringFromClass(type(of: window))
        if className.contains("Menu") || className.contains("Popup") {
            return true
        }
        var parent = window.parent
        while let current = parent {
            if current === rootWindow { return true }
            if resources.recordsByLevel.values.contains(where: { $0.panel === current }) { return true }
            parent = current.parent
        }
        return false
    }
}

final class MacCascadingSubmenuPanel: NSPanel {
    var onFittingSizeChange: ((NSSize) -> Void)?

    override init(
        contentRect: NSRect,
        styleMask style: NSWindow.StyleMask,
        backing backingStoreType: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(contentRect: contentRect, styleMask: style, backing: backingStoreType, defer: flag)
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .utilityWindow
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class MacSizingHostingView<Content: View>: NSHostingView<Content> {
    var onFittingSizeChange: ((NSSize) -> Void)?
    private var lastReportedSize: NSSize = .zero

    override func layout() {
        super.layout()
        let current = fittingSize
        if abs(current.width - lastReportedSize.width) > 0.5
            || abs(current.height - lastReportedSize.height) > 0.5 {
            lastReportedSize = current
            onFittingSizeChange?(current)
        }
    }
}

private final class MacSizingHostingController<Content: View>: NSViewController {
    private let rootView: Content

    init(rootView: Content) {
        self.rootView = rootView
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let host = MacSizingHostingView(rootView: rootView)
        host.onFittingSizeChange = { [weak self] size in
            (self?.view.window as? MacCascadingSubmenuPanel)?.onFittingSizeChange?(size)
        }
        self.view = host
    }
}

final class MacCascadingMenuCoordinatorWeakBox: @unchecked Sendable {
    weak var coordinator: MacCascadingMenuCoordinator?

    init(_ coordinator: MacCascadingMenuCoordinator?) {
        self.coordinator = coordinator
    }
}

private struct MacCascadingMenuCoordinatorKey: EnvironmentKey {
    static let defaultValue: MacCascadingMenuCoordinatorWeakBox? = nil
}

private struct MacCascadingMenuLevelKey: EnvironmentKey {
    static let defaultValue: Int = 0
}

extension EnvironmentValues {
    /// Holds only a weak box so SwiftUI's `_EnvironmentKeyWritingModifier` inside
    /// submenu panels never retains `MacCascadingMenuCoordinator` strongly.
    var macCascadingMenuCoordinatorBox: MacCascadingMenuCoordinatorWeakBox? {
        get { self[MacCascadingMenuCoordinatorKey.self] }
        set { self[MacCascadingMenuCoordinatorKey.self] = newValue }
    }

    var macCascadingMenuCoordinator: MacCascadingMenuCoordinator? {
        get { self[MacCascadingMenuCoordinatorKey.self]?.coordinator }
        set { self[MacCascadingMenuCoordinatorKey.self] = newValue.map(MacCascadingMenuCoordinatorWeakBox.init) }
    }

    var macCascadingMenuLevel: Int {
        get { self[MacCascadingMenuLevelKey.self] }
        set { self[MacCascadingMenuLevelKey.self] = newValue }
    }
}

private struct MacCascadingSubmenuShell<Content: View>: View {
    let coordinatorBox: MacCascadingMenuCoordinatorWeakBox
    let level: Int
    let colorScheme: ColorScheme
    @ViewBuilder let content: () -> Content

    init(
        coordinator: MacCascadingMenuCoordinator,
        level: Int,
        colorScheme: ColorScheme,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.coordinatorBox = MacCascadingMenuCoordinatorWeakBox(coordinator)
        self.level = level
        self.colorScheme = colorScheme
        self.content = content
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        content()
            .environment(\.macCascadingMenuCoordinatorBox, coordinatorBox)
            .environment(\.macCascadingMenuLevel, level)
            .environment(\.colorScheme, colorScheme)
            .background(PMColor.bg)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
            }
            .focusEffectDisabled()
    }
}

@MainActor
final class MacSubmenuAnchorBox {
    weak var view: NSView?
}

private final class MacPassthroughAnchorNSView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct MacSubmenuAnchorReader: NSViewRepresentable {
    let box: MacSubmenuAnchorBox

    func makeNSView(context: Context) -> NSView {
        let view = MacPassthroughAnchorNSView(frame: .zero)
        box.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }
}

struct MacCascadingMenuRootReader: NSViewRepresentable {
    let coordinator: MacCascadingMenuCoordinator
    var onDismissRoot: (() -> Void)? = nil

    func makeNSView(context: Context) -> NSView {
        let view = MacPassthroughAnchorNSView(frame: .zero)
        DispatchQueue.main.async { [weak coordinator, weak view] in
            coordinator?.attachRoot(window: view?.window, onDismissRoot: onDismissRoot)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        coordinator.attachRoot(window: nsView.window, onDismissRoot: onDismissRoot)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {}
}

@MainActor
@Observable
final class PlayerMoreMenuTransientState {
    var currentHasTranscript: Bool?
    var sourceLyricsReloadingSongID: String?
    @ObservationIgnored var cachedTranscriptSongID: String?
    @ObservationIgnored var transcriptCacheLookupCount = 0

    init() {}
}

extension PlayerMoreMenuTransientState {
    /// 仅在菜单真正打开（`isMenuShown == true`）时才返回需要查询缓存的 `songID`；
    /// 菜单未打开时切歌只失效旧状态，避免多处挂载实例在后台并发读歌词缓存。
    func prepareLyricsCacheRefresh(songID: String?, isMenuShown: Bool) -> String? {
        guard let songID else {
            currentHasTranscript = nil
            cachedTranscriptSongID = nil
            return nil
        }
        if cachedTranscriptSongID != songID {
            currentHasTranscript = nil
        }
        guard isMenuShown, cachedTranscriptSongID != songID else { return nil }
        return songID
    }

    func invalidateLyricsCache(forSongID changedSongID: String) {
        if cachedTranscriptSongID == changedSongID {
            cachedTranscriptSongID = nil
        }
    }

    func recordLyricsCacheResult(hasTranscript: Bool, forSongID songID: String) {
        transcriptCacheLookupCount += 1
        cachedTranscriptSongID = songID
        currentHasTranscript = hasTranscript
    }
}

struct PlayerMoreMenuFontSizePanel: View {
    let onPicked: () -> Void
    @AppStorage("lyricsFontScale") private var lyricsFontScale: Double = 1.0
    @AppStorage(CloudKVSKey.lyricsTranslationFontScale) private var lyricsTranslationFontScale: Double = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            fontPickerRow("lyrics_font_small", value: 0.85)
            fontPickerRow("lyrics_font_medium", value: 1.0)
            fontPickerRow("lyrics_font_large", value: 1.2)
            fontPickerRow("lyrics_font_xlarge", value: 1.5)
            Rectangle()
                .fill(PMColor.divider)
                .frame(height: 0.5)
                .padding(.vertical, 4)
                .padding(.horizontal, 8)
            Text("lyrics_translation_font_size")
                .font(.caption)
                .foregroundStyle(PMColor.textMuted)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
            fontPickerRow("lyrics_translation_font_follow", value: 0, translation: true)
            fontPickerRow("lyrics_font_small", value: 0.85, translation: true)
            fontPickerRow("lyrics_font_medium", value: 1.0, translation: true)
            fontPickerRow("lyrics_font_large", value: 1.2, translation: true)
            fontPickerRow("lyrics_font_xlarge", value: 1.5, translation: true)
        }
        .padding(.vertical, 6)
        .frame(width: 180)
        .focusEffectDisabled()
    }

    private func fontPickerRow(_ title: LocalizedStringKey, value: Double, translation: Bool = false) -> some View {
        let current = translation ? lyricsTranslationFontScale : lyricsFontScale
        return Button {
            if translation {
                lyricsTranslationFontScale = value
                CloudKVSSync.shared.markChanged(key: CloudKVSKey.lyricsTranslationFontScale)
            } else {
                lyricsFontScale = value
                CloudKVSSync.shared.markChanged(key: CloudKVSKey.lyricsFontScale)
            }
            onPicked()
        } label: {
            HStack {
                Text(title)
                    .font(.callout)
                    .foregroundStyle(PMColor.text)
                Spacer()
                if abs(current - value) < 0.001 {
                    Image(systemName: "checkmark")
                        .font(.caption)
                        .foregroundStyle(PMColor.brand)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .pmRowBackground(cornerRadius: 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct PlayerMoreMenuLyricsMotionRow: View {
    @AppStorage(ImmersiveLyricsMotionSettings.storageKey)
    private var lyricsMotionEnabled = ImmersiveLyricsMotionSettings.defaultValue
    @AppStorage(FullscreenPlayerEffect.storageKey)
    private var fullscreenEffectRawValue = FullscreenPlayerEffect.defaultValue.rawValue

    var body: some View {
        let isNative = (FullscreenPlayerEffect(rawValue: fullscreenEffectRawValue) ?? .defaultValue).isNative
        Button { lyricsMotionEnabled.toggle() } label: {
            HStack(spacing: 10) {
                Image(systemName: "text.line.first.and.arrowtriangle.forward")
                    .frame(width: 18)
                    .foregroundStyle(isNative ? PMColor.textFaint : PMColor.textMuted)
                VStack(alignment: .leading, spacing: 1) {
                    Text("immersive_lyrics_motion_title")
                        .font(.callout)
                        .foregroundStyle(isNative ? PMColor.textMuted : PMColor.text)
                    if isNative {
                        Text("immersive_lyrics_motion_native_note")
                            .font(.caption2)
                            .foregroundStyle(PMColor.textFaint)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                Image(systemName: "checkmark")
                    .font(.caption)
                    .foregroundStyle(PMColor.brand)
                    .opacity(lyricsMotionEnabled ? 1 : 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .pmRowBackground(cornerRadius: 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .macCascadingSubmenuDismissOnHover()
        .help(Text("immersive_lyrics_motion_subtitle"))
        .accessibilityAddTraits(lyricsMotionEnabled ? [.isToggle, .isSelected] : .isToggle)
    }
}

struct MacCascadingSubmenuTrigger<RowLabel: View, SubmenuContent: View>: View {
    let id: String
    var disabled: Bool = false
    @ViewBuilder let label: (_ isSubmenuOpen: Bool) -> RowLabel
    @ViewBuilder let submenu: () -> SubmenuContent

    @Environment(\.macCascadingMenuCoordinatorBox) private var coordinatorBox
    @Environment(\.macCascadingMenuLevel) private var level
    @Environment(\.colorScheme) private var colorScheme
    @State private var anchorBox = MacSubmenuAnchorBox()

    private var coordinator: MacCascadingMenuCoordinator? {
        coordinatorBox?.coordinator
    }

    var body: some View {
        let isOpen = coordinator?.isOpen(id: id, at: level) == true
        Button {
            guard !disabled else { return }
            coordinator?.openSubmenuImmediately(
                id: id,
                level: level,
                anchorView: anchorBox.view,
                colorScheme: colorScheme,
                content: submenu
            )
        } label: {
            label(isOpen)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .background(MacSubmenuAnchorReader(box: anchorBox))
        .onHover { hovering in
            guard let coordinator, !disabled else {
                if hovering { coordinator?.hoverNonSubmenuRow(at: level) }
                return
            }
            if hovering {
                coordinator.scheduleOpenSubmenu(
                    id: id,
                    level: level,
                    anchorView: anchorBox.view,
                    colorScheme: colorScheme,
                    content: submenu
                )
            } else {
                coordinator.scheduleCloseIfOutside(from: level)
            }
        }
    }
}

extension View {
    func macCascadingSubmenuDismissOnHover() -> some View {
        modifier(MacCascadingNonSubmenuHoverModifier())
    }
}

private struct MacCascadingNonSubmenuHoverModifier: ViewModifier {
    @Environment(\.macCascadingMenuCoordinatorBox) private var coordinatorBox
    @Environment(\.macCascadingMenuLevel) private var level

    func body(content: Content) -> some View {
        content.onHover { hovering in
            if hovering {
                coordinatorBox?.coordinator?.hoverNonSubmenuRow(at: level)
            }
        }
    }
}
#endif
