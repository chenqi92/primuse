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
        .modifier(MascotLaunchDrivers(sequence: $sequence, elapsed: $elapsed, gate: gate))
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

/// 动画只跟随当前场景的显示刷新，不主动触发曲库读取。
private struct MascotLaunchDrivers: ViewModifier {
    @Binding var sequence: MascotLaunchSequence?
    @Binding var elapsed: TimeInterval
    let gate: MascotLaunchGate
    @Environment(\.scenePhase) private var scenePhase
    @State private var display = MascotLaunchDisplay()

    func body(content: Content) -> some View {
        content
            .onAppear(perform: restartClock)
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active {
                    display.start(sequence: $sequence, elapsed: $elapsed)
                } else {
                    display.stop()
                    if phase == .background { finish(fading: false) }
                }
            }
            .onDisappear { display.stop() }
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

    private func finish(fading: Bool) {
        display.stop()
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

@MainActor
final class MascotLaunchDisplay: NSObject {
    private var clock = MascotLaunchClock()
    nonisolated(unsafe) private var link: CADisplayLink?
    private var render: ((TimeInterval) -> Void)?

    var isRunningForTesting: Bool { link != nil }

    deinit {
        link?.invalidate()
    }

    func start(sequence: Binding<MascotLaunchSequence?>, elapsed: Binding<TimeInterval>) {
        guard link == nil, sequence.wrappedValue != nil else { return }
        render = { [weak self] now in
            guard var current = sequence.wrappedValue else {
                self?.stop()
                return
            }
            if now != elapsed.wrappedValue { elapsed.wrappedValue = now }
            let phase = current.phase
            current.advance(to: now)
            if current.phase != phase { sequence.wrappedValue = current }
        }
        let target = Target(self)
        let link = CADisplayLink(target: target, selector: #selector(Target.tick(_:)))
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    func stop() {
        link?.invalidate()
        link = nil
        render = nil
        clock.tick(at: 0, isActive: false)
    }

    func stepForTesting(at timestamp: CFTimeInterval) {
        render?(clock.tick(at: timestamp, isActive: true))
    }

    private func tick(_ link: CADisplayLink) {
        render?(clock.tick(at: link.targetTimestamp, isActive: true))
    }

    @MainActor
    private final class Target: NSObject {
        weak var owner: MascotLaunchDisplay?

        init(_ owner: MascotLaunchDisplay) {
            self.owner = owner
        }

        @objc func tick(_ link: CADisplayLink) {
            owner?.tick(link)
        }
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
