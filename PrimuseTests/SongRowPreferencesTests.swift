import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 歌曲行设置:没动过时和原来一样;每一项各存一个键、互不牵连;收起的操作只从整行尾部的 ⋯ 里拿掉,
/// 长按菜单与单独摆的 ⋯ 一项不少;歌单页的 ⋯ 在多选、调整顺序时让开。
@MainActor
final class SongRowPreferencesTests: XCTestCase {
    private static let keys = [
        SongRowPreferences.showsSourceBadgeKey,
        SongRowPreferences.showsDislikeMarkerKey,
        SongRowPreferences.playlistActionButtonKey,
        SongRowPreferences.actionButtonAxisKey,
        SongRowPreferences.hiddenMenuActionsKey,
    ]

    /// 一份设置读出来的样子;`init()` 是没动过时的默认值。
    private struct Snapshot: Equatable {
        var showsSourceBadge = true
        var showsDislikeMarker = true
        var showsActionButtonInPlaylists = false
        var actionButtonAxis = SongRowActionButtonAxis.horizontal
        var hiddenMenuActions = SongRowMenuActions()

        init() {}

        @MainActor
        init(_ preferences: SongRowPreferences) {
            showsSourceBadge = preferences.showsSourceBadge
            showsDislikeMarker = preferences.showsDislikeMarker
            showsActionButtonInPlaylists = preferences.showsActionButtonInPlaylists
            actionButtonAxis = preferences.actionButtonAxis
            hiddenMenuActions = preferences.hiddenMenuActions
        }
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "SongRowPreferencesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    func testUntouchedSettingsKeepTodaysRowsAndMenus() throws {
        try withDefaults { defaults in
            let preferences = SongRowPreferences(defaults: defaults)
            XCTAssertEqual(Snapshot(preferences), Snapshot())
            for action in SongRowMenuAction.allCases {
                XCTAssertTrue(preferences.showsMenuAction(action), "\(action)")
            }
            for entryPoint in SingleSongScrapeEntryPoint.allCases {
                for standalone in [false, true] {
                    XCTAssertEqual(
                        SongRowPreferences.visibleMenuActions(
                            hidden: preferences.hiddenMenuActions, entryPoint: entryPoint, isStandaloneMenu: standalone
                        ),
                        .all,
                        "\(entryPoint) standalone=\(standalone)"
                    )
                }
            }
            XCTAssertFalse(SongRowPreferences.showsPlaylistActionButton(
                preference: preferences.showsActionButtonInPlaylists, isSelecting: false, isReordering: false
            ))
            // 只是读出来不写任何东西。
            for key in Self.keys {
                XCTAssertNil(defaults.object(forKey: key), key)
            }
        }
    }

    func testEachOptionPersistsOnItsOwnKey() throws {
        XCTAssertEqual(Set(Self.keys).count, Self.keys.count)
        let changes: [(name: String, change: @MainActor (SongRowPreferences) -> Void, expect: (inout Snapshot) -> Void)] = [
            ("source", { $0.showsSourceBadge = false }, { $0.showsSourceBadge = false }),
            ("dislike icon", { $0.showsDislikeMarker = false }, { $0.showsDislikeMarker = false }),
            ("playlist more button", { $0.showsActionButtonInPlaylists = true }, { $0.showsActionButtonInPlaylists = true }),
            ("more button axis", { $0.actionButtonAxis = .vertical }, { $0.actionButtonAxis = .vertical }),
            ("menu actions", { $0.setMenuAction(.radio, shown: false) }, {
                $0.hiddenMenuActions = SongRowMenuActions(.radio)
            }),
        ]
        for item in changes {
            try withDefaults { defaults in
                item.change(SongRowPreferences(defaults: defaults))
                var expected = Snapshot()
                item.expect(&expected)
                XCTAssertEqual(Snapshot(SongRowPreferences(defaults: defaults)), expected, item.name)
                XCTAssertEqual(Self.keys.filter { defaults.object(forKey: $0) != nil }.count, 1, item.name)
            }
        }
    }

    func testHiddenActionsLeaveOnlyTheRowMoreButton() throws {
        try withDefaults { defaults in
            let preferences = SongRowPreferences(defaults: defaults)
            for action in [SongRowMenuAction.edit, .offlineDownload, .clipExport] {
                preferences.setMenuAction(action, shown: false)
            }
            let hidden = SongRowPreferences(defaults: defaults).hiddenMenuActions
            XCTAssertEqual(hidden.knownCount, 3)

            let rowMenu = SongRowPreferences.visibleMenuActions(
                hidden: hidden, entryPoint: .songRowActionMenu, isStandaloneMenu: false
            )
            for action in SongRowMenuAction.allCases {
                let isHidden = [.edit, .offlineDownload, .clipExport].contains(action)
                XCTAssertEqual(rowMenu.contains(action), !isHidden, "\(action)")
            }

            // 长按同一行、没有长按兜底的单独 ⋯、播放页与 Mac 这些入口一项不少。
            XCTAssertEqual(SongRowPreferences.visibleMenuActions(
                hidden: hidden, entryPoint: .songRowActionMenu, isStandaloneMenu: true
            ), .all)
            for entryPoint in SingleSongScrapeEntryPoint.allCases where entryPoint != .songRowActionMenu {
                XCTAssertEqual(SongRowPreferences.visibleMenuActions(
                    hidden: hidden, entryPoint: entryPoint, isStandaloneMenu: false
                ), .all, "\(entryPoint)")
            }

            // 打开一项只放回那一项。
            preferences.setMenuAction(.edit, shown: true)
            let restored = SongRowPreferences(defaults: defaults)
            XCTAssertTrue(restored.showsMenuAction(.edit))
            XCTAssertFalse(restored.showsMenuAction(.offlineDownload))
            XCTAssertFalse(restored.showsMenuAction(.clipExport))
            XCTAssertEqual(restored.hiddenMenuActions.knownCount, 2)
        }
    }

    func testHidingEveryOptionalActionStillLeavesLongPressComplete() throws {
        try withDefaults { defaults in
            let preferences = SongRowPreferences(defaults: defaults)
            for action in SongRowMenuAction.allCases {
                preferences.setMenuAction(action, shown: false)
            }
            let hidden = preferences.hiddenMenuActions
            XCTAssertTrue(SongRowPreferences.visibleMenuActions(
                hidden: hidden, entryPoint: .songRowActionMenu, isStandaloneMenu: false
            ).isEmpty)
            XCTAssertEqual(SongRowPreferences.visibleMenuActions(
                hidden: hidden, entryPoint: .songRowContextMenu, isStandaloneMenu: false
            ), .all)
        }
    }

    func testStoredBitsKeepTheirMeaning() throws {
        // 原始值是存进设置里的位序号,改了老用户收起的项就对不上了。
        XCTAssertEqual(SongRowMenuAction.allCases.map(\.rawValue), Array(0..<7))
        try withDefaults { defaults in
            // 以后版本的位、坏数据不收起任何认识的项。
            defaults.set((1 << 40) | (1 << SongRowMenuAction.similar.rawValue), forKey: SongRowPreferences.hiddenMenuActionsKey)
            defaults.set("diagonal", forKey: SongRowPreferences.actionButtonAxisKey)
            let preferences = SongRowPreferences(defaults: defaults)
            XCTAssertEqual(preferences.hiddenMenuActions.knownCount, 1)
            XCTAssertEqual(
                SongRowPreferences.visibleMenuActions(
                    hidden: preferences.hiddenMenuActions, entryPoint: .songRowActionMenu, isStandaloneMenu: false
                ),
                SongRowMenuActions.all.subtracting(SongRowMenuActions(.similar))
            )
            XCTAssertEqual(preferences.actionButtonAxis, .horizontal)
        }
    }

    func testPlaylistMoreButtonStepsAsideWhileSelectingOrReordering() {
        XCTAssertTrue(SongRowPreferences.showsPlaylistActionButton(preference: true, isSelecting: false, isReordering: false))
        XCTAssertFalse(SongRowPreferences.showsPlaylistActionButton(preference: true, isSelecting: true, isReordering: false))
        XCTAssertFalse(SongRowPreferences.showsPlaylistActionButton(preference: true, isSelecting: false, isReordering: true))
        XCTAssertFalse(SongRowPreferences.showsPlaylistActionButton(preference: false, isSelecting: false, isReordering: false))
    }

    func testRowMenuPassesRangeAndExportChoicesToTheRangeItems() {
        let song = Song(id: "song-row-prefs-1", title: "Paper Lantern", albumTitle: "Quiet Harbor", artistName: "Mira Vale",
                        fileFormat: .flac, filePath: "/Music/Quiet Harbor/01.flac", sourceID: "song-row-prefs-source")
        let rowMenu = SongRowPreferences.visibleMenuActions(
            hidden: SongRowMenuActions(.clipExport), entryPoint: .songRowActionMenu, isStandaloneMenu: false
        )
        let rowItems = SongPlaybackRangeMenuItems(song: song, shown: rowMenu) { _ in }
        XCTAssertTrue(rowItems.showsPlaybackRange)
        XCTAssertFalse(rowItems.showsClipExport)

        let longPressItems = SongPlaybackRangeMenuItems(song: song, shown: .all) { _ in }
        XCTAssertTrue(longPressItems.showsPlaybackRange)
        XCTAssertTrue(longPressItems.showsClipExport)
    }

    /// 行和歌单页实际读的是 `shared`:收起的项只影响行尾 ⋯,歌单页 ⋯ 跟设置走、多选和排序时让开。
    func testSharedPreferencesDriveTheRowEntryPoints() {
        let shared = SongRowPreferences.shared
        let standard = UserDefaults.standard
        let storedHidden = standard.object(forKey: SongRowPreferences.hiddenMenuActionsKey)
        let storedPlaylist = standard.object(forKey: SongRowPreferences.playlistActionButtonKey)
        let savedHidden = shared.hiddenMenuActions
        let savedPlaylist = shared.showsActionButtonInPlaylists
        defer {
            shared.hiddenMenuActions = savedHidden
            shared.showsActionButtonInPlaylists = savedPlaylist
            if storedHidden == nil { standard.removeObject(forKey: SongRowPreferences.hiddenMenuActionsKey) }
            if storedPlaylist == nil { standard.removeObject(forKey: SongRowPreferences.playlistActionButtonKey) }
        }

        shared.hiddenMenuActions = SongRowMenuActions(.shuffleLink)
        shared.showsActionButtonInPlaylists = true
        XCTAssertFalse(SongRowPreferences.visibleMenuActions(entryPoint: .songRowActionMenu, isStandaloneMenu: false)
            .contains(.shuffleLink))
        XCTAssertTrue(SongRowPreferences.visibleMenuActions(entryPoint: .songRowContextMenu, isStandaloneMenu: false)
            .contains(.shuffleLink))
        XCTAssertTrue(SongRowPreferences.visibleMenuActions(entryPoint: .songRowActionMenu, isStandaloneMenu: true)
            .contains(.shuffleLink))
        XCTAssertTrue(SongRowPreferences.showsPlaylistActionButton())
        XCTAssertFalse(SongRowPreferences.showsPlaylistActionButton(isSelecting: true))
        XCTAssertFalse(SongRowPreferences.showsPlaylistActionButton(isReordering: true))

        shared.showsActionButtonInPlaylists = false
        XCTAssertFalse(SongRowPreferences.showsPlaylistActionButton())
    }
}
