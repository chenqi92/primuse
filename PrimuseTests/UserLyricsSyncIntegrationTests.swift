import CloudKit
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class UserLyricsSyncIntegrationTests: XCTestCase {
    func testMacEditedAppleMusicLyricsAndOffsetSyncToPhoneCatalogTrack() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suiteA = "test.userLyricsSync.mac.\(UUID().uuidString)"
        let suiteB = "test.userLyricsSync.phone.\(UUID().uuidString)"
        let defaultsA = try XCTUnwrap(UserDefaults(suiteName: suiteA))
        let defaultsB = try XCTUnwrap(UserDefaults(suiteName: suiteB))
        defer {
            try? FileManager.default.removeItem(at: root)
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let macAssets = MetadataAssetStore(storageDirectory: root.appendingPathComponent("mac-assets"))
        let phoneAssets = MetadataAssetStore(storageDirectory: root.appendingPathComponent("phone-assets"))
        let macOffsets = SpokenWordTranscriptOffsetStore(defaults: defaultsA)
        let phoneOffsets = SpokenWordTranscriptOffsetStore(defaults: defaultsB)

        let macSync = UserLyricsSyncStore(
            directory: root.appendingPathComponent("mac-sync"),
            assets: macAssets,
            defaults: defaultsA,
            offsetStore: macOffsets,
            isDefaultInstance: true
        )
        let phoneSync = UserLyricsSyncStore(
            directory: root.appendingPathComponent("phone-sync"),
            assets: phoneAssets,
            defaults: defaultsB,
            offsetStore: phoneOffsets,
            isDefaultInstance: true
        )

        // Mac 侧是 Apple Music 资料库曲目（i.* ID），iPhone 侧是同一首歌的目录播放 ID（纯数字 catalog ID）。
        let macSong = Song(
            id: "mac-am-id-1",
            title: "远航信号",
            albumTitle: "北纬三十度",
            artistName: "林岸",
            albumArtistName: "林岸",
            trackNumber: 2,
            duration: 238.4,
            fileFormat: .aac,
            filePath: "i.MacCloudTrack01",
            sourceID: AppleMusicLibraryIdentity.sourceID
        )
        let phoneSong = Song(
            id: "phone-am-id-99",
            title: "远航信号",
            albumTitle: "北纬三十度",
            artistName: "林岸",
            albumArtistName: "林岸",
            trackNumber: 2,
            duration: 238.6,
            fileFormat: .aac,
            filePath: "1829304950",
            sourceID: AppleMusicLibraryIdentity.sourceID
        )

        macSync.rememberSong(macSong)
        let editedLines = [
            LyricLine(timestamp: 8.2, text: "灯塔穿过夜雾照向甲板"),
            LyricLine(timestamp: 14.6, text: "潮声把航线写进星图"),
        ]
        let savedState = try XCTUnwrap(UserLyricsDocumentState.saved(lines: editedLines, updatedAt: 1_700_000_100))
        macSync.recordLocalDocumentChange(songID: macSong.id, state: savedState)
        macSync.recordLocalMusicOffset(delay: -0.8, forLyricsItemKey: "lyrics:\(macSong.id)")

        let pendingIDs = macSync.syncRecordIDs(pendingOnly: true)
        XCTAssertEqual(pendingIDs.count, 1)
        let cloudKey = try XCTUnwrap(pendingIDs.first)

        // 封装为 CloudKit LibraryReview 记录（验证复用已部署 schema 的编码与解码）。
        let ckRecordID = CKRecord.ID(
            recordName: "\(CloudKitSyncService.RecordType.libraryReview)/\(cloudKey)",
            zoneID: CloudKitSyncService.zoneID
        )
        let ckRecord = CKRecord(recordType: CloudKitSyncService.RecordType.libraryReview, recordID: ckRecordID)
        XCTAssertTrue(CloudKitSyncService.populateUserLyricsRecord(ckRecord, cloudKey: cloudKey, store: macSync))

        let decodedRemote = try XCTUnwrap(CloudKitSyncService.decodedUserLyricsRecord(ckRecord))
        XCTAssertFalse(try phoneSync.applyRemote(decodedRemote))

        // iPhone 播放该 Apple Music 曲目时按需物化歌词与单曲时间偏移。
        await phoneSync.prepareForSong(phoneSong)
        let phoneCached = await phoneAssets.cachedLyricsForPlayback(for: phoneSong)
        XCTAssertEqual(phoneCached?.map(\.text), ["灯塔穿过夜雾照向甲板", "潮声把航线写进星图"])
        XCTAssertEqual(phoneOffsets.effectiveDelay(for: phoneSong), -0.8, accuracy: 0.001)
        let phonePinned = await phoneAssets.isUserPinned(forSongID: phoneSong.id)
        XCTAssertTrue(phonePinned)

        // Mac 随后清空这首歌的歌词并同步到 iPhone。
        macSync.recordLocalDocumentChange(songID: macSong.id, state: .cleared(updatedAt: 1_700_000_500))
        let clearRecord = CKRecord(recordType: CloudKitSyncService.RecordType.libraryReview, recordID: ckRecordID)
        XCTAssertTrue(CloudKitSyncService.populateUserLyricsRecord(clearRecord, cloudKey: cloudKey, store: macSync))
        let decodedClear = try XCTUnwrap(CloudKitSyncService.decodedUserLyricsRecord(clearRecord))
        XCTAssertFalse(try phoneSync.applyRemote(decodedClear))

        await phoneSync.prepareForSong(phoneSong)
        let phoneCleared = await phoneAssets.hasUserClearedLyrics(forSongID: phoneSong.id)
        let phoneLyricsAfterClear = await phoneAssets.cachedLyricsForPlayback(for: phoneSong)
        XCTAssertTrue(phoneCleared)
        XCTAssertNil(phoneLyricsAfterClear)
    }

    func testSourceICloudSyncToggleGatesOutboundParksInboundAndRejoins() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suiteA = "test.userLyricsSync.sourceA.\(UUID().uuidString)"
        let suiteB = "test.userLyricsSync.sourceB.\(UUID().uuidString)"
        let defaultsA = try XCTUnwrap(UserDefaults(suiteName: suiteA))
        let defaultsB = try XCTUnwrap(UserDefaults(suiteName: suiteB))
        defer {
            try? FileManager.default.removeItem(at: root)
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let sourceID = "webdav-\(UUID().uuidString)"
        let sourcesA = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources-a"))
        let sourcesB = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources-b"))
        sourcesA.add(MusicSource(id: sourceID, name: "Home WebDAV", type: .webdav))
        sourcesB.add(MusicSource(id: sourceID, name: "Home WebDAV", type: .webdav))

        let libraryA = MusicLibrary(storageDirectory: root.appendingPathComponent("lib-a"))
        let libraryB = MusicLibrary(storageDirectory: root.appendingPathComponent("lib-b"))
        let assetsA = MetadataAssetStore(storageDirectory: root.appendingPathComponent("assets-a"))
        let assetsB = MetadataAssetStore(storageDirectory: root.appendingPathComponent("assets-b"))
        let offsetsA = SpokenWordTranscriptOffsetStore(defaults: defaultsA)
        let offsetsB = SpokenWordTranscriptOffsetStore(defaults: defaultsB)

        let syncA = UserLyricsSyncStore(
            directory: root.appendingPathComponent("sync-a"),
            assets: assetsA, defaults: defaultsA, offsetStore: offsetsA, isDefaultInstance: true
        )
        let syncB = UserLyricsSyncStore(
            directory: root.appendingPathComponent("sync-b"),
            assets: assetsB, defaults: defaultsB, offsetStore: offsetsB, isDefaultInstance: true
        )
        syncA.attach(library: libraryA, sourcesStore: sourcesA)
        syncB.attach(library: libraryB, sourcesStore: sourcesB)

        let nasSong = Song(
            id: "nas-track-01",
            title: "海岸线信笺",
            albumTitle: "微光纪",
            artistName: "苏澈",
            albumArtistName: "苏澈",
            trackNumber: 1,
            duration: 196,
            fileFormat: .flac,
            filePath: "/Music/海岸线信笺.flac",
            sourceID: sourceID
        )
        syncA.rememberSong(nasSong)
        syncB.rememberSong(nasSong)

        // 1. 仅在设备 A 上「停用该源显示」（setEnabledOnThisDevice(false)）不影响 iCloud 同步资格。
        sourcesA.setEnabledOnThisDevice(sourceID, false)
        let firstDoc = try XCTUnwrap(UserLyricsDocumentState.saved(
            lines: [LyricLine(timestamp: 4.0, text: "设备 A 初次调词")],
            updatedAt: 1_700_001_000
        ))
        syncA.recordLocalDocumentChange(songID: nasSong.id, state: firstDoc)
        XCTAssertEqual(syncA.syncRecordIDs(pendingOnly: true).count, 1)
        let recordKey = try XCTUnwrap(syncA.syncRecordIDs(pendingOnly: true).first)
        let remoteFromA = try XCTUnwrap(try syncA.syncRecord(for: recordKey))

        // 2. 设备 B 单独关掉该音乐源的 iCloud 同步：收到远端记录时只暂存，不改写本机歌词与时间偏移。
        sourcesB.setSyncsViaICloud(false, for: sourceID)
        XCTAssertFalse(try syncB.applyRemote(remoteFromA))
        await syncB.prepareForSong(nasSong)
        let cachedWhileOptedOut = await assetsB.cachedLyricsForPlayback(for: nasSong)
        XCTAssertNil(cachedWhileOptedOut)

        // 同时设备 B 在关闭同步期间自己在本地调了时间偏移：不出站上传，但保留待传状态。
        syncB.recordLocalMusicOffset(delay: 0.5, forLyricsItemKey: "lyrics:\(nasSong.id)")
        XCTAssertTrue(syncB.syncRecordIDs(pendingOnly: true).isEmpty)
        XCTAssertNil(try syncB.syncRecord(for: recordKey))

        // 3. 设备 B 重新开启该音乐源的 iCloud 同步：暂存的远端歌词自动合并落盘，同时关着期间改的偏移排入补传。
        sourcesB.setSyncsViaICloud(true, for: sourceID)
        let rejoinedKeys = syncB.reconcileSyncAvailability(forSourceID: sourceID, pendingOnly: true)
        XCTAssertEqual(rejoinedKeys, [recordKey])
        await syncB.prepareForSong(nasSong)
        let cachedAfterRejoin = await assetsB.cachedLyricsForPlayback(for: nasSong)
        XCTAssertEqual(cachedAfterRejoin?.map(\.text), ["设备 A 初次调词"])
        let outgoingMerged = try XCTUnwrap(try syncB.syncRecord(for: recordKey))
        XCTAssertEqual(outgoingMerged.document?.decodedLines()?.map(\.text), ["设备 A 初次调词"])
        XCTAssertEqual(outgoingMerged.offset?.delay ?? 0, 0.5, accuracy: 0.001)
    }
}
