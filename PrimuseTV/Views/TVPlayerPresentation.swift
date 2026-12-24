#if os(tvOS)
import PrimuseKit
import SwiftUI
import UIKit

// MARK: - 播放页的焦点

/// 播放页此刻在放什么,决定焦点该落到哪一颗主按钮上。
enum TVNowPlayingFocusMode: Equatable, Sendable {
    case empty
    case liveRadio
    case song
}

/// 播放页里可以由程序放上焦点的几颗键。
enum TVNowPlayingFocusTarget: Hashable, Sendable {
    case previous
    case liveRadioPrimary
    case songPrimary
    case playPause
    case next
}

// MARK: - 呈现中心

/// 播放页开没开、由哪一层弹出、弹出后焦点先落在哪。
///
/// 播放页不是一个页签,而是由此刻最上层的全屏页(根视图、专辑页、艺人页、章节页……)盖上来;
/// 按 Menu 回到弹出它的那一层,焦点由系统放回原来那一行。宿主栈的规则在 Kit 的 `TVPlayerHostStack`。
/// 栈本身不参与观察:各层出现、消失只改栈,谁也不会因此重算;只有开、关、换焦点请求会改下面几个属性。
@MainActor
@Observable
final class TVPlayerPresentationCenter {
    private(set) var isPresented = false
    /// 弹出播放页的那一层,只在 `isPresented` 时有值。
    private(set) var presenterID: UUID?
    /// 每次重新弹出换一个,播放页按它整页重建。
    private(set) var sessionID = UUID()
    private(set) var focusRequest = TVPlayerFocusRequest(serial: 0, focus: .primary)
    @ObservationIgnored private var stack = TVPlayerHostStack()

    init() {}
}

extension TVPlayerPresentationCenter {
    static let shared = TVPlayerPresentationCenter()

    /// 打开播放页,由此刻的栈顶弹出;已经开着时只换焦点请求(播放页里长按播放键回到进度条)。
    func present(focus: TVPlayerInitialFocus = .primary) {
        let result = stack.present(focus: focus)
        if result == .presented { sessionID = UUID() }
        let depth = stack.presenter.flatMap { presenter in stack.hosts.firstIndex(of: presenter) } ?? -1
        pdiag("TV player present result=\(result) focus=\(focus) layer=\(depth)/\(stack.hosts.count)")
        publish()
    }

    func dismiss() {
        guard stack.isPresented else { return }
        stack.dismiss()
        pdiag("TV player dismiss")
        publish()
    }

    func pushHost(_ id: UUID) {
        stack.push(id)
    }

    func popHost(_ id: UUID) {
        guard stack.pop(id) else { return }
        pdiag("TV player reset: the layer that presented it went away")
        publish()
    }

    func shouldPresent(hostID: UUID) -> Bool {
        isPresented && presenterID == hostID
    }

    /// 某一刻开着哪几层整页,播放页开着的话是哪一次弹出的。
    struct Layers {
        fileprivate let hosts: [UUID]
        fileprivate let player: UUID?
    }

    var layers: Layers { Layers(hosts: stack.hosts, player: stack.isPresented ? sessionID : nil) }

    /// 从那一刻起又盖上来了别的整页或播放页:那时按下的那一页已经不在眼前。只是收掉了几层不算。
    func isCovered(since before: Layers) -> Bool {
        stack.hosts.contains { !before.hosts.contains($0) } || (stack.isPresented && sessionID != before.player)
    }

    /// 把栈里的状态抄到被观察的属性上;值没变就不写,免得读它的视图白白重算。
    private func publish() {
        if isPresented != stack.isPresented { isPresented = stack.isPresented }
        if presenterID != stack.presenter { presenterID = stack.presenter }
        if focusRequest != stack.focusRequest { focusRequest = stack.focusRequest }
    }
}

// MARK: - 宿主

/// 能弹出播放页的一层。根视图挂一份,`tvFullScreenCover` 给每一层弹出的整页各挂一份;
/// 播放页本身和全屏效果页用普通的 `fullScreenCover`,不挂。
///
/// 播放页开没开只在这个修饰器的 body 里读:`Binding(get:)` 一建出来就会读一次,写在根视图或详情页的
/// body 里的话,每次打开、关掉播放页整页都要跟着重算(Viozi 同一处的实测)。修饰器自成一层,只重算它自己。
struct TVPlayerCoverHost: ViewModifier {
    @State private var hostID = UUID()
    @State private var center = TVPlayerPresentationCenter.shared
    @Environment(TVStore.self) private var store
    @Environment(MusicIntelligenceService.self) private var intelligence

    func body(content: Content) -> some View {
        content
            .onAppear { center.pushHost(hostID) }
            .onDisappear { center.popHost(hostID) }
            .fullScreenCover(isPresented: Binding(
                get: { center.shouldPresent(hostID: hostID) },
                // 只有自己正是弹出者时才关:已经出栈的那一层迟到的回调不能关掉别人弹的播放页。
                set: { presented in
                    if !presented, center.shouldPresent(hostID: hostID) { center.dismiss() }
                }
            )) {
                TVPresentedPlayer()
                    .environment(store)
                    .environment(intelligence)
                    .id(center.sessionID)
            }
    }
}

// MARK: - 弹出的播放页

/// 盖上来的播放页:播放页本身、自己的遥控快捷、播放时屏幕常亮,以及开着时由它来弹的验证码、证书、明文 HTTP 确认。
struct TVPresentedPlayer: View {
    @Environment(TVStore.self) private var store
    @State private var center = TVPlayerPresentationCenter.shared
    @State private var certificateTrustStore = TVServerCertificateTrustStore.shared
    /// 播放页自己弹着更多、歌词翻译、全屏效果这些层:停掉播放快捷键,验证码也先不弹。
    @State private var hasPlayerModal = false
    /// 遥控有操作就加一,播放页据此推迟空闲进沉浸展示。
    @State private var interactionRequest = 0

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            TVNowPlayingView(
                focusRequest: center.focusRequest,
                interactionRequest: interactionRequest,
                onModalActivityChanged: { hasPlayerModal = $0 }
            )
            .modifier(TVPlayerEntrance())
        }
        // 播放时屏幕常亮只在沉浸画面上起作用:播放页盖着的时候就是。
        .screenIdleImmersiveSurface(true)
        .modifier(TVRemoteTransportModifier(
            shortcutsEnabled: store.hasNowPlaying && !hasPlayerModal && !hasPendingTrustPrompt,
            playbackKeyboardShortcutsEnabled: store.hasNowPlaying && !hasPlayerModal,
            searchKeyboardShortcutEnabled: false
        ) { command in
            interactionRequest &+= 1
            switch command {
            case .seek:
                // 长按播放键:焦点去进度条;直播电台没有进度条,落到主按钮上。
                center.present(focus: store.isLiveRadio || store.duration <= 0 ? .primary : .scrubber)
            case .focusSearch:
                break
            default:
                store.performCommonTransportCommand(command)
            }
        })
        .modifier(TVPlaybackPrompts(yieldsToPlayer: false, isSuppressed: hasPlayerModal))
        // 放着放着队列被清空(电台被删、放完不续播):播放页跟着关。先弹后起播的那一下不算。
        .onChange(of: store.hasNowPlaying) { wasPlaying, isPlaying in
            if wasPlaying, !isPlaying { center.dismiss() }
        }
        #if DEBUG
        .task { await closeForDebugIfRequested() }
        #endif
    }

    private var hasPendingTrustPrompt: Bool {
        certificateTrustStore.pendingRequest != nil || certificateTrustStore.pendingInsecureHTTPRequest != nil
    }

    #if DEBUG
    /// 截图钩子:`TV_PLAYER_AUTOCLOSE=<秒>` 弹出后过几秒自动关掉,看焦点回到了弹出它的那一层的哪一行。
    private func closeForDebugIfRequested() async {
        guard let raw = ProcessInfo.processInfo.environment["TV_PLAYER_AUTOCLOSE"],
              let seconds = Double(raw), seconds > 0 else { return }
        try? await Task.sleep(for: .seconds(seconds))
        guard !Task.isCancelled else { return }
        plog("TV player autoclose after \(seconds)s")
        center.dismiss()
    }
    #endif
}

/// 播放页盖上来时从稍远处落到眼前(和原来进全屏播放页的远近一致)。只缩放、不动透明度,
/// 淡入交给系统那一下溶解;「减弱动态效果」打开时不动。
private struct TVPlayerEntrance: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settled = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(settled || reduceMotion ? 1 : 1 - TVPageMotion.depthScale)
            .onAppear {
                guard !settled else { return }
                withAnimation(reduceMotion ? nil : TVPageMotion.animation) { settled = true }
            }
    }
}

// MARK: - 经典顶栏迷你播放器打开的那一次

/// 从经典顶栏的迷你播放器打开播放页:关掉时告诉根视图,由它按「从顶栏打开的弹层」收尾,焦点留在迷你播放器上。
/// 只在这一层里读中心,根视图的 body 不随播放页开关重算。
struct TVPlayerDismissalObserver: ViewModifier {
    let isWatching: Bool
    let onDismissed: () -> Void
    @State private var center = TVPlayerPresentationCenter.shared

    func body(content: Content) -> some View {
        content.onChange(of: center.isPresented) { _, presented in
            if !presented, isWatching { onDismissed() }
        }
    }
}

extension View {
    /// 轻量浮层弹窗宿主：去掉整页 `TVModalPageEntrance` 缩放、用透明呈现底配合前景卡片自入场与单层调暗遮罩。
    func tvCardFullScreenCover<Content: View>(
        isPresented: Binding<Bool>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        fullScreenCover(isPresented: isPresented, onDismiss: onDismiss) {
            content()
                .modifier(TVPlayerCoverHost())
                .environment(\.tvUsesSystemSidebar, false)
                .presentationBackground(.clear)
        }
    }
}
#endif
