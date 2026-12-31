import Foundation
import PrimuseKit
import XCTest
#if os(tvOS)
@testable import PrimuseTV
#else
@testable import Primuse
#endif

@MainActor
final class SongwritingTagReadTests: XCTestCase {
    func testLyricistAloneSurvivesLocalAndRangeReadsWithoutBecomingLyrics() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for (ext, data) in samples {
            let url = directory.appendingPathComponent("Track.\(ext)")
            try data.write(to: url)
            let local = await FileMetadataReader.read(from: url)
            let remote = await FileMetadataReader.RangeReadSession().read(from: data, fileExtension: ext)
            for (source, result) in [("local", local), ("range", remote)] {
                let context = "\(ext) \(source)"
                XCTAssertEqual(result.contentMetadata?.lyricist, "Lin Vale", context)
                XCTAssertNil(result.contentMetadata?.composer, context)
                XCTAssertNil(result.lyricsText, context)
                XCTAssertTrue((result.artist ?? "").isEmpty, context)
            }
        }
    }

    private var samples: [(String, Data)] {
        let value = Data("LYRICIST=Lin Vale".utf8)
        let comments = Data([0, 0, 0, 0, 1, 0, 0, 0, UInt8(value.count), 0, 0, 0]) + value
        let streamInfo = Data(base64Encoded: "EgASAAAADgAAEArEQvAAAKxE0rEgGZAZtjnVp+KzRj6clw==")!
        let flac = Data("fLaC".utf8) + Data([0, 0, 0, 34]) + streamInfo
            + Data([0x84, 0, 0, UInt8(comments.count)]) + comments
        let packet = Data("OpusTags".utf8) + comments
        let opus = Data("OggS".utf8) + Data([0, 2]) + Data(count: 20) + Data([1, UInt8(packet.count)]) + packet
        let payload = Data([1, 0xff, 0xfe]) + "Lin Vale".data(using: .utf16LittleEndian)!
        let frame = Data("TEXT".utf8) + Data([0, 0, 0, UInt8(payload.count), 0, 0]) + payload
        let mp3 = Data("ID3".utf8) + Data([3, 0, 0, 0, 0, 0, UInt8(frame.count)]) + frame
        return [("flac", flac), ("opus", opus), ("mp3", mp3)]
    }
}
