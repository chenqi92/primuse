import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class SourceDownloadExportTests: XCTestCase {
    func testOnlyAvailableWritableFoldersCanBePicked() {
        let source = MusicSource(id: "original", name: "Music", type: .navidrome)
        let web = MusicSource(id: "web", name: "Archive", type: .webdav, extraConfig: #"["/Backup"]"#)
        let smb = MusicSource(id: "share", name: "Music", type: .smb, shareName: "Records")
        let blocked = [
            MusicSource(id: "original", name: "Same", type: .webdav),
            MusicSource(name: "Read only", type: .smb, shareName: "Share", readOnlyMode: true),
            MusicSource(name: "Disabled", type: .webdav, isEnabled: false),
            MusicSource(name: "Trash", type: .webdav, isDeleted: true),
            MusicSource(name: "No share", type: .smb),
            MusicSource(name: "Untrusted", type: .webdav, extraConfig: #"["/Music/../Other"]"#),
            MusicSource(name: "No folder", type: .webdav, extraConfig: "[]"),
            source
        ]
        let choices = SourceDownloadExport.destinations(for: source, in: [web, smb] + blocked)
        XCTAssertEqual(choices.map(\.id), ["web", "share"])
        XCTAssertEqual(SourceDownloadExport.directories(for: web), ["/Backup"])
    }

    func testNamesKeepFormatAndSeparateRecordingsWithIdenticalTags() throws {
        var song = Song(id: "a", title: "../A:B?" + String(repeating: "河", count: 130), artistName: "/.",
                        fileFormat: .flac, filePath: "opaque1", sourceID: "music")
        let first = try SourceDownloadExport.fileName(for: song)
        XCTAssertFalse(first.contains("/"))
        XCTAssertFalse(first.hasPrefix("."))
        XCTAssertTrue(first.hasSuffix(".flac"))
        XCTAssertLessThanOrEqual(first.utf8.count, 255)
        song.filePath = "opaque2"
        XCTAssertNotEqual(first, try SourceDownloadExport.fileName(for: song))
    }

    func testNavidromeToChosenNASFolderDoesNotPinOrReplaceOriginal() async throws {
        let source = MusicSource(name: "Records", type: .navidrome, host: "music.invalid")
        let archive = MusicSource(name: "Archive", type: .webdav, host: "archive.invalid",
                                  extraConfig: #"["/Library","/Backups"]"#)
        let song = Song(id: "track", title: "Rainfall", fileFormat: .flac, filePath: "id123.flac",
                        sourceID: source.id, fileSize: 4)
        let bytes = Data([1, 2, 3, 4])
        let url = try fixture(bytes)
        defer { try? FileManager.default.removeItem(at: url) }
        let origin = ExportDestinationFixture(id: source.id, original: url)
        let target = ExportDestinationFixture(id: archive.id)
        let manager = SourceManager(sourcesProvider: { [source, archive] }, songsProvider: { [song] },
                                    connectorFactory: { $0.id == source.id ? origin : target })
        manager.syncOfflineModeSources([source, archive])
        do {
            try await SourceDownloadExport.export(song, to: archive, manager: manager)
            XCTFail("Multiple folders require an explicit choice")
        } catch { XCTAssertEqual(error as? SourceFolderMutationError, .invalidDestination) }
        try await SourceDownloadExport.export(song, to: archive, directory: "/Backups", manager: manager)
        let files = await target.files
        XCTAssertEqual(files, ["/Backups/" + (try SourceDownloadExport.fileName(for: song)): bytes])
        let originWrites = await origin.files
        XCTAssertTrue(originWrites.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let downloaded = await manager.downloadedSongIDs(in: [song])
        XCTAssertTrue(downloaded.isEmpty)
    }

    func testWebDAVPublishesOnlyAfterCheckingStagedFileWithoutReplacing() async throws {
        let fixture = DirectoryQuotaFixture { request in
            switch request.httpMethod {
            case "PUT", "MOVE": return (201, [:], Data())
            case "PROPFIND" where request.url?.pathExtension == "part":
                let path = request.url?.path ?? ""
                let xml = """
                <D:multistatus xmlns:D="DAV:"><D:response><D:href>\(path)</D:href>
                <D:propstat><D:prop><D:getcontentlength>3</D:getcontentlength></D:prop>
                <D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>
                """
                return (207, ["Content-Type": "application/xml"], Data(xml.utf8))
            case "PROPFIND": return DirectoryQuotaFixture.listing(request)
            default: return (403, [:], Data())
            }
        }
        let target = WebDAVSource(sourceID: UUID().uuidString, host: "archive.invalid", useSsl: true,
                                  basePath: "/DAV", username: "", password: "",
                                  sessionConfiguration: { fixture.configuration() }, quotaRegistry: fixture.registry)
        addTeardownBlock { await target.disconnect(); fixture.close() }
        let url = try self.fixture(Data([1, 2, 3]))
        defer { try? FileManager.default.removeItem(at: url) }
        try await target.connect()
        try await NewAudioCopy(url: url, path: "/Music/Rain.flac", expectedSize: 3, validate: {}).run(on: target)
        let requests = fixture.requests
        XCTAssertEqual(requests.compactMap(\.httpMethod).suffix(3), ["PUT", "PROPFIND", "MOVE"])
        let put = try XCTUnwrap(requests.first { $0.httpMethod == "PUT" })
        XCTAssertEqual(put.value(forHTTPHeaderField: "If-None-Match"), "*")
        XCTAssertEqual(put.url?.pathExtension, "part")
        let move = try XCTUnwrap(requests.last)
        XCTAssertEqual(move.url, put.url)
        XCTAssertEqual(move.value(forHTTPHeaderField: "Overwrite"), "F")
        XCTAssertEqual(move.value(forHTTPHeaderField: "Destination").flatMap { URL(string: $0) }?.path,
                       "/DAV/Music/Rain.flac")
    }

    func testPublishIsIdempotentButNeverReplacesSameSizeConflict() async throws {
        let data = Data([1, 2, 3])
        let url = try fixture(data)
        defer { try? FileManager.default.removeItem(at: url) }
        let target = ExportDestinationFixture()
        let job = NewAudioCopy(url: url, path: "/Music/Track.flac", expectedSize: 3, validate: {})
        try await job.run(on: target)
        try await job.run(on: target)
        try Data([9, 9, 9]).write(to: url)
        do {
            try await job.run(on: target)
            XCTFail("An unrelated file must never count as a successful export")
        } catch { XCTAssertEqual(error as? SourceFolderMutationError, .destinationExists) }
        let files = await target.files
        XCTAssertEqual(files, [job.path: data])
    }

    func testRejectsTruncationAndRevokedPermissionBeforePublish() async throws {
        let url = try fixture(Data([1, 2, 3]))
        defer { try? FileManager.default.removeItem(at: url) }
        for truncate in [true, false] {
            var permissionChecks = 0
            let target = ExportDestinationFixture(truncate: truncate)
            let job = NewAudioCopy(url: url, path: "/Music/Track.flac", expectedSize: 3) {
                permissionChecks += 1
                if permissionChecks == 2 { throw SourceFileMutationError.readOnly }
            }
            do {
                try await job.run(on: target)
                XCTFail("No audio may be published")
            } catch {
                if truncate { XCTAssertTrue(error is EmbeddedMetadataWritebackSourceError) }
                else { XCTAssertEqual(error as? SourceFileMutationError, .readOnly) }
            }
            let files = await target.files
            XCTAssertTrue(files.isEmpty)
        }
    }

    private func fixture(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        return url
    }
}

private actor ExportDestinationFixture: NewAudioDestination {
    let sourceID: String
    let original: URL?
    let truncate: Bool
    private(set) var files = [String: Data]()

    init(id: String = "archive", original: URL? = nil, truncate: Bool = false) {
        sourceID = id
        self.original = original
        self.truncate = truncate
    }
    func stageNewAudio(_ url: URL, at path: String) async throws {
        guard files[path] == nil else { throw SourceFolderMutationError.destinationExists }
        let bytes = try Data(contentsOf: url)
        files[path] = truncate ? bytes.dropLast() : bytes
    }
    func newAudioByteCount(at path: String) async throws -> Int64? { files[path].map { Int64($0.count) } }
    func moveItem(at path: String, to newPath: String, isDirectory: Bool) async throws {
        guard files[newPath] == nil else { throw SourceFolderMutationError.destinationExists }
        files[newPath] = files.removeValue(forKey: path)
    }
    func deleteFile(at path: String) async throws { files[path] = nil }
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        guard let data = files[path] else { throw SourceError.fileNotFound(path) }
        return data.subdata(in: Int(offset)..<Int(offset + length))
    }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL {
        guard let original else { throw SourceError.timeout }
        return original
    }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { throw SourceError.timeout }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
