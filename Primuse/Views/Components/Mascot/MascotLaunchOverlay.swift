#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit

/// 冷启动的小猴开场：盖在主界面上面的一层，主界面照常在下面装载。
///
/// 只在这一次进程的第一个主窗口播（`MascotLaunchGate`），播完整层移除，不留视图、计时器或 TimelineView。
/// 宿主自己不读开场的每一帧，主界面不会因为开场而重算。
struct MascotLaunchOverlayHost: ViewModifier {
    @State private var sequence: MascotLaunchSequence? = MascotLaunchGate.shared.claimColdLaunch()

    func body(content: Content) -> some View {
        content.overlay {
            if sequence != nil {
                MascotLaunchCurtain(sequence: $sequence)
                    .transition(.opacity)
            }
            #if DEBUG
            if MascotLoadingEvidence.isRequested {
                MascotLoadingEvidence()
            }
            #endif
        }
    }
}

/// 开场这一层：按状态机推进，按开场自己的钟（`MascotLaunchClock`）画每一帧。
private struct MascotLaunchCurtain: View {
    @Binding var sequence: MascotLaunchSequence?
    @Environment(MusicLibrary.self) private var library
    @State private var gate = MascotLaunchGate.shared
    /// 系统启动图（没有改，仍是系统底色）跟着系统的深浅色，开场第一帧也跟系统走（不跟 App 自己选的外观），两者之间不闪。
    @State private var isDark = MascotLaunchCurtain.systemIsDark()
    /// 开场自己的钟（秒，从 0 起）：只在场景活跃、真的画得出帧时往前走，由 `MascotLaunchDrivers` 一帧一帧推。
    @State private var elapsed: TimeInterval = 0

    var body: some View {
        let accepting = sequence.map { $0.phase == .entering || $0.phase == .waiting } ?? false
        GeometryReader { proxy in
            if let sequence {
                MascotLaunchScene(sequence: sequence.advanced(to: elapsed), now: elapsed,
                                  size: proxy.size, isDark: isDark)
            }
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        // 退场开始后点按穿过去落到主界面上。
        .allowsHitTesting(accepting)
        .onTapGesture { update { $0.tap(at: elapsed) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("mascot_launch_label"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { update { $0.tap(at: elapsed) } }
        .modifier(MascotLaunchDrivers(sequence: $sequence, elapsed: $elapsed, library: library, gate: gate))
    }

    private func update(_ change: (inout MascotLaunchSequence) -> Void) {
        guard var value = sequence else { return }
        change(&value)
        sequence = value
    }

    private static func systemIsDark() -> Bool {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.screen.traitCollection.userInterfaceStyle == .dark
    }
}

/// 推动状态机的几件事：一帧一帧走开场的钟、等首屏、到点换阶段、深链接收掉、结束移除。
private struct MascotLaunchDrivers: ViewModifier {
    @Binding var sequence: MascotLaunchSequence?
    @Binding var elapsed: TimeInterval
    let library: MusicLibrary
    let gate: MascotLaunchGate
    @Environment(\.scenePhase) private var scenePhase
    /// 场景活跃才算用户看得见开场：系统从启动图换到 App 之前钟不走。
    @State private var isSceneActive = false

    func body(content: Content) -> some View {
        content
            .onAppear(perform: restartClock)
            .onChange(of: scenePhase, initial: true) { _, phase in isSceneActive = phase == .active }
            .task { await waitForFirstScreen() }
            .task { await runClock() }
            .onChange(of: gate.directEntryRequests) { _, _ in
                sequence?.interrupt()
                finish(fading: true)
            }
            .onChange(of: sequence?.isFinished == true) { _, finished in
                if finished { finish(fading: false) }
            }
    }

    /// 状态在界面第一次搭起来时就有了（按墙上的钟）；换成开场自己的钟，从 0 起。
    private func restartClock() {
        guard let current = sequence, current.phase == .entering, current.startedAt != 0 else { return }
        var restarted = MascotLaunchSequence(style: current.style, timing: current.timing, startedAt: 0)
        if current.isReady { restarted.markReady(at: 0) }
        sequence = restarted
        elapsed = 0
    }

    /// 首屏准备好 = 资料库可用（与 `LaunchDiagnostics` 的 homeFirstFrame 同一个信号）。
    private func waitForFirstScreen() async {
        if MascotLaunchGate.debugOverride == "hold" { return }
        let maximumWait = sequence?.timing.maximumWait ?? 2.5
        guard await library.whenUsable(timeout: .seconds(maximumWait)), !Task.isCancelled else { return }
        sequence?.markReady(at: elapsed)
    }

    /// 约 60 帧每秒走一次钟，到点换阶段；宿主只在换阶段时收到新状态。整层移除时任务跟着取消。
    private func runClock() async {
        var clock = MascotLaunchClock()
        while !Task.isCancelled, var current = sequence {
            let now = clock.tick(at: Date().timeIntervalSinceReferenceDate, isActive: isSceneActive)
            if now != elapsed { elapsed = now }
            let phase = current.phase
            current.advance(to: now)
            if current.phase != phase { sequence = current }
            if current.isFinished { return }
            try? await Task.sleep(for: .seconds(1.0 / 60))
        }
    }

    private func finish(fading: Bool) {
        guard sequence != nil else { return }
        if fading {
            withAnimation(.easeOut(duration: 0.2)) { sequence = nil }
        } else {
            sequence = nil
        }
        // 开场整层移除后，VoiceOver 的焦点回到主界面。
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }
}

/// 开场这一层的版面：小猴在中间偏下，地面线在屏高 58% 处。
private struct MascotLaunchLayout {
    let size: CGSize

    var mascotHeight: CGFloat {
        min(280, size.height * 0.32, size.width * 0.6 / MascotArt.aspect)
    }

    var mascotWidth: CGFloat { mascotHeight * MascotArt.aspect }
    var groundY: CGFloat { size.height * 0.58 }
    /// 掉落起点在屏幕上方外面。
    var dropDistance: Double { Double(groundY + mascotHeight * 0.1) }

    /// 画布中心（离地 `lift` 点时）。
    func mascotCenter(lift: Double) -> CGPoint {
        let top = groundY - mascotHeight * MascotArt.groundAnchor.y - CGFloat(lift)
        return CGPoint(x: size.width / 2, y: top + mascotHeight / 2)
    }

    /// 光圈以跳到最高点的小猴为圆心。
    var irisCenter: CGPoint { mascotCenter(lift: MascotLaunchChoreography.jumpHeight) }

    /// 盖满全屏：圆心到最远一角的距离。
    var irisMaxRadius: CGFloat {
        let center = irisCenter
        let dx = max(center.x, size.width - center.x)
        let dy = max(center.y, size.height - center.y)
        return (dx * dx + dy * dy).squareRoot() + 2
    }

    func footPoint(_ foot: CGPoint) -> CGPoint {
        let left = (size.width - mascotWidth) / 2
        return CGPoint(x: left + foot.x * mascotWidth, y: groundY)
    }
}

/// 开场的一帧。
private struct MascotLaunchScene: View {
    let sequence: MascotLaunchSequence
    let now: TimeInterval
    let size: CGSize
    let isDark: Bool

    private var sceneLayout: MascotLaunchLayout { MascotLaunchLayout(size: size) }

    /// 萌宠的底色：浅色 #DDF4F0、深色 #0B3A40。
    private var backgroundColor: Color {
        isDark
            ? Color(.sRGB, red: 0x0B / 255.0, green: 0x3A / 255.0, blue: 0x40 / 255.0, opacity: 1)
            : Color(.sRGB, red: 0xDD / 255.0, green: 0xF4 / 255.0, blue: 0xF0 / 255.0, opacity: 1)
    }

    /// 系统启动图的底色（`UILaunchScreen` 没有指定颜色时是系统底色：浅色纯白、深色纯黑）。
    private var launchScreenColor: Color { isDark ? .black : .white }

    /// 品牌深海青；深色底上用亮一档的青绿。
    private var brandColor: Color {
        isDark
            ? Color(.sRGB, red: 0x54 / 255.0, green: 0xC7 / 255.0, blue: 0x9E / 255.0, opacity: 1)
            : Color(.sRGB, red: 0x14 / 255.0, green: 0x7D / 255.0, blue: 0x8A / 255.0, opacity: 1)
    }

    private var currentFrame: MascotLaunchFrame {
        if sequence.style == .still {
            let fade = sequence.exitElapsed(at: now).map { $0 / max(sequence.exitDuration, 0.01) } ?? 0
            return MascotLaunchChoreography.stillFrame(at: now - sequence.startedAt, fade: fade)
        }
        return MascotLaunchChoreography.frame(
            at: now - sequence.startedAt,
            exitElapsed: sequence.exitElapsed(at: now),
            dropDistance: sceneLayout.dropDistance
        )
    }

    var body: some View {
        let frame = currentFrame
        let layout = sceneLayout
        let radius = layout.irisMaxRadius * CGFloat(frame.irisProgress)
        ZStack(alignment: .topLeading) {
            // 第一帧和系统启动图一样，0.2 秒交叉淡入到萌宠底色。
            ZStack {
                launchScreenColor
                backgroundColor.opacity(frame.backdropProgress)
            }
            .clipShape(IrisHole(center: layout.irisCenter, radius: radius), style: FillStyle(eoFill: true))
            .opacity(sequence.style == .still ? frame.mascotOpacity : 1)
            if frame.irisProgress > 0, frame.irisProgress < 1 {
                IrisGrooves(center: layout.irisCenter, radius: radius, color: brandColor)
            }
            if let dust = frame.dustProgress {
                LandingDust(progress: dust, layout: layout)
            }
            Text(verbatim: "Primuse")
                .font(.system(size: 32, weight: .heavy, design: .rounded))
                .foregroundStyle(brandColor)
                .opacity(frame.titleOpacity)
                .position(x: size.width / 2, y: layout.groundY + 44)
            MascotStage(height: layout.mascotHeight, pose: frame.pose, scaleX: frame.scaleX,
                        scaleY: frame.scaleY, tilt: frame.tilt, notes: frame.notes)
                .scaleEffect(frame.mascotZoom)
                .opacity(frame.mascotOpacity)
                .position(layout.mascotCenter(lift: frame.lift))
        }
        .frame(width: size.width, height: size.height)
    }
}

/// 整屏减去一个圆：圆里露出下面的 App。
private struct IrisHole: Shape {
    let center: CGPoint
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        return path
    }
}

/// 跟着圆的边缘的三圈细纹，像黑胶唱片的纹路。
private struct IrisGrooves: View {
    let center: CGPoint
    let radius: CGFloat
    let color: Color

    var body: some View {
        ForEach(0..<3, id: \.self) { ring in
            let r = radius - CGFloat(ring) * 7
            if r > 1 {
                Circle()
                    .stroke(color.opacity(0.3), lineWidth: 1.5)
                    .frame(width: r * 2, height: r * 2)
                    .position(center)
            }
        }
    }
}

/// 落地时两脚各冒一个小灰尘圆点，往外散开再淡出。
private struct LandingDust: View {
    let progress: Double
    let layout: MascotLaunchLayout

    var body: some View {
        let spread = CGFloat(MascotEasing.easeOut(progress))
        let diameter = layout.mascotHeight * (0.035 + 0.05 * spread)
        let feet: [(CGPoint, CGFloat)] = [(MascotArt.leftFoot, -1), (MascotArt.rightFoot, 1)]
        ForEach(0..<feet.count, id: \.self) { index in
            let direction = feet[index].1
            let point = layout.footPoint(feet[index].0)
            Circle()
                .fill(Color.gray.opacity(0.45 * (1 - progress)))
                .frame(width: diameter, height: diameter)
                .position(x: point.x + direction * layout.mascotHeight * 0.12 * spread,
                          y: point.y - diameter * 0.4)
        }
    }
}

#if DEBUG
/// 录屏取证：`PRIMUSE_VISUAL_EVIDENCE=mascotLoading` 时在主界面上盖一页，同时摆整页（120pt）和区块（72pt）两种加载。
private struct MascotLoadingEvidence: View {
    static var isRequested: Bool {
        ProcessInfo.processInfo.environment["PRIMUSE_VISUAL_EVIDENCE"] == "mascotLoading"
    }

    var body: some View {
        VStack(spacing: 48) {
            MascotLoadingView(.page, caption: Text("library_preparing"))
            MascotLoadingView(.section, caption: Text("loading_directories"))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}
#endif
#endif
