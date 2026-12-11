import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// 播放页音质标签的设置:默认值、自己关过的不受新默认值影响、随 iCloud / 备份 / 扫码直传走、设置搜索里找得到,
/// 以及标签上用到的系统符号在这台系统上真的有。
@MainActor
final class NowPlayingAudioTagSettingsTests: XCTestCase {
    func testDefaultsShowTheIconAndTierTextWithoutTierColors() {
        XCTAssertTrue(PlayerAppearancePreferences.audioInfoShowsSymbolByDefault)
        XCTAssertTrue(PlayerAppearancePreferences.audioInfoShowsTierByDefault)
        XCTAssertFalse(PlayerAppearancePreferences.audioInfoTierColorsByDefault)
    }

    /// 新默认值只给没动过这一项的人:存过 false 的(自己关过)读出来仍是 false。
    func testStoredChoiceWinsOverTheNewIconDefault() throws {
        let name = "NowPlayingAudioTagSettingsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let key = PlayerAppearancePreferences.audioInfoShowsSymbolKey

        let untouched = AppStorage(
            wrappedValue: PlayerAppearancePreferences.audioInfoShowsSymbolByDefault, key, store: defaults
        )
        XCTAssertTrue(untouched.wrappedValue)

        defaults.set(false, forKey: key)
        let turnedOff = AppStorage(
            wrappedValue: PlayerAppearancePreferences.audioInfoShowsSymbolByDefault, key, store: defaults
        )
        XCTAssertFalse(turnedOff.wrappedValue)
    }

    func testBadgeSettingsTravelWithICloudBackupAndShare() {
        let keys = [
            PlayerAppearancePreferences.audioInfoTagStyleKey,
            PlayerAppearancePreferences.audioInfoShowsSymbolKey,
            PlayerAppearancePreferences.audioInfoShowsTierKey,
            PlayerAppearancePreferences.audioInfoTierColorsKey,
            PlayerAppearancePreferences.audioInfoDetailModeKey,
        ]
        for key in keys {
            XCTAssertTrue(InterfaceLayoutSync.keys.contains(key), key)
            XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key), key)
            XCTAssertTrue(ListeningShareSettingsPolicy.allowedKeys.contains(key), key)
        }
        for style in NowPlayingAudioTagStyle.allCases {
            XCTAssertNoThrow(try ListeningShareSettingsPolicy.validate(
                ListeningShareSettingsPolicy.encode(style.rawValue),
                key: PlayerAppearancePreferences.audioInfoTagStyleKey
            ))
        }
    }

    func testNewBadgeSettingsAreSearchable() throws {
        let expectations: [String: [String]] = [
            "appearance.audioInfoStyle": ["胶囊", "渐变", "capsule", "gradient"],
            "appearance.audioInfoTierColors": ["按档位着色", "tier color"],
            "appearance.audioInfoShowsTier": ["档位文字", "quality label"],
            "appearance.audioInfoShowsSymbol": ["波形", "杜比", "waveform", "Dolby Atmos"],
        ]
        for (id, queries) in expectations {
            let definition = try XCTUnwrap(SettingsCatalog.byID[id], id)
            XCTAssertEqual(definition.iosPage, .player, id)
            XCTAssertNil(definition.macPage, id)
            // 这几行只在音频信息打开时出现,搜索落到总是在的那一行。
            XCTAssertEqual(definition.anchorID, "appearance.audioInfo", id)
            for query in queries {
                XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, "\(id) \(query)")
            }
        }
    }

    /// 标签上用到的系统符号(档位一族和杜比全景声那一枚)在这台系统上都画得出来。
    func testEveryBadgeSymbolExistsOnThisSystem() {
        var names = AudioQuality.allCases.flatMap { quality in
            [false, true].map { NowPlayingAudioTagBadgePolicy.symbolName(for: quality, isTranscoded: $0) }
        }
        names.append(NowPlayingAudioTagBadgePolicy.spatialAudioSymbolName)
        for name in Set(names) {
            #if canImport(UIKit)
            XCTAssertNotNil(UIImage(systemName: name), name)
            #elseif canImport(AppKit)
            XCTAssertNotNil(NSImage(systemSymbolName: name, accessibilityDescription: nil), name)
            #endif
        }
    }

    func testEveryStyleHasALocalizedTitle() {
        for style in NowPlayingAudioTagStyle.allCases {
            let title = Bundle.main.localizedString(forKey: style.titleKey, value: nil, table: nil)
            XCTAssertNotEqual(title, style.titleKey, style.rawValue)
        }
    }
}
