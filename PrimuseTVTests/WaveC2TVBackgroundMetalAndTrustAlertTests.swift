#if os(tvOS)
import PrimuseKit
import XCTest
@testable import PrimuseTV

@MainActor
final class WaveC2TVBackgroundMetalAndTrustAlertTests: XCTestCase {
    // MARK: - TV-47: TVImmersivePresentationActivity suspends on inactive/background scene

    func testImmersivePresentationSuspendsOnInactiveSceneAndHonorsModalCoverOnReturn() {
        var activity = TVImmersivePresentationActivity()
        activity.handle(.appeared)
        XCTAssertTrue(activity.isRenderingActive)

        activity.handle(.sceneBecameInactive)
        XCTAssertTrue(activity.isMounted)
        XCTAssertFalse(activity.isRenderingActive)

        // Returning active resumes rendering when not covered.
        activity.handle(.sceneBecameActive)
        XCTAssertTrue(activity.isRenderingActive)

        // If a queue cover is presented and app backgrounds then returns, rendering stays suspended until cover dismisses.
        activity.handle(.queuePresented)
        activity.handle(.sceneBecameInactive)
        activity.handle(.sceneBecameActive)
        XCTAssertFalse(activity.isRenderingActive)

        activity.handle(.queueDismissed)
        XCTAssertTrue(activity.isRenderingActive)
    }

    // MARK: - TV-45: TVTrustAlertPresenter retries modal transition and never deadlocks

    func testTrustAlertPresenterRetriesTransientTransitionAndResolves() async {
        var attempts = 0
        var capturedResolve: (@MainActor (Bool) -> Void)?
        let presenter = TVTrustAlertPresenter(
            retryDelay: .milliseconds(10),
            maximumRetryAttempts: 5,
            present: { _, onResolve, _ in
                attempts += 1
                if attempts < 2 { return false }
                capturedResolve = onResolve
                return true
            },
            dismiss: {}
        )

        let prompt = TVTrustPrompt.insecureHTTP(id: UUID(), endpoint: "http://podcast.example.com", purpose: .podcast)
        var resolvedValue: Bool?
        presenter.synchronize(prompt: prompt, isSceneActive: true) { _, approved in
            resolvedValue = approved
        }

        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(presenter.presentedPromptID, prompt.id)
        XCTAssertNil(resolvedValue)

        capturedResolve?(true)
        XCTAssertEqual(resolvedValue, true)
        XCTAssertNil(presenter.presentedPromptID)
    }

    func testTrustAlertPresenterRejectsAfterRetryLimitInsteadOfDeadlocking() async {
        let presenter = TVTrustAlertPresenter(
            retryDelay: .milliseconds(5),
            maximumRetryAttempts: 3,
            present: { _, _, _ in false },
            dismiss: {}
        )

        let prompt = TVTrustPrompt.certificate(id: UUID(), endpoint: "https://nas.example.com")
        let rejected = expectation(description: "presenter rejects after retry exhaustion")
        var resolvedValue: Bool?
        presenter.synchronize(prompt: prompt, isSceneActive: true) { _, approved in
            resolvedValue = approved
            rejected.fulfill()
        }

        await fulfillment(of: [rejected], timeout: 2)
        XCTAssertEqual(resolvedValue, false)
    }

    func testTrustAlertPresenterRecoversFromUnexpectedParentModalDismissal() async {
        var presentCount = 0
        var unexpectedDismiss: (@MainActor () -> Void)?
        let presenter = TVTrustAlertPresenter(
            retryDelay: .milliseconds(10),
            maximumRetryAttempts: 3,
            present: { _, _, onUnexpectedDismiss in
                presentCount += 1
                unexpectedDismiss = onUnexpectedDismiss
                return true
            },
            dismiss: {}
        )

        let prompt = TVTrustPrompt.insecureHTTP(id: UUID(), endpoint: "http://radio.example.com", purpose: .radioPlaylist)
        presenter.synchronize(prompt: prompt, isSceneActive: true) { _, _ in }
        XCTAssertEqual(presentCount, 1)

        // Parent fullScreenCover tears down unexpectedly while prompt is still pending -> re-presents on new top VC.
        unexpectedDismiss?()
        XCTAssertEqual(presentCount, 2)
        XCTAssertEqual(presenter.presentedPromptID, prompt.id)
    }

    func testTVServerCertificateTrustStorePreCancelledTaskReturnsFalseWithoutHanging() async {
        let store = TVServerCertificateTrustStore.shared
        let task = Task { @MainActor in
            await store.requestInsecureHTTPTrust(endpoint: "http://cancelled-\(UUID().uuidString).example.com", purpose: .podcast)
        }
        task.cancel()
        let approved = await task.value
        XCTAssertFalse(approved)
    }

    func testTrustAlertPresenterOwnerHandoffDoesNotClobberPromptOnPlayerDismissal() {
        var presentCount = 0
        var dismissCount = 0
        var latestResolve: (@MainActor (Bool) -> Void)?
        var latestUnexpectedDismiss: (@MainActor () -> Void)?
        let presenter = TVTrustAlertPresenter(
            retryDelay: .milliseconds(10),
            maximumRetryAttempts: 3,
            present: { _, onResolve, onUnexpectedDismiss in
                presentCount += 1
                latestResolve = onResolve
                latestUnexpectedDismiss = onUnexpectedDismiss
                return true
            },
            dismiss: { dismissCount += 1 }
        )

        let rootOwner = UUID()
        let playerOwner = UUID()
        let prompt = TVTrustPrompt.certificate(id: UUID(), endpoint: "https://handoff.example.com")
        var resolvedValue: Bool?

        // 1. Presented player host claims and presents prompt P.
        presenter.synchronize(ownerID: playerOwner, prompt: prompt, isSceneActive: true) { _, approved in
            resolvedValue = approved
        }
        XCTAssertEqual(presentCount, 1)
        XCTAssertEqual(presenter.activeOwnerID, playerOwner)

        // 2. Player begins dismissing -> TVRoot immediately claims ownership of prompt P.
        presenter.synchronize(ownerID: rootOwner, prompt: prompt, isSceneActive: true) { _, approved in
            resolvedValue = approved
        }
        XCTAssertEqual(presenter.activeOwnerID, rootOwner)

        // 3. Outgoing player's onDisappear detaches (and even a stale nil sync) must NOT clobber TVRoot's prompt.
        presenter.detach(ownerID: playerOwner)
        presenter.synchronize(ownerID: playerOwner, prompt: nil, isSceneActive: false) { _, _ in }
        XCTAssertEqual(dismissCount, 0)
        XCTAssertEqual(presenter.activeOwnerID, rootOwner)
        XCTAssertEqual(presenter.presentedPromptID, prompt.id)
        XCTAssertNil(resolvedValue)

        // 4. When the dismissing cover tears down the old alert controller, presenter re-presents under TVRoot and resolves.
        latestUnexpectedDismiss?()
        XCTAssertEqual(presentCount, 2)
        latestResolve?(true)
        XCTAssertEqual(resolvedValue, true)
        XCTAssertNil(presenter.presentedPromptID)
    }

    func testTrustAlertPresenterSelectPresentableWindowSkipsHiddenAndRootlessWindows() {
        let hiddenKey = UIWindow()
        hiddenKey.rootViewController = UIViewController()
        hiddenKey.isHidden = true

        let rootless = UIWindow()
        rootless.isHidden = false
        rootless.rootViewController = nil

        let visibleRooted = UIWindow()
        visibleRooted.rootViewController = UIViewController()
        visibleRooted.isHidden = false

        let selected = TVTrustAlertPresenter.selectPresentableWindow(
            from: [hiddenKey, rootless, visibleRooted],
            keyWindow: hiddenKey
        )
        XCTAssertTrue(selected === visibleRooted)
    }
}
#endif
