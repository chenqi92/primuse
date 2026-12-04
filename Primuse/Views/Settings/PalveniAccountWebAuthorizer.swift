import Foundation
import PrimuseKit
#if os(iOS)
import AuthenticationServices
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 「用 Palveni 账号登录」打开 palveni.com 授权页的那一步,交给 `PalveniConnectService.signInWithPalveniAccount`。
///
/// - iPhone、iPad:`ASWebAuthenticationSession`,回调的 `primuse://palveni-connect` 由它直接截住,不经过
///   App 的 `onOpenURL`。沿用 Safari 里已登录的 palveni.com,不用再登一次。
/// - Mac:和云盘授权一样走系统默认浏览器(沙盒里的 `ASWebAuthenticationSession` 窗口常常不出来),网页回到
///   `primuse://palveni-connect` 时由 `onOpenURL` 交给 `MacOAuthBridge`。浏览器那边可能一直没回来,所以等的时候
///   设置页给一个「取消」(`cancel()`)。
@MainActor
final class PalveniAccountWebAuthorizer: NSObject {
    static let shared = PalveniAccountWebAuthorizer()

    #if os(iOS)
    private var session: ASWebAuthenticationSession?
    #endif

    override private init() {
        super.init()
    }

    func open(_ url: URL) async throws -> URL {
        #if os(iOS)
        return try await withCheckedThrowingContinuation { continuation in
            // 回调在系统的 XPC 队列上:闭包不能继承主线程隔离(见 `OAuthService.presentAuthSession`)。
            let session = ASWebAuthenticationSession(
                url: url,
                callbackURLScheme: PalveniAccountAuthorization.callbackScheme
            ) { @Sendable callbackURL, error in
                Task { @MainActor in PalveniAccountWebAuthorizer.shared.session = nil }
                if let error {
                    let nsError = error as NSError
                    if nsError.domain == ASWebAuthenticationSessionErrorDomain,
                       nsError.code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                        continuation.resume(throwing: PalveniAccountSignInCancelled())
                    } else {
                        continuation.resume(throwing: PalveniAccountSignInError.webSignInUnavailable)
                    }
                } else if let callbackURL {
                    continuation.resume(returning: callbackURL)
                } else {
                    continuation.resume(throwing: PalveniAccountSignInError.webSignInUnavailable)
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            if !session.start() {
                self.session = nil
                continuation.resume(throwing: PalveniAccountSignInError.webSignInUnavailable)
            }
        }
        #elseif os(macOS)
        return try await withCheckedThrowingContinuation { continuation in
            MacOAuthBridge.shared.expectCallback(
                scheme: PalveniAccountAuthorization.callbackScheme,
                registeredRedirectURI: PalveniAccountAuthorization.redirectURI
            ) { @Sendable result in
                switch result {
                case .success(let callbackURL):
                    continuation.resume(returning: callbackURL)
                case .failure(let error as PalveniAccountSignInError):
                    continuation.resume(throwing: error)
                case .failure:
                    // 用户点了「取消」,或者又发起了别的授权把这一次顶掉。
                    continuation.resume(throwing: PalveniAccountSignInCancelled())
                }
            }
            if !NSWorkspace.shared.open(url) {
                MacOAuthBridge.shared.cancel(reason: .failure(PalveniAccountSignInError.webSignInUnavailable))
            }
        }
        #endif
    }

    #if os(macOS)
    /// 不等了(浏览器那边一直没回来时)。iPhone、iPad 上用户自己关掉网页登录窗口就是取消。
    func cancel() {
        MacOAuthBridge.shared.cancel()
    }
    #endif
}

#if os(iOS)
extension PalveniAccountWebAuthorizer: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes
            let windowScene = scenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene
            return windowScene?.windows.first(where: \.isKeyWindow) ?? ASPresentationAnchor()
        }
    }
}
#endif
