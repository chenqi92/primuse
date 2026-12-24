import Foundation
import PrimuseKit
import XCTest
import SFTPKit
@testable import Primuse

/// 列一个文件夹时各协议答的「没有权限」「没有这个文件夹」都换成扫描认得的说法(跳过它 / 照常丢掉);
/// 账号层面的登录被拒、连不上照旧是原来的错误。
final class ScanFolderFailureMappingTests: XCTestCase {
    private func assertDenied(_ error: Error, _ path: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let unreadable = error as? RemoteLocationUnreadableError else {
            return XCTFail("expected a folder the scan skips, got \(error)", file: file, line: line)
        }
        XCTAssertEqual(unreadable.reason, .accessDenied, file: file, line: line)
        XCTAssertEqual(unreadable.path, path, file: file, line: line)
        XCTAssertTrue(ScanDirectoryFailureKind.isUnreadable(error), file: file, line: line)
        XCTAssertFalse(RemoteDirectoryTransportErrorPolicy.isRetryable(error), "a refusal is not retried", file: file, line: line)
        XCTAssertEqual(MetadataWriteFailurePolicy.denial(error), .permissionDenied, file: file, line: line)
        XCTAssertEqual(error.localizedDescription, String(localized: "auth_permission_denied"), file: file, line: line)
    }

    private func assertMissing(_ error: Error, _ path: String, file: StaticString = #filePath, line: UInt = #line) {
        guard case SourceError.pathNotFound(let missing)? = error as? SourceError else {
            return XCTFail("expected a missing folder, got \(error)", file: file, line: line)
        }
        XCTAssertEqual(missing, path, file: file, line: line)
        XCTAssertTrue(ScanDirectoryFailureKind.isMissingPath(error), file: file, line: line)
    }

    private func assertAuthenticationFailed(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard case SourceError.authenticationFailed? = error as? SourceError else {
            return XCTFail("expected an authentication failure, got \(error)", file: file, line: line)
        }
    }

    func testSourceWideFailuresAreRecognizedAcrossConnectors() {
        let quota = CloudDriveError.downloadQuotaExceeded(service: "123 云盘", detail: "")
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(SourceError.authenticationFailed), .signInRejected)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(SynologyError.notLoggedIn), .signInRejected)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(CloudDriveError.tokenRefreshFailed("revoked")), .signInRejected)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(CloudDriveError.apiError(401, "")), .signInRejected)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(HTTPResponseFailure(statusCode: 401)), .signInRejected)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(CloudDriveError.credentialTemporarilyUnavailable(-25308)), .credentialUnavailable)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(CloudDriveError.permissionDenied(.accountAccess)), .accountAccessDenied)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(HTTPResponseFailure(statusCode: 429)), .rateLimited)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(CloudDriveError.rateLimited), .rateLimited)
        XCTAssertEqual(ConnectorScanner.sourceWideFailure(quota), .downloadQuotaExhausted)
        XCTAssertTrue(ConnectorScanner.stopsRemoteReads(quota))
        XCTAssertEqual(ConnectorScanner.stopsWalk(quota), .downloadQuotaExhausted, "a listing refused for quota stops the walk")
        XCTAssertFalse(ConnectorScanner.stopsRemoteReads(SourceError.authenticationFailed))
        // 只关一个文件夹、一个文件的照旧接着扫。
        XCTAssertNil(ConnectorScanner.sourceWideFailure(CloudDriveError.permissionDenied(.fileRead)))
        XCTAssertNil(ConnectorScanner.stopsWalk(RemoteLocationUnreadableError.accessDenied("/Music/Private")))
        XCTAssertNil(ConnectorScanner.stopsWalk(SourceError.pathNotFound("/Music/Gone")))
        XCTAssertNil(ConnectorScanner.stopsWalk(HTTPResponseFailure(statusCode: 500)))
    }

    @MainActor
    func testDeferredQuotaNoticeNamesTheDriveAndKeepsAnEarlierNotice() {
        let noted = ScanService.ScanState().notingDeferredDownloadQuotaReads(service: "123 云盘")
        XCTAssertEqual(
            noted.reconciliationMessage,
            String(format: String(localized: "scan_download_quota_deferred_reads_format"), "123 云盘")
        )
        var earlier = ScanService.ScanState()
        earlier.reconciliationMessage = "pending removal"
        XCTAssertEqual(earlier.notingDeferredDownloadQuotaReads(service: "123 云盘").reconciliationMessage, "pending removal")
        XCTAssertEqual(ScanService.ScanState().notingRefusedSheets(3).reconciliationMessage,
                       String(format: String(localized: "scan_refused_cue_sheets_format"), 3))
        XCTAssertEqual(earlier.notingRefusedSheets(3).reconciliationMessage, "pending removal")
        XCTAssertNil(ScanService.ScanState().notingRefusedSheets(0).reconciliationMessage)
    }

    func testSMBListingRefusalSkipsTheFolderButOtherRefusalsStayAuthenticationFailures() {
        assertDenied(SMBSource.mapSMBError(POSIXError(.EACCES), listingPath: "/Share/System Volume Information"),
                     "/Share/System Volume Information")
        assertDenied(SMBSource.mapSMBError(POSIXError(.EPERM), listingPath: "/Share/Private"), "/Share/Private")
        assertMissing(SMBSource.mapSMBError(POSIXError(.ENOENT), listingPath: "/Share/Gone"), "/Share/Gone")
        // 连接(登录、连共享)和读文件时的「没有权限」照旧是认证失败。
        assertAuthenticationFailed(SMBSource.mapSMBError(POSIXError(.EACCES)))
        let emptyReply = RemoteLocationUnreadableError(path: "/Share/A", operation: "list")
        XCTAssertEqual(emptyReply.reason, .emptyReply)
        XCTAssertNil(MetadataWriteFailurePolicy.denial(emptyReply))
    }

    func testSFTPListingStatusesBecomeASkippedOrMissingFolder() {
        let denied = SFTPStatusError(code: .permissionDenied, message: "Permission denied", languageTag: "en")
        let missing = SFTPStatusError(code: .noSuchFile, message: "No such file", languageTag: "en")
        assertDenied(SFTPSource.listingError(denied, path: "/srv/music/lost+found"), "/srv/music/lost+found")
        assertMissing(SFTPSource.listingError(missing, path: "/srv/music/Gone"), "/srv/music/Gone")
        assertAuthenticationFailed(SFTPSource.listingError(SFTPError.authenticationFailed, path: "/"))
    }

    /// FTP 数据连接一时没建起来(超时、425)再试一次;登录被拒(530)、路径不在(550)再试也一样,不重来。
    func testFTPRetriesADataConnectionFailureOnceButNotARefusal() {
        for failure in [FTPClientError.dataConnectionFailed("10.0.0.2:50000 refused"), .timedOut("data connection"),
                        .replyFailure(command: "LIST", code: 425, message: "Can't open data connection")] {
            let mapped = FTPSource.sourceError(for: failure, path: "/Music/A", isDirectory: true)
            XCTAssertFalse(FTPSource.isPermanentDirectoryError(mapped), "\(failure)")
        }
        let missing = FTPSource.sourceError(for: FTPClientError.replyFailure(command: "LIST", code: 550, message: "No such directory"),
                                            path: "/Music/Gone", isDirectory: true)
        assertMissing(missing, "/Music/Gone")
        XCTAssertTrue(FTPSource.isPermanentDirectoryError(missing))
        let login = FTPSource.sourceError(for: FTPClientError.replyFailure(command: "PASS", code: 530, message: "Login incorrect"),
                                          path: "/", isDirectory: true)
        assertAuthenticationFailed(login)
        XCTAssertTrue(FTPSource.isPermanentDirectoryError(login))
    }

    func testNFSListingErrorsBecomeASkippedOrMissingFolder() {
        let denied = NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [NSLocalizedDescriptionKey: "NFSv3 opendir failed (-13)"])
        assertDenied(NFSSource.listingError(denied, exportPath: "/volume1/music", relativePath: "/lost+found"),
                     "/volume1/music/lost+found")
        let missing = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
        assertMissing(NFSSource.listingError(missing, exportPath: "/volume1/music", relativePath: "/Gone"), "/volume1/music/Gone")
        let stalled = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        XCTAssertEqual((NFSSource.listingError(stalled, exportPath: "/volume1/music", relativePath: "/A") as NSError).code, Int(ETIMEDOUT))
    }

    func testLocalFolderListingErrorsBecomeASkippedOrMissingFolder() throws {
        assertDenied(try XCTUnwrap(RemoteLocationUnreadableError.listingFailure(CocoaError(.fileReadNoPermission), path: "/Private")),
                     "/Private")
        let gone = FileManager.default.temporaryDirectory.appendingPathComponent("primuse-gone-\(UUID().uuidString)")
        do {
            _ = try FileManager.default.contentsOfDirectory(at: gone, includingPropertiesForKeys: nil)
            XCTFail("a folder that does not exist cannot be listed")
        } catch {
            assertMissing(try XCTUnwrap(RemoteLocationUnreadableError.listingFailure(error, path: "/Gone")), "/Gone")
        }
        XCTAssertNil(RemoteLocationUnreadableError.listingFailure(URLError(.timedOut), path: "/A"))
        XCTAssertNil(RemoteLocationUnreadableError.listingFailure(SourceError.timeout, path: "/A"))
    }

    /// 本地文件夹的扫描走自己的整树遍历:根下没有读权限的文件夹跳过、系统文件夹不进去,它们下面以前扫进来的歌照旧交回去。
    func testLocalFolderScanSkipsUnreadableAndSystemFoldersAndKeepsTheirSongs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("primuse-local-skip-\(UUID().uuidString)")
        let fm = FileManager.default
        for folder in ["Album", "Private", "#recycle"] {
            try fm.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let audio = Data(repeating: 0x41, count: 64 * 1024)
        try audio.write(to: root.appendingPathComponent("Album/a.mp3"))
        try audio.write(to: root.appendingPathComponent("Private/p.mp3"))
        try audio.write(to: root.appendingPathComponent("#recycle/r.mp3"))
        let locked = root.appendingPathComponent("Private")
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }
        if (try? fm.contentsOfDirectory(atPath: locked.path)) != nil {
            throw XCTSkip("this process can read a folder without permissions")
        }
        let sourceID = "local-skip-\(UUID().uuidString)"
        let source = LocalFileSource(sourceID: sourceID, basePath: root)
        let keptPrivate = Song(id: "kept-private", title: "P", fileFormat: .mp3, filePath: "/Private/p.mp3", sourceID: sourceID)
        let keptRecycled = Song(id: "kept-recycled", title: "R", fileFormat: .mp3, filePath: "/#recycle/r.mp3", sourceID: sourceID)
        var paths: [String: String] = [:]
        for try await scanned in try await source.scanSongs(from: "/", existingSongs: [keptPrivate, keptRecycled]) {
            paths[scanned.song.id] = scanned.song.filePath
        }
        XCTAssertEqual(Set(paths.values), ["/Album/a.mp3", "/Private/p.mp3", "/#recycle/r.mp3"])
        XCTAssertEqual(paths["kept-private"], "/Private/p.mp3")
        XCTAssertEqual(paths["kept-recycled"], "/#recycle/r.mp3")
    }
}
