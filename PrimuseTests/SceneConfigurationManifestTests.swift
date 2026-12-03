import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// App 代理自己配主窗口场景之后,CarPlay 与外接屏仍要拿到 Info.plist 里登记的那份配置。
@MainActor
final class SceneConfigurationManifestTests: XCTestCase {
    func testFamilyShareInvitationsAreSupportedByInstalledAppAndSceneDelegate() {
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CKSharingSupported") as? Bool, true)
        XCTAssertTrue(PrimuseWindowSceneDelegate().responds(to:
            #selector(UIWindowSceneDelegate.windowScene(_:userDidAcceptCloudKitShareWith:))))
    }

    /// 内置的 Fanart.tv 项目 Key 从构建配置经 Info.plist 进来：键要在，没配时读出来是空，不是没展开的 `$(…)`。
    func testFanartProjectKeyIsDeclaredInTheInstalledInfoPlist() {
        XCTAssertNotNil(Bundle.main.object(forInfoDictionaryKey: "PrimuseFanartProjectKey") as? String)
        XCTAssertFalse(AppSecrets.fanartProjectKey.hasPrefix("$("))
        XCTAssertEqual(AppSecrets.fanartProjectKey, AppSecrets.fanartProjectKey.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func testCarPlayAndExternalDisplayResolveTheirManifestConfigurations() {
        let carPlay = UISceneSession.Role(rawValue: "CPTemplateApplicationSceneSessionRoleApplication")
        XCTAssertEqual(PrimuseAppDelegate.manifestConfigurationName(for: carPlay), "CarPlay")
        XCTAssertEqual(
            PrimuseAppDelegate.manifestConfigurationName(for: .windowExternalDisplayNonInteractive),
            "ExternalDisplay"
        )
        XCTAssertNil(PrimuseAppDelegate.manifestConfigurationName(for: .windowApplication))
    }

    func testWatchOfflineLyricsPreserveTheLastLineAtDuplicateTimes() {
        let lines = [
            WatchOfflineLyric(time: 5, text: "The lamps wake up"),
            WatchOfflineLyric(time: 10, text: "The last ferry slows"),
            WatchOfflineLyric(time: 10, text: "A light waits on the pier"),
            WatchOfflineLyric(time: 20, text: "The tide carries us home"),
        ]
        let cases: [(time: TimeInterval, current: String, next: String)] = [
            (2, "", lines[0].text),
            (5, lines[0].text, lines[1].text),
            (10, lines[2].text, lines[3].text),
            (15, lines[2].text, lines[3].text),
            (25, lines[3].text, ""),
            (.nan, lines[3].text, ""),
        ]

        for sample in cases {
            let result = WatchOfflineLyric.visibleLines(lines, at: sample.time)
            XCTAssertEqual(result.current, sample.current, "Time \(sample.time)")
            XCTAssertEqual(result.next, sample.next, "Time \(sample.time)")
        }
        let empty = WatchOfflineLyric.visibleLines([], at: 0)
        XCTAssertTrue(empty.current.isEmpty)
        XCTAssertTrue(empty.next.isEmpty)
    }

    func testExternalDisplayNowPlayingRendersInIndependentWindow() async throws {
        try await renderExternalDisplay(mode: .nowPlaying)
    }

    func testExternalDisplayImmersiveRendersInIndependentWindow() async throws {
        try await renderExternalDisplay(mode: .immersive)
    }

    private func renderExternalDisplay(mode: ExternalDisplayContentMode) async throws {
        let defaults = UserDefaults.standard
        let modeKey = ExternalDisplayContentMode.storageKey
        let previousMode = defaults.object(forKey: modeKey)
        defaults.set(mode.rawValue, forKey: modeKey)
        defer { defaults.set(previousMode, forKey: modeKey) }
        XCTAssertEqual(ExternalDisplayPreferences.shared.mode, mode)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let previousWindow = scene.keyWindow
        let appeared = expectation(description: "External display content appeared")
        let host = UIHostingController(rootView: ExternalDisplaySceneContent()
            .onAppear { appeared.fulfill() })
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        await fulfillment(of: [appeared], timeout: 5)
    }
}
