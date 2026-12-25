#if os(tvOS)
import PrimuseKit
import SwiftUI

/// 播放时要用户处理的几个确认:二步验证码、服务器证书、明文 HTTP。
///
/// 根视图和弹出的播放页各挂一份。全屏覆盖一层只能盖一层,alert 也弹不到别人盖着的页上,
/// 所以播放页开着时根上那份让给播放页那份(`yieldsToPlayer`)。
struct TVPlaybackPrompts: ViewModifier {
    /// 根上那份传 true:播放页开着时三样都不弹,由播放页那份弹。
    let yieldsToPlayer: Bool
    /// 这一层自己有全屏弹层开着:验证码先不弹(同一层只能盖一层)。证书和 HTTP 的确认照旧不看它。
    let isSuppressed: Bool
    @Environment(TVStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var center = TVPlayerPresentationCenter.shared
    @State private var certificateTrustStore = TVServerCertificateTrustStore.shared
    @State private var verifiedPlaybackAuthentication: TVStore.PlaybackAuthentication?
    @State private var presenterOwnerID = UUID()

    private var isActive: Bool { !(yieldsToPlayer && center.isPresented) }

    private var activeTrustPrompt: TVTrustPrompt? {
        guard isActive else { return nil }
        if let request = certificateTrustStore.pendingRequest {
            return .certificate(id: request.id, endpoint: request.endpoint)
        }
        if let request = certificateTrustStore.pendingInsecureHTTPRequest {
            return .insecureHTTP(id: request.id, endpoint: request.endpoint, purpose: request.purpose)
        }
        return nil
    }

    func body(content: Content) -> some View {
        content
            .onAppear { synchronizeTrustPrompt() }
            .onChange(of: activeTrustPrompt) { _, _ in synchronizeTrustPrompt() }
            .onChange(of: scenePhase) { _, _ in synchronizeTrustPrompt() }
            .onDisappear {
                TVTrustAlertPresenter.shared.detach(ownerID: presenterOwnerID)
            }
            .tvFullScreenCover(item: Binding(
                get: {
                    guard isActive, !isSuppressed,
                          certificateTrustStore.pendingRequest == nil,
                          certificateTrustStore.pendingInsecureHTTPRequest == nil else { return nil }
                    return store.playbackAuthentication
                },
                set: { store.playbackAuthentication = $0 }
            ), onDismiss: {
                if let request = verifiedPlaybackAuthentication {
                    verifiedPlaybackAuthentication = nil
                    store.resumeAfterAuthentication(request)
                }
            }) { request in
                TVOTPEntryView(source: request.source, onVerified: {
                    verifiedPlaybackAuthentication = request
                }, onCancel: {
                    store.playbackAuthentication = nil
                }).environment(store)
            }
    }

    private func synchronizeTrustPrompt() {
        guard isActive else { return }
        let trustStore = certificateTrustStore
        TVTrustAlertPresenter.shared.synchronize(
            ownerID: presenterOwnerID,
            prompt: activeTrustPrompt,
            isSceneActive: scenePhase == .active
        ) { prompt, approved in
            switch prompt {
            case .certificate(let id, _):
                trustStore.resolveRequest(id: id, approved: approved)
            case .insecureHTTP(let id, _, _):
                trustStore.resolveInsecureHTTPRequest(id: id, approved: approved)
            }
        }
    }
}
#endif
