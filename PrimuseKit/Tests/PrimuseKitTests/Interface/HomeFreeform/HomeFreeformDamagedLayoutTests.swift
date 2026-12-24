import Foundation
import Testing
@testable import PrimuseKit

/// 首页版面存在偏好里、经 iCloud 在几台设备之间来回：写坏的一项、更新的版本加的种类，都不能让切换版面出错或丢掉别的方案。
@Suite("Home layouts keep switching with empty, damaged and foreign storage")
struct HomeFreeformDamagedLayoutTests {
    /// 三套能读的方案夹着写坏的：不是对象的方案、没有编号的、编号重复的、区块里混着空值和认不出的种类。
    private static let damaged = #"""
    {
      "activeMode": {"kind": "freeform", "schemeID": "evening"},
      "schemes": [
        {"id": "evening", "name": "Evening", "blocks": [
          {"id": "recent", "source": {"kind": "dynamicFeed", "feedKind": "recentlyPlayed"}, "displayStyle": "coverCarousel"},
          null,
          "not a block",
          {"source": {"kind": "genre", "targetID": "g1", "targetName": "Paper Folk"}, "itemLimit": 9223372036854775807},
          {"source": {"kind": "somethingNewer"}, "displayStyle": "ribbon", "rowCount": -4},
          {"id": "recent", "source": {"kind": "customRule", "group": 5}},
          {"id": "", "source": {"kind": "curatedGroup", "entries": [
            {"kind": "genre", "targetID": "g2", "title": "Lantern Jazz"},
            {"kind": "hologram", "targetID": "h1", "title": "Unknown"},
            {"kind": "decade", "targetID": "1990"},
            {"kind": "decade"},
            {"id": "twice", "kind": "genre", "targetID": "g3", "title": "One"},
            {"id": "twice", "kind": "genre", "targetID": "g4", "title": "Two"}
          ]}}
        ]},
        17,
        {"name": "Nameless id", "blocks": "gone"},
        {"id": "evening", "name": "Same id"},
        {"id": "morning", "name": "Morning", "showsSpaceFilterBar": "yes", "wideArrangement": "spiral", "blocks": []}
      ]
    }
    """#

    @Test("One unreadable layout, block or tile does not take the others with it")
    func readableItemsSurvive() throws {
        let workspace = HomeFreeformWorkspace.decode(Self.damaged)
        #expect(workspace.schemes.map(\.name) == ["Evening", "Nameless id", "Same id", "Morning"])
        #expect(workspace.schemes.map(\.id) == ["evening", "scheme", "evening#2", "morning"])
        #expect(workspace.activeFreeformScheme?.name == "Evening")

        let blocks = try #require(workspace.activeFreeformScheme?.blocks)
        #expect(blocks.map(\.id) == ["recent", "block", "block#2", "recent#2", "block#3"])
        #expect(blocks[1].itemLimit == HomeFreeformPolicy.itemLimitRange(for: blocks[1].displayStyle).upperBound)
        #expect(blocks[2].source == .dynamicFeed(.recentlyPlayed))
        guard case .curatedGroup(let entries) = blocks[4].source else {
            Issue.record("The tile group should still be a tile group")
            return
        }
        #expect(entries.map(\.id) == ["entry", "entry#2", "twice", "twice#2"])
        #expect(entries.map(\.targetID) == ["g2", "1990", "g3", "g4"])
        #expect(entries[1].title.isEmpty)
    }

    /// 编辑页每次重画都重新读一遍存档。编号要是现生成的，每读一次整页区块就全部重建，改动也对不上任何一块。
    @Test("The same storage always reads back as the same layout")
    func decodingIsRepeatable() {
        let first = HomeFreeformWorkspace.decode(Self.damaged)
        for _ in 0..<20 {
            #expect(HomeFreeformWorkspace.decode(Self.damaged) == first)
        }
        #expect(HomeFreeformWorkspace.decode(first.encoded()) == first)
    }

    @Test("Layouts and blocks that had no id can be selected and edited")
    func repairedItemsCanBeUsed() {
        var workspace = HomeFreeformWorkspace.decode(Self.damaged)
        workspace.selectScheme(id: "scheme")
        #expect(HomeFreeformWorkspace.decode(workspace.encoded()).activeFreeformScheme?.name == "Nameless id")

        workspace.selectScheme(id: "evening")
        workspace.updateScheme(id: "evening") { $0.updateBlock(id: "block#2") { $0.isVisible = false } }
        let reread = HomeFreeformWorkspace.decode(workspace.encoded())
        #expect(reread.activeFreeformScheme?.blocks.map(\.isVisible) == [true, true, false, true, true])
    }

    @Test("A mode that cannot be read shows the default home and leaves the layouts selectable", arguments: [
        #"{"schemes":[{"id":"evening","name":"Evening"}]}"#,
        #"{"activeMode":null,"schemes":[{"id":"evening","name":"Evening"}]}"#,
        #"{"activeMode":"classic","schemes":[{"id":"evening","name":"Evening"}]}"#,
        #"{"activeMode":{"kind":"freeform"},"schemes":[{"id":"evening","name":"Evening"}]}"#,
        #"{"activeMode":{"kind":"freeform","schemeID":"deleted elsewhere"},"schemes":[{"id":"evening","name":"Evening"}]}"#,
    ])
    func unreadableModeFallsBackToTheDefaultHome(raw: String) {
        var workspace = HomeFreeformWorkspace.decode(raw)
        #expect(workspace.activeMode == .classic)
        workspace.selectScheme(id: "evening")
        #expect(HomeFreeformWorkspace.decode(workspace.encoded()).activeFreeformScheme?.name == "Evening")
    }

    @Test("Storage that holds no layouts at all is an empty workspace on the default home", arguments: [
        "", "{", "null", "[]", "5", "\"classic\"", "{}", #"{"schemes":null}"#, #"{"schemes":{"id":"x"}}"#, #"{"schemes":[null,1]}"#,
    ])
    func emptyStorage(raw: String) {
        let workspace = HomeFreeformWorkspace.decode(raw)
        #expect(workspace == HomeFreeformWorkspace())
        #expect(workspace.encoded().isEmpty)
    }

    /// 默认首页、八种样式的方案、空方案和修补过的方案之间快速来回切，每切一次都按存档走一遍。
    @Test("Switching back and forth between every kind of layout never changes a layout")
    func fastSwitchingKeepsEveryLayout() {
        var workspace = HomeFreeformWorkspace.decode(Self.damaged)
        workspace.createScheme(name: "All styles", blocks: HomeFreeformDisplayStyle.allCases.map { style in
            HomeFreeformBlock(id: style.rawValue, displayStyle: style, source: .dynamicFeed(.recentlyAddedAlbums))
        })
        workspace.createScheme(name: "Blank")
        let expected = workspace.schemes
        var modes: [HomeLayoutModeSelection] = [.classic]
        for scheme in expected { modes.append(.freeform(schemeID: scheme.id)) }

        var raw = workspace.encoded()
        var step = 7
        for _ in 0..<600 {
            step = (step * 31 + 11) % 997
            let mode = step.isMultiple(of: 2) ? .classic : modes[step % modes.count]
            var next = HomeFreeformWorkspace.decode(raw)
            switch mode {
            case .classic: next.selectClassic()
            case .freeform(let id): next.selectScheme(id: id)
            }
            raw = next.encoded()
            let reread = HomeFreeformWorkspace.decode(raw)
            #expect(reread.activeMode == mode)
            #expect(reread.schemes == expected)
        }
    }

    /// 编辑页、区块面板开着的时候，别的设备经 iCloud 换成了「Morning」：给「Evening」动的手还是写进「Evening」。
    /// 两套里各有一块编号一样的，认的是哪一套，不是哪一块。
    @Test("An edit reaches the layout it was made for, also after another one became active")
    func editsReachTheLayoutTheyWereMadeFor() throws {
        let block = HomeFreeformBlock(id: "recent", source: .dynamicFeed(.recentlyPlayed))
        var workspace = HomeFreeformWorkspace()
        let evening = workspace.createScheme(name: "Evening", blocks: [block])
        let morning = workspace.createScheme(name: "Morning", blocks: [block])
        let stored = workspace.encoded()

        let added = HomeFreeformBlock(id: "added", source: .dynamicFeed(.forYou))
        let afterAdding = try #require(HomeFreeformWorkspace.editing(stored, schemeID: evening.id) { $0.replaceBlock(added) })
        let withBlock = HomeFreeformWorkspace.decode(afterAdding)
        #expect(withBlock.schemes.map(\.id) == [evening.id, morning.id])
        #expect(withBlock.schemes.first?.blocks == [block, added])
        #expect(withBlock.activeFreeformScheme == morning)

        let afterHiding = try #require(HomeFreeformWorkspace.editing(afterAdding, schemeID: evening.id) { scheme in
            scheme.updateBlock(id: "recent") { $0.isVisible = false }
        })
        let hidden = HomeFreeformWorkspace.decode(afterHiding)
        #expect(hidden.schemes.first?.blocks.map(\.isVisible) == [false, true])
        #expect(hidden.activeFreeformScheme == morning)
    }

    /// 那一套已经被别的设备删掉、或者改完没有变化，就没有东西要存：写回去只会让各处白白重读、再推一次 iCloud。
    @Test("An edit for a layout that is gone, or one that changes nothing, leaves nothing to store")
    func editsWithNothingToStore() {
        let block = HomeFreeformBlock(id: "recent", source: .dynamicFeed(.recentlyPlayed))
        var workspace = HomeFreeformWorkspace()
        let evening = workspace.createScheme(name: "Evening", blocks: [block])
        workspace.createScheme(name: "Morning")
        let stored = workspace.encoded()
        let unchanged = HomeFreeformWorkspace.editing(stored, schemeID: evening.id) { $0.replaceBlock(block) }
        #expect(unchanged == nil)
        let missingBlock = HomeFreeformWorkspace.editing(stored, schemeID: evening.id) { $0.removeBlock(id: "gone") }
        #expect(missingBlock == nil)

        workspace.deleteScheme(id: evening.id)
        for raw in [workspace.encoded(), "", "{", "null"] {
            let deleted = HomeFreeformWorkspace.editing(raw, schemeID: evening.id) { $0.addBlock(block) }
            #expect(deleted == nil, "\(raw)")
        }
    }

    @Test("Only a number that can be a year starts a decade", arguments: [
        ("1990", 1990), ("0", 0), ("9990", 9990), ("9991", nil), ("-10", nil), ("", nil), ("199x", nil),
        ("9223372036854775807", nil), ("9223372036854775800", nil), ("99999999999999999999", nil),
    ] as [(String, Int?)])
    func decadeStart(value: String, expected: Int?) {
        #expect(HomeFreeformPolicy.decadeStart(value) == expected)
        // 拿起始年份算到第九年不能溢出。
        #expect((HomeFreeformPolicy.decadeStart(value) ?? 2000).addingReportingOverflow(9).overflow == false)
    }
}
