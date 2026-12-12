import Foundation
import Testing
@testable import PrimuseKit

@Suite struct TVSidebarExitPolicyTests {
    @Test func coldLaunchSidebarFocusIsInterceptedOnce() {
        var policy = TVSidebarExitPolicy()
        policy.focusChanged(inSidebar: true, at: 10)
        #expect(policy.entrySource == .launch)
        #expect(policy.shouldInterceptExitInSidebar)
        // 拦过一次就算用掉:内容接不住焦点时,下一次返回键照常退出。
        policy.consumeInterceptedExit()
        #expect(!policy.shouldInterceptExitInSidebar)
    }

    @Test func leftMoveFromContentIsInterceptedButMenuTwiceStillExits() {
        var policy = TVSidebarExitPolicy()
        policy.focusChanged(inSidebar: false, at: 1)
        #expect(policy.hasVisitedContent)
        #expect(!policy.shouldInterceptExitInSidebar)

        // 在内容里往左误进了侧栏(没按返回键)。
        policy.focusChanged(inSidebar: true, at: 3)
        #expect(policy.entrySource == .leftNavigation)
        #expect(policy.shouldInterceptExitInSidebar)

        // 回到内容,再故意按返回展开侧栏:这一次再按返回就该退出。
        policy.focusChanged(inSidebar: false, at: 4)
        policy.noteMenuPressed(at: 5)
        policy.focusChanged(inSidebar: true, at: 5.15)
        #expect(policy.entrySource == .menuCommand)
        #expect(!policy.shouldInterceptExitInSidebar)
    }

    @Test func menuPressOutsideTheWindowCountsAsLeftNavigation() {
        var policy = TVSidebarExitPolicy()
        policy.focusChanged(inSidebar: false, at: 1)
        policy.noteMenuPressed(at: 2)
        policy.focusChanged(inSidebar: true, at: 2 + TVSidebarExitPolicy.menuCorrelationWindow + 0.01)
        #expect(policy.entrySource == .leftNavigation)
        #expect(policy.shouldInterceptExitInSidebar)
    }

    @Test func menuPressInsideTheSidebarIsNotRemembered() {
        var policy = TVSidebarExitPolicy()
        policy.focusChanged(inSidebar: false, at: 1)
        policy.focusChanged(inSidebar: true, at: 2)
        // 焦点已经在侧栏里:这一下返回键是要退出,不能留到下一次进侧栏时当成「按返回进来的」。
        policy.noteMenuPressed(at: 3)
        policy.focusChanged(inSidebar: false, at: 3.1)
        policy.focusChanged(inSidebar: true, at: 3.2)
        #expect(policy.entrySource == .leftNavigation)
    }

    @Test func movingInsideTheSidebarKeepsHowItWasEntered() {
        var policy = TVSidebarExitPolicy()
        policy.focusChanged(inSidebar: false, at: 1)
        policy.noteMenuPressed(at: 2)
        policy.focusChanged(inSidebar: true, at: 2.1)
        policy.focusChanged(inSidebar: true, at: 2.5)
        #expect(policy.entrySource == .menuCommand)
        policy.focusChanged(inSidebar: false, at: 3)
        #expect(policy.entrySource == .none)
        #expect(!policy.isSidebarFocused)
        #expect(!policy.shouldInterceptExitInSidebar)
    }
}
