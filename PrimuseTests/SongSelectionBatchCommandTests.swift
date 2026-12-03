import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// Mac 列表的多选:⌘ 点、⇧ 点进入多选,多选中的单击/⌘/⇧ 点;选中项按列表先后排的 id(不读目录);
/// 右键菜单在多选时用的批量动作登记;选中的多时批量动作改按 id 走、移除前按歌筛。
@MainActor
final class SongSelectionBatchCommandTests: XCTestCase {
    private let list = (0..<12).map { "song-\($0)" }

    func testDesktopClickPolicy() {
        // 平时:单击交给行自己(播放),⌘ 点、⇧ 点进入多选。
        XCTAssertEqual(SongSelectionDesktopClick.resolve(isSelecting: false, command: false, shift: false), .rowAction)
        XCTAssertEqual(SongSelectionDesktopClick.resolve(isSelecting: false, command: true, shift: false), .beginSelection)
        XCTAssertEqual(SongSelectionDesktopClick.resolve(isSelecting: false, command: false, shift: true), .beginSelection)
        // 多选中:单击只选这一行,⌘ 点增减,⇧ 点连选(⇧ 优先)。
        XCTAssertEqual(SongSelectionDesktopClick.resolve(isSelecting: true, command: false, shift: false), .selectOnly)
        XCTAssertEqual(SongSelectionDesktopClick.resolve(isSelecting: true, command: true, shift: false), .toggle)
        XCTAssertEqual(SongSelectionDesktopClick.resolve(isSelecting: true, command: false, shift: true), .extendRange)
        XCTAssertEqual(SongSelectionDesktopClick.resolve(isSelecting: true, command: true, shift: true), .extendRange)
    }

    func testCommandAndShiftClicksBuildAMultipleSelection() {
        let selection = SongSelectionModel()
        XCTAssertFalse(selection.apply(.rowAction, songID: "song-1", orderedIDs: { self.list }))
        XCTAssertFalse(selection.isActive)

        // ⌘ 点第 2 首:进入多选并选中它。
        selection.apply(.beginSelection, songID: "song-2", orderedIDs: { self.list })
        XCTAssertTrue(selection.isActive)
        XCTAssertEqual(selection.selectedIDs, ["song-2"])
        // ⌘ 点第 5 首:加上;再 ⌘ 点第 2 首:去掉。
        selection.apply(.toggle, songID: "song-5", orderedIDs: { self.list })
        selection.apply(.toggle, songID: "song-2", orderedIDs: { self.list })
        XCTAssertEqual(selection.selectedIDs, ["song-5"])
        // ⇧ 点第 8 首:从锚点(第 2 首,上一次点的)连到第 8 首,已选的保留。
        selection.apply(.extendRange, songID: "song-8", orderedIDs: { self.list })
        XCTAssertEqual(selection.selectedIDs, Set((2...8).map { "song-\($0)" }))
        XCTAssertEqual(selection.count, 7)
        // 单击:只剩这一首。
        selection.apply(.selectOnly, songID: "song-3", orderedIDs: { self.list })
        XCTAssertEqual(selection.selectedIDs, ["song-3"])
        XCTAssertTrue(selection.isActive)
    }

    func testOrderedSelectedIDsFollowTheListWithoutReadingSongs() {
        let selection = SongSelectionModel()
        selection.activate()
        selection.selectAll(["song-9", "song-1", "gone", "song-4"])
        // 按列表先后;不在列表里的不算;列表里重复出现的只算一次。
        XCTAssertEqual(selection.orderedSelectedIDs(in: list + ["song-1"]), ["song-1", "song-4", "song-9"])
        selection.clear()
        XCTAssertEqual(selection.orderedSelectedIDs(in: list), [])
    }

    func testBatchMenuAppliesOnlyToASelectedRowOfAMultipleSelection() {
        let selection = SongSelectionModel()
        var performed: [SongBatchCommand] = []
        let token = UUID()
        selection.registerBatchCommands(SongBatchCommandHandler(
            token: token, available: SongBatchCommandRouting.availableCommands(removesFromPlaylist: false)
        ) { performed.append($0) })

        selection.activate(seed: "song-1")
        XCTAssertFalse(selection.batchMenuApplies(to: "song-1"), "one selected song keeps its own menu")
        selection.toggle("song-2")
        XCTAssertTrue(selection.batchMenuApplies(to: "song-1"))
        XCTAssertFalse(selection.batchMenuApplies(to: "song-3"), "an unselected row keeps its own menu")

        XCTAssertEqual(
            selection.availableBatchCommands,
            [.play, .insertNext, .addToQueue, .addToPlaylist, .like, .deselectAll]
        )
        selection.performBatchCommand(.insertNext)
        selection.performBatchCommand(.removeFromPlaylist) // 这一页给不了:不做。
        XCTAssertEqual(performed, [.insertNext])

        // 另一层页面登记了自己的那一份;先前那一层消失时不能把它撤掉。
        let newer = UUID()
        selection.registerBatchCommands(SongBatchCommandHandler(
            token: newer, available: SongBatchCommandRouting.availableCommands(removesFromPlaylist: true)
        ) { performed.append($0) })
        selection.unregisterBatchCommands(token: token)
        XCTAssertNotNil(selection.batchCommandHandler)
        XCTAssertTrue(selection.availableBatchCommands.contains(.removeFromPlaylist))
        selection.unregisterBatchCommands(token: newer)
        XCTAssertNil(selection.batchCommandHandler)
        XCTAssertFalse(selection.batchMenuApplies(to: "song-1"), "no page registered: keep the row menu")

        selection.deactivate()
        XCTAssertFalse(selection.batchMenuApplies(to: "song-1"))
    }

    func testLargeSelectionsGoByIDsInListOrder() {
        let selection = SongSelectionModel()
        let ids = (0..<(SongSelectionModel.offMainResolutionThreshold + 50)).map { String(format: "id-%05d", $0) }
        selection.activate()
        selection.selectAll(Array(ids.prefix(SongSelectionModel.offMainResolutionThreshold)))
        XCTAssertFalse(SongBatchSelectionResolver.isLarge(selection))
        XCTAssertNil(SongBatchSelectionResolver.largeSelectionIDs(selection, orderedIDs: { ids }))

        // 选中的超过门槛:按 id 交给入队、播放,先后照列表(与选中的先后无关)。
        selection.selectAll(ids.reversed())
        XCTAssertTrue(SongBatchSelectionResolver.isLarge(selection))
        XCTAssertEqual(SongBatchSelectionResolver.largeSelectionIDs(selection, orderedIDs: { ids }), ids)
        // 列表里一首都不在(已换了一页):不交空列表。
        XCTAssertNil(SongBatchSelectionResolver.largeSelectionIDs(selection, orderedIDs: { ["other"] }))
    }

    func testRemovalChecksTheSongsTheMenuDidNotInspect() {
        let plain = Song(id: "plain", title: "Plain", fileFormat: .flac, filePath: "/a.flac", sourceID: "nas")
        let apple = Song(id: "apple", title: "Apple", fileFormat: .aac, filePath: "i.1", sourceID: AppleMusicLibraryIdentity.sourceID)
        var segment = Song(id: "cue", title: "Track 2", fileFormat: .flac, filePath: "/album.flac", sourceID: "nas")
        segment.cueSheetPath = "/album.cue"
        let songs = [plain, apple, segment]
        XCTAssertEqual(SongBatchSelectionResolver.eligibleForRemoval(songs, mode: .libraryOnly).map(\.id), ["plain"])
        XCTAssertEqual(SongBatchSelectionResolver.eligibleForRemoval(songs, mode: .deviceLocal).map(\.id), ["plain", "cue"])
        XCTAssertEqual(SongBatchSelectionResolver.eligibleForRemoval(songs, mode: .sourceFiles).map(\.id), ["plain", "apple", "cue"])
    }
}
