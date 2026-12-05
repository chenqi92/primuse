import PrimuseKit
import XCTest
@testable import Primuse

/// 「播放队列跟随播放页深色」(#553):默认关(保持 #423 的样子),随 iCloud、设置备份、扫码直传、
/// 一起听的设置包一起走,在设置搜索里搜得到。
@MainActor
final class PlayerQueuePresentationTests: XCTestCase {
    func testQueueFollowsDarkPlayerIsOffByDefault() {
        XCTAssertFalse(PlayerAppearancePreferences.queueFollowsDarkPlayerByDefault)
        XCTAssertFalse(PlayerAppearancePreferences.queueFollowsDarkPlayerKey.contains("."))
    }

    func testQueueFollowsDarkPlayerIsSyncedBackedUpSharedAndSearchable() {
        for key in PlayerAppearancePreferences.queuePresentationPreferenceKeys {
            XCTAssertTrue(InterfaceLayoutSync.keys.contains(key), key)
            XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key), key)
            XCTAssertTrue(ListeningShareSettingsPolicy.allowedKeys.contains(key), key)
        }
        XCTAssertTrue(SettingsCatalog.search("队列").map(\.id).contains("appearance.playerQueueFollowsDark"))
        #if os(iOS)
        XCTAssertEqual(SettingsCatalog.byID["appearance.playerQueueFollowsDark"]?.anchorID, "appearance.playerQueueFollowsDark")
        #endif
    }
}
