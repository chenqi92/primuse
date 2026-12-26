import CloudKit
import Foundation
import PrimuseKit
import UIKit
import XCTest
@testable import Primuse

/// 往 iCloud 写之前没读到、或者本机的东西读不出来时,别的设备存在那里的内容不能丢,也不能为一条记录卡住其余的。
@MainActor
final class CloudRecordUploadSafetyTests: XCTestCase {
    private var directory: URL!
    private let cloud = CloudRecordStub()

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cloud-record-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        LibrarySnapshotSync.uploadDatabaseForTesting = cloud
    }

    override func tearDown() async throws {
        LibrarySnapshotSync.uploadDatabaseForTesting = nil
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private func nas(_ id: String) -> MusicSource {
        MusicSource(id: id, name: id, type: .smb, host: "192.0.2.10")
    }

    private func sourceIDs(in record: CKRecord, _ sync: LibrarySnapshotSync) throws -> Set<String> {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try XCTUnwrap(sync.sourcesSnapshotData(from: record, fm: .default))
        return Set(try decoder.decode([MusicSource].self, from: data).map(\.id))
    }

    // MARK: - 音乐源和电台

    /// 断网、限流时没读到云端那条记录,不等于它不存在:这次不传,下次再来。拿一条空记录去存,别的设备加的源会被盖掉。
    func testARecordThatCouldNotBeReadIsNotReplaced() async throws {
        try Self.encoder.encode([nas("here")]).write(to: directory.appendingPathComponent("sources.json"))
        try Self.encoder.encode([RadioStation(name: "Harbour Radio", streamURL: "https://stream.example/live")])
            .write(to: directory.appendingPathComponent("radio-stations.json"))
        let sync = LibrarySnapshotSync(storageDirectoryURL: directory)
        for code in [CKError.Code.networkFailure, .requestRateLimited, .serviceUnavailable] {
            cloud.fetchResult = .failure(CKError(code))
            let sources = await sync.uploadSourcesOnly()
            XCTAssertFalse(sources, "\(code)")
            let stations = await sync.uploadRadioStationsOnly()
            XCTAssertFalse(stations, "\(code)")
        }
        XCTAssertTrue(cloud.savedRecords.isEmpty)
    }

    func testTheFirstUploadCreatesTheRecord() async throws {
        try Self.encoder.encode([nas("here")]).write(to: directory.appendingPathComponent("sources.json"))
        let sync = LibrarySnapshotSync(storageDirectoryURL: directory)
        cloud.fetchResult = .failure(CKError(.unknownItem))
        let uploaded = await sync.uploadSourcesOnly()
        XCTAssertTrue(uploaded)
        let record = try XCTUnwrap(cloud.savedRecords.last)
        XCTAssertEqual(record.recordID, sync.recordID)
        XCTAssertEqual(try sourceIDs(in: record, sync), ["here"])
    }

    func testASourceAddedOnAnotherDeviceSurvivesThisUpload() async throws {
        try Self.encoder.encode([nas("here")]).write(to: directory.appendingPathComponent("sources.json"))
        let sync = LibrarySnapshotSync(storageDirectoryURL: directory)
        let record = CKRecord(recordType: sync.recordType, recordID: sync.recordID)
        record["sourcesGz"] = LibrarySnapshotSync.gzip(try Self.encoder.encode([nas("elsewhere")]))
        cloud.fetchResult = .success(record)
        let uploaded = await sync.uploadSourcesOnly()
        XCTAssertTrue(uploaded)
        XCTAssertEqual(try sourceIDs(in: XCTUnwrap(cloud.savedRecords.last), sync), ["here", "elsewhere"])
    }

    // MARK: - 电视收快照

    /// 有一台设备传上来的曲库读不懂(写坏了,或者没有曲库),电视照样装其余设备的。它的标签也要记下:
    /// 少一台,标签就永远对不上,云端没变也会每次把几台设备的曲库整份重下。
    func testOneUnreadableDeviceLibraryDoesNotStopTheOthers() throws {
        func device(_ id: String, _ library: Data?) -> (entry: LibrarySnapshotDeviceEntry, record: CKRecord) {
            let record = CKRecord(recordType: "LibrarySnapshot", recordID: CKRecord.ID(recordName: id))
            record["libraryGz"] = library
            return (LibrarySnapshotDeviceEntry(deviceID: id, deviceName: id, modifiedAt: Date(), songCount: 1), record)
        }
        let library = Data(#"{"songs":[]}"#.utf8)
        let packed = try XCTUnwrap(LibrarySnapshotSync.gzip(library))
        let result = try LibrarySnapshotSync.readableDeviceLibraries(in: [
            device("phone", packed), device("damaged", Data([1, 2, 3, 4])), device("empty", nil), device("tablet", packed),
        ])
        XCTAssertEqual(result.libraries.map { $0.entry?.deviceID }, ["phone", "tablet"])
        XCTAssertEqual(result.libraries.map(\.library), [library, library])
        XCTAssertEqual(Set(result.changeTags.keys), ["phone", "damaged", "empty", "tablet"])
    }

    // MARK: - 自选封面与账号变化

    private func makeSync() async throws -> (MusicLibrary, CloudKitSyncService) {
        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory.appendingPathComponent("library")))
        await library.whenReady()
        let suite = "cloud-record-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let sync = CloudKitSyncService(
            library: library,
            sourcesStore: SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources")),
            radioStationsStore: RadioStationsStore(storeURL: directory.appendingPathComponent("radio.json")),
            scraperSettingsStore: ScraperSettingsStore(defaults: defaults)
        )
        return (library, sync)
    }

    /// 自选封面的文件读不出来,多半是重启后还没解锁:留在待发里,下次再传。文件已经没了就不等了 ——
    /// 等不来的改动会让待发的永远清不空,重新拉取 iCloud 也就永远开始不了。
    func testALostCoverIsGivenUpAndALockedOneWaits() async throws {
        let (library, sync) = try await makeSync()
        let color = UIColor(hue: .random(in: 0...1), saturation: .random(in: 0.2...1), brightness: 0.8, alpha: 1)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let contentID = try XCTUnwrap(MetadataAssetStore.shared.storeCustomArtworkSync(image))
        let file = MetadataAssetStore.shared.customArtworkDirectoryURL.appendingPathComponent("\(contentID).jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        let owner = LibraryArtworkOwner(kind: .artist, id: "artist-\(UUID().uuidString)")
        XCTAssertTrue(library.setUploadedArtwork(contentID: contentID, for: owner))

        func outcome() -> String {
            switch sync.recordBuildOutcomeForTesting(
                recordType: CloudKitSyncService.RecordType.playlist, localID: owner.cloudRecordID
            ) {
            case .built: "built"
            case .cannotAnswerNow: "later"
            case .gone: "gone"
            }
        }
        XCTAssertEqual(outcome(), "built")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        XCTAssertEqual(outcome(), "later")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertEqual(outcome(), "built")
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(outcome(), "gone")
    }

    /// 系统会误报「退出了 iCloud」,账号其实还在。这时排着没传的删除要留下:之后的整份上传补得上每条改动,补不上删除。
    func testAMistakenSignOutKeepsTheQueuedChanges() async throws {
        let (_, sync) = try await makeSync()
        let defaults = UserDefaults.standard
        let queued = CloudKitSyncService.deferredRecordChangesKey, catchUp = CloudKitSyncService.motionCoverCatchUpPendingKey
        let before = [queued, catchUp].map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip([queued, catchUp], before) { defaults.set(value, forKey: key) } }
        let changes = ["-\(CloudKitSyncService.RecordType.playlist)/gone"]
        defaults.set(changes, forKey: queued)
        defaults.set(true, forKey: catchUp)

        sync.resetStateForAccountChange(confirmed: false)
        XCTAssertEqual(defaults.stringArray(forKey: queued), changes)
        XCTAssertTrue(defaults.bool(forKey: catchUp))

        // 真的退出或换了账号:旧账号排着的不能传进新账号。
        sync.resetStateForAccountChange(confirmed: true)
        XCTAssertNil(defaults.object(forKey: queued))
        XCTAssertNil(defaults.object(forKey: catchUp))
    }
}

/// 记下存上去的记录;读那条记录时按测试说的回答。
private final class CloudRecordStub: LibrarySnapshotUploadDatabase, @unchecked Sendable {
    private let lock = NSLock()
    private var _fetchResult: Result<CKRecord, Error> = .failure(CKError(.unknownItem))
    private var _savedRecords: [CKRecord] = []

    var fetchResult: Result<CKRecord, Error> {
        get { lock.withLock { _fetchResult } }
        set { lock.withLock { _fetchResult = newValue } }
    }
    var savedRecords: [CKRecord] { lock.withLock { _savedRecords } }

    func fetchUploadRecord(_ recordID: CKRecord.ID) async throws -> CKRecord { try fetchResult.get() }

    func saveUploadRecord(
        _ record: CKRecord, savePolicy: CKModifyRecordsOperation.RecordSavePolicy
    ) async throws -> Result<CKRecord, Error>? {
        lock.withLock { _savedRecords.append(record) }
        return .success(record)
    }

    func deleteUploadRecord(_ recordID: CKRecord.ID) async throws {}
}
