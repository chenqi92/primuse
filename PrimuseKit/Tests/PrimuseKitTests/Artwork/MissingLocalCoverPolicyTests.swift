import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PrimuseKit

@Suite("Covers whose local file is gone")
struct MissingLocalCoverPolicyTests {
    private let hash = String(repeating: "a", count: 64)
    /// 更早的文件名:歌曲 ID 哈希的前 16 个字节。
    private let olderName = String(repeating: "0f", count: 16) + ".jpg"

    @Test("Names the cover store gives itself are never asked for on a source")
    func localNamesAreNotRequested() {
        for origin in StoredArtworkOrigin.allCases {
            let name = "\(origin.rawValue)-\(hash).jpg"
            #expect(StoredArtworkOrigin.isLocalFileName(name))
            #expect(!SourceArtworkPolicy.canAskSource(for: name))
        }
        #expect(StoredArtworkOrigin.isLocalFileName(olderName))
        #expect(!SourceArtworkPolicy.canAskSource(for: olderName))
        #expect(!SourceArtworkPolicy.canAskSource(for: ""))
    }

    @Test("Paths, addresses and server cover IDs are still asked for")
    func sourceReferencesAreRequested() {
        for reference in [
            "/Harbor/Paper Lanterns/cover.jpg", "/Harbor/embedded-\(hash).jpg", "https://nas.invalid/cover.jpg",
            "subsonic-cover/al-42", "cover.jpg", "embedded-short.jpg", "embedded-\(hash).png",
            String(repeating: "0F", count: 16) + ".jpg",
        ] {
            #expect(!StoredArtworkOrigin.isLocalFileName(reference), "\(reference)")
            #expect(SourceArtworkPolicy.canAskSource(for: reference), "\(reference)")
        }
    }

    @Test("An automatic cover takes what the file holds, a cover picked by hand only the same picture")
    func replacementRules() {
        for origin in ["embedded", "sidecar", "scraped"] {
            #expect(MissingLocalCoverPolicy.replacement(
                for: "\(origin)-\(hash).jpg", lostContentID: nil, userEdited: true
            ) == .anyCover)
        }
        #expect(MissingLocalCoverPolicy.replacement(
            for: "selected-\(hash).jpg", lostContentID: nil, userEdited: false
        ) == .onlySameImage(contentID: hash))
        #expect(MissingLocalCoverPolicy.replacement(
            for: "/Harbor/cover.jpg", lostContentID: hash, userEdited: false
        ) == .nothing)
    }

    @Test("An older name does not say who picked the cover: when the lost picture is known, only that one will do")
    func olderNamesWithAKnownPicture() {
        // 那时只换封面不算手改过这首歌,没有手改标记也可能是用户挑的。
        for userEdited in [false, true] {
            #expect(MissingLocalCoverPolicy.replacement(
                for: olderName, lostContentID: hash, userEdited: userEdited
            ) == .onlySameImage(contentID: hash))
        }
    }

    @Test("An older name with no trace of the lost picture goes by what is known about the song")
    func olderNamesWithoutTheLostPicture() {
        #expect(MissingLocalCoverPolicy.replacement(
            for: olderName, lostContentID: nil, userEdited: false
        ) == .anyCover)
        #expect(MissingLocalCoverPolicy.replacement(
            for: olderName, lostContentID: nil, userEdited: true
        ) == .nothing)
        #expect(MissingLocalCoverPolicy.replacement(
            for: olderName, chosen: .image(original: hash, portable: nil), lostContentID: nil, userEdited: false
        ) == .onlySameImage(contentID: hash))
        for chosen in [SongTagEditCover.removed, .sourceFile("/Harbor/cover.jpg")] {
            #expect(MissingLocalCoverPolicy.replacement(
                for: olderName, chosen: chosen, lostContentID: nil, userEdited: false
            ) == .nothing)
        }
    }

    @Test("The smaller copy of a picked cover stands in only for that very picture")
    func portableCopies() {
        let portable = String(repeating: "b", count: 64), other = String(repeating: "c", count: 64)
        let chosen = SongTagEditCover.image(original: hash, portable: portable)
        func copy(of reference: String, chosen: SongTagEditCover? = chosen, lost: String? = nil) -> String? {
            MissingLocalCoverPolicy.portableCopy(of: reference, chosen: chosen, lostContentID: lost)
        }
        #expect(copy(of: "selected-\(hash).jpg") == portable)
        #expect(copy(of: "selected-\(portable).jpg") == portable)
        #expect(copy(of: "selected-\(other).jpg") == nil)
        #expect(copy(of: olderName) == portable)
        #expect(copy(of: olderName, lost: hash) == portable)
        #expect(copy(of: olderName, lost: other) == nil)
        #expect(copy(of: "embedded-\(hash).jpg") == nil)
        #expect(copy(of: "/Harbor/cover.jpg") == nil)
        #expect(copy(of: olderName, chosen: nil) == nil)
        #expect(copy(of: olderName, chosen: .image(original: hash, portable: nil)) == nil)
    }

    @Test("Only the wanted picture is accepted for a cover picked by hand")
    func acceptance() throws {
        let pictures = [try png(red: 200), try png(red: 40)]
        let wanted = try #require(EmbeddedCoverImage(pictures[0]))
        let other = try #require(EmbeddedCoverImage(pictures[1]))
        #expect(wanted.contentID != other.contentID)
        #expect(MissingLocalCoverPolicy.Replacement.anyCover.accepts(other))
        #expect(MissingLocalCoverPolicy.Replacement.onlySameImage(contentID: wanted.contentID).accepts(wanted))
        #expect(!MissingLocalCoverPolicy.Replacement.onlySameImage(contentID: wanted.contentID).accepts(other))
        #expect(!MissingLocalCoverPolicy.Replacement.nothing.accepts(wanted))
    }

    @Test("The copy sent through iCloud stands in for automatic covers only")
    func songCopy() {
        #expect(MissingLocalCoverPolicy.acceptsSongCopy(for: "embedded-\(hash).jpg"))
        #expect(MissingLocalCoverPolicy.acceptsSongCopy(for: "scraped-\(hash).jpg"))
        #expect(!MissingLocalCoverPolicy.acceptsSongCopy(for: "selected-\(hash).jpg"))
        #expect(!MissingLocalCoverPolicy.acceptsSongCopy(for: olderName))
        #expect(!MissingLocalCoverPolicy.acceptsSongCopy(for: "/Harbor/cover.jpg"))
    }

    @Test("A picture cut short is not a cover")
    func incompletePictures() throws {
        let picture = try png(red: 200)
        #expect(EmbeddedCoverImage(picture)?.data == picture)
        #expect(EmbeddedCoverImage(picture.prefix(picture.count / 2)) == nil)
        #expect(EmbeddedCoverImage(Data()) == nil)
        #expect(EmbeddedCoverImage(nil) == nil)
    }

    @Test("Reading stops at the byte budget")
    func budget() throws {
        let budget = CoverReadBudget(bytes: 100)
        try budget.spend(60)
        #expect(throws: CoverReadBudget.Exceeded.self) { try budget.spend(41) }
        #expect(budget.remainingByteCount == 40, "What was refused is not spent")
        try budget.spend(40)
        #expect(throws: CoverReadBudget.Exceeded.self) { try budget.spend(1) }
    }

    @Test("Tracks cut from one file share it, and a changed file is a new one")
    func fileIdentity() {
        func file(_ id: String, revision: String = "1", size: Int64 = 10) -> MissingCoverFile {
            MissingCoverFile(Song(
                id: id, title: id, fileFormat: .flac, filePath: "/Harbor/album.flac", sourceID: "drive",
                fileSize: size, revision: revision
            ))
        }
        #expect(file("track-1") == file("track-2"))
        #expect(file("track-1") != file("track-1", revision: "2"))
        #expect(file("track-1") != file("track-1", size: 11))
    }

    private func png(red: UInt8) throws -> Data {
        let pixels = Data((0..<256).flatMap { _ in [red, 0x20, 0x30, 0xFF] as [UInt8] })
        let provider = try #require(CGDataProvider(data: pixels as CFData))
        let image = try #require(CGImage(
            width: 16, height: 16, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 64,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let encoded = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(
            encoded, UTType.png.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return encoded as Data
    }
}
