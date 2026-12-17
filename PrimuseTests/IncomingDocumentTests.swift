import PrimuseKit
import UniformTypeIdentifiers
import XCTest
@testable import Primuse

@MainActor
final class IncomingDocumentTests: XCTestCase {
    func testInstalledAppCanOpenAudioAndListeningPackages() throws {
        let types = try XCTUnwrap(Bundle.main.infoDictionary?["CFBundleDocumentTypes"] as? [[String: Any]])
        let identifiers = types.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
        XCTAssertTrue(identifiers.contains("com.welape.primuse.listening-share"))
        for ext in ["mp3", "flac", "m4a", "wav"] {
            let fileType = try XCTUnwrap(UTType(filenameExtension: ext))
            XCTAssertTrue(identifiers.compactMap { UTType($0) }.contains { fileType.conforms(to: $0) }, ext)
        }
        XCTAssertFalse(identifiers.contains(UTType.data.identifier))
    }

    func testSingleFileGateRejectsDirectoriesLinksAndOtherDocuments() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }
        let audio = directory.appendingPathComponent("Harbor.FLAC")
        try Data([1]).write(to: audio)
        XCTAssertTrue(IncomingDocument.acceptsAudio(audio))
        let link = directory.appendingPathComponent("link.mp3")
        try manager.createSymbolicLink(at: link, withDestinationURL: audio)
        XCTAssertFalse(IncomingDocument.acceptsAudio(link))
        let folder = directory.appendingPathComponent("Album.wav", isDirectory: false)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        XCTAssertFalse(IncomingDocument.acceptsAudio(folder))
        for ext in ["strm", "primuseshare", "txt"] {
            let other = directory.appendingPathComponent("Other.\(ext)")
            try Data([1]).write(to: other)
            XCTAssertFalse(IncomingDocument.acceptsAudio(other))
        }
        XCTAssertFalse(IncomingDocument.acceptsAudio(try XCTUnwrap(URL(string: "https://example.invalid/foo.mp3"))))
    }

    func testExportedOriginalIsAnImportableFileWithUnchangedAudio() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let original = root.appendingPathComponent("sample.wav")
        let fixture = try XCTUnwrap(Bundle.main.url(forResource: "PrimuseNotice", withExtension: "wav"))
        try manager.copyItem(at: fixture, to: original)
        let source = MusicSource(id: UUID().uuidString, name: "Local", type: .local, basePath: root.path)
        let local = LocalFileSource(sourceID: source.id, basePath: root)
        let sources = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in local })
        let song = Song(id: "harbor", title: "Harbor", fileFormat: .wav, filePath: "/sample.wav", sourceID: source.id)
        let exported = try await SongAudioFileExporter.export(
            song: song, artist: "Lights", to: nil, sourceManager: sources, onPhase: { _ in }
        )
        defer { try? manager.removeItem(at: exported.deletingLastPathComponent()) }
        XCTAssertTrue(IncomingDocument.acceptsAudio(exported))
        XCTAssertEqual(exported.lastPathComponent, "Harbor - Lights.wav")
        XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: exported))
    }
}
