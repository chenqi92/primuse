import Foundation
import Testing
@testable import PrimuseKit

@Suite struct TVNavigationStyleTests {
    @Test func olderSystemsOnlyHaveTheClassicBarAndAreNeverAsked() {
        for stored in [nil, "sidebar", "classic", "garbage"] as [String?] {
            for existing in [true, false] {
                let decision = TVNavigationStylePolicy.decide(
                    storedRawValue: stored, hasBeenPrompted: false, supportsSidebar: false, isExistingUser: existing
                )
                #expect(decision == .init(style: .classic, storesStyle: nil, marksPrompted: false, shouldPrompt: false))
            }
        }
        #expect(TVNavigationStyle.resolved("sidebar", supportsSidebar: false) == .classic)
    }

    @Test func freshInstallsStartOnTheSidebarWithoutBeingAsked() {
        let decision = TVNavigationStylePolicy.decide(
            storedRawValue: nil, hasBeenPrompted: false, supportsSidebar: true, isExistingUser: false
        )
        #expect(decision == .init(style: .sidebar, storesStyle: .sidebar, marksPrompted: true, shouldPrompt: false))
    }

    @Test func upgradingUsersKeepTheClassicBarUntilTheyAnswer() {
        let first = TVNavigationStylePolicy.decide(
            storedRawValue: nil, hasBeenPrompted: false, supportsSidebar: true, isExistingUser: true
        )
        #expect(first == .init(style: .classic, storesStyle: .classic, marksPrompted: false, shouldPrompt: true))
        // 弹出来之前就退出了:下次启动还问。
        let relaunch = TVNavigationStylePolicy.decide(
            storedRawValue: "classic", hasBeenPrompted: false, supportsSidebar: true, isExistingUser: true
        )
        #expect(relaunch.shouldPrompt)
        #expect(relaunch.style == .classic)
        #expect(relaunch.storesStyle == nil)
    }

    @Test func answeredChoicesAreKeptAndNotAskedAgain() {
        for style in TVNavigationStyle.allCases {
            let decision = TVNavigationStylePolicy.decide(
                storedRawValue: style.rawValue, hasBeenPrompted: true, supportsSidebar: true, isExistingUser: true
            )
            #expect(decision == .init(style: style, storesStyle: nil, marksPrompted: false, shouldPrompt: false))
        }
        // 已经在侧栏上(新装或者在设置里换过)的不问。
        let onSidebar = TVNavigationStylePolicy.decide(
            storedRawValue: "sidebar", hasBeenPrompted: false, supportsSidebar: true, isExistingUser: true
        )
        #expect(!onSidebar.shouldPrompt)
    }

    @Test func unknownStoredValuesFallBackLikeNothingWasStored() {
        let existing = TVNavigationStylePolicy.decide(
            storedRawValue: "floating", hasBeenPrompted: false, supportsSidebar: true, isExistingUser: true
        )
        #expect(existing.style == .classic && existing.shouldPrompt)
        #expect(TVNavigationStyle.resolved("floating", supportsSidebar: true) == .classic)
        #expect(TVNavigationStyle.resolved(nil, supportsSidebar: true) == .classic)
        #expect(TVNavigationStyle.resolved("sidebar", supportsSidebar: true) == .sidebar)
    }
}
