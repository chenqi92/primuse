#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit

/// 帧率浮层的窗口：一块和浮层一样大的小窗口，浮在所有页面（含弹出的页面与全屏播放器）上面，不抢键盘焦点，
/// 窗口外面的点按照常落到底下的页面；按住浮层可以拖到别处。设置里开关时、App 回到前台时按开关挂上或摘掉。
@MainActor
enum FrameRateHUDWindow {
    private static var window: UIWindow?
    private static var preferredOrigin = CGPoint.zero
    fileprivate static let protectedViews = NSHashTable<FrameRateHUDClearance.Marker>.weakObjects()
    private static var observers: [NSObjectProtocol] = []
    static let size = CGSize(width: 204, height: 92)
    static let compactSize = CGSize(width: 96, height: 19)

    /// 启动时叫一次：场景每次进入前台都按设置挂上或摘掉浮层，场景断开时及时清理失活窗口。
    static func install() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(
                forName: UIScene.didActivateNotification,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated { refresh() }
            },
            center.addObserver(
                forName: UIScene.didDisconnectNotification,
                object: nil,
                queue: .main
            ) { notification in
                let disconnected = notification.object as? UIWindowScene
                MainActor.assumeIsolated { handleSceneDidDisconnect(disconnected) }
            },
        ]
    }

    /// 只有 Xcode 构建与 TestFlight 有帧率浮层；正式版里开关就算留着也不挂。
    static var isAvailable: Bool {
        FrameRateHUDPolicy.isAvailable(channel: Bundle.main.distributionChannel)
    }

    /// 按设置里的开关挂上或摘掉（设置页切开关时也叫）。
    static func refresh() {
        let hudEnabled = isAvailable && (UserDefaults.standard.bool(forKey: FrameRateMonitor.enabledKey) || debugForced)
        let logOnly = UserDefaults.standard.bool(forKey: "primuse.diagnostics.hitchLog")
        FrameRateMonitor.shared.setRunning(hudEnabled || logOnly)
        if hudEnabled { attach() } else { detach() }
    }

    private static func handleSceneDidDisconnect(_ scene: UIWindowScene?) {
        guard let window else { return }
        if scene == nil || window.windowScene === scene || window.windowScene == nil {
            detach()
            refresh()
        }
    }

    private static func attach() {
        if let existing = window,
           existing.windowScene == nil || existing.windowScene?.activationState == .unattached {
            detach()
        }
        if window != nil {
            clampIntoScene()
            return
        }
        guard let scene = activeScene else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert - 1
        window.backgroundColor = .clear
        let controller = FrameRateHUDController(rootView: FrameRateHUDView())
        // 浮层窗口已按主窗口安全区定位，内容不再重复套用旋转前的边距。
        controller.safeAreaRegions = []
        controller.view.backgroundColor = .clear
        window.rootViewController = controller
        let bounds = scene.coordinateSpace.bounds
        let insets = hostSafeAreaInsets(in: scene)
        let proposed = CGPoint(
            x: bounds.maxX - size.width - 12,
            y: bounds.maxY - insets.bottom - size.height - 140
        )
        preferredOrigin = proposed
        window.frame = CGRect(origin: proposed, size: size)
        self.window = window
        clampIntoScene()
    }

    private static func detach() {
        window?.isHidden = true
        window = nil
    }

    static var activeScene: UIWindowScene? {
        FrameRateMonitor.activeScene
    }

    /// 编译机或模拟器截图：`PRIMUSE_DEBUG_FPS_HUD=1` 这一次启动打开浮层。
    private static var debugForced: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_FPS_HUD"] == "1"
        #else
        false
        #endif
    }

    static func clampedOrigin(
        proposed: CGPoint,
        size: CGSize,
        bounds: CGRect,
        safeAreaInsets: UIEdgeInsets
    ) -> CGPoint {
        let horizontalPad: CGFloat = 8
        let leftPad = max(safeAreaInsets.left + horizontalPad, horizontalPad)
        let rightPad = max(safeAreaInsets.right + horizontalPad, horizontalPad)
        let topPad = max(safeAreaInsets.top + 4, 12)
        let bottomPad = max(safeAreaInsets.bottom + 8, 12)
        let minX = bounds.minX + leftPad
        let maxX = max(minX, bounds.maxX - rightPad - size.width)
        let minY = bounds.minY + topPad
        let maxY = max(minY, bounds.maxY - bottomPad - size.height)
        return CGPoint(
            x: min(max(minX, proposed.x), maxX),
            y: min(max(minY, proposed.y), maxY)
        )
    }

    private static func hostSafeAreaInsets(in scene: UIWindowScene) -> UIEdgeInsets {
        let hostWindow = scene.windows.first { $0 !== window && !$0.isHidden && $0.windowLevel == .normal }
            ?? scene.windows.first { $0 !== window && !$0.isHidden }
        return hostWindow?.safeAreaInsets ?? .zero
    }

    fileprivate static func drag(_ gesture: UIPanGestureRecognizer, grab: inout CGPoint) {
        guard let window = gesture.view?.window, let scene = window.windowScene else { return }
        let point = window.convert(gesture.location(in: window), to: scene.coordinateSpace)
        switch gesture.state {
        case .began:
            grab = CGPoint(x: point.x - window.frame.minX, y: point.y - window.frame.minY)
        case .changed:
            let proposed = CGPoint(x: point.x - grab.x, y: point.y - grab.y)
            preferredOrigin = clampedOrigin(
                proposed: proposed,
                size: window.frame.size,
                bounds: scene.coordinateSpace.bounds,
                safeAreaInsets: hostSafeAreaInsets(in: scene)
            )
            clampIntoScene()
        default:
            break
        }
    }

    static func clampIntoScene() {
        guard let window, let scene = window.windowScene else { return }
        let bounds = scene.coordinateSpace.bounds
        var insets = hostSafeAreaInsets(in: scene)
        var lyrics = CGRect.null
        var hasBottomControls = false
        // 浮层自己接收拖动。临时让开同一窗口场景的控件，收起后回到用户放置的位置。
        for view in protectedViews.allObjects where view.window?.windowScene === scene {
            let rect = view.visibleRect(in: scene).intersection(bounds)
            guard !rect.isNull, !rect.isEmpty else { continue }
            switch view.edge {
            case .top: insets.top = max(insets.top, rect.maxY - bounds.minY)
            case .bottom:
                hasBottomControls = true
                insets.bottom = max(insets.bottom, bounds.maxY - rect.minY)
            case .left: insets.left = max(insets.left, rect.maxX - bounds.minX)
            case .right: insets.right = max(insets.right, bounds.maxX - rect.minX)
            case .lyrics: lyrics = lyrics.union(rect)
            }
        }
        let safe = bounds.inset(by: insets)
        // 播放器在封面和歌词之间淡入淡出，进度条和播放键在两种状态下都可见。
        let compact = hasBottomControls || !lyrics.isNull
        let frame: CGRect
        if compact {
            // 播放页只用顶部把手旁的空位，不改变用户拖动后的停靠位置。
            let right = CGRect(x: safe.maxX - compactSize.width - 16, y: safe.minY + 1,
                               width: compactSize.width, height: compactSize.height)
            frame = right.intersects(lyrics) ? CGRect(origin: CGPoint(x: safe.minX + 16, y: right.minY), size: compactSize) : right
        } else {
            let origin = clampedOrigin(proposed: preferredOrigin, size: size, bounds: bounds, safeAreaInsets: insets)
            frame = CGRect(origin: origin, size: size)
        }
        if let controller = window.rootViewController as? FrameRateHUDController, controller.rootView.isCompact != compact {
            controller.rootView = FrameRateHUDView(isCompact: compact)
            window.isUserInteractionEnabled = !compact
        }
        let hidden = !safe.contains(frame) || lyrics.intersects(frame)
        if window.frame != frame { window.frame = frame }
        if window.isHidden != hidden { window.isHidden = hidden }
    }
}

struct FrameRateHUDLyricsClearance: View {
    let isVisible: Bool
    let presentation: NowPlayingLyricsPresentation?

    var body: some View {
        if isVisible && (presentation?.isFollowingPlayback ?? true) {
            FrameRateHUDClearance(edge: .lyrics)
        }
    }
}

struct FrameRateHUDClearance: UIViewRepresentable {
    enum Edge { case top, bottom, left, right, lyrics }
    let edge: Edge

    final class Marker: UIView {
        var edge: Edge = .top

        func visibleRect(in scene: UIWindowScene) -> CGRect {
            var rect = convert(bounds, to: scene.coordinateSpace)
            var ancestor = superview
            while let view = ancestor {
                guard !view.isHidden, view.alpha > 0.01 else { return .null }
                if view.clipsToBounds {
                    rect = rect.intersection(view.convert(view.bounds, to: scene.coordinateSpace))
                }
                ancestor = view.superview
            }
            return rect
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { FrameRateHUDWindow.protectedViews.add(self) }
            else { FrameRateHUDWindow.protectedViews.remove(self) }
            FrameRateHUDWindow.clampIntoScene()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            FrameRateHUDWindow.clampIntoScene()
        }
    }

    func makeUIView(context: Context) -> Marker {
        let view = Marker()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Marker, context: Context) {
        guard view.edge != edge else { return }
        view.edge = edge
        view.setNeedsLayout()
    }
}

private final class FrameRateHUDController: UIHostingController<FrameRateHUDView> {
    private var grab = CGPoint.zero

    override func viewDidLoad() {
        super.viewDidLoad()
        view.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(pan(_:))))
        if let probe = FrameRateMonitor.shared.probe {
            probe.view.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
            view.addSubview(probe.view)
        }
    }

    @objc private func pan(_ gesture: UIPanGestureRecognizer) {
        FrameRateHUDWindow.drag(gesture, grab: &grab)
    }

    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { _ in
            MainActor.assumeIsolated { FrameRateHUDWindow.clampIntoScene() }
        }
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }
}

/// 「设置 › 诊断信息」里的开关（只在 Xcode 构建与 TestFlight 里有）。
struct FrameRateHUDSettingsSection: View {
    @AppStorage(FrameRateMonitor.enabledKey) private var enabled = false

    var body: some View {
        if FrameRateHUDWindow.isAvailable {
            toggleSection
        }
    }

    private var toggleSection: some View {
        Section {
            Toggle(isOn: $enabled) {
                SettingsInfoLabel("fps_hud_toggle") {
                    Text("fps_hud_footer")
                }
            }
            .settingsAnchor("diagnostics.frameRateHUD")
        } header: {
            Text("fps_hud_title")
        }
        .onChange(of: enabled) { _, _ in FrameRateHUDWindow.refresh() }
    }
}

struct FrameRateHUDView: View {
    var isCompact = false
    private var monitor: FrameRateMonitor { .shared }

    var body: some View {
        if isCompact {
            let snapshot = monitor.snapshot
            HStack(spacing: 4) {
                Text(verbatim: snapshot.isIdle ? "– fps" : "\(Int(snapshot.framesPerSecond.rounded())) fps")
                    .foregroundStyle(Self.rateColor(snapshot))
                if !snapshot.isIdle, snapshot.refreshRate > 0 {
                    Text(verbatim: "· \(snapshot.refreshRate) Hz")
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .padding(.horizontal, 5)
            .frame(width: FrameRateHUDWindow.compactSize.width, height: FrameRateHUDWindow.compactSize.height)
            .background(Color.black.opacity(0.72), in: Capsule())
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("diagnostics.frameRateHUD")
        } else {
            detailed
        }
    }

    private var detailed: some View {
        let snapshot = monitor.snapshot
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 2.5) {
                    Text(verbatim: snapshot.isIdle ? "–" : "\(Int(snapshot.framesPerSecond.rounded()))")
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .foregroundStyle(Self.rateColor(snapshot))
                    Text(verbatim: "fps")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(snapshot.isIdle ? .white.opacity(0.55) : .white)
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)

                Spacer(minLength: 6)

                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(verbatim: "CPU \(snapshot.processCPUPercent)%")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Self.cpuColor(snapshot))
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(3)
                    if !snapshot.isIdle, snapshot.refreshRate > 0 {
                        Text(verbatim: "· \(snapshot.refreshRate)Hz")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.7))
                            .layoutPriority(1)
                    }
                }
                .minimumScaleFactor(0.8)
            }
            FrameTimeGraph(events: snapshot.recent, end: snapshot.recentEnd, expected: snapshot.expectedInterval)
                .frame(height: 26)
            HStack(spacing: 6) {
                Text(String(format: String(localized: "fps_hud_main_format"), snapshot.mainThreadMissed))
                    .foregroundStyle(snapshot.mainThreadMissed > 0 ? Color.yellow : Color.white.opacity(0.8))
                if let render = snapshot.renderMissed {
                    Text(String(format: String(localized: "fps_hud_render_format"), render))
                        .foregroundStyle(render > 0 ? FrameTimeGraph.renderColor : Color.white.opacity(0.8))
                } else {
                    Text("fps_hud_render_unavailable")
                        .foregroundStyle(.white.opacity(0.5))
                }
                Spacer(minLength: 4)
                Text(String(format: String(localized: "fps_hud_worst_format"), Int(snapshot.worstMilliseconds.rounded())))
            }
            .font(.system(size: 10.5, weight: .medium))
            .minimumScaleFactor(0.75)
        }
        .monospacedDigit()
        .lineLimit(1)
        .foregroundStyle(.white)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(width: FrameRateHUDWindow.size.width, height: FrameRateHUDWindow.size.height)
        .background(Color.black.opacity(0.74), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 0.5) }
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("diagnostics.frameRateHUD")
    }

    private static func rateColor(_ snapshot: FrameRateSnapshot) -> Color {
        if snapshot.isIdle { return .white.opacity(0.62) }
        guard snapshot.refreshRate > 0 else { return .white }
        let ratio = snapshot.framesPerSecond / Double(snapshot.refreshRate)
        return ratio >= 0.9 ? .green : ratio >= 0.6 ? .yellow : .red
    }

    private static func cpuColor(_ snapshot: FrameRateSnapshot) -> Color {
        if snapshot.processCPUPercent >= 80 || snapshot.thermalLevel >= 2 { return .red }
        if snapshot.processCPUPercent >= 35 || snapshot.thermalLevel == 1 { return .yellow }
        return .white.opacity(0.75)
    }
}

private struct FrameTimeGraph: View {
    let events: [FrameDeliveryLedger.Event]
    let end: Double
    let expected: Double
    static let renderColor = Color(red: 1, green: 0.35, blue: 0.85)

    var body: some View {
        Canvas { context, size in
            let ceiling = 50.0
            let span = FrameRateMonitor.graphSpan
            let start = end - span
            let barWidth = max(0.5, size.width * CGFloat(max(expected, 1.0 / 240) / span))
            for cause in [FrameDeliveryLedger.Cause.mainThread, .render] {
                for event in events where event.cause == cause {
                    let value = event.duration * 1000
                    let height = CGFloat(min(value, ceiling) / ceiling) * size.height
                    let x = CGFloat((event.time - start) / span) * size.width
                    let rect = CGRect(x: x - barWidth, y: size.height - height, width: max(0.5, barWidth - 0.2), height: height)
                    let color: Color = cause == .render ? Self.renderColor
                        : event.missed >= 2 ? .red : event.missed == 1 ? .yellow : .green
                    context.fill(Path(rect), with: .color(color.opacity(0.85)))
                }
            }
            if expected > 0 {
                let y = size.height - CGFloat(min(expected * 1000, ceiling) / ceiling) * size.height
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y))
                line.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(line, with: .color(.white.opacity(0.5)), style: StrokeStyle(lineWidth: 0.5, dash: [2, 2]))
            }
        }
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
    }
}
#endif
