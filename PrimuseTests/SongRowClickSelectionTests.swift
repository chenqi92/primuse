import Foundation
import XCTest
@testable import Primuse

/// Mac 歌曲列表「单击选中、双击播放」:点按怎么分、单击选中不进多选、选到两首才进多选,以及这个设置的登记。
@MainActor
final class SongRowClickSelectionTests: XCTestCase {
    private let list = (0..<10).map { "song-\($0)" }

    func testClickSelectsResolution() {
        // 设为选中、没在多选:单击只选中,⌘ 点增减,⇧ 点连选,双击播放。
        XCTAssertEqual(SongSelectionDesktopClick.resolve(isSelecting: false, command: false, shift: false, clickSelects: true), .selectQuietly)
        XCTAssertEqual(SongSelectionDesktopClick.resolve(isSelecting: false, command: true, shift: false, clickSelects: true), .toggle)
        XCTAssertEqual(SongSelectionDesktopClick.resolve(isSelecting: false, command: false, shift: true, clickSelects: true), .extendRange)
        XCTAssertEqual(
            SongSelectionDesktopClick.resolve(isSelecting: false, command: false, shift: false, clickSelects: true, clickCount: 2),
            .rowAction
        )
        // 多选中两种设置一样:单击只选这一行,双击播放。
        for clickSelects in [false, true] {
            XCTAssertEqual(SongSelectionDesktopClick.resolve(isSelecting: true, command: false, shift: false, clickSelects: clickSelects), .selectOnly)
            XCTAssertEqual(
                SongSelectionDesktopClick.resolve(isSelecting: true, command: false, shift: false, clickSelects: clickSelects, clickCount: 2),
                .rowAction
            )
        }
        // 设为播放:单击播放,双击的第二下不再播一遍;按着修饰键双击照修饰键算。
        XCTAssertEqual(SongSelectionDesktopClick.resolve(isSelecting: false, command: false, shift: false, clickSelects: false), .rowAction)
        XCTAssertEqual(
            SongSelectionDesktopClick.resolve(isSelecting: false, command: false, shift: false, clickSelects: false, clickCount: 2),
            .ignore
        )
        XCTAssertEqual(
            SongSelectionDesktopClick.resolve(isSelecting: false, command: true, shift: false, clickSelects: false, clickCount: 2),
            .beginSelection
        )
    }

    func testQuietSelectionStaysOutOfBatchModeUntilTwoSongs() {
        let selection = SongSelectionModel()
        XCTAssertFalse(selection.hasSelection)

        // 单击:只选中这一首,不进多选(不出批量操作栏)。
        XCTAssertTrue(selection.apply(.selectQuietly, songID: "song-2", orderedIDs: { self.list }))
        XCTAssertFalse(selection.isActive)
        XCTAssertTrue(selection.hasSelection)
        XCTAssertEqual(selection.selectedIDs, ["song-2"])
        // 再单击另一首:换成它。
        selection.apply(.selectQuietly, songID: "song-4", orderedIDs: { self.list })
        XCTAssertEqual(selection.selectedIDs, ["song-4"])
        XCTAssertFalse(selection.isActive)

        // ⌘ 点第二首:选了两首,进入多选。
        selection.apply(.toggle, songID: "song-6", orderedIDs: { self.list })
        XCTAssertTrue(selection.isActive)
        XCTAssertEqual(selection.selectedIDs, ["song-4", "song-6"])

        // 退出多选:选中的一起清掉。
        selection.deactivate()
        XCTAssertFalse(selection.hasSelection)
        XCTAssertEqual(selection.count, 0)
    }

    func testShiftClickFromAQuietSelectionExtendsAndPromotes() {
        let selection = SongSelectionModel()
        selection.apply(.selectQuietly, songID: "song-3", orderedIDs: { self.list })
        selection.apply(.extendRange, songID: "song-6", orderedIDs: { self.list })
        XCTAssertTrue(selection.isActive)
        XCTAssertEqual(selection.selectedIDs, Set((3...6).map { "song-\($0)" }))
    }

    func testCommandClickTogglingTheOnlySongClearsTheQuietSelection() {
        let selection = SongSelectionModel()
        selection.apply(.selectQuietly, songID: "song-1", orderedIDs: { self.list })
        selection.apply(.toggle, songID: "song-1", orderedIDs: { self.list })
        XCTAssertFalse(selection.isActive)
        XCTAssertFalse(selection.hasSelection)

        // 「单击就播放」时双击的第二下:什么也不改,也不交给行去播放。
        XCTAssertTrue(selection.apply(.ignore, songID: "song-1", orderedIDs: { self.list }))
        XCTAssertFalse(selection.hasSelection)
    }

    func testClickBehaviorDefaultsToSelectAndReadsTheStoredValue() throws {
        XCTAssertEqual(SongRowClickBehavior.resolved(nil), .select)
        XCTAssertEqual(SongRowClickBehavior.resolved("unknown"), .select)
        XCTAssertEqual(SongRowClickBehavior.resolved("play"), .play)
        XCTAssertTrue(SongRowClickBehavior.select.clickSelects)
        XCTAssertFalse(SongRowClickBehavior.play.clickSelects)

        let suiteName = "SongRowClickSelectionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertEqual(SongRowClickBehavior.current(in: defaults), .select)
        defaults.set(SongRowClickBehavior.play.rawValue, forKey: SongRowClickBehavior.storageKey)
        XCTAssertEqual(SongRowClickBehavior.current(in: defaults), .play)
    }

    func testClickBehaviorIsAMacOnlySearchableSetting() throws {
        // iPhone、iPad 上没有这一页,`byID` 只收本机有的设置,从全部登记里找。
        let definition = try XCTUnwrap(SettingsCatalog.definitions.first { $0.id == "library.songRowClick" })
        #if os(iOS)
        XCTAssertNil(SettingsCatalog.byID["library.songRowClick"])
        #endif
        XCTAssertNil(definition.iosPage)
        XCTAssertEqual(definition.macPage, .appearance)
        XCTAssertTrue(definition.keywords.contains("双击"))
        XCTAssertTrue(definition.keywords.contains("double-click"))
    }

    /// iPhone、iPad 上行的主动作照旧播放,不改选择。
    #if os(iOS)
    func testRowPrimaryActionPlaysOnIOS() {
        let selection = SongSelectionModel()
        var played = 0
        selection.performRowPrimaryAction(songID: "song-1", orderedIDs: { self.list }) { played += 1 }
        XCTAssertEqual(played, 1)
        XCTAssertFalse(selection.hasSelection)
    }
    #endif
}
