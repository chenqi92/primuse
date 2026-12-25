#if os(tvOS)
import PrimuseKit
import UIKit

enum TVTrustPrompt: Equatable {
    case certificate(id: UUID, endpoint: String)
    case insecureHTTP(id: UUID, endpoint: String, purpose: TVServerCertificateTrustStore.InsecureHTTPPurpose)

    var id: UUID {
        switch self {
        case .certificate(let id, _), .insecureHTTP(let id, _, _):
            return id
        }
    }

    var title: String {
        switch self {
        case .certificate:
            return PMString("ext.tv.certificate.title")
        case .insecureHTTP:
            return PMString("ext.tv.http.title")
        }
    }

    var message: String {
        switch self {
        case .certificate(_, let endpoint):
            return PMString("ext.tv.certificate.message", endpoint)
        case .insecureHTTP(_, let endpoint, let purpose):
            switch purpose {
            case .server:
                return PMString("ext.tv.http.message", endpoint)
            case .radioPlaylist:
                return PMString("ext.tv.http.radioMessage", endpoint)
            case .podcast:
                return String(format: String(localized: "podcast_tv_http_message %@"), endpoint)
            }
        }
    }

    var confirmTitle: String {
        switch self {
        case .certificate:
            return PMString("ext.tv.certificate.trust")
        case .insecureHTTP:
            return PMString("ext.tv.http.allow")
        }
    }

    var cancelTitle: String {
        PMString("ext.tv.sources.cancel")
    }
}

/// Subclass that detects unexpected dismissal (for example when a parent `fullScreenCover`
/// tears down underneath the alert) so a `CheckedContinuation` in `TVServerCertificateTrustStore`
/// can never deadlock.
final class TVTrustAlertController: UIAlertController {
    var isResolved = false
    var onUnexpectedDismiss: (@MainActor () -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard !isResolved, isBeingDismissed || presentingViewController == nil else { return }
        let callback = onUnexpectedDismiss
        onUnexpectedDismiss = nil
        if let callback {
            Task { @MainActor in callback() }
        }
    }
}

/// Presents `TVServerCertificateTrustStore` SSL and insecure-HTTP alerts from the topmost
/// visible `UIViewController`, so active `fullScreenCover` modals (podcasts, immersive player,
/// source form, options, etc.) never drop the alert or deadlock awaiting continuations.
@MainActor
final class TVTrustAlertPresenter {
    static let shared = TVTrustAlertPresenter()

    typealias PresentClosure = @MainActor (
        _ prompt: TVTrustPrompt,
        _ onResolve: @escaping @MainActor (Bool) -> Void,
        _ onUnexpectedDismiss: @escaping @MainActor () -> Void
    ) -> Bool

    private(set) var presentedPromptID: UUID?
    private(set) var activeOwnerID: UUID?
    private weak var presentedController: TVTrustAlertController?
    private var retryTask: Task<Void, Never>?
    private var retryCount = 0
    private var lastDesiredPrompt: TVTrustPrompt?
    private var lastResolve: (@MainActor (TVTrustPrompt, Bool) -> Void)?
    private var isSceneActive = true

    private let retryDelay: Duration
    private let maximumRetryAttempts: Int
    private let customPresent: PresentClosure?
    private let customDismiss: (@MainActor () -> Void)?

    init(
        retryDelay: Duration = .milliseconds(250),
        maximumRetryAttempts: Int = 20,
        present: PresentClosure? = nil,
        dismiss: (@MainActor () -> Void)? = nil
    ) {
        self.retryDelay = retryDelay
        self.maximumRetryAttempts = max(1, maximumRetryAttempts)
        self.customPresent = present
        self.customDismiss = dismiss
    }

    func synchronize(
        ownerID: UUID = UUID(),
        prompt: TVTrustPrompt?,
        isSceneActive: Bool,
        resolve: @escaping @MainActor (TVTrustPrompt, Bool) -> Void
    ) {
        guard let prompt else {
            // Never let a stale/outgoing host clear a prompt already claimed by another active host.
            guard activeOwnerID == nil || activeOwnerID == ownerID else { return }
            activeOwnerID = nil
            self.isSceneActive = isSceneActive
            self.lastDesiredPrompt = nil
            self.lastResolve = nil
            cancelRetry(resetCount: true)
            dismissPresentedAlert()
            return
        }

        let promptChanged = self.lastDesiredPrompt?.id != prompt.id
        self.activeOwnerID = ownerID
        self.isSceneActive = isSceneActive
        self.lastDesiredPrompt = prompt
        self.lastResolve = resolve

        if promptChanged {
            retryCount = 0
        }

        if let currentID = presentedPromptID, currentID != prompt.id {
            dismissPresentedAlert()
        }

        if presentedPromptID == prompt.id {
            // Confirm UIKit controller is still alive when using default presenter.
            if customPresent == nil, presentedController == nil {
                presentedPromptID = nil
            } else {
                cancelRetry(resetCount: true)
                return
            }
        }

        guard isSceneActive else {
            cancelRetry(resetCount: true)
            return
        }

        attemptPresent(prompt, resolve: resolve)
    }

    func detach(ownerID: UUID) {
        guard activeOwnerID == ownerID else { return }
        activeOwnerID = nil
        lastDesiredPrompt = nil
        lastResolve = nil
        isSceneActive = false
        cancelRetry(resetCount: true)
        dismissPresentedAlert()
    }

    func reset() {
        activeOwnerID = nil
        cancelRetry(resetCount: true)
        dismissPresentedAlert()
        lastDesiredPrompt = nil
        lastResolve = nil
    }

    private func attemptPresent(
        _ prompt: TVTrustPrompt,
        resolve: @escaping @MainActor (TVTrustPrompt, Bool) -> Void
    ) {
        cancelRetry(resetCount: false)
        let didPresent: Bool
        if let customPresent {
            didPresent = customPresent(
                prompt,
                { [weak self] approved in
                    self?.handleResolution(prompt: prompt, approved: approved, resolve: resolve)
                },
                { [weak self] in
                    self?.handleUnexpectedDismiss(for: prompt)
                }
            )
        } else {
            didPresent = presentViaUIKit(prompt, resolve: resolve)
        }

        if didPresent {
            presentedPromptID = prompt.id
            retryCount = 0
            return
        }

        retryCount += 1
        if retryCount >= maximumRetryAttempts {
            plog("⚠️ TV trust prompt timed out waiting for a presentable controller id=\(prompt.id.uuidString.prefix(8))")
            retryCount = 0
            resolve(prompt, false)
            return
        }

        let delay = retryDelay
        retryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled,
                  self.isSceneActive,
                  self.lastDesiredPrompt?.id == prompt.id,
                  let resolve = self.lastResolve else { return }
            self.attemptPresent(prompt, resolve: resolve)
        }
    }

    private func handleResolution(
        prompt: TVTrustPrompt,
        approved: Bool,
        resolve: @escaping @MainActor (TVTrustPrompt, Bool) -> Void
    ) {
        if presentedPromptID == prompt.id {
            presentedPromptID = nil
            presentedController = nil
        }
        if lastDesiredPrompt?.id == prompt.id {
            lastDesiredPrompt = nil
        }
        cancelRetry()
        resolve(prompt, approved)
    }

    private func handleUnexpectedDismiss(for prompt: TVTrustPrompt) {
        guard presentedPromptID == prompt.id else { return }
        presentedPromptID = nil
        presentedController = nil
        // If the request is still pending (e.g. a parent cover dismissed while another caller
        // still awaits trust), re-present on the new topmost controller instead of deadlocking.
        guard let desired = lastDesiredPrompt, desired.id == prompt.id,
              let resolve = lastResolve else { return }
        if isSceneActive {
            attemptPresent(desired, resolve: resolve)
        }
    }

    private func cancelRetry(resetCount: Bool = true) {
        retryTask?.cancel()
        retryTask = nil
        if resetCount {
            retryCount = 0
        }
    }

    private func dismissPresentedAlert() {
        presentedPromptID = nil
        if let customDismiss {
            customDismiss()
            return
        }
        guard let controller = presentedController else { return }
        controller.isResolved = true
        controller.onUnexpectedDismiss = nil
        presentedController = nil
        controller.dismiss(animated: true)
    }

    private func presentViaUIKit(
        _ prompt: TVTrustPrompt,
        resolve: @escaping @MainActor (TVTrustPrompt, Bool) -> Void
    ) -> Bool {
        guard let presenter = Self.topMostViewController() else { return false }
        let alert = TVTrustAlertController(title: prompt.title, message: prompt.message, preferredStyle: .alert)
        alert.onUnexpectedDismiss = { [weak self] in
            self?.handleUnexpectedDismiss(for: prompt)
        }
        alert.addAction(UIAlertAction(title: prompt.cancelTitle, style: .cancel) { [weak self, weak alert] _ in
            alert?.isResolved = true
            alert?.onUnexpectedDismiss = nil
            Task { @MainActor in
                self?.handleResolution(prompt: prompt, approved: false, resolve: resolve)
            }
        })
        alert.addAction(UIAlertAction(title: prompt.confirmTitle, style: .destructive) { [weak self, weak alert] _ in
            alert?.isResolved = true
            alert?.onUnexpectedDismiss = nil
            Task { @MainActor in
                self?.handleResolution(prompt: prompt, approved: true, resolve: resolve)
            }
        })
        presenter.present(alert, animated: true)
        presentedController = alert
        plog("🔐 TV trust prompt presented on topmost VC id=\(prompt.id.uuidString.prefix(8))")
        return true
    }

    static func selectPresentableWindow(from windows: [UIWindow], keyWindow: UIWindow? = nil) -> UIWindow? {
        if let keyWindow, !keyWindow.isHidden, keyWindow.rootViewController != nil {
            return keyWindow
        }
        let visible = windows.filter { !$0.isHidden && $0.rootViewController != nil }
        return visible.first(where: \.isKeyWindow) ?? visible.first
    }

    private static func topMostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let orderedScenes = scenes.sorted { lhs, rhs in
            (lhs.activationState == .foregroundActive ? 0 : 1)
                < (rhs.activationState == .foregroundActive ? 0 : 1)
        }
        var window: UIWindow?
        for scene in orderedScenes {
            if let candidate = selectPresentableWindow(from: scene.windows, keyWindow: scene.keyWindow) {
                window = candidate
                break
            }
        }
        guard var top = window?.rootViewController else { return nil }
        while let presented = top.presentedViewController {
            top = presented
        }
        guard !(top is UIAlertController),
              !top.isBeingDismissed,
              !top.isBeingPresented,
              top.viewIfLoaded?.window != nil else {
            return nil
        }
        return top
    }
}
#endif
