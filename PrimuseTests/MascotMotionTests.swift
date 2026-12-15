#if os(iOS)
import PrimuseKit
import UIKit
import SwiftUI
import XCTest
@testable import Primuse

/// 萌宠动画在 App 里的接线：「萌宠」是新增的备用图标，主图标和启动图都没动。冷启动开场不看图标，
/// 整页加载的小猴要选了萌宠图标才出现。
/// 判断规则本身（图标、开关、减弱动态效果、开场状态机、每一帧、延迟显示）在 PrimuseKit 的单测里。
@MainActor
final class MascotMotionTests: XCTestCase {
    func testLaunchArtworkMovesThenHoldsInBothAppearances() throws {
        func frame(_ progress: Double, dark: Bool) throws -> Data {
            let scene = MusicLaunchView(progress: progress, dark: dark).frame(width: 320, height: 568)
            return try XCTUnwrap(ImageRenderer(content: scene).uiImage?.pngData())
        }
        for dark in [false, true] {
            let start = try frame(0.2, dark: dark)
            let middle = try frame(0.54, dark: dark)
            let mark = try frame(1, dark: dark)
            let hold = try frame(1.6, dark: dark)
            XCTAssertNotEqual(start, middle)
            XCTAssertNotEqual(middle, mark)
            XCTAssertEqual(mark, hold)
        }
        let day = try frame(1, dark: false)
        let night = try frame(1, dark: true)
        XCTAssertNotEqual(day, night)
    }

    func testMascotIsANewAlternateIconAndThePrimaryIconIsUnchanged() throws {
        let suite = "MascotMotionTests.icons.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = AppIconService(defaults: defaults, supportsIcons: { true }, liveIconName: { nil },
                                     changeIcon: { _ in })
        let primary = try XCTUnwrap(service.options.first)
        XCTAssertEqual(primary.id, "")
        XCTAssertNil(primary.alternateName)
        XCTAssertEqual(primary.previewAsset, "AppIconPreview")
        let mascot = try XCTUnwrap(service.options.first { $0.id == MascotIconPolicy.iconName })
        XCTAssertEqual(mascot.alternateName, "AppIconMascot")
        XCTAssertTrue(mascot.supportsAppearance)
        XCTAssertNotNil(UIImage(named: mascot.previewAsset))
        XCTAssertNotNil(UIImage(named: "AppIconMascotMark"))
        // 原来的备用图标都还在。
        for kept in ["AppIcon20", "AppIcon19", "AppIcon22", "AppIcon23", "AppIcon15", "AppIcon12"] {
            XCTAssertTrue(service.options.contains { $0.id == kept }, kept)
        }
        XCTAssertEqual(service.hiddenOptions.map(\.id), ["AppIconGroove"])
    }

    func testChoosingTheMascotIconAndSwitchingBackFollowsTheSystemIcon() async throws {
        let suite = "MascotMotionTests.switch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let system = LiveIcon()
        let service = AppIconService(defaults: defaults, supportsIcons: { true }, liveIconName: { system.name },
                                     changeIcon: { system.name = $0 })
        XCTAssertFalse(MascotIconPolicy.isMascotIcon(system.name))
        let mascot = try XCTUnwrap(service.options.first { $0.id == MascotIconPolicy.iconName })
        let chosen = await service.setIcon(mascot)
        XCTAssertTrue(chosen)
        XCTAssertTrue(MascotIconPolicy.isMascotIcon(system.name))
        let back = await service.setIcon(service.options[0])
        XCTAssertTrue(back)
        XCTAssertFalse(MascotIconPolicy.isMascotIcon(system.name))
    }

    func testToggleIsFoundNextToTheIconPicker() {
        let id = "appearance.mascotAnimations"
        XCTAssertEqual(SettingsCatalog.byID[id]?.page, .appearance)
        XCTAssertEqual(SettingsCatalog.byID[id]?.anchorID, "appearance.appIcon")
        for query in ["猿音", "小猴", "启动动画", "加载动画", "monkey", "splash"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == id }, query)
        }
        // 界面上不再叫「萌宠」：旧名字搜不到这一项。
        for retired in ["萌宠", "mascot"] {
            XCTAssertFalse(SettingsCatalog.search(retired).contains { $0.id == id }, retired)
        }
    }

    func testToggleUsesTheSharedKeyAndDefaultsOn() throws {
        let suite = "MascotMotionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(MascotMotionPreferences.isEnabled(in: defaults))
        defaults.set(false, forKey: MascotMotionPreferences.storageKey)
        XCTAssertFalse(MascotMotionPreferences.isEnabled(in: defaults))
    }

    func testToggleHintMentionsTheLoadingMonkeyOnlyWithTheMascotIcon() {
        XCTAssertEqual(MascotMotionSettingsSection.footerKey(isMascotIconSelected: true),
                       LocalizedStringKey("mascot_animations_footer"))
        XCTAssertEqual(MascotMotionSettingsSection.footerKey(isMascotIconSelected: false),
                       LocalizedStringKey("mascot_animations_footer_launch_only"))
        for key in ["mascot_animations_footer", "mascot_animations_footer_launch_only"] {
            XCTAssertNotEqual(Bundle.main.localizedString(forKey: key, value: nil, table: nil), key, key)
        }
    }

    func testPoseFramesShareOneCanvas() throws {
        let jump = try XCTUnwrap(UIImage(named: "MascotJump"))
        let listen = try XCTUnwrap(UIImage(named: "MascotListen"))
        XCTAssertEqual(jump.size.width / jump.size.height, MascotArt.aspect, accuracy: 0.001)
        XCTAssertEqual(jump.size, listen.size)
    }

    func testSystemLaunchScreenIsUntouched() throws {
        let launch = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "UILaunchScreen") as? [String: Any])
        XCTAssertTrue(launch.isEmpty, "\(launch)")
        XCTAssertNil(UIColor(named: "LaunchScreenBackground"))
    }

    func testTestsAndSecondWindowsNeverGetTheOpening() {
        let gate = MascotLaunchGate()
        XCTAssertNil(gate.claimColdLaunch())
        XCTAssertNil(gate.claimColdLaunch())
    }

    @MainActor
    private final class LiveIcon {
        var name: String?
    }
}
#endif
