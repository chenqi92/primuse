import CloudKit
import PrimuseKit
import XCTest
@testable import Primuse

/// 音乐源在一台设备上删掉、另一台设备跟着没了;音源配置读不出来、被当成空的盖掉。
@MainActor
final class SyncedSourceRemovalTests: XCTestCase {
    private var directory: URL!
    private var storeURL: URL { directory.appendingPathComponent("sources.json") }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseSyncedSourceRemoval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for url in [storeURL] + SourcesFileRescue.asideURLs(for: storeURL) { setReadable(url, true) }
        try? FileManager.default.removeItem(at: directory)
    }

    private func setReadable(_ url: URL, _ readable: Bool) {
        try? FileManager.default.setAttributes([.posixPermissions: readable ? 0o600 : 0o000], ofItemAtPath: url.path)
    }

    private func nas(_ id: String, songs: Int = 0, host: String = "nas.local", path: String? = nil) -> MusicSource {
        var source = MusicSource(id: id, name: id, type: .synology, host: host, username: "listener")
        source.basePath = path
        source.songCount = songs
        return source
    }

    func testRemovalIsAnnouncedOnlyWhenItReachesOtherDevices() throws {
        let suite = "synced-source-removal-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let store = SourcesStore(storageDirectoryURL: directory)
        let source = nas("nas")
        let folder = MusicSource(id: "folder", name: "Folder", type: .local)
        store.add(source)
        store.add(folder)

        XCTAssertTrue(store.removalReachesOtherDevices(source, defaults: defaults))
        XCTAssertFalse(store.removalReachesOtherDevices(folder, defaults: defaults), "本机文件夹不进 iCloud")
        defaults.set(false, forKey: CloudSyncChannel.sources.defaultsKey)
        XCTAssertFalse(store.removalReachesOtherDevices(source, defaults: defaults), "音乐源这一项没开")
    }

    func testRemovalElsewhereIsExplainedWhenSongsDisappearHere() {
        let store = SourcesStore(storageDirectoryURL: directory)
        XCTAssertTrue(store.shouldExplainRemovalElsewhere(nas("gone", songs: 12)))
        XCTAssertFalse(store.shouldExplainRemovalElsewhere(nas("empty")), "这台设备本来就没有它的歌")
        var disabled = nas("disabled", songs: 12)
        disabled.isEnabled = false
        XCTAssertFalse(store.shouldExplainRemovalElsewhere(disabled), "停用的源,歌本来就看不到")

        store.add(nas("other-folder", songs: 30, path: "/volume1/live"))
        XCTAssertTrue(store.shouldExplainRemovalElsewhere(nas("gone", songs: 12, path: "/volume1/music")), "同一台 NAS 的另一个目录顶替不了")
        store.add(nas("same", songs: 12, path: "/volume1/music"))
        XCTAssertFalse(store.shouldExplainRemovalElsewhere(nas("gone", songs: 12, path: "/volume1/music")), "还有一模一样的一份")
    }

    func testMergedCloudDriveDuplicatesAreNotReported() {
        let store = SourcesStore(storageDirectoryURL: directory)
        func drive(_ id: String, account: String?) -> MusicSource {
            var source = MusicSource(id: id, name: id, type: .oneDrive)
            source.cloudAccountID = account
            source.songCount = 20
            return source
        }
        store.add(drive("kept", account: "account"))
        XCTAssertFalse(store.shouldExplainRemovalElsewhere(drive("merged", account: "account")))
        XCTAssertTrue(store.shouldExplainRemovalElsewhere(drive("another-account", account: "other")))
        XCTAssertTrue(store.shouldExplainRemovalElsewhere(drive("unknown-account", account: nil)), "两边都不知道账号,不能当成同一个")
    }

    func testCleanupSkipsASourceRestoredWhileItWaited() {
        let pending: [String: AppServices.SourceCleanupRequest] = ["restored": .init(), "deleted": .init(), "purged": .init()]
        let kept = AppServices.cleanupsStillWanted(pending) { $0 == "restored" }
        XCTAssertEqual(Set(kept.keys), ["deleted", "purged"])
    }

    func testAnUnreadableSourceListIsKeptAndComesBack() throws {
        SourcesStore(storageDirectoryURL: directory).add(nas("old", songs: 9))
        setReadable(storeURL, false)
        try XCTSkipIf((try? Data(contentsOf: storeURL)) != nil, "这台机器上改权限拦不住读取")

        let store = SourcesStore(storageDirectoryURL: directory)
        XCTAssertTrue(store.sources.isEmpty)
        XCTAssertFalse(store.hasCompleteSnapshot, "读不出来不等于没有,启动时不能据此清歌")
        store.add(nas("new"))
        XCTAssertFalse(store.hasCompleteSnapshot)
        let aside = SourcesFileRescue.asideURLs(for: storeURL)[0]
        XCTAssertTrue(FileManager.default.fileExists(atPath: aside.path), "先挪到旁边,再保存")

        XCTAssertEqual(SourcesStore(storageDirectoryURL: directory).sources.map(\.id), ["new"])
        setReadable(aside, true)
        let recovered = SourcesStore(storageDirectoryURL: directory)
        XCTAssertEqual(Set(recovered.sources.map(\.id)), ["old", "new"])
        XCTAssertTrue(recovered.hasCompleteSnapshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path))
        XCTAssertEqual(Set(SourcesStore(storageDirectoryURL: directory).sources.map(\.id)), ["old", "new"])
    }

    func testAListThatBecomesReadableIsMergedBeforeTheNextSave() throws {
        SourcesStore(storageDirectoryURL: directory).add(nas("old", songs: 9))
        setReadable(storeURL, false)
        try XCTSkipIf((try? Data(contentsOf: storeURL)) != nil, "这台机器上改权限拦不住读取")

        let store = SourcesStore(storageDirectoryURL: directory)
        store.setSceneBackgrounded(true)
        setReadable(storeURL, true)
        store.setSceneBackgrounded(false)
        XCTAssertEqual(store.sources.map(\.id), ["old"], "解锁以后回到前台就读回来")
        XCTAssertTrue(store.hasCompleteSnapshot)
        store.add(nas("new"))
        XCTAssertEqual(Set(SourcesStore(storageDirectoryURL: directory).sources.map(\.id)), ["old", "new"])
        XCTAssertFalse(SourcesFileRescue.isWaiting(for: storeURL))
    }

    /// 开机后还没解锁时起的进程:第一次到前台之前从没报过「进了后台」。按设备关掉的 iCloud 同步也要一起读回来。
    func testTheFirstActivationReadsTheListAndTheDeviceSettingsBack() throws {
        let first = SourcesStore(storageDirectoryURL: directory)
        first.add(nas("private", songs: 9))
        first.setSyncsViaICloud(false, for: "private")
        let settings = directory.appendingPathComponent(MusicSourceDeviceSettings.fileName)
        for url in [storeURL, settings] { setReadable(url, false) }
        defer { setReadable(settings, true) }
        try XCTSkipIf((try? Data(contentsOf: storeURL)) != nil, "这台机器上改权限拦不住读取")

        let store = SourcesStore(storageDirectoryURL: directory)
        XCTAssertTrue(store.sources.isEmpty)
        for url in [storeURL, settings] { setReadable(url, true) }
        store.setSceneBackgrounded(false)
        let source = try XCTUnwrap(store.source(id: "private"), "第一次到前台就读回来")
        XCTAssertFalse(store.isCloudSyncEligible(source), "关掉的同步不能因此打开")
        store.add(nas("new"))
        let reopened = SourcesStore(storageDirectoryURL: directory)
        XCTAssertFalse(reopened.isCloudSyncEligible(try XCTUnwrap(reopened.source(id: "private"))))
        XCTAssertTrue(reopened.isCloudSyncEligible(try XCTUnwrap(reopened.source(id: "new"))))
    }

    /// 删它的那台设备时钟走得快:恢复之后马上改设置,改动要排在恢复后面,不能被自己传上去的那份恢复盖掉。
    func testAnEditRightAfterRestoringStaysNewerThanTheRestore() throws {
        let store = SourcesStore(storageDirectoryURL: directory)
        store.add(nas("nas"))
        var tombstone = try XCTUnwrap(store.source(id: "nas"))
        tombstone.isDeleted = true
        tombstone.deletedAt = Date().addingTimeInterval(600)
        store.registerDeletionTombstone(tombstone)
        store.restore(id: "nas")
        let restored = try XCTUnwrap(store.source(id: "nas"))
        XCTAssertFalse(restored.isDeleted)
        store.update("nas") { $0.name = "renamed" }
        let edited = try XCTUnwrap(store.source(id: "nas"))
        XCTAssertGreaterThan(
            SourcesStore.sourceClock(edited).timeIntervalSinceReferenceDate,
            SourcesStore.sourceClock(restored).timeIntervalSinceReferenceDate
        )
    }

    private func makeSync(_ name: String, library: MusicLibrary, store: SourcesStore) throws -> CloudKitSyncService {
        let suite = "synced-source-\(name)-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return CloudKitSyncService(
            library: library, sourcesStore: store,
            radioStationsStore: RadioStationsStore(storeURL: directory.appendingPathComponent("radio-\(name).json")),
            scraperSettingsStore: ScraperSettingsStore(defaults: defaults)
        )
    }

    func testASourceTheServerNeverGotIsSentAgain() throws {
        let store = SourcesStore(storageDirectoryURL: directory)
        let sync = try makeSync("upload", library: closingAtTeardown(MusicLibrary(storageDirectory: directory)), store: store)
        let missing = nas("missing-\(UUID().uuidString)")
        store.add(missing)
        store.add(MusicSource(id: "folder", name: "Folder", type: .local))
        XCTAssertEqual(sync.sourceIDsMissingFromServer(), [missing.id])
    }

    /// 刚打开 App 就从通知里点了恢复:同步还没起来,先记下,起来以后补传。
    func testARestoreBeforeSyncStartsIsQueued() throws {
        let key = CloudKitSyncService.deferredRecordChangesKey, defaults = UserDefaults.standard
        let before = defaults.stringArray(forKey: key)
        defer { defaults.set(before, forKey: key) }
        defaults.removeObject(forKey: key)
        let suite = "synced-source-restore-\(UUID().uuidString)"
        let channels = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { channels.removePersistentDomain(forName: suite) }

        let store = SourcesStore(storageDirectoryURL: directory)
        let sync = try makeSync("restore", library: closingAtTeardown(MusicLibrary(storageDirectory: directory)), store: store)
        store.add(nas("nas", songs: 3))
        store.add(MusicSource(id: "folder", name: "Folder", type: .local))
        store.remove(id: "nas")
        sync.sendRestoredSource(id: "nas", defaults: channels)
        XCTAssertNil(defaults.stringArray(forKey: key), "还删着的不传")
        store.restore(id: "nas")
        sync.sendRestoredSource(id: "nas", defaults: channels)
        sync.sendRestoredSource(id: "folder", defaults: channels)
        XCTAssertEqual(defaults.stringArray(forKey: key), ["+\(CloudKitSyncService.RecordType.musicSource)/nas"])
    }
}
