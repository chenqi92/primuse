import Foundation
import NFSKit
import PrimuseKit
import SFTPKit
import XCTest
@testable import Primuse

final class PrimuseNFSAndSFTPKitTests: XCTestCase {
    func testNFSDeletionCountsOnlyTheMissingFileItselfAsGone() {
        func resolved(_ error: any Error) -> Error { NFSDeletionFailure.resolved(error, deleting: "/Album/a.flac") }
        for gone in [NFSError.nfs3Status(2, operation: "remove"), .nfs4Status(2, operation: "remove")] {
            XCTAssertTrue(SourceManager.isMissingFileError(resolved(gone)), "\(gone)")
        }
        for unclear in [NFSError.nfs3Status(2, operation: "lookup"), .nfs4Status(2, operation: "lookup"), .nfs4Status(2, operation: "mount_lookup"),
                        .nfs4Status(2, operation: "remove-compound"),
                        .mountStatus(2, detail: "export"), .nfs3Status(13, operation: "remove"), .nfs3Status(70, operation: "remove"), .timeout("remove")] {
            XCTAssertFalse(SourceManager.isMissingFileError(resolved(unclear)), "\(unclear)")
        }
        // 连接出的错也可能带着「没有这个文件」的系统错误码。
        for connection in [NFSError.transportError("lost", posixCode: ENOENT), POSIXError(.ENOENT)] as [any Error] {
            XCTAssertFalse(SourceManager.isMissingFileError(resolved(connection)), "\(connection)")
        }
    }

    /// NFS 服务器按字节比文件名：答「没有」时，文件可能只是重音换了一种拼写。另一种拼写只看一眼，不删。
    func testNFSLooksForTheOtherSpellingBeforeCountingASongAsGone() async {
        func outcome(_ name: String, removing: (any Error)?, looking: (any Error)?) async -> (gone: Bool, failed: Bool, calls: [String]) {
            let backend = OneSongNFSBackend(removing: removing, looking: looking)
            do {
                try await backend.removeSong(path: "/R\u{E9}/" + name)
                return (false, false, backend.calls)
            } catch {
                return (SourceManager.isMissingFileError(NFSDeletionFailure.resolved(error, deleting: name)), true, backend.calls)
            }
        }
        let missing = NFSError.nfs3Status(2, operation: "remove")
        let gone = await outcome("Caf\u{E9}.flac", removing: missing, looking: NFSError.nfs3Status(2, operation: "lookup"))
        XCTAssertTrue(gone.gone)
        XCTAssertEqual(gone.calls.count, 2)
        XCTAssertTrue(gone.calls.last?.utf16.elementsEqual("size /R\u{E9}/Cafe\u{301}.flac".utf16) == true, "only the file name is spelled the other way")

        for looking in [nil, NFSError.nfs3Status(13, operation: "lookup"), NFSError.nfs4Status(70, operation: "lookup"), NFSError.timeout("lookup"),
                        NFSError.transportError("lost", posixCode: ENOENT), POSIXError(.ENOENT), CancellationError()] as [(any Error)?] {
            let kept = await outcome("Caf\u{E9}.flac", removing: missing, looking: looking)
            XCTAssertTrue(kept.failed && !kept.gone, "\(String(describing: looking))")
            XCTAssertEqual(kept.calls.filter { $0.hasPrefix("remove") }.count, 1)
        }
        for (name, removing) in [("plain.flac", missing), ("Caf\u{E9}.flac", nil), ("Caf\u{E9}.flac", .nfs3Status(13, operation: "remove"))] as [(String, NFSError?)] {
            let direct = await outcome(name, removing: removing, looking: nil)
            XCTAssertEqual(direct.calls.count, 1, "nothing more to look at: \(name) \(String(describing: removing))")
        }
    }

    /// SFTP 对「文件没了」和「文件夹没了」答同一个状态，要看上级文件夹和文件本身：文件夹确实是文件夹，文件恰好答「没有」，才算数。
    func testSFTPDeletionCountsASongAsGoneOnlyBesideARealFolder() async {
        let looks = LookCounter()
        @Sendable func counts(folder: @escaping @Sendable () async throws -> SFTPFileAttributes = { SFTPFileAttributes(permissions: 0o040755) },
                              file: @escaping @Sendable () async throws -> SFTPFileAttributes = { throw SFTPStatusError(code: .noSuchFile) }) async -> Bool {
            SourceManager.isMissingFileError(await SFTPSource.missingSongError("/srv/Album/a.flac", folder: folder, file: { looks.add(); return try await file() }))
        }
        for type in [SFTPSource.self, WebDAVSource.self, RoutedMusicSourceConnector.self] as [any MusicSourceConnector.Type] {
            XCTAssertTrue(type is any SongFileDeletingConnector.Type, "\(type) takes a second look before a song counts as gone")
        }
        let gone = await counts()
        XCTAssertTrue(gone)
        XCTAssertEqual(looks.count, 1)

        let problems: [any Error & Sendable] = [
            SFTPStatusError(code: .noSuchPath), SFTPStatusError(code: .permissionDenied), SFTPStatusError(code: .failure), SFTPStatusError(code: .unknown),
            SFTPError.channelClosed, SFTPError.timeout, SFTPError.transportError("unreachable", posixCode: ENOENT), CancellationError()
        ]
        for (name, mode) in [("a file", 0o100644), ("a dangling link", 0o120777), ("a mode without a type", 0o755), ("no mode", nil)] as [(String, UInt32?)] {
            let accepted = await counts(folder: { SFTPFileAttributes(size: 4096, permissions: mode) })
            XCTAssertFalse(accepted, name)
        }
        for problem in problems + [SFTPStatusError(code: .noSuchFile)] {
            let accepted = await counts(folder: { throw problem })
            XCTAssertFalse(accepted, "folder: \(problem)")
        }
        XCTAssertEqual(looks.count, 1, "the file is not looked at without a folder around it")

        for (name, mode) in [("the disk is back", 0o100644), ("a link whose target is missing", 0o120777), ("no mode", nil)] as [(String, UInt32?)] {
            let accepted = await counts(file: { SFTPFileAttributes(permissions: mode) })
            XCTAssertFalse(accepted, name)
        }
        for problem in problems {
            let accepted = await counts(file: { throw problem })
            XCTAssertFalse(accepted, "file: \(problem)")
        }
        let cancelled = await Task {
            await counts(file: {
                withUnsafeCurrentTask { $0?.cancel() }
                throw SFTPStatusError(code: .noSuchFile)
            })
        }.value
        XCTAssertFalse(cancelled, "cancelled while looking")
    }

    func testSFTPListingWriteDenialAndTransportErrorMapping() {
        let denied = SFTPStatusError(code: .permissionDenied, message: "Permission denied")
        XCTAssertTrue(SFTPSource.listingError(denied, path: "/srv/music/lost+found") is RemoteLocationUnreadableError)
        XCTAssertEqual(MetadataWriteFailurePolicy.denial(denied), .permissionDenied)

        let missing = SFTPStatusError(code: .noSuchFile, message: "No such file")
        if case .pathNotFound(let p)? = SFTPSource.listingError(missing, path: "/srv/music/gone") as? SourceError {
            XCTAssertEqual(p, "/srv/music/gone")
        } else {
            XCTFail("Expected SourceError.pathNotFound")
        }

        XCTAssertTrue(SourceTransportFailure.isTransportFailure(SFTPError.timeout))
        XCTAssertTrue(SourceTransportFailure.isTransportFailure(SFTPError.channelClosed))
        XCTAssertFalse(SourceTransportFailure.isTransportFailure(SFTPError.authenticationFailed))

        let krb = LibNFSSession.resolveKerberosCredentials(
            username: "nfsuser@SMBKIT.INTERNAL",
            password: "secret",
            extraConfig: #"{"nfsSecurity":"krb5p","kdcHost":"192.168.0.2","kdcPort":18888,"serviceHost":"nfs.smbkit.internal"}"#
        )
        XCTAssertEqual(krb?.principal, "nfsuser@SMBKIT.INTERNAL")
        XCTAssertEqual(krb?.security, .krb5p)
        XCTAssertEqual(krb?.kdcHost, "192.168.0.2")
        XCTAssertEqual(krb?.kdcPort, 18888)
        XCTAssertEqual(krb?.serviceHost, "nfs.smbkit.internal")
        XCTAssertNil(LibNFSSession.resolveKerberosCredentials(username: nil, password: nil, extraConfig: nil))
    }

    func testLiveNASNFSv3AndSFTPSourceEndToEndWhenConfigured() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["PRIMUSE_LIVE_NAS_HOST"], !host.isEmpty else { return }

        if let v3Export = env["PRIMUSE_LIVE_V3_EXPORT"], !v3Export.isEmpty {
            let exports = try await LibNFSSession.exports(host: host, timeout: 10)
            XCTAssertTrue(exports.contains(v3Export))

            let nfs = LibNFSSession(
                configuration: .init(host: host, port: nil, version: .v3, timeout: 15),
                label: "primuse.test"
            )
            try await nfs.mount(exportPath: v3Export)
            let entries = try await nfs.listDirectory("/音乐_Music_Café")
            XCTAssertTrue(entries.contains { $0.name == "01 - 晴天 (Live).flac" })
            let flacMagic = try await nfs.read("/音乐_Music_Café/01 - 晴天 (Live).flac", offset: 0, length: 4)
            XCTAssertEqual(String(decoding: flacMagic, as: UTF8.self), "fLaC")
            await nfs.unmount()
        }

        if let portStr = env["PRIMUSE_LIVE_SFTP_PORT"],
           let port = Int(portStr),
           let user = env["PRIMUSE_LIVE_SFTP_USER"],
           let pass = env["PRIMUSE_LIVE_SFTP_PASS"] {
            let base = env["PRIMUSE_LIVE_SFTP_BASE"] ?? "/tmp"
            let sftp = SFTPSource(
                sourceID: "primuse-sftp-live-\(UUID().uuidString.prefix(6))",
                host: host,
                port: port,
                basePath: base,
                username: user,
                secret: pass,
                authType: .password
            )
            try await sftp.connect()
            let sample = Data((0..<98_304).map { UInt8(($0 * 23 + 7) & 0xFF) })
            let relPath = "\(base)/primuse-live-\(UUID().uuidString.prefix(8)).flac"
            try await sftp.writeFile(data: sample, to: relPath)
            let metaSlice = try await sftp.fetchMetadataRange(
                path: relPath,
                offset: 0,
                length: 8192,
                intent: .bulkBounded
            )
            XCTAssertEqual(metaSlice, sample.prefix(8192))
            let tail = try await sftp.fetchRange(path: relPath, offset: -4096, length: 4096)
            XCTAssertEqual(tail, sample.suffix(4096))
            try await sftp.deleteFile(at: relPath)
            await sftp.disconnect()
        }

        if let krbPortStr = env["PRIMUSE_LIVE_KRB_NFS_PORT"],
           let krbPort = Int(krbPortStr),
           let krbUser = env["PRIMUSE_LIVE_KRB_USER"],
           let krbPass = env["PRIMUSE_LIVE_KRB_PASS"],
           let kdcPortStr = env["PRIMUSE_LIVE_KRB_KDC_PORT"],
           let kdcPort = UInt16(kdcPortStr),
           let svcHost = env["PRIMUSE_LIVE_KRB_SVC_HOST"] {
            let krbSession = LibNFSSession(
                configuration: .init(
                    host: host,
                    port: krbPort,
                    version: .v4,
                    timeout: 20,
                    kerberos: .init(
                        principal: krbUser,
                        password: krbPass,
                        kdcHost: host,
                        kdcPort: kdcPort,
                        serviceHost: svcHost,
                        security: .krb5p
                    )
                ),
                label: "primuse.krb5p"
            )
            try await krbSession.mount(exportPath: env["PRIMUSE_LIVE_KRB_EXPORT"] ?? "/krb")
            let krbEntries = try await krbSession.listDirectory("/音乐_Music_Café")
            XCTAssertTrue(krbEntries.contains { $0.name == "01 - 晴天 (Live).flac" })
            let magic = try await krbSession.read("/音乐_Music_Café/01 - 晴天 (Live).flac", offset: 0, length: 4)
            XCTAssertEqual(String(decoding: magic, as: UTF8.self), "fLaC")
            await krbSession.unmount()
        }
    }
}

private final class OneSongNFSBackend: NFSClientBackend, @unchecked Sendable {
    private let removing: (any Error)?
    private let looking: (any Error)?
    private let lock = NSLock()
    private var log: [String] = []
    var calls: [String] { lock.withLock { log } }

    init(removing: (any Error)?, looking: (any Error)?) {
        (self.removing, self.looking) = (removing, looking)
    }

    func remove(path: String) async throws {
        lock.withLock { log.append("remove " + path) }
        if let removing { throw removing }
    }

    func fileSize(path: String) async throws -> Int64 {
        lock.withLock { log.append("size " + path) }
        if let looking { throw looking }
        return 4
    }

    func connect(exportPath: String) async throws {}
    func disconnect() async {}
    func listExports() async throws -> [String] { [] }
    func listDirectory(path: String) async throws -> [NFSRemoteEntry] { [] }
    func read(path: String, offset: Int64, length: Int64) async throws -> Data { Data() }
    func download(path: String, to localURL: URL) async throws {}
    func upload(localURL: URL, to path: String) async throws {}
    func rename(path: String, to newPath: String) async throws {}
}

private final class LookCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}
