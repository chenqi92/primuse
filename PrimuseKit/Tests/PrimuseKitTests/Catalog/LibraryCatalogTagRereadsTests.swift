import Foundation
import Testing
@testable import PrimuseKit

/// 「重新读取文件标签」挑歌(`LibraryCatalog.tagRereads`):整个源、一个文件夹(连同子文件夹)、点名的几首各挑到哪些,
/// 排除了什么、各数了几首。
@Suite("Songs picked for reading file tags again")
struct LibraryCatalogTagRereadsTests {
    private static func song(_ id: String, _ path: String, source: String = "share", cueStart: TimeInterval? = nil) -> Song {
        Song(
            id: id, title: id, duration: 60, fileFormat: .flac, filePath: path, sourceID: source,
            cueSheetPath: cueStart == nil ? nil : "/Music/Live/Night.cue", cueStartTime: cueStart
        )
    }

    /// 两层文件夹,夹着两轨 CUE、一个流地址文件和另一个源里的一首。
    private static let songs = [
        song("harbour", "/Music/Studio/Harbour.flac"),
        song("lantern", "/Music/Studio/Lantern.flac"),
        song("lantern-demo", "/Music/Studio/Demos/Lantern Demo.flac"),
        song("night-1", "/Music/Live/Night.flac", cueStart: 0),
        song("night-2", "/Music/Live/Night.flac", cueStart: 120),
        song("encore", "/Music/Live/Encore.flac"),
        song("radio", "/Music/Live/Harbour Radio.strm"),
        song("elsewhere", "/Music/Studio/Harbour.flac", source: "other"),
    ]

    private struct Picked: Equatable {
        var ids: [String] = []
        var tally = LibraryTagRereadTally()
    }

    private static func pick(
        _ scope: LibraryTagRereadScope, in catalog: LibraryCatalog, source: String = "share",
        admits: (String) -> Bool = { _ in true }, isListed: (String) -> Bool = { _ in false }
    ) throws -> Picked {
        var picked = Picked()
        picked.tally = try catalog.tagRereads(
            in: scope, sourceID: source, admits: admits, isListed: isListed
        ) { picked.ids.append($0) }
        return picked
    }

    private static func makeCatalog() throws -> TemporaryCatalog {
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: songs)
        return temporary
    }

    private static func folderIndex(of catalog: LibraryCatalog) throws -> LibraryFolderIndex {
        try LibraryFolderIndexBuilder.build(
            sources: ["share", "other"].map {
                LibraryFolderSourceDescriptor(sourceID: $0, displayName: $0, scanRoots: ["/Music"],
                                              pathSemantics: .hierarchical, pathEncoding: .native)
            },
            catalog: LibraryFolderCatalogInput(catalog: catalog, kinds: nil, ordersSpokenWordLikeShelf: false)
        )
    }

    private static func node(
        _ name: String, in index: LibraryFolderIndex, source: String = "share"
    ) throws -> LibraryFolderNodeID {
        var pending = index.sourceNodeIDs.filter { $0.sourceID == source }
        while let id = pending.popLast() {
            if index.node(withID: id)?.displayName == name { return id }
            pending.append(contentsOf: index.children(of: id).map(\.id))
        }
        throw CocoaError(.fileNoSuchFile)
    }

    @Test("A whole source: every file of that source, in library order, without CUE tracks and stream links")
    func wholeSource() throws {
        let temporary = try Self.makeCatalog()
        let picked = try Self.pick(.source, in: temporary.catalog)
        #expect(picked.ids == ["harbour", "lantern", "lantern-demo", "encore"])
        #expect(picked.tally == LibraryTagRereadTally(readable: 4, withoutOwnTags: 3))
    }

    @Test("A folder includes its subfolders and nothing beside it")
    func folderWithSubfolders() throws {
        let temporary = try Self.makeCatalog()
        let index = try Self.folderIndex(of: temporary.catalog)
        let studio = try Self.pick(.folder(Self.node("Studio", in: index), index), in: temporary.catalog)
        #expect(Set(studio.ids) == ["harbour", "lantern", "lantern-demo"])
        #expect(studio.tally == LibraryTagRereadTally(readable: 3))
        let demos = try Self.pick(.folder(Self.node("Demos", in: index), index), in: temporary.catalog)
        #expect(demos.ids == ["lantern-demo"])
        let live = try Self.pick(.folder(Self.node("Live", in: index), index), in: temporary.catalog)
        #expect(live.ids == ["encore"])
        #expect(live.tally == LibraryTagRereadTally(readable: 1, withoutOwnTags: 3))
    }

    @Test("Named songs keep their order, count once, and songs of another source are not this source's")
    func namedSongs() throws {
        let temporary = try Self.makeCatalog()
        let picked = try Self.pick(
            .songs(["lantern", "elsewhere", "night-1", "harbour", "lantern", "gone"]), in: temporary.catalog
        )
        #expect(picked.ids == ["lantern", "harbour"])
        #expect(picked.tally == LibraryTagRereadTally(readable: 2, withoutOwnTags: 1))
    }

    @Test("Songs already waiting in the running batch are counted apart, not listed twice")
    func alreadyListed() throws {
        let temporary = try Self.makeCatalog()
        let picked = try Self.pick(.source, in: temporary.catalog, isListed: { ["lantern", "encore"].contains($0) })
        #expect(picked.ids == ["harbour", "lantern-demo"])
        #expect(picked.tally == LibraryTagRereadTally(readable: 2, withoutOwnTags: 3, alreadyListed: 2))
    }

    @Test("Songs removed on this device and songs of a source that is turned off are not read")
    func removedAndTurnedOff() throws {
        let temporary = try Self.makeCatalog()
        let picked = try Self.pick(.source, in: temporary.catalog, admits: { $0 != "/Music/Studio/Harbour.flac" })
        #expect(picked.ids == ["lantern", "lantern-demo", "encore"])
        try temporary.catalog.setSourceEnabled(false, sourceID: "share")
        let off = try Self.pick(.source, in: temporary.catalog)
        #expect(off == Picked())
    }

    @Test("More songs than one page: all of them, once, and it can be stopped on the way")
    func pages() throws {
        let temporary = try TemporaryCatalog()
        let count = LibraryScale.importBatchSize + 37
        try temporary.catalog.apply(upserts: (0..<count).map { Self.song("s\($0)", "/Music/\($0 % 40)/\($0).flac") })
        let picked = try Self.pick(.source, in: temporary.catalog)
        #expect(picked.tally.readable == count)
        #expect(Set(picked.ids).count == count)
        let index = try Self.folderIndex(of: temporary.catalog)
        let root = try #require(index.sourceNodeIDs.first { $0.sourceID == "share" })
        #expect(try Self.pick(.folder(root, index), in: temporary.catalog).tally.readable == count)
        for scope in [LibraryTagRereadScope.source, .folder(root, index), .songs(picked.ids)] {
            var taken = 0
            #expect(throws: CancellationError.self) {
                _ = try temporary.catalog.tagRereads(in: scope, sourceID: "share", isCancelled: { true }) { _ in taken += 1 }
            }
            #expect(taken < count)
        }
    }
}
