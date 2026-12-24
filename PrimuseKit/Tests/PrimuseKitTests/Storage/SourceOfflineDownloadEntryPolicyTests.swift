import Testing
@testable import PrimuseKit

/// 音乐源「全部下载」入口(#652):哪些源有、此刻是什么样子。
@Suite("Source Offline Download Entry Policy")
struct SourceOfflineDownloadEntryPolicyTests {
    private func source(_ type: MusicSourceType, id: String = "attic", enabled: Bool = true, deleted: Bool = false) -> MusicSource {
        MusicSource(id: id, name: "Attic", type: type, isEnabled: enabled, isDeleted: deleted)
    }

    private func entry(
        _ source: MusicSource,
        hasSongs: Bool = true,
        cloudBacked: Set<String> = [],
        menu: Bool = false,
        offline: Bool = false,
        preparing: String? = nil,
        tracked: String? = nil,
        active: Set<String> = [],
        rootFolder: Bool = false
    ) -> SourceOfflineDownloadEntry {
        SourceOfflineDownloadEntryPolicy.resolve(
            source: source,
            hasPlayableSongs: hasSongs,
            cloudBackedLocalSourceIDs: cloudBacked,
            offersLocalOriginals: menu,
            isManuallyOffline: offline,
            preparingSourceID: preparing,
            locallyTrackedBatchSourceID: tracked,
            activeBatchSourceIDs: active,
            isDownloadingRootFolder: rootFolder
        )
    }

    @Test("Remote sources with playable songs offer the download", arguments: [
        MusicSourceType.smb, .webdav, .synology, .navidrome, .jellyfin, .googleDrive,
    ])
    func remoteSourcesOfferTheDownload(type: MusicSourceType) {
        #expect(entry(source(type)) == .available)
        #expect(entry(source(type), menu: true) == .available)
    }

    @Test("Nothing to download hides the entry")
    func nothingToDownloadHidesTheEntry() {
        #expect(entry(source(.smb), hasSongs: false) == .hidden)
        #expect(entry(source(.smb, enabled: false)) == .hidden)
        #expect(entry(source(.smb, deleted: true)) == .hidden)
        #expect(entry(source(.appleMusic)) == .hidden)
        #expect(entry(source(.appleMusic), menu: true) == .hidden)
    }

    @Test("Local originals only keep the context menu item")
    func localOriginalsKeepTheMenuItem() {
        // 本机文件夹里的 .strm 指向网上的音频,长按菜单里一直能整源下载。
        #expect(entry(source(.local)) == .hidden)
        #expect(entry(source(.local), menu: true) == .available)
        #expect(entry(source(.local, enabled: false), menu: true) == .hidden)
        #expect(entry(source(.local), hasSongs: false, menu: true) == .hidden)
        #expect(entry(source(.local), cloudBacked: ["attic"]) == .available)
    }

    @Test("Offline mode stays tappable and says so")
    func offlineModeIsItsOwnState() {
        #expect(entry(source(.smb), offline: true) == .offlineMode)
        #expect(entry(source(.smb), offline: true, active: ["cellar"]) == .offlineMode)
    }

    @Test("Preparing belongs to one source and does not block the others")
    func preparingDoesNotBlockOtherSources() {
        #expect(entry(source(.smb), preparing: "attic") == .preparing)
        #expect(entry(source(.smb), preparing: "cellar") == .available)
    }

    @Test("A registered run can be stopped, a run that was just confirmed cannot yet")
    func downloadingKnowsWhetherItCanStop() {
        #expect(entry(source(.smb), tracked: "attic") == .downloading(canStop: false))
        #expect(entry(source(.smb), tracked: "attic", active: ["attic"]) == .downloading(canStop: true))
        #expect(entry(source(.smb), active: ["attic"]) == .downloading(canStop: true))
    }

    @Test("Downloading the source's root folder is the same download")
    func rootFolderRunCountsAsDownloading() {
        #expect(entry(source(.smb), rootFolder: true) == .downloading(canStop: true))
    }

    @Test("A running download can always be stopped", arguments: [true, false])
    func downloadingWinsOverEverythingElse(menu: Bool) {
        let running = SourceOfflineDownloadEntry.downloading(canStop: true)
        #expect(entry(source(.smb), menu: menu, offline: true, active: ["attic"]) == running)
        #expect(entry(source(.smb), hasSongs: false, menu: menu, active: ["attic"]) == running)
        #expect(entry(source(.smb, enabled: false), menu: menu, active: ["attic"]) == running)
        #expect(entry(source(.smb), menu: menu, preparing: "attic", active: ["attic", "cellar"]) == running)
        #expect(running.isDownloading)
        #expect(!SourceOfflineDownloadEntry.available.isDownloading)
    }

    @Test("Another source's run blocks and names itself")
    func anotherRunBlocksAndNamesItself() {
        #expect(entry(source(.smb), active: ["cellar"]) == .blockedByAnotherSource(sourceID: "cellar"))
        #expect(entry(source(.smb), tracked: "cellar") == .blockedByAnotherSource(sourceID: "cellar"))
        // 几个都在跑时每次说的是同一个,不随集合的先后变。
        #expect(entry(source(.smb), active: ["studio", "cellar"]) == .blockedByAnotherSource(sourceID: "cellar"))
    }
}
