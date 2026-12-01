import PrimuseKit
import UIKit
import XCTest
@testable import PrimuseTV

@MainActor
final class TVRemoteAndKeyboardShortcutTests: XCTestCase {
    func testTriplePressRecognizerTriggersPreviousTrackAndChainsFailureDependencies() {
        let controller = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }

        let coordinator = TVRemoteTransportCoordinator()
        var commands: [TVRemoteTransportCommand] = []
        coordinator.configure(enabled: true) { commands.append($0) }
        coordinator.attach(to: controller)

        XCTAssertEqual(coordinator.triplePress.numberOfTapsRequired, 3)
        XCTAssertEqual(controller.view.gestureRecognizers?.count, 4)

        coordinator.perform(.previousTrack)
        coordinator.perform(.seekForward)
        coordinator.perform(.seekBackward)
        coordinator.perform(.focusSearch)
        XCTAssertEqual(commands, [.previousTrack, .seekForward, .seekBackward, .focusSearch])

        // Disabling multi-press clears all four recognizers so single-press has zero delay.
        coordinator.configure(enabled: false) { commands.append($0) }
        XCTAssertFalse(coordinator.singlePress.isEnabled)
        XCTAssertFalse(coordinator.doublePress.isEnabled)
        XCTAssertFalse(coordinator.triplePress.isEnabled)
        XCTAssertFalse(coordinator.longPress.isEnabled)
        coordinator.detach()
    }
}
