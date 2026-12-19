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
    @State private var center = TVPlayerPresentationCenter.shared
    @State private var certificateTrustStore = TVServerCertificateTrustStore.shared
    @State private var verifiedPlaybackAuthentication: TVStore.PlaybackAuthentication?

    private var isActive: Bool { !(yieldsToPlayer && center.isPresented) }

    func body(content: Content) -> some View {
        content
            .alert(
                PMString("ext.tv.certificate.title"),
                isPresented: Binding(
                    get: { isActive && certificateTrustStore.pendingRequest != nil },
                    set: { _ in }
                )
            ) {
                Button(PMString("ext.tv.certificate.trust"), role: .destructive) {
                    certificateTrustStore.resolvePendingRequest(approved: true)
                }
                Button(PMString("ext.tv.sources.cancel"), role: .cancel) {
                    certificateTrustStore.resolvePendingRequest(approved: false)
                }
            } message: {
                if let request = certificateTrustStore.pendingRequest {
                    Text(verbatim: PMString(
                        "ext.tv.certificate.message",
                        request.endpoint
                    ))
                }
            }
            .alert(
                PMString("ext.tv.http.title"),
                isPresented: Binding(
                    get: { isActive && certificateTrustStore.pendingInsecureHTTPRequest != nil },
                    set: { _ in }
                )
            ) {
                Button(PMString("ext.tv.http.allow"), role: .destructive) {
                    certificateTrustStore.resolvePendingInsecureHTTPRequest(approved: true)
                }
                Button(PMString("ext.tv.sources.cancel"), role: .cancel) {
                    certificateTrustStore.resolvePendingInsecureHTTPRequest(approved: false)
                }
            } message: {
                if let request = certificateTrustStore.pendingInsecureHTTPRequest {
                    switch request.purpose {
                    case .server:
                        Text(verbatim: PMString("ext.tv.http.message", request.endpoint))
                    case .radioPlaylist:
                        Text(verbatim: PMString("ext.tv.http.radioMessage", request.endpoint))
                    case .podcast:
                        Text(verbatim: String(format: String(localized: "podcast_tv_http_message %@"), request.endpoint))
                    }
                }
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
}
#endif
