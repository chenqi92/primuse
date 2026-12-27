import Foundation
import Testing
@testable import PrimuseKit

@Suite("LibraryCatalog override locations")
struct LibraryCatalogOverrideLookupTests {
    @Test("Finds only requested song override locations within the given source")
    func lookupLocations() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog

        let s1 = Song(
            id: "s1",
            title: "Ep 1",
            fileFormat: .m4a,
            filePath: "/tingreader/books/b1/chapters/c1.m4a",
            sourceID: "tr-1",
            serverLibraryID: "lib-pod"
        )
        let s2 = Song(
            id: "s2",
            title: "Ep 2",
            fileFormat: .m4a,
            filePath: "/tingreader/books/b1/chapters/c2.m4a",
            sourceID: "tr-1",
            serverLibraryID: "lib-pod"
        )
        let s3 = Song(
            id: "s3",
            title: "Other Source",
            fileFormat: .mp3,
            filePath: "/Music/a.mp3",
            sourceID: "nas-1"
        )
        try catalog.apply(upserts: [s1, s2, s3])

        #expect(try catalog.songOverrideLocations(sourceID: "tr-1", among: []) == [])
        #expect(try catalog.songOverrideLocations(sourceID: "missing", among: ["s1"]) == [])

        let found = try catalog.songOverrideLocations(sourceID: "tr-1", among: ["s2", "s3"])
        #expect(found == [
            LibrarySongOverrideLocation(
                id: "s2",
                filePath: "/tingreader/books/b1/chapters/c2.m4a",
                serverLibraryID: "lib-pod"
            )
        ])
    }
}
