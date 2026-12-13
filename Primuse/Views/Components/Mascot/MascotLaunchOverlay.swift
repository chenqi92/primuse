#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit

/// 冷启动的声波开场：盖在主界面上面的一层，主界面照常在下面装载。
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
        Group {
            if let sequence {
                MascotLaunchScene(sequence: sequence.advanced(to: elapsed), now: elapsed,
                                  isDark: isDark)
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
            .onChange(of: scenePhase, initial: true) { _, phase in
                isSceneActive = phase == .active
                if phase == .background { finish(fading: false) }
            }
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

private struct MascotLaunchScene: View {
    let sequence: MascotLaunchSequence
    let now: TimeInterval
    let isDark: Bool

    var body: some View {
        let frame = MascotLaunchFrame(sequence: sequence, now: now)
        ZStack {
            isDark ? Color.black : Color.white
            MusicLaunchView(progress: frame.animationProgress, dark: isDark)
                .opacity(frame.backdropProgress)
        }
        .opacity(frame.opacity)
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
