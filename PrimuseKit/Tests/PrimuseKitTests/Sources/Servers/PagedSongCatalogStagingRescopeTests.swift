import Foundation
import Testing
@testable import PrimuseKit

/// 只改线路、名称的编辑之后, 暂存页换到新作用域下接着用。
@Suite("Paged catalog staging rescope")
struct PagedSongCatalogStagingRescopeTests {
    private static func makeStore() throws -> (store: PagedSongCatalogStagingStore, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("staging-rescope-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try PagedSongCatalogStagingStore(
            path: directory.appendingPathComponent("paged-catalog-staging.sqlite").path
        )
        return (store, directory)
    }

    @Test("The same session moves onto the new scope and keeps its pages")
    func sameSessionMovesOntoTheNewScope() throws {
        let (store, directory) = try Self.makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.reset(sourceID: "s", stageSessionID: "a", ownerGeneration: 1, replacingStageSessionID: nil,
                        scopeFingerprint: "old", catalogRevision: "r1")
        let before = try #require(try store.snapshot(sourceID: "s"))

        #expect(try store.rescope(sourceID: "s", stageSessionID: "a", from: "old", to: "new"))
        let after = try #require(try store.snapshot(sourceID: "s"))
        #expect(after.scopeFingerprint == "new")
        #expect(after.stageSessionID == before.stageSessionID)
        #expect(after.catalogRevision == before.catalogRevision)
        #expect(after.nextOffset == before.nextOffset)
        #expect(after.stagedSongCount == before.stagedSongCount)
    }

    @Test("Another session or another scope is left alone")
    func mismatchedStageIsLeftAlone() throws {
        let (store, directory) = try Self.makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.reset(sourceID: "s", stageSessionID: "a", ownerGeneration: 1, replacingStageSessionID: nil,
                        scopeFingerprint: "old", catalogRevision: "r1")

        #expect(try !store.rescope(sourceID: "s", stageSessionID: "b", from: "old", to: "new"))
        #expect(try !store.rescope(sourceID: "s", stageSessionID: "a", from: "other", to: "new"))
        #expect(try !store.rescope(sourceID: "missing", stageSessionID: "a", from: "old", to: "new"))
        #expect(try store.snapshot(sourceID: "s")?.scopeFingerprint == "old")
    }
}
