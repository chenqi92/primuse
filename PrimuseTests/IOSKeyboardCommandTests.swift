#if os(iOS)
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class IOSKeyboardCommandTests: XCTestCase {
    func testKeyboardNotificationNamesAreDistinct() {
        let names: [Notification.Name] = [
            .primuseIOSFocusSearch,
            .primuseIOSOpenSettings,
            .primuseIOSSelectTab,
            .primuseIOSToggleNowPlaying,
            .primuseIOSToggleQueue,
            .primuseIOSNavigateBack,
        ]
        XCTAssertEqual(Set(names).count, names.count)
    }

    func testKeyboardPolicyClampsSeekAndVolume() {
        XCTAssertEqual(
            IOSKeyboardCommandPolicy.seekTarget(currentTime: 12, duration: 100, delta: 10),
            22
        )
        XCTAssertNil(
            IOSKeyboardCommandPolicy.adjustedVolume(
                current: 0.5,
                delta: 0.05,
                applicationVolumeEnabled: false
            )
        )
        XCTAssertEqual(
            IOSKeyboardCommandPolicy.adjustedVolume(
                current: 0.5,
                delta: 0.05,
                applicationVolumeEnabled: true
            ) ?? -1,
            0.55,
            accuracy: 0.001
        )
    }
}
#endif
