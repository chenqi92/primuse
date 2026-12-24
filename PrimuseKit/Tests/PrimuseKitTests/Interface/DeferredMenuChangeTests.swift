import Foundation
import Testing
@testable import PrimuseKit

@Suite("A menu choice that replaces the page waits until the menu has closed")
@MainActor
struct DeferredMenuChangeTests {
    private final class Page {
        var applied: [String] = []
        var stored = ""
    }

    @Test("Nothing changes while the menu is closing, then the last choice is applied once")
    func appliesTheLastChoiceOnce() async throws {
        let page = Page()
        let menu = DeferredMenuChange(delay: .milliseconds(60))
        for choice in ["classic", "evening", "classic", "morning"] {
            menu.run { page.applied.append(choice) }
        }
        #expect(page.applied.isEmpty)
        try await waitUntil { !page.applied.isEmpty }
        #expect(page.applied == ["morning"])
        try await Task.sleep(for: .milliseconds(120))
        #expect(page.applied == ["morning"])
    }

    @Test("Two separate choices are both applied, even when nothing holds on to them")
    func separateChoicesAreAllApplied() async throws {
        let page = Page()
        for choice in ["move", "delete"] {
            DeferredMenuChange(delay: .milliseconds(60)).run { page.applied.append(choice) }
        }
        #expect(page.applied.isEmpty)
        try await waitUntil { page.applied.count == 2 }
        #expect(page.applied.sorted() == ["delete", "move"])
    }

    @Test("The change works on what is stored by then, so a layout that arrived meanwhile is kept")
    func seesWhatArrivedMeanwhile() async throws {
        let page = Page()
        let menu = DeferredMenuChange(delay: .milliseconds(60))
        var workspace = HomeFreeformWorkspace()
        let evening = workspace.createScheme(name: "Evening")
        page.stored = workspace.encoded()
        menu.run {
            var next = HomeFreeformWorkspace.decode(page.stored)
            next.selectClassic()
            page.stored = next.encoded()
        }
        // 菜单还没收起来，另一台设备新建的方案经 iCloud 到了。
        workspace.createScheme(name: "Weekend", activate: false)
        page.stored = workspace.encoded()

        try await waitUntil { HomeFreeformWorkspace.decode(page.stored).activeMode == .classic }
        let result = HomeFreeformWorkspace.decode(page.stored)
        #expect(result.activeMode == .classic)
        #expect(result.schemes.map(\.name) == ["Evening", "Weekend"])
        #expect(result.schemes.first?.id == evening.id)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
