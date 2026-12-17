import Foundation
import NFSKit
import PrimuseKit
import SFTPKit
import XCTest
@testable import Primuse

final class PrimuseNFSAndSFTPKitTests: XCTestCase {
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
    }

    func testLiveNASNFSv3AndSFTPSourceEndToEndWhenConfigured() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["PRIMUSE_LIVE_NAS_HOST"], !host.isEmpty else { return }

        let exports = try await LibNFSSession.exports(host: host, timeout: 10)
        XCTAssertTrue(exports.contains("/qa_rw"))

        let nfs = LibNFSSession(
            configuration: .init(host: host, port: nil, version: .v3, timeout: 15),
            label: "primuse.test"
        )
        try await nfs.mount(exportPath: "/qa_rw")
        let entries = try await nfs.listDirectory("/音乐_Music_Café")
        XCTAssertTrue(entries.contains { $0.name == "01 - 晴天 (Live).flac" })
        let flacMagic = try await nfs.read("/音乐_Music_Café/01 - 晴天 (Live).flac", offset: 0, length: 4)
        XCTAssertEqual(String(decoding: flacMagic, as: UTF8.self), "fLaC")
        await nfs.unmount()

        if let portStr = env["PRIMUSE_LIVE_SFTP_PORT"],
           let port = Int(portStr),
           let user = env["PRIMUSE_LIVE_SFTP_USER"],
           let pass = env["PRIMUSE_LIVE_SFTP_PASS"] {
            let sftp = SFTPSource(
                sourceID: "primuse-sftp-live-\(UUID().uuidString.prefix(6))",
                host: host,
                port: port,
                basePath: "/upload",
                username: user,
                secret: pass,
                authType: .password
            )
            try await sftp.connect()
            let sample = Data((0..<98_304).map { UInt8(($0 * 23 + 7) & 0xFF) })
            let relPath = "/upload/primuse-live-\(UUID().uuidString.prefix(8)).flac"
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
    }
}
