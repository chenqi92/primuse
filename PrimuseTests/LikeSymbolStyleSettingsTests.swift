import PrimuseKit
import XCTest
@testable import Primuse

/// 「喜欢的图标」(心形 / 五角星)这个设置的登记:随 iCloud、设置备份、扫码直传走,设置搜索里找得到。
@MainActor
final class LikeSymbolStyleSettingsTests: XCTestCase {
    func testLikeSymbolStyleIsSyncedBackedUpSharedAndSearchable() throws {
        for key in LikeSymbolStyle.preferenceKeys {
            XCTAssertTrue(InterfaceLayoutSync.keys.contains(key), key)
            XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key), key)
            XCTAssertTrue(ListeningShareSettingsPolicy.allowedKeys.contains(key), key)
        }
        let definition = try XCTUnwrap(SettingsCatalog.byID["library.likeSymbolStyle"])
        XCTAssertEqual(definition.iosPage, .libraryDisplay)
        XCTAssertEqual(definition.macPage, .appearance)
        for query in ["五角星", "心形", "star", "heart"] {
            XCTAssertTrue(SettingsCatalog.search(query).map(\.id).contains("library.likeSymbolStyle"), query)
        }
    }

    /// 扫码直传只收得下认得的值;两种样式的存储值都能通过校验。
    func testBothStylesPassTheShareValidation() throws {
        for style in LikeSymbolStyle.allCases {
            let data = try ListeningShareSettingsPolicy.encode(style.rawValue)
            XCTAssertNoThrow(try ListeningShareSettingsPolicy.validate(data, key: LikeSymbolStyle.storageKey))
        }
    }

    /// 视图读的是同一个现值:设置里改了,主线程上马上读到新值;改回心形时图标名和原来一模一样。
    func testCurrentStyleFollowsTheStoredSetting() {
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: LikeSymbolStyle.storageKey)
        defer {
            if let previous {
                defaults.set(previous, forKey: LikeSymbolStyle.storageKey)
            } else {
                defaults.removeObject(forKey: LikeSymbolStyle.storageKey)
            }
        }
        defaults.set(LikeSymbolStyle.star.rawValue, forKey: LikeSymbolStyle.storageKey)
        XCTAssertEqual(LikeSymbolStyle.current, .star)
        XCTAssertEqual(LikeSymbolStyle.current.symbol(isLiked: true), "star.fill")
        defaults.set(LikeSymbolStyle.heart.rawValue, forKey: LikeSymbolStyle.storageKey)
        XCTAssertEqual(LikeSymbolStyle.current, .heart)
        XCTAssertEqual(LikeSymbolStyle.current.symbol(isLiked: true), "heart.fill")
        XCTAssertEqual(LikeSymbolStyle.current.symbol(isLiked: false), "heart")
    }
}
