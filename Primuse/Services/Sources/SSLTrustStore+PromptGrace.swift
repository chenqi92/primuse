import Foundation
import PrimuseKit
#if os(iOS) || os(tvOS)
import UIKit
#endif

extension SSLTrustStore {
    static var insecureHTTPPromptGraceDuration: TimeInterval = InsecureHTTPPromptGracePolicy.defaultGraceDuration
    /// 证书提示这么久都没能显示出来(没有窗口、别的弹窗一直占着)就当作不信任,免得连接一直挂着。
    static var certificatePromptGraceDuration: TimeInterval = 60
    #if DEBUG
    static var interactiveTrustPromptsOverrideForTesting: Bool?
    #endif

    func cancelCertificatePromptGraceTimer() {
        certificateGraceTask?.cancel()
        certificateGraceTask = nil
    }

    /// 提示已经在屏幕上:从这时起等到有人点为止。核对证书指纹可能要好几分钟,不能替他拒绝。
    func transportPromptDidAppear(id: UUID) {
        guard pendingTrustRequest?.id == id else { return }
        cancelCertificatePromptGraceTimer()
    }

    func scheduleCertificatePromptGraceExpiry(
        for requestID: UUID,
        after duration: TimeInterval = SSLTrustStore.certificatePromptGraceDuration
    ) {
        cancelCertificatePromptGraceTimer()
        guard duration > 0 else { return }
        certificateGraceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(max(1, Int((duration * 1_000).rounded()))))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            guard let active = self.pendingTrustRequest,
                  active.id == requestID else {
                return
            }
            plog("🔐 Certificate trust prompt could not be shown in time domain=\(active.domain); failing closed")
            self.certificateGraceTask = nil
            self.resolveTrustRequest(approved: false)
        }
    }

    func activateInitialTrustRequest(_ request: TrustRequest) {
        pendingTrustRequest = request
        scheduleCertificatePromptGraceExpiry(for: request.id)
        AppAlertCoordinator.shared.enqueue(.transport(request.id))
    }

    func advanceTrustRequestQueue(finishing requestID: UUID) {
        cancelCertificatePromptGraceTimer()
        let nextRequest = waitingTrustRequests.isEmpty ? nil : waitingTrustRequests.removeFirst()
        pendingTrustRequest = nextRequest
        AppAlertCoordinator.shared.finish(.transport(requestID))
        if let nextRequest {
            scheduleCertificatePromptGraceExpiry(for: nextRequest.id)
            AppAlertCoordinator.shared.enqueue(.transport(nextRequest.id))
        }
    }

    func advanceTrustRequestQueue(cancelling requestID: UUID) {
        cancelCertificatePromptGraceTimer()
        let nextRequest = waitingTrustRequests.isEmpty ? nil : waitingTrustRequests.removeFirst()
        pendingTrustRequest = nextRequest
        AppAlertCoordinator.shared.cancel(.transport(requestID))
        if let nextRequest {
            scheduleCertificatePromptGraceExpiry(for: nextRequest.id)
            AppAlertCoordinator.shared.enqueue(.transport(nextRequest.id))
        }
    }

    func cancelInsecureHTTPGraceTimer() {
        insecureHTTPGraceTask?.cancel()
        insecureHTTPGraceTask = nil
    }

    func scheduleInsecureHTTPGraceExpiry(for requestID: UUID, after duration: TimeInterval) {
        cancelInsecureHTTPGraceTimer()
        insecureHTTPGraceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Int((duration * 1_000).rounded())))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            guard let active = self.pendingInsecureHTTPTrustRequest,
                  active.id == requestID,
                  active.waiters.isEmpty else {
                return
            }
            self.insecureHTTPGraceTask = nil
            let nextRequest = self.waitingInsecureHTTPTrustRequests.isEmpty
                ? nil
                : self.waitingInsecureHTTPTrustRequests.removeFirst()
            self.pendingInsecureHTTPTrustRequest = nextRequest
            AppAlertCoordinator.shared.cancel(.transport(requestID))
            if let nextRequest {
                AppAlertCoordinator.shared.enqueue(.transport(nextRequest.id))
            }
        }
    }
}

#if os(iOS) || os(tvOS)
/// Presents the transport prompt from the top-most view controller so a sheet,
/// full-screen cover or hidden tab can never swallow it.
@MainActor
final class IOSTransportPromptPresenter {
    private(set) var promptID: UUID?
    private weak var controller: UIAlertController?

    /// Returns false when no view controller can present right now.
    func present(
        _ prompt: SSLTrustStore.TransportPrompt,
        title: String,
        message: String,
        confirmTitle: String,
        cancelTitle: String,
        resolve: @escaping @MainActor @Sendable (UUID, Bool) -> Void
    ) -> Bool {
        if promptID == prompt.id, controller != nil { return true }
        guard let presenter = Self.topMostViewController() else { return false }
        let requestID = prompt.id
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: cancelTitle, style: .cancel) { _ in
            Task { @MainActor in resolve(requestID, false) }
        })
        alert.addAction(UIAlertAction(title: confirmTitle, style: .destructive) { _ in
            Task { @MainActor in resolve(requestID, true) }
        })
        presenter.present(alert, animated: true)
        promptID = requestID
        controller = alert
        plog("🔐 Certificate trust prompt presented natively id=\(requestID.uuidString.prefix(8))")
        return true
    }

    func dismissIfStale(activePromptID: UUID?) {
        guard let promptID, promptID != activePromptID else { return }
        dismiss()
    }

    func dismiss() {
        controller?.dismiss(animated: true)
        controller = nil
        promptID = nil
    }

    private static func topMostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let orderedScenes = scenes.sorted { lhs, rhs in
            (lhs.activationState == .foregroundActive ? 0 : 1)
                < (rhs.activationState == .foregroundActive ? 0 : 1)
        }
        var window: UIWindow?
        for scene in orderedScenes {
            if let candidate = scene.keyWindow
                ?? scene.windows.first(where: \.isKeyWindow)
                ?? scene.windows.first {
                window = candidate
                break
            }
        }
        guard var top = window?.rootViewController else { return nil }
        while let presented = top.presentedViewController {
            top = presented
        }
        guard !top.isBeingDismissed, !top.isBeingPresented, top.viewIfLoaded?.window != nil else {
            return nil
        }
        return top
    }
}
#endif
