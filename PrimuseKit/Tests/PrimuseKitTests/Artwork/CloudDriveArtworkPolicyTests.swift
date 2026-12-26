import Foundation
import Testing
@testable import PrimuseKit

@Suite("Cloud drive opaque artwork references")
struct CloudDriveArtworkPolicyTests {
    @Test("ID-addressed cloud cover IDs get source-scoped cache keys and do not lock preservesLocalChoice")
    func cloudDriveOpaqueCoverIDs() throws {
        let cloudIDs = [
            "1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms", // Google Drive
            "01BYE5RZ6QN3ZWBTUFOFD3GSPGOHDJD36K",           // OneDrive
            "F123456789ABCDEF!4567",                         // OneDrive personal
            "65f1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9",     // Aliyun Drive
            "c8d7e6f5g4h3i2j1",                              // 115 pickcode
            "12345678",                                      // 123 Drive
            "987654321",                                     // GuangYa
            "f1234567890",                                   // pCloud
            "485529678",                                     // Drime
        ]

        for id in cloudIDs {
            #expect(SourceArtworkPolicy.isOpaqueCoverReference(id), "expected opaque: \(id)")
            #expect(!StoredArtworkOrigin.isLocalFileName(id), "must not be local filename: \(id)")
            #expect(!StoredArtworkOrigin.preservesLocalChoice(id), "must not lock local choice: \(id)")
            #expect(SourceArtworkPolicy.canAskSource(for: id))
            #expect(SourceArtworkPolicy.hasReference(sourceID: "drive-a", reference: id))
            #expect(!SourceArtworkPolicy.hasReference(sourceID: nil, reference: id))

            let thumb = try #require(
                SourceArtworkPolicy.cacheID(sourceID: "drive-a", reference: id, maximumPixels: 480)
            )
            let full = try #require(
                SourceArtworkPolicy.cacheID(sourceID: "drive-a", reference: id, maximumPixels: 1536)
            )
            let otherSource = try #require(
                SourceArtworkPolicy.cacheID(sourceID: "drive-b", reference: id, maximumPixels: 480)
            )
            // Same folder cover ID yields identical cache key regardless of song ID.
            #expect(thumb == SourceArtworkPolicy.cacheID(sourceID: "drive-a", reference: id, maximumPixels: 192))
            #expect(thumb != full)
            #expect(thumb != otherSource)
            #expect(SourceArtworkPolicy.cacheID(sourceID: nil, reference: id, maximumPixels: 480) == nil)
            #expect(SourceArtworkPolicy.shouldAdoptServerReference(existing: id, incoming: "replacement-id"))
        }
    }

    @Test("Legacy bare local image filenames and app-owned artwork names remain local")
    func legacyAndOwnedLocalFilenamesStayLocal() {
        let hash64 = String(repeating: "a", count: 64)
        let hash32 = String(repeating: "0f", count: 16)

        for origin in StoredArtworkOrigin.allCases {
            let name = "\(origin.rawValue)-\(hash64).jpg"
            #expect(!SourceArtworkPolicy.isOpaqueCoverReference(name))
            #expect(StoredArtworkOrigin.isLocalFileName(name))
            #expect(StoredArtworkOrigin.preservesLocalChoice(name) == (origin == .selected))
            #expect(!SourceArtworkPolicy.hasReference(sourceID: "drive-a", reference: name))
            #expect(SourceArtworkPolicy.cacheID(sourceID: "drive-a", reference: name, maximumPixels: 480) == nil)
        }

        let legacyNames = [
            "\(hash32).jpg",
            "legacy.jpg",
            "cover.jpg",
            "preserved-cover.jpg",
            "custom-cover.png",
            "animated.webp",
            "photo.heic",
        ]
        for name in legacyNames {
            #expect(!SourceArtworkPolicy.isOpaqueCoverReference(name), "must stay local: \(name)")
            #expect(StoredArtworkOrigin.preservesLocalChoice(name), "legacy local choice preserved: \(name)")
            #expect(!SourceArtworkPolicy.hasReference(sourceID: "drive-a", reference: name))
            #expect(SourceArtworkPolicy.cacheID(sourceID: "drive-a", reference: name, maximumPixels: 480) == nil)
            #expect(!SourceArtworkPolicy.shouldAdoptServerReference(existing: name, incoming: "1BxiMVs0XRA5nFMdKv"))
        }
    }

    @Test("Invalid control/whitespace strings are never treated as opaque references")
    func invalidStringsRejected() {
        for bad in ["", " ", "\0", "has space", "line\nbreak", "bad\\path"] {
            #expect(!SourceArtworkPolicy.isOpaqueCoverReference(bad), "bad=\(bad.debugDescription)")
        }
    }
}
