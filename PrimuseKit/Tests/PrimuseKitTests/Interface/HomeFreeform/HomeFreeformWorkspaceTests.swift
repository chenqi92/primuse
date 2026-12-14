import Foundation
import Testing
@testable import PrimuseKit

@Suite("Home freeform workspace, display styles, and category presets")
struct HomeFreeformWorkspaceTests {
    @Test("Default workspace stays in classic mode and encodes empty")
    func defaultWorkspaceIsClassic() {
        let empty = HomeFreeformWorkspace.decode("")
        #expect(empty.activeMode == .classic)
        #expect(!empty.isFreeformActive)
        #expect(empty.schemes.isEmpty)
        #expect(empty.encoded().isEmpty)
    }

    @Test("Scheme lifecycle supports creation, switching, duplication, renaming, and fallback on deletion")
    func schemeLifecycleAndCodableRoundTrip() {
        var workspace = HomeFreeformWorkspace()
        let starter = HomeFreeformPreset.makeStarterBlocks(
            localizedPresetTitle: { $0.rawValue },
            recentlyPlayedTitle: "Recent",
            recentAlbumsTitle: "Albums"
        )
        #expect(starter.count == 5)

        let first = workspace.createScheme(name: "华语首页", blocks: starter, activate: true)
        #expect(workspace.isFreeformActive)
        #expect(workspace.activeFreeformScheme?.id == first.id)
        #expect(workspace.activeFreeformScheme?.blocks.count == 5)

        let cloned = workspace.duplicateScheme(id: first.id, newName: "粤语之夜", activate: true)
        #expect(cloned != nil)
        #expect(workspace.schemes.count == 2)
        #expect(workspace.activeFreeformScheme?.name == "粤语之夜")

        if let clonedID = cloned?.id {
            workspace.renameScheme(id: clonedID, name: "港乐精选")
            #expect(workspace.activeFreeformScheme?.name == "港乐精选")
        }

        let encoded = workspace.encoded()
        let decoded = HomeFreeformWorkspace.decode(encoded)
        #expect(decoded == workspace)

        if let clonedID = cloned?.id {
            workspace.deleteScheme(id: clonedID)
            #expect(workspace.activeFreeformScheme?.id == first.id)
        }
        workspace.deleteScheme(id: first.id)
        #expect(workspace.activeMode == .classic)
        #expect(!workspace.isFreeformActive)
    }

    @Test("All eight regional display styles clamp rows, columns, and item limits")
    func displayStylePolicyClamping() {
        #expect(HomeFreeformDisplayStyle.allCases.count == 8)

        var mandopop = HomeFreeformPreset.mandopop.makeBlock(localizedTitle: { $0.rawValue })
        #expect(mandopop.displayStyle == .compactCards)

        var scheme = HomeFreeformScheme(name: "Test", blocks: [mandopop])
        scheme.updateBlock(id: mandopop.id) { block in
            block.displayStyle = .horizontalList
            block.rowCount = 99
            block.itemLimit = 500
        }
        mandopop = scheme.blocks[0]
        #expect(mandopop.displayStyle == .horizontalList)
        #expect(mandopop.rowCount == 4)
        #expect(mandopop.itemLimit == 32)

        scheme.advanceBlockStyle(id: mandopop.id)
        #expect(scheme.blocks[0].displayStyle != .horizontalList)

        let widgetBlock = HomeFreeformBlock(source: .classicWidget(.listeningRanking))
        #expect(HomeFreeformPolicy.supportedStyles(for: widgetBlock.source).isEmpty)
    }

    @Test("Category presets generate multi-field rules for Mandopop and Cantopop")
    func categoryPresetsProduceValidRules() {
        let mandoGroup = HomeFreeformPreset.mandopop.ruleGroup
        #expect(mandoGroup.combinator == .or)
        #expect(mandoGroup.rules.contains { $0.field == .language && $0.value == "国语" })
        #expect(mandoGroup.rules.contains { $0.field == .genre && $0.value == "Mandopop" })

        let cantoGroup = HomeFreeformPreset.cantopop.ruleGroup
        #expect(cantoGroup.combinator == .or)
        #expect(cantoGroup.rules.contains { $0.field == .language && $0.value == "粤语" })
        #expect(cantoGroup.rules.contains { $0.field == .genre && $0.value == "Cantopop" })

        let hubBlock = HomeFreeformPreset.chineseHub.makeBlock(localizedTitle: { $0.rawValue })
        if case .curatedGroup(let entries) = hubBlock.source {
            #expect(entries.count == 4)
        } else {
            Issue.record("Expected curatedGroup source for chineseHub preset")
        }
    }
}
