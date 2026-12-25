#if os(macOS)
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class SettingsPolishAndOnboardingTests: XCTestCase {
    // MARK: - WIN-P3-2: Menu bar title & Lyrics Island target display settings

    func testMenuBarShowTitleAndLyricsIslandDisplayAreRegisteredInMacSettingsCatalog() throws {
        let menuBarTitle = try XCTUnwrap(SettingsCatalog.byID["lyrics.menuBarShowTitle"])
        XCTAssertEqual(menuBarTitle.macPage, .lyrics)
        XCTAssertNil(menuBarTitle.iosPage)
        XCTAssertEqual(menuBarTitle.anchorID, "lyrics.menuBarShowTitle")
        XCTAssertFalse(menuBarTitle.title.isEmpty)
        XCTAssertNotEqual(menuBarTitle.title, menuBarTitle.titleKey)

        let islandDisplay = try XCTUnwrap(SettingsCatalog.byID["lyrics.islandDisplay"])
        XCTAssertEqual(islandDisplay.macPage, .lyrics)
        XCTAssertNil(islandDisplay.iosPage)
        XCTAssertEqual(islandDisplay.anchorID, "lyrics.islandDisplay")
        XCTAssertFalse(islandDisplay.title.isEmpty)
        XCTAssertNotEqual(islandDisplay.title, islandDisplay.titleKey)

        for query in ["菜单栏", "menu bar", "Primuse"] {
            XCTAssertTrue(
                SettingsCatalog.search(query).contains { $0.id == "lyrics.menuBarShowTitle" },
                "Expected lyrics.menuBarShowTitle in search results for \(query)"
            )
        }
        for query in ["显示器", "歌词岛", "display", "monitor"] {
            XCTAssertTrue(
                SettingsCatalog.search(query).contains { $0.id == "lyrics.islandDisplay" },
                "Expected lyrics.islandDisplay in search results for \(query)"
            )
        }
    }

    func testLyricsIslandDisplayOptionsIncludeAutomaticConnectedScreensAndDisconnectedSelection() {
        let screens: [(id: Int, name: String)] = [
            (id: 69733382, name: "Built-in Liquid Retina XDR Display"),
            (id: 41288901, name: "Studio Display"),
            (id: 69733382, name: "Duplicate Display Entry"),
        ]

        let defaultOptions = MacLyricsIslandDisplayRow.displayOptions(
            availableScreens: screens,
            selectedID: MacLyricsIslandDisplayRow.automaticDisplayID
        )
        XCTAssertEqual(defaultOptions.map(\.0), [0, 69733382, 41288901])
        XCTAssertEqual(defaultOptions[1].1, "Built-in Liquid Retina XDR Display")
        XCTAssertEqual(defaultOptions[2].1, "Studio Display")

        let disconnectedOptions = MacLyricsIslandDisplayRow.displayOptions(
            availableScreens: [(id: 69733382, name: "Built-in Liquid Retina XDR Display")],
            selectedID: 99887766
        )
        XCTAssertEqual(disconnectedOptions.map(\.0), [0, 69733382, 99887766])
        XCTAssertEqual(disconnectedOptions.last?.1, "#99887766")
    }

    // MARK: - SET-P2-4: Siri tab anchors & single-sheet 2-step editor state

    func testSiriMacSettingsAnchorsRemainDiscoverableOnSiriPage() throws {
        let expectedIDs = [
            "siri.spokenNames",
            "siri.customPhrase",
            "siri.spotlightIndex",
            "siri.spotlightArtwork",
        ]
        for id in expectedIDs {
            let item = try XCTUnwrap(SettingsCatalog.byID[id], "Missing Siri catalog item \(id)")
            XCTAssertEqual(item.macPage, .siri, id)
            XCTAssertEqual(item.anchorID, id, id)
            XCTAssertFalse(item.title.isEmpty, id)
        }
    }

    func testOpenSubsonicTwoStepEditorDraftResolutionSwitchesBetweenListAddAndEdit() {
        XCTAssertNil(
            OpenSubsonicScraperSettingsView.activeEditorDraft(isAdding: false, editingDraft: nil)
        )

        let addingDraft = OpenSubsonicScraperSettingsView.activeEditorDraft(
            isAdding: true,
            editingDraft: nil
        )
        XCTAssertNotNil(addingDraft)
        XCTAssertNil(addingDraft?.id)
        XCTAssertEqual(addingDraft?.address, "")

        let existing = OpenSubsonicScraperSettingsView.ServerDraft(
            id: "srv-1",
            name: "Home Navidrome",
            address: "https://music.example.com",
            username: "listener",
            password: ""
        )
        let editing = OpenSubsonicScraperSettingsView.activeEditorDraft(
            isAdding: true,
            editingDraft: existing
        )
        XCTAssertEqual(editing, existing)
    }

    // MARK: - SET-P3-1: Consolidated audio cache settings in Storage page

    func testAudioCacheControlsResolveToStoragePageWhileQueuePrewarmStaysOnPlayback() throws {
        for id in ["storage.audioCacheEnabled", "storage.audioCacheLimit", "storage.clearAudioCache"] {
            let item = try XCTUnwrap(SettingsCatalog.byID[id], id)
            XCTAssertEqual(item.macPage, .storage, id)
        }
        XCTAssertEqual(
            SettingsCatalog.byID["storage.clearAudioCache"]?.anchorID,
            "storage.audioCacheLimit"
        )

        for id in ["playback.prewarmQueue", "playback.priorityMode", "playback.memoryBuffer"] {
            let item = try XCTUnwrap(SettingsCatalog.byID[id], id)
            XCTAssertEqual(item.macPage, .playback, id)
        }
    }

    // MARK: - SET-P3-2: Localized onboarding protocol names & global hotkey clear-all

    func testMacOnboardingProtocolGroupsUseLocalizedMusicSourceDisplayNames() {
        let groups = OnboardingView.macProtocolGroupDefinitions()
        XCTAssertEqual(groups.count, 4)

        let allItems = groups.flatMap(\.items)
        XCTAssertFalse(allItems.contains(where: \.isEmpty))
        XCTAssertTrue(allItems.contains(MusicSourceType.smb.displayName))
        XCTAssertTrue(allItems.contains(MusicSourceType.upnp.displayName))
        XCTAssertTrue(allItems.contains(MusicSourceType.fnMusic.displayName))
        XCTAssertTrue(allItems.contains(MusicSourceType.pan123.displayName))
        XCTAssertTrue(allItems.contains(MusicSourceType.baiduPan.displayName))
        XCTAssertTrue(allItems.contains(MusicSourceType.aliyunDrive.displayName))
        XCTAssertTrue(allItems.contains(MusicSourceType.appleMusic.displayName))
        XCTAssertTrue(allItems.contains(String(localized: "onboarding_mac_source_local_file")))
    }

    func testGlobalHotKeyRestoreDefaultsClearsCustomBindingsInIsolatedDefaults() throws {
        let suiteName = "SettingsPolishAndOnboardingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = MacGlobalHotKeyController(defaults: defaults)
        let shortcut = MacKeyboardShortcut(
            keyCode: 35,
            modifiers: MacKeyboardShortcut.commandModifier | MacKeyboardShortcut.controlModifier,
            keyEquivalent: "p"
        )
        controller.assign(shortcut, to: .playPause)
        XCTAssertEqual(controller.shortcut(for: .playPause), shortcut)
        XCTAssertFalse(controller.bindings.isEmpty)

        controller.restoreDefaults()
        XCTAssertTrue(controller.bindings.isEmpty)
        XCTAssertNil(controller.shortcut(for: .playPause))
    }
}
#endif
