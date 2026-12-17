#if os(tvOS)
import XCTest
import PrimuseKit
@testable import PrimuseTV

@MainActor
final class TVHomeStyleTests: XCTestCase {
    private func preferences() throws -> UserDefaults {
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return preferences
    }

    func testFirstUseAndUpgradePromptOnceWithoutSwallowingNavigationChoice() throws {
        for navigation in [true, false] {
            let defaults = try preferences()
            XCTAssertNil(TVLaunchStylePrompt.pending(defaults: defaults, navigation: nil))
            XCTAssertEqual(TVLaunchStylePrompt.pending(defaults: defaults, navigation: navigation), .home)
            TVHomeStyle.record(.charts, launch: true, defaults: defaults)
            XCTAssertEqual(TVLaunchStylePrompt.pending(defaults: defaults, navigation: navigation),
                           navigation ? .navigation : nil)
            XCTAssertEqual(TVHomeStyle.resolved(defaults.string(forKey: TVHomeStyle.storageKey)), .charts)
            defaults.set(true, forKey: TVNavigationStyle.promptedKey)
            XCTAssertNil(TVLaunchStylePrompt.pending(defaults: defaults, navigation: true))
        }
    }

    func testMenuDismissalKeepsOriginalHomeAndSettingsCanStillSwitch() throws {
        let defaults = try preferences()
        defaults.set("original", forKey: TVHomeLayout.storageKey)
        TVHomeStyle.record(nil, launch: false, defaults: defaults)
        XCTAssertEqual(TVLaunchStylePrompt.pending(defaults: defaults, navigation: false), .home)
        TVHomeStyle.record(nil, launch: true, defaults: defaults)
        XCTAssertNil(TVLaunchStylePrompt.pending(defaults: defaults, navigation: false))
        XCTAssertEqual(TVHomeStyle.resolved(defaults.string(forKey: TVHomeStyle.storageKey)), .classic)
        for style in TVHomeStyle.allCases {
            TVHomeStyle.record(style, launch: false, defaults: defaults)
            TVHomeStyle.record(nil, launch: false, defaults: defaults)
            XCTAssertEqual(TVHomeStyle.resolved(defaults.string(forKey: TVHomeStyle.storageKey)), style)
            XCTAssertEqual(defaults.string(forKey: TVHomeLayout.storageKey), "original")
        }
    }

    func testEarlySettingsSelectionSuppressesLaunchPromptAndPreservesSectionOrder() throws {
        let defaults = try preferences()
        TVHomeStyle.record(.recommendations, launch: false, defaults: defaults)
        XCTAssertNil(TVLaunchStylePrompt.pending(defaults: defaults, navigation: false))
        let saved: [TVHomeSection] = [.genres, .albumPick, .radio, .recommendations, .homeScenes]
        XCTAssertEqual(TVHomeStyle.recommendations.sections(saved), [.genres, .radio, .homeScenes])
        XCTAssertEqual(TVHomeStyle.charts.sections(saved), [.genres, .radio, .recommendations, .homeScenes])
        XCTAssertEqual(TVHomeStyle.classic.sections(saved), saved)
        XCTAssertEqual(TVHomeStyle.resolved("unknown"), .classic)
    }

    func testRotationIsBoundedWrapsAndProtectsFocusedPlayback() {
        let ids = TVHomeRotation.candidates(first: "a", picks: ["b", "a", "b", "c", "d", "e", "f", "g"])
        XCTAssertEqual(ids, ["a", "b", "c", "d", "e", "f"])
        XCTAssertEqual(TVHomeRotation.next(in: ids, current: "f", by: 1), "a")
        XCTAssertEqual(TVHomeRotation.next(in: ids, current: "a", by: -1), "f")
        XCTAssertNil(TVHomeRotation.next(in: ["a"], current: "a", by: 1))
        XCTAssertFalse(TVHomeRotation.canAdvance(count: 1, visible: true, automatic: true, focus: nil))
        XCTAssertFalse(TVHomeRotation.canAdvance(count: 6, visible: false, automatic: true, focus: nil))
        XCTAssertFalse(TVHomeRotation.canAdvance(count: 6, visible: true, automatic: false, focus: nil))
        XCTAssertFalse(TVHomeRotation.canAdvance(count: 6, visible: true, automatic: true, focus: "home.play"))
        XCTAssertTrue(TVHomeRotation.canAdvance(count: 6, visible: true, automatic: true, focus: "home.rotate.next"))
        XCTAssertTrue(TVHomeRotation.canAdvance(count: 6, visible: true, automatic: true, focus: nil))
    }
}
#endif
