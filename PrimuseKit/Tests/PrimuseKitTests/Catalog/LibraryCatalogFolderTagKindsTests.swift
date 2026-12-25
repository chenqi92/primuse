import Foundation
import GRDB
import os
import Testing
@testable import PrimuseKit

/// 给文件夹换标签(音乐、有声书、播客、环境音、不放进资料库)只重判那几个文件夹里的歌,不整库重建:结果与参照实现、
/// 与整库重建逐项相同;停在半路时目录是一致的,接着调用、重开之后都接得上。
@Suite("Library catalog folder tag changes", .serialized)
struct LibraryCatalogFolderTagKindsTests {
    private typealias Differential = LibraryGroupingDifferentialTests

    private static let descriptors = [
        LibraryFolderSourceDescriptor(source: MusicSource(id: "nas", name: "nas", type: .webdav)),
        LibraryFolderSourceDescriptor(source: MusicSource(id: "smb", name: "smb", type: .smb)),
        LibraryFolderSourceDescriptor(source: MusicSource(id: "local", name: "local", type: .local)),
        LibraryFolderSourceDescriptor(source: MusicSource(id: "server", name: "server", type: .navidrome)),
        LibraryFolderSourceDescriptor(source: MusicSource(id: "drive", name: "drive", type: .googleDrive)),
    ]

    /// 各源上的标签:文件夹、整个源,与按文件编号寻址的网盘里已经认出来的文件。
    private struct Tags {
        static let folderPool = [
            "/Music", "/Music/OST", "/Music/OST/CD 2", "/Music/Pop", "/Music/Hits", "/有声书", "/有声书/纸灯记", "/Nowhere",
        ]

        var folders: [String: [String: ListeningContentKind]] = [:]
        var files: [String: ListeningContentKind] = [:]

        var rules: SpokenWordFolderRules {
            SpokenWordFolderRules(
                folderTags: folders, sources: LibraryCatalogFolderTagKindsTests.descriptors,
                taggedFileKinds: files.isEmpty ? [:] : ["drive": files]
            )
        }

        mutating func change(_ rng: inout CatalogTestRandom, songs: [Song]) {
            for _ in 0..<rng.int(1...2) {
                switch rng.int(0...9) {
                case 0...6:
                    set(rng.chance(30) ? nil : rng.pick(ListeningContentKind.allCases),
                        on: rng.pick(Self.folderPool), of: rng.pick(["nas", "smb", "local"]))
                case 7:
                    set(rng.chance(40) ? nil : rng.pick(ListeningContentKind.allCases),
                        on: SpokenWordFolderTag.wholeSourcePath, of: rng.pick(["nas", "server"]))
                default:
                    let items = songs.filter { $0.sourceID == "drive" }
                    guard !items.isEmpty else { continue }
                    let path = rng.pick(items).filePath
                    files[path] = rng.chance(40) ? nil : rng.pick(ListeningContentKind.allCases)
                }
            }
        }

        private mutating func set(_ kind: ListeningContentKind?, on folder: String, of sourceID: String) {
            var tags = folders[sourceID] ?? [:]
            tags[folder] = kind
            folders[sourceID] = tags.isEmpty ? nil : tags
        }
    }

    /// 三个文件夹各三首,专辑、艺人各一。
    private static func threeFolders() throws -> (temporary: TemporaryCatalog, model: Differential.Model) {
        let temporary = try TemporaryCatalog()
        var model = Differential.Model()
        try temporary.catalog.setGroupingConfiguration(model.configuration)
        for (index, folder) in ["Rain", "Talks", "Live"].enumerated() {
            for track in 1...3 {
                var song = Differential.song(
                    "\(folder)-\(track)", path: "Library/\(folder)/\(track).flac", album: "\(folder) Set",
                    artist: "Artist \(index)", track: track
                )
                Differential.fill(&song, configuration: model.configuration)
                model.upsert(song)
            }
        }
        try temporary.catalog.apply(upserts: model.songs)
        return (temporary, model)
    }

    private static func rules(_ tags: [String: ListeningContentKind]) -> SpokenWordFolderRules {
        SpokenWordFolderRules(folderTags: ["nas": tags], sources: descriptors)
    }

    // MARK: - Against the reference

    @Test("Random tag changes between random library steps never regroup the whole library and equal the reference",
          arguments: (UInt64(1)...UInt64(8)).map { $0 &* 65_537 })
    func randomTags(seed: UInt64) throws {
        var rng = CatalogTestRandom(seed: seed)
        var model = Differential.Model()
        var tags = Tags()
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(model.configuration)
        var serial = 0
        var changes = 0
        for step in 0..<90 {
            let action: String
            if step > 4, rng.chance(30) {
                tags.change(&rng, songs: model.songs)
                model.configuration.classification.folderRules = tags.rules
                let generation = try catalog.groupingGeneration()
                try catalog.setGroupingConfiguration(model.configuration)
                #expect(try catalog.groupingGeneration() == generation, "seed \(seed) step \(step): regrouped everything")
                #expect(try !catalog.groupingNeedsRebuild, "seed \(seed) step \(step)")
                changes += 1
                action = "folder tags"
            } else {
                action = try Differential.randomStep(&rng, model: &model, catalog: catalog, serial: &serial)
            }
            let expected = Differential.referenceSnapshot(model)
            let actual = try Differential.catalogSnapshot(catalog)
            if actual != expected {
                Issue.record("tags seed \(seed) step \(step) after \(action):\n\(Differential.describeDifference(actual, expected))")
                return
            }
        }
        #expect(changes > 5)
        // 整库重建一次,结果不变。
        let incremental = try Differential.catalogSnapshot(catalog)
        try catalog.rebuildGrouping()
        #expect(try Differential.catalogSnapshot(catalog) == incremental)
    }

    @Test("Only the songs whose kind changed are written and reported to the indexes that follow the catalog")
    func reportsOnlyWhatChanged() throws {
        let (temporary, original) = try Self.threeFolders()
        var model = original
        let catalog = temporary.catalog
        try LibraryCatalogChangeFeedTests.markImported(catalog)
        let start = try #require(try catalog.changeCursor())
        let revision = try catalog.currentRevision()

        model.configuration.classification.folderRules = Self.rules(["/Library/Rain": .excluded])
        #expect(try catalog.reclassifyTaggedFolders(to: model.configuration) == 3)
        let changed = try #require(try catalog.changedSongIDs(since: start, limit: 100))
        #expect(Set(changed.songIDs) == ["Rain-1", "Rain-2", "Rain-3"])
        #expect(try catalog.currentRevision() > revision, "readers keyed by the revision look again")

        // 换一个里面没有歌的文件夹,或者只换了写法:一行都不写,修订号也不动。
        let settled = try catalog.currentRevision()
        model.configuration.classification.folderRules = Self.rules(["/Library/Rain": .excluded, "/Library/Empty": .podcast])
        #expect(try catalog.reclassifyTaggedFolders(to: model.configuration) == 0)
        model.configuration.classification.folderRules = Self.rules(["Library/Rain/": .excluded, "/Library/Empty": .podcast])
        #expect(try catalog.reclassifyTaggedFolders(to: model.configuration) == 0)
        #expect(try catalog.currentRevision() == settled)
        #expect(try !catalog.groupingNeedsRebuild)
    }

    // MARK: - Interruptions

    @Test("Stopping between folders leaves a consistent catalog; the next call, or a reopened catalog, finishes the rest")
    func stopsAndResumes() throws {
        let (temporary, original) = try Self.threeFolders()
        var model = original
        let catalog = temporary.catalog
        let generation = try catalog.groupingGeneration()
        let target = Self.rules(["/Library/Rain": .excluded, "/Library/Talks": .podcast, "/Library/Live": .spokenWord])
        model.configuration.classification.folderRules = target

        let asked = OSAllocatedUnfairLock(initialState: 0)
        #expect(throws: LibraryCatalogError.cancelled) {
            try catalog.setGroupingConfiguration(model.configuration, isCancelled: {
                asked.withLock { count in
                    count += 1
                    return count > 1
                }
            })
        }
        #expect(try catalog.groupingNeedsRebuild, "an older version, or a launch, sees that it is not finished")
        // 判过的是先后固定的第一处,别的文件夹还是原来的样子;统计与它们一致。
        var partial = original
        partial.configuration.classification.folderRules = Self.rules(["/Library/Live": .spokenWord])
        let halfway = try Differential.catalogSnapshot(catalog)
        let expectedHalfway = Differential.referenceSnapshot(partial)
        #expect(halfway == expectedHalfway, "\(Differential.describeDifference(halfway, expectedHalfway))")

        // 停着的时候写进来的歌按新标签判。
        var late = Differential.song("Rain-4", path: "Library/Rain/4.flac", album: "Rain Set", artist: "Artist 0", track: 4)
        Differential.fill(&late, configuration: model.configuration)
        model.upsert(late)
        try catalog.apply(upserts: [late])
        #expect(try catalog.contentKind(songID: "Rain-4") == .excluded)

        catalog.close()
        let reopened = try LibraryCatalog(path: temporary.path)
        defer { reopened.close() }
        #expect(try !reopened.adoptGroupingConfigurationIfCurrent(model.configuration))
        #expect(try reopened.differsOnlyInFolderTags(from: model.configuration))
        try reopened.setGroupingConfiguration(model.configuration)
        #expect(try reopened.groupingGeneration() == generation, "finished without a whole-library regroup")
        #expect(try !reopened.groupingNeedsRebuild)
        let finished = try Differential.catalogSnapshot(reopened)
        let expected = Differential.referenceSnapshot(model)
        #expect(finished == expected, "\(Differential.describeDifference(finished, expected))")
    }

    @Test("Changing the tags again while a pass is unfinished ends at the newest tags")
    func changesWhileUnfinished() throws {
        let (temporary, original) = try Self.threeFolders()
        var model = original
        let catalog = temporary.catalog
        let generation = try catalog.groupingGeneration()
        model.configuration.classification.folderRules = Self.rules([
            "/Library/Rain": .excluded, "/Library/Talks": .excluded, "/Library/Live": .excluded,
        ])
        let asked = OSAllocatedUnfairLock(initialState: 0)
        #expect(throws: LibraryCatalogError.cancelled) {
            try catalog.setGroupingConfiguration(model.configuration, isCancelled: {
                asked.withLock { count in
                    count += 1
                    return count > 2
                }
            })
        }
        model.configuration.classification.folderRules = Self.rules(["/Library/Talks": .podcast])
        try catalog.setGroupingConfiguration(model.configuration)
        #expect(try catalog.groupingGeneration() == generation)
        let actual = try Differential.catalogSnapshot(catalog)
        let expected = Differential.referenceSnapshot(model)
        #expect(actual == expected, "\(Differential.describeDifference(actual, expected))")
    }

    // MARK: - When the whole library still has to be regrouped

    @Test("Any other changed input, or a catalog that never noted its tags, falls back to the whole-library regroup")
    func fallsBackToTheRebuild() throws {
        let (temporary, original) = try Self.threeFolders()
        var model = original
        let catalog = temporary.catalog
        let generation = try catalog.groupingGeneration()

        var both = model.configuration
        both.classification.folderRules = Self.rules(["/Library/Rain": .excluded])
        both.genreSeparators = .slash
        #expect(try !catalog.differsOnlyInFolderTags(from: both))
        #expect(try catalog.reclassifyTaggedFolders(to: both) == nil, "nothing is touched")
        #expect(try catalog.contentKind(songID: "Rain-1") == .music)

        // 旧版本建的目录没有这份记录:第一次换标签照旧整库重建,重建完就记下了。
        try catalog.pool.write { db in try LibraryCatalog.removeMeta(LibraryCatalog.MetaKey.folderTags, in: db) }
        model.configuration.classification.folderRules = Self.rules(["/Library/Rain": .excluded])
        #expect(try !catalog.differsOnlyInFolderTags(from: model.configuration))
        try catalog.setGroupingConfiguration(model.configuration)
        #expect(try catalog.groupingGeneration() == generation + 1)
        #expect(try catalog.contentKind(songID: "Rain-1") == .excluded)
        model.configuration.classification.folderRules = Self.rules([:])
        try catalog.setGroupingConfiguration(model.configuration)
        #expect(try catalog.groupingGeneration() == generation + 1, "from here on only the folders are looked at")
        #expect(try catalog.contentKind(songID: "Rain-1") == .music)
    }

    // MARK: - Which places have to be looked at

    @Test("Folders inside another changed folder are not listed twice; look-alike names are")
    func mergesNestedScopes() {
        func scope(_ folder: String?, _ sourceID: String = "nas") -> FolderTagLedger.Scope {
            FolderTagLedger.Scope(sourceID: sourceID, folder: folder, usesNativePaths: false)
        }
        #expect(FolderTagLedger.merged([scope("/a/b"), scope("/a"), scope("/ab"), scope("/a/b/c")]) == [scope("/a"), scope("/ab")])
        #expect(FolderTagLedger.merged([scope("/a"), scope(nil), scope("/z", "smb")]) == [scope(nil), scope("/z", "smb")])
        #expect(FolderTagLedger.isInside("/a/b", "/a"))
        #expect(FolderTagLedger.isInside("/a", "/a"))
        #expect(!FolderTagLedger.isInside("/ab", "/a"))
        #expect(FolderTagLedger.isInside("/anything", "/"))
    }

    @Test("A changed whole-source tag looks at the whole source; an unchanged source is not looked at")
    func scopesFollowTheChange() {
        let before = SpokenWordFolderRules(
            folderTags: ["nas": ["/A": .podcast, "/B": .music], "smb": ["/C": .music]], sources: Self.descriptors
        ).sourceTags
        let folder = SpokenWordFolderRules(
            folderTags: ["nas": ["/A": .excluded, "/B": .music], "smb": ["/C": .music]], sources: Self.descriptors
        ).sourceTags
        let scopes = FolderTagLedger.scopes(from: before, to: folder)
        #expect(scopes.count == 1)
        #expect(scopes.first?.sourceID == "nas")
        #expect(scopes.first?.folder?.lowercased() == "/a")

        let whole = SpokenWordFolderRules(
            folderTags: ["nas": ["/A": .podcast, "/B": .music, SpokenWordFolderTag.wholeSourcePath: .spokenWord], "smb": ["/C": .music]],
            sources: Self.descriptors
        ).sourceTags
        #expect(FolderTagLedger.scopes(from: before, to: whole).map(\.folder) == [nil])
        #expect(FolderTagLedger.scopes(from: before, to: before).isEmpty)
    }
}
