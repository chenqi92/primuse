import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// 歌曲行设置:没动过时和原来一样;每一项各存一个键、互不牵连;收起的操作只从整行尾部的 ⋯ 里拿掉,
/// 长按菜单与单独摆的 ⋯ 一项不少;歌单页的 ⋯ 在多选、调整顺序时让开。
/// 和行号、横滑一样设置搜索里找得到、随 iCloud 与设置备份走;同步、恢复写进来的值不用重开 App 就生效。
@MainActor
final class SongRowPreferencesTests: XCTestCase {
    private static let keys = [
        SongRowPreferences.showsSourceBadgeKey,
        SongRowPreferences.showsDislikeMarkerKey,
        SongRowPreferences.playlistActionButtonKey,
        SongRowPreferences.actionButtonAxisKey,
        SongRowPreferences.hiddenMenuActionsKey,
        SongRowPreferences.qualityBadgeContentKey,
    ]

    /// 一份设置读出来的样子;`init()` 是没动过时的默认值。
    private struct Snapshot: Equatable {
        var showsSourceBadge = true
        var showsDislikeMarker = true
        var showsActionButtonInPlaylists = false
        var actionButtonAxis = SongRowActionButtonAxis.horizontal
        var hiddenMenuActions = SongRowMenuActions()
        var qualityBadgeContent = AudioQualityBadgeContent.words

        init() {}

        @MainActor
        init(_ preferences: SongRowPreferences) {
            showsSourceBadge = preferences.showsSourceBadge
            showsDislikeMarker = preferences.showsDislikeMarker
            showsActionButtonInPlaylists = preferences.showsActionButtonInPlaylists
            actionButtonAxis = preferences.actionButtonAxis
            hiddenMenuActions = preferences.hiddenMenuActions
            qualityBadgeContent = preferences.qualityBadgeContent
        }
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "SongRowPreferencesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    /// 给异步的用例:测完清掉。`syncsSettings` 打开 iCloud 总开关与设置这一路。
    private func makeDefaults(syncsSettings: Bool = false) throws -> UserDefaults {
        let suite = "SongRowPreferencesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        if syncsSettings {
            defaults.set(true, forKey: CloudSyncChannel.masterDefaultsKey)
            defaults.set(true, forKey: CloudSyncChannel.settings.defaultsKey)
        }
        return defaults
    }

    /// 变更通知在写的那条线程上送达;等一小会儿,不靠它一定同步。
    private func eventually(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<100 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), file: file, line: line)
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
            ("quality badge", { $0.qualityBadgeContent = .symbolOnly }, { $0.qualityBadgeContent = .symbolOnly }),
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
        XCTAssertEqual(SongRowMenuAction.allCases.map(\.rawValue), Array(0..<8))
        try withDefaults { defaults in
            // 以后版本的位、坏数据不收起任何认识的项。
            defaults.set((1 << 40) | (1 << SongRowMenuAction.similar.rawValue), forKey: SongRowPreferences.hiddenMenuActionsKey)
            defaults.set("diagonal", forKey: SongRowPreferences.actionButtonAxisKey)
            defaults.set("hologram", forKey: SongRowPreferences.qualityBadgeContentKey)
            let preferences = SongRowPreferences(defaults: defaults)
            XCTAssertEqual(preferences.hiddenMenuActions.knownCount, 1)
            XCTAssertEqual(
                SongRowPreferences.visibleMenuActions(
                    hidden: preferences.hiddenMenuActions, entryPoint: .songRowActionMenu, isStandaloneMenu: false
                ),
                SongRowMenuActions.all.subtracting(SongRowMenuActions(.similar))
            )
            XCTAssertEqual(preferences.actionButtonAxis, .horizontal)
            XCTAssertEqual(preferences.qualityBadgeContent, .words)
        }
    }

    /// 极简模式歌曲行的音质标签:没选过时只有文字,和以前一样宽;选了图标加文字更宽,只画图标最窄。
    /// 三种都有高度,只画图标的那种也不是一块空牌。
    func testQualityBadgeFollowsTheChosenContent() {
        let shared = SongRowPreferences.shared
        let standard = UserDefaults.standard
        let stored = standard.object(forKey: SongRowPreferences.qualityBadgeContentKey)
        let saved = shared.qualityBadgeContent
        defer {
            shared.qualityBadgeContent = saved
            if stored == nil { standard.removeObject(forKey: SongRowPreferences.qualityBadgeContentKey) }
        }
        func size(_ content: AudioQualityBadgeContent) -> CGSize {
            shared.qualityBadgeContent = content
            return UIHostingController(rootView: SongRowQualityBadge(quality: .hiRes))
                .sizeThatFits(in: CGSize(width: 400, height: 200))
        }
        let words = size(.words)
        let both = size(.symbolAndWords)
        let icon = size(.symbolOnly)
        XCTAssertGreaterThan(both.width, words.width + 6)
        XCTAssertLessThan(icon.width, words.width)
        for badge in [words, both, icon] {
            XCTAssertGreaterThan(badge.height, 8)
            XCTAssertGreaterThan(badge.width, 12)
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

    /// 设置搜索里找得到这几行,点进去落在「资料库」页它们自己那一行上(锚点就是 id,和行上的一样);
    /// 和横滑一样只有 iPhone、iPad 有,Mac 不读这些设置。
    func testSongRowSettingsAreSearchableOnTheLibraryPage() throws {
        let queries: [String: [String]] = [
            "library.songRowShowsSource": ["音乐源", "来源", "music source"],
            "library.songRowQualityBadge": ["音质标签", "图标", "quality badge"],
            "library.songRowShowsDislikeIcon": ["不喜欢", "thumbs down"],
            "library.songRowPlaylistMoreButton": ["智能歌单", "三个点", "more button"],
            "library.songRowMoreButtonStyle": [
                "竖排", "orientation",
                Bundle.main.localizedString(forKey: "library_song_row_more_button_vertical", value: nil, table: nil),
            ],
            "library.songRowMenuActions": [
                "菜单", "收起", "song menu",
                Bundle.main.localizedString(forKey: "similar_songs", value: nil, table: nil),
            ],
        ]
        for (id, terms) in queries {
            let definition = try XCTUnwrap(SettingsCatalog.byID[id], id)
            XCTAssertEqual(definition.iosPage, .libraryDisplay, id)
            XCTAssertNil(definition.macPage, id)
            XCTAssertEqual(definition.anchorID, id)
            for term in terms + [definition.title] {
                XCTAssertTrue(SettingsCatalog.search(term).contains { $0.id == id }, "\(id) \(term)")
            }
        }
        // 搜「歌曲行」一次列出这一节里管行样子的几项。
        let rowResults = Set(SettingsCatalog.search("歌曲行").map(\.id))
        XCTAssertTrue(rowResults.isSuperset(of: queries.keys), "\(rowResults)")
    }

    /// 和行号、横滑一样随 iCloud 键值同步与设置备份走。
    func testSongRowSettingsTravelWithICloudAndSettingsBackup() {
        let synced = Set(InterfaceLayoutSync.keys)
        XCTAssertTrue(synced.contains(LibraryRowNumberPreferences.storageKey))
        XCTAssertTrue(synced.contains(SongRowSwipePolicy.enabledKey))
        for key in Self.keys {
            XCTAssertTrue(synced.contains(key), key)
            XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key), key)
        }
        XCTAssertEqual(synced.count, InterfaceLayoutSync.keys.count)
    }

    func testPlayerSourceRespectsBothVisibilitySwitchesWithoutChangingOtherStatusItems() throws {
        let preferences = SongRowPreferences(defaults: try makeDefaults())
        let visible = NowPlayingControlLayout.default
        let hidden = visible.settingStatusItem(.source, visible: false)
        XCTAssertTrue(preferences.showsPlayerStatusItem(.source, in: visible))
        XCTAssertFalse(preferences.showsPlayerStatusItem(.source, in: hidden))
        preferences.showsSourceBadge = false
        XCTAssertFalse(preferences.showsPlayerStatusItem(.source, in: visible))
        XCTAssertFalse(preferences.showsPlayerStatusItem(.source, in: hidden))
        XCTAssertTrue(preferences.showsPlayerStatusItem(.output, in: visible))
        XCTAssertTrue(preferences.showsPlayerStatusItem(.sleepTimer, in: visible))
        preferences.showsSourceBadge = true
        XCTAssertTrue(preferences.showsPlayerStatusItem(.source, in: visible))
        XCTAssertFalse(preferences.showsPlayerStatusItem(.source, in: hidden))
    }

    /// iCloud 拉下来、恢复备份时值直接写进 UserDefaults,不经过这一份:已经在用的这一份跟上,只动变了的那几项,
    /// 不顺手写别的键;跟上之后在设置里改照样存下来。
    func testValuesWrittenElsewhereTakeEffectWithoutRestart() async throws {
        let defaults = try makeDefaults()
        let preferences = SongRowPreferences(defaults: defaults)

        defaults.set(false, forKey: SongRowPreferences.showsSourceBadgeKey)
        await eventually { !preferences.showsSourceBadge }
        XCTAssertEqual(Self.keys.filter { defaults.object(forKey: $0) != nil }, [SongRowPreferences.showsSourceBadgeKey])

        // iCloud 键值同步把整数当小数推上去;认不出的方向按横排。
        defaults.set(Double(SongRowMenuActions(.radio).rawValue), forKey: SongRowPreferences.hiddenMenuActionsKey)
        defaults.set(SongRowActionButtonAxis.vertical.rawValue, forKey: SongRowPreferences.actionButtonAxisKey)
        await eventually {
            preferences.actionButtonAxis == .vertical && preferences.hiddenMenuActions == SongRowMenuActions(.radio)
        }
        defaults.set("diagonal", forKey: SongRowPreferences.actionButtonAxisKey)
        await eventually { preferences.actionButtonAxis == .horizontal }

        // 恢复的备份里没有这一项时键被删掉,回到原来的样子。
        defaults.removeObject(forKey: SongRowPreferences.showsSourceBadgeKey)
        await eventually { preferences.showsSourceBadge }
        XCTAssertTrue(preferences.showsDislikeMarker)
        XCTAssertFalse(preferences.showsActionButtonInPlaylists)

        preferences.showsDislikeMarker = false
        XCTAssertEqual(defaults.object(forKey: SongRowPreferences.showsDislikeMarkerKey) as? Bool, false)
        XCTAssertFalse(SongRowPreferences(defaults: defaults).showsDislikeMarker)
    }

    /// 恢复设置备份:备份里带着这几项,恢复后已经在用的这一份照备份里的样子,不用重开 App。
    func testRestoredSettingsBackupTakesEffectWithoutRestart() async throws {
        let source = try makeDefaults()
        let edited = SongRowPreferences(defaults: source)
        edited.showsSourceBadge = false
        edited.showsDislikeMarker = false
        edited.showsActionButtonInPlaylists = true
        edited.actionButtonAxis = .vertical
        edited.setMenuAction(.offlineDownload, shown: false)
        edited.qualityBadgeContent = .symbolAndWords
        let expected = Snapshot(edited)
        let backup = try OfflineSettingsBackupService.snapshot(defaults: source, sharedDefaults: nil)
        for key in Self.keys {
            XCTAssertNotNil(backup.standard.values[key], key)
        }

        let target = try makeDefaults()
        let preferences = SongRowPreferences(defaults: target)
        XCTAssertEqual(Snapshot(preferences), Snapshot())
        try OfflineSettingsBackupService.restorePreferences(
            backup, defaults: target, cloud: CloudKVSSync(store: nil, defaults: target, observing: nil), sharedDefaults: nil
        )
        await eventually { Snapshot(preferences) == expected }
    }

    /// 在一台设备上改了,经 iCloud 键值同步到另一台:那边已经在用的这一份跟上,不用重开 App;
    /// 拉下来的值也不当成那台设备自己的修改再推回去。
    func testChangeMadeOnAnotherDeviceTakesEffectWithoutRestart() async throws {
        let cloud = SongRowCloudKeyValueStore()
        let phone = try makeDefaults(syncsSettings: true)
        let pad = try makeDefaults(syncsSettings: true)
        let phoneSync = CloudKVSSync(store: cloud, defaults: phone, observing: nil)
        let padSync = CloudKVSSync(store: cloud, defaults: pad, observing: nil)
        let phoneLayout = InterfaceLayoutSync(cloud: phoneSync, defaults: phone)
        let padLayout = InterfaceLayoutSync(cloud: padSync, defaults: pad)
        phoneLayout.start()
        padLayout.start()
        let onPad = SongRowPreferences(defaults: pad)

        let onPhone = SongRowPreferences(defaults: phone)
        onPhone.showsDislikeMarker = false
        onPhone.actionButtonAxis = .vertical
        onPhone.setMenuAction(.similar, shown: false)
        phoneLayout.pushEditedKeys()
        XCTAssertEqual(cloud.string(forKey: SongRowPreferences.actionButtonAxisKey), SongRowActionButtonAxis.vertical.rawValue)

        padSync.handleExternalChange(changedKeys: Self.keys, reason: .serverChange)
        await eventually { Snapshot(onPad) == Snapshot(onPhone) }
        XCTAssertNotEqual(Snapshot(onPad), Snapshot())

        let writerKey = SongRowPreferences.hiddenMenuActionsKey + "__writerID"
        let writer = cloud.string(forKey: writerKey)
        padLayout.pushEditedKeys()
        XCTAssertEqual(cloud.string(forKey: writerKey), writer)
    }

    /// App 里用的 `shared` 听的是标准的 UserDefaults:iCloud 拉下来与恢复备份都写在那里。
    func testSharedPreferencesFollowWritesToStandardDefaults() async {
        let shared = SongRowPreferences.shared
        let standard = UserDefaults.standard
        let key = SongRowPreferences.actionButtonAxisKey
        let stored = standard.string(forKey: key)
        let saved = shared.actionButtonAxis
        defer {
            if let stored {
                standard.set(stored, forKey: key)
            } else {
                standard.removeObject(forKey: key)
            }
        }

        let flipped: SongRowActionButtonAxis = saved == .vertical ? .horizontal : .vertical
        standard.set(flipped.rawValue, forKey: key)
        await eventually { shared.actionButtonAxis == flipped }
    }

    func testAlbumAndMoreButtonRowOptionsPersistReloadAndApply() async throws {
        let defaults = try makeDefaults()
        let preferences = SongRowPreferences(defaults: defaults)
        XCTAssertTrue(preferences.showsAlbumName)
        XCTAssertTrue(preferences.showsActionButton)
        XCTAssertNil(defaults.object(forKey: SongRowPreferences.showsAlbumNameKey))
        XCTAssertNil(defaults.object(forKey: SongRowPreferences.showsActionButtonKey))

        preferences.showsAlbumName = false
        XCTAssertFalse(SongRowPreferences(defaults: defaults).showsAlbumName)
        XCTAssertTrue(SongRowPreferences(defaults: defaults).showsActionButton)

        preferences.showsActionButton = false
        XCTAssertFalse(SongRowPreferences(defaults: defaults).showsActionButton)

        defaults.set(true, forKey: SongRowPreferences.showsAlbumNameKey)
        defaults.set(true, forKey: SongRowPreferences.showsActionButtonKey)
        await eventually { preferences.showsAlbumName && preferences.showsActionButton }

        defaults.removeObject(forKey: SongRowPreferences.showsAlbumNameKey)
        defaults.removeObject(forKey: SongRowPreferences.showsActionButtonKey)
        await eventually { preferences.showsAlbumName && preferences.showsActionButton }
    }

    func testAlbumAndMoreButtonDisplayRulesRespectBothCallerAndPreference() {
        XCTAssertTrue(SongRowPreferences.showsAlbumName(callerShowsAlbum: true, preference: true))
        XCTAssertFalse(SongRowPreferences.showsAlbumName(callerShowsAlbum: true, preference: false))
        XCTAssertFalse(SongRowPreferences.showsAlbumName(callerShowsAlbum: false, preference: true))

        XCTAssertTrue(SongRowPreferences.showsTrailingActionButton(callerShowsActions: true, preference: true))
        XCTAssertFalse(SongRowPreferences.showsTrailingActionButton(callerShowsActions: true, preference: false))
        XCTAssertFalse(SongRowPreferences.showsTrailingActionButton(callerShowsActions: false, preference: true))

        // 关闭行尾 ⋯ 总开关后，即使开启歌单行 ⋯ 也不再显示。
        XCTAssertTrue(SongRowPreferences.showsPlaylistActionButton(
            preference: true, showsRowActionButton: true, isSelecting: false, isReordering: false
        ))
        XCTAssertFalse(SongRowPreferences.showsPlaylistActionButton(
            preference: true, showsRowActionButton: false, isSelecting: false, isReordering: false
        ))

        let shared = SongRowPreferences.shared
        let standard = UserDefaults.standard
        let storedAlbum = standard.object(forKey: SongRowPreferences.showsAlbumNameKey)
        let storedMore = standard.object(forKey: SongRowPreferences.showsActionButtonKey)
        let storedPlaylistMore = standard.object(forKey: SongRowPreferences.playlistActionButtonKey)
        let savedAlbum = shared.showsAlbumName
        let savedMore = shared.showsActionButton
        let savedPlaylistMore = shared.showsActionButtonInPlaylists
        defer {
            shared.showsAlbumName = savedAlbum
            shared.showsActionButton = savedMore
            shared.showsActionButtonInPlaylists = savedPlaylistMore
            if storedAlbum == nil { standard.removeObject(forKey: SongRowPreferences.showsAlbumNameKey) }
            if storedMore == nil { standard.removeObject(forKey: SongRowPreferences.showsActionButtonKey) }
            if storedPlaylistMore == nil { standard.removeObject(forKey: SongRowPreferences.playlistActionButtonKey) }
        }

        shared.showsAlbumName = false
        shared.showsActionButton = false
        shared.showsActionButtonInPlaylists = true
        XCTAssertFalse(SongRowPreferences.showsAlbumName(callerShowsAlbum: true))
        XCTAssertFalse(SongRowPreferences.showsTrailingActionButton(callerShowsActions: true))
        XCTAssertFalse(SongRowPreferences.showsPlaylistActionButton())
    }

    func testPlaylistHeaderCommentsVisibilityHidesBothDescriptionAndReviewSection() {
        XCTAssertTrue(PlaylistHeaderCommentsVisibility.showsDescription(text: "Night drive", hidesHeaderComments: false))
        XCTAssertFalse(PlaylistHeaderCommentsVisibility.showsDescription(text: "", hidesHeaderComments: false))
        XCTAssertFalse(PlaylistHeaderCommentsVisibility.showsDescription(text: "Night drive", hidesHeaderComments: true))

        XCTAssertTrue(PlaylistHeaderCommentsVisibility.showsReviewSection(
            hidesHeaderComments: false, reviewsGloballyEnabled: true
        ))
        XCTAssertFalse(PlaylistHeaderCommentsVisibility.showsReviewSection(
            hidesHeaderComments: true, reviewsGloballyEnabled: true
        ))
        XCTAssertFalse(PlaylistHeaderCommentsVisibility.showsReviewSection(
            hidesHeaderComments: false, reviewsGloballyEnabled: false
        ))
        XCTAssertFalse(PlaylistHeaderCommentsVisibility.showsReviewSection(
            hidesHeaderComments: true, reviewsGloballyEnabled: false
        ))
    }

    func testPlaylistHeaderKeepsAllFourButtonsInsideTheArtworkColumn() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        defer {
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        var taps = 0
        let actions = PlaylistHeaderActions(
            canPlay: true, favorite: .init(isLiked: false, toggle: {}),
            downloading: false, play: {}, shuffle: {}, download: { taps += 1 }
        )
        for (width, typeSize) in [(CGFloat(320), DynamicTypeSize.large), (375, .large), (393, .large),
                                  (413, .accessibility2), (740, .large)] {
            let header = HStack(alignment: .top, spacing: 14) {
                Color.gray.frame(width: 116, height: 116)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Heavy_Español").font(.title2.bold()).lineLimit(2)
                    Text("37 canciones").font(.caption)
                    actions
                }
            }
            .padding(.horizontal, 16)
            .environment(\.locale, Locale(identifier: "es-MX"))
            .dynamicTypeSize(typeSize)
            let host = UIHostingController(rootView: header)
            let size = host.sizeThatFits(in: CGSize(width: width, height: 600))
            XCTAssertLessThanOrEqual(size.width, width + 0.5, "Header exceeds \(width) pt")
            window.rootViewController = host
            window.frame = CGRect(x: 0, y: 0, width: width, height: 600)
            window.makeKeyAndVisible()
            try await Task.sleep(for: .milliseconds(100))
            let buttons = AccessibilityTreeForTests.all(in: host.view) {
                $0.accessibilityTraits.contains(.button) && !$0.accessibilityFrame.isEmpty
            }
            XCTAssertEqual(buttons.count, 4)
            let screen = window.convert(window.bounds, to: scene.screen.coordinateSpace)
            for button in buttons {
                let frame = button.accessibilityFrame
                XCTAssertGreaterThanOrEqual(frame.minX, screen.minX + 16 + 116 + 14 - 1)
                XCTAssertLessThanOrEqual(frame.maxX, screen.maxX - 15)
                XCTAssertGreaterThanOrEqual(frame.width, 44)
                XCTAssertGreaterThanOrEqual(frame.height, 44)
            }
            if width == 393 {
                let download = try XCTUnwrap(buttons.first {
                    AccessibilityTreeForTests.identifier(of: $0) == "playlistDetail.download"
                })
                XCTAssertTrue(download.accessibilityActivate())
                XCTAssertEqual(taps, 1)
            }
        }
    }

    func testPlaylistResumePromptTimeWindowDoesNotDiscardOlderPositions() throws {
        let ledger = PlaylistResumeLedger(defaults: try makeDefaults())
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let point = PlaylistResumePoint(playlistID: "mix", songID: "b", position: 73, updatedAt: now)
        ledger.save(point)
        XCTAssertTrue(PlaylistResumePrompt.lastDay.allows(point, now: now))
        XCTAssertTrue(PlaylistResumePrompt.lastDay.allows(point, now: now.addingTimeInterval(86_400)))
        let later = now.addingTimeInterval(86_401)
        XCTAssertFalse(PlaylistResumePrompt.lastDay.allows(point, now: later))
        XCTAssertFalse(PlaylistResumePrompt.lastDay.allows(point, now: now.addingTimeInterval(-1)))
        XCTAssertFalse(PlaylistResumePrompt.never.allows(point, now: now))
        let stored = try XCTUnwrap(ledger.point(for: "mix"))
        XCTAssertTrue(PlaylistResumePrompt.always.allows(stored, now: later))
        XCTAssertEqual(PlaylistResumePolicy.offer(point: stored, songIDs: ["a", "b"], currentSongID: nil)?.position, 73)
    }

    func testSongRowOfflineCheckmarkIsSlightlySmallerWithoutAffectingOtherStatesOrSpace() {
        XCTAssertEqual(OfflineAudioStatusBadge.checkmarkFont(compact: false), .callout)
        XCTAssertEqual(OfflineAudioStatusBadge.checkmarkFont(compact: true), .footnote)

        func badgeSize(state: OfflineAudioCacheState, reservesSpace: Bool = false, compact: Bool) -> CGSize {
            let snapshot = OfflineAudioCacheSnapshot(state: state, progress: nil, byteCount: nil, errorMessage: nil)
            return UIHostingController(
                rootView: OfflineAudioStatusBadge(snapshot: snapshot, reservesSpace: reservesSpace, compactCheckmark: compact)
            )
            .sizeThatFits(in: CGSize(width: 200, height: 200))
        }

        for state in [OfflineAudioCacheState.pinned, .cached] {
            let regular = badgeSize(state: state, compact: false)
            let compact = badgeSize(state: state, compact: true)
            XCTAssertLessThan(compact.width, regular.width)
            XCTAssertLessThan(compact.height, regular.height)
            XCTAssertGreaterThan(compact.width, 10)
            XCTAssertGreaterThan(compact.height, 10)
        }

        let regularFailed = badgeSize(state: .failed, compact: false)
        let compactFailed = badgeSize(state: .failed, compact: true)
        XCTAssertEqual(compactFailed.width, regularFailed.width, accuracy: 0.5)
        XCTAssertEqual(compactFailed.height, regularFailed.height, accuracy: 0.5)

        let reservedCompact = badgeSize(state: .pinned, reservesSpace: true, compact: true)
        XCTAssertEqual(reservedCompact.width, 20, accuracy: 0.5)
    }
}

@MainActor
final class PlaylistHeaderDisplayTests: LibraryReleasedTwinTestCase {
    func testHidingAlwaysDownloadLeavesTheDownloadActionAndSettingAlone() async throws {
        let suite = "PlaylistHeader.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: PlaylistDetailDisplayPreferences.compactHeaderKey)
        let songs = (1...12).map { index in
            Song(id: "header-\(index)", title: "Track \(index)", albumTitle: "Heavy", artistName: "River",
                 duration: 234, fileFormat: .flac, filePath: "/tracks/\(index).flac",
                 sourceID: Self.sourceA, fileSize: 24_000_000)
        }
        let (library, _) = try makeTwin("header", songs: songs)
        let playlist = library.createPlaylist(name: "Heavy_Español", songIDs: songs.map(\.id))
        await library.waitForCatalogMirror()
        let sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        sources.add(MusicSource(id: Self.sourceA, name: "Music", type: .navidrome))
        let services = AppServices.shared
        let player = services.playerService
        let root = NavigationStack { PlaylistDetailView(playlist: playlist) }
            .environment(player).environment(library).environment(services.sourceManager).environment(sources)
            .environment(services.metadataBackfill).environment(services.scraperService)
            .environment(services.scraperSettingsStore).environment(services.themeService)
            .environment(services.coverTintProvider).environment(services.playbackSettingsStore)
            .environment(services.scanService).environment(services.batchRemoval)
            .environment(services.musicIntelligence).environment(services.updateChecker)
            .environment(services.serverListeningStats).environment(services.radioStationsStore)
            .environment(services.appleMusic).environment(services.dlnaRenderer)
            .environment(services.audioCacheSync).environment(services.duplicateCleanup)
            .environment(services.serverCatalogAutoRefresh).environment(services.cloudSync)
            .environment(services.appleMusicLibrary).environment(services.visualizer)
            .environment(player.audioEngine).environment(player.equalizerService).environment(player.audioEffectsService)
            .environment(\.locale, Locale(identifier: "es-MX"))
            .defaultAppStorage(defaults)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        defer {
            window.rootViewController = nil
            AccessibilityTreeForTests.tearDown(window)
        }
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 812)
        window.rootViewController = UIHostingController(rootView: root)
        window.isHidden = false

        func item(_ id: String) -> NSObject? {
            AccessibilityTreeForTests.first(in: window) {
                AccessibilityTreeForTests.identifier(of: $0) == id && !$0.accessibilityFrame.isEmpty
            }
        }
        let control = "playlistDetail.alwaysDownloadHeader"
        for (step, hidden) in [false, true, false].enumerated() {
            defaults.set(hidden, forKey: PlaylistDetailDisplayPreferences.hidesDownloadControlKey)
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(50))
                if item("playlistDetail.download") != nil, (item(control) == nil) == hidden { break }
            }
            XCTAssertEqual(item(control) == nil, hidden)
            let download = try XCTUnwrap(item("playlistDetail.download"))
            let bounds = window.convert(window.bounds, to: scene.screen.coordinateSpace)
            XCTAssertLessThanOrEqual(download.accessibilityFrame.maxX, bounds.maxX - 15)
            let firstTrack = try XCTUnwrap(AccessibilityTreeForTests.first(in: window) {
                $0.accessibilityLabel?.contains("Track 1 —") == true && !$0.accessibilityFrame.isEmpty
            })
            XCTAssertLessThanOrEqual(firstTrack.accessibilityFrame.maxX, bounds.maxX + 0.5)
            if let toggle = item(control) {
                XCTAssertLessThanOrEqual(toggle.accessibilityFrame.maxX, bounds.maxX - 15)
                XCTAssertLessThan(toggle.accessibilityFrame.maxY, firstTrack.accessibilityFrame.minY)
            }
            XCTAssertFalse(services.alwaysDownload.isEnabled(for: playlist.id))
            if step == 0 {
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                let attachment = XCTAttachment(image: image)
                attachment.name = "Playlist-compact-375"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
    }
}

/// 几台设备共用的 iCloud 键值存储。
private final class SongRowCloudKeyValueStore: CloudKeyValueStore {
    var dictionaryRepresentation: [String: Any] = [:]
    func object(forKey key: String) -> Any? { dictionaryRepresentation[key] }
    func set(_ value: Any?, forKey key: String) { dictionaryRepresentation[key] = value }
    func removeObject(forKey key: String) { dictionaryRepresentation.removeValue(forKey: key) }
    func double(forKey key: String) -> Double { (dictionaryRepresentation[key] as? NSNumber)?.doubleValue ?? 0 }
    func string(forKey key: String) -> String? { dictionaryRepresentation[key] as? String }
    func synchronize() -> Bool { true }
}
