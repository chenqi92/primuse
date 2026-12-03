import XCTest
@testable import Primuse

/// 自动上传的记账单独存一份设置:旧版本记在 App 自己那份里的账只抄一次,之后不再碰 App 自己那份。
final class AutomaticUploadBookkeepingDefaultsTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        suites = []
        super.tearDown()
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "AutomaticUploadBookkeepingDefaultsTests-\(UUID().uuidString)"
        suites.append(name)
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    func testTheOldBookkeepingIsCopiedOnceAndTheOldStoreIsLeftAlone() throws {
        let old = try makeDefaults()
        let new = try makeDefaults()
        let lastAttempt = Date(timeIntervalSince1970: 1_000)
        old.set(lastAttempt, forKey: LibrarySnapshotSync.automaticUploadLastAttemptKey)
        old.set(true, forKey: LibrarySnapshotSync.automaticUploadExportRetryOwedKey)
        old.set(3, forKey: LibrarySnapshotSync.automaticUploadConsecutiveRestartsKey)
        // 单独那份里已经有的不被旧值盖掉。
        new.set(1, forKey: LibrarySnapshotSync.automaticUploadConsecutiveRestartsKey)

        LibrarySnapshotSync.moveAutomaticUploadBookkeeping(from: old, to: new)

        XCTAssertEqual(new.object(forKey: LibrarySnapshotSync.automaticUploadLastAttemptKey) as? Date, lastAttempt)
        XCTAssertTrue(new.bool(forKey: LibrarySnapshotSync.automaticUploadExportRetryOwedKey))
        XCTAssertEqual(new.integer(forKey: LibrarySnapshotSync.automaticUploadConsecutiveRestartsKey), 1)
        // 不删旧键:删一个就会让 App 自己那份发一次变更通知。
        XCTAssertEqual(old.object(forKey: LibrarySnapshotSync.automaticUploadLastAttemptKey) as? Date, lastAttempt)
    }

    func testAKeyRemovedLaterIsNotCopiedBackFromTheOldStore() throws {
        let old = try makeDefaults()
        let new = try makeDefaults()
        old.set(true, forKey: LibrarySnapshotSync.automaticUploadExportRetryOwedKey)
        LibrarySnapshotSync.moveAutomaticUploadBookkeeping(from: old, to: new)

        // 欠着的那次补上了,记账删掉这个键;下一次启动不能再从旧的那份抄回来。
        new.removeObject(forKey: LibrarySnapshotSync.automaticUploadExportRetryOwedKey)
        LibrarySnapshotSync.moveAutomaticUploadBookkeeping(from: old, to: new)

        XCTAssertNil(new.object(forKey: LibrarySnapshotSync.automaticUploadExportRetryOwedKey))
    }

    func testEveryBookkeepingKeyIsCovered() {
        let keys = Set(LibrarySnapshotSync.automaticUploadBookkeepingKeys)
        XCTAssertEqual(keys.count, LibrarySnapshotSync.automaticUploadBookkeepingKeys.count)
        for key in [
            LibrarySnapshotSync.automaticUploadFingerprintKey, LibrarySnapshotSync.automaticUploadLastAttemptKey,
            LibrarySnapshotSync.automaticUploadExportRetryOwedKey, LibrarySnapshotSync.readingProgressPendingKey,
            LibrarySnapshotSync.automaticUploadAttemptsWithoutProgressKey,
            LibrarySnapshotSync.automaticUploadConsecutiveRestartsKey, LibrarySnapshotSync.automaticUploadLastRestartAtKey,
            LibrarySnapshotSync.automaticUploadRetryNotBeforeKey, LibrarySnapshotSync.automaticUploadTimingsKey,
            LibrarySnapshotSync.automaticUploadInfeasibleLoggedKey,
        ] {
            XCTAssertTrue(keys.contains(key), key)
        }
    }
}
