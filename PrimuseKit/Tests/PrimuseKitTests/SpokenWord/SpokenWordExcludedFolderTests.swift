import Foundation
import Testing
@testable import PrimuseKit

/// 文件夹标成「不放进资料库」(#651):按最近一级的标签算,压过单曲更正和文件自己说的;真放起来照它本来是什么算;
/// 存盘、上 iCloud 时写成音乐另带一份清单,没有这一项的版本照旧读得懂,也不会把它弄丢。
@Suite("Folders kept out of the library")
struct SpokenWordExcludedFolderTests {
    private typealias Policy = SpokenWordSyncPolicy
    private let key = SpokenWordFolderTag.overrideKey(sourceID: "nas", path: "/Samples")

    private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: 800_000_000 + seconds) }

    private func descriptor(_ id: String, _ type: MusicSourceType) -> LibraryFolderSourceDescriptor {
        LibraryFolderSourceDescriptor(source: MusicSource(id: id, name: id, type: type))
    }

    private func rules(_ tags: [String: ListeningContentKind]) -> SpokenWordFolderRules {
        SpokenWordFolderRules(folderTags: ["nas": tags], sources: [descriptor("nas", .smb)])
    }

    private func song(_ id: String, _ path: String, source: String = "nas", genre: String? = nil) -> Song {
        Song(id: id, title: id, duration: 60, fileFormat: .flac, filePath: path, sourceID: source, genre: genre)
    }

    // MARK: - Which songs

    @Test("The nearest folder tag decides, above corrections, file names and playlist-only songs")
    func nearestTagDecides() {
        let inputs = SpokenWordClassificationInputs(
            overrides: ["loop": .spokenWord],
            folderRules: rules(["/Music": .music, "/Music/Samples": .excluded, "/Music/Samples/Set": .spokenWord]),
            collectionOnlySongIDs: ["loop"]
        )
        var verdicts: [String: ListeningContentKind] = [:]
        for (id, path, expected) in [
            ("one", "/Music/1.flac", ListeningContentKind.music),
            ("loop", "/Music/Samples/1.flac", .excluded),
            ("book", "/Music/Samples/Deep/2.m4b", .excluded),
            ("set", "/Music/Samples/Set/3.flac", .spokenWord),
            ("alike", "/Music/Samples2/4.flac", .music),
        ] {
            #expect(inputs.kind(of: song(id, path)) == expected, "\(path)")
            #expect(inputs.kind(songID: id, sourceID: "nas", filePath: path, genre: nil) == expected, "\(path)")
            #expect(
                inputs.kind(songID: id, sourceID: "nas", filePath: path, genre: nil, genreVerdicts: &verdicts) == expected, "\(path)"
            )
            #expect(inputs.folderRules.excludes(song(id, path)) == (expected == .excluded), "\(path)")
        }
        #expect(!inputs.isLibraryMusic(song("book", "/Music/Samples/Deep/2.m4b")))
        #expect(inputs.kind(of: song("loop", "/Elsewhere/1.flac")) == .spokenWord, "the correction is only set aside, not dropped")
    }

    @Test("Ambient rules do not bring an excluded folder back into the library")
    func ambientRulesStayOut() {
        let inputs = SpokenWordClassificationInputs(
            folderRules: rules(["/Samples": .excluded]),
            ambientRules: AmbientSoundRules(groups: [
                SmartPlaylistRuleGroup(rules: [SmartPlaylistRule(field: .title, op: .contains, value: "rain")]),
            ])
        )
        #expect(inputs.kind(of: song("rain", "/Elsewhere/rain.flac")) == .ambient)
        #expect(inputs.kind(of: song("rain", "/Samples/rain.flac")) == .excluded)
        #expect(inputs.listeningKind(of: song("rain", "/Samples/rain.flac")) == .ambient)
    }

    @Test("On a drive addressed by file id the folders come from the scan, and the nearest tag still decides")
    func cloudDrive() {
        let topology = SpokenWordFolderTopology(
            fileParents: ["a": "samples", "b": "kept", "c": "music"],
            directoryParents: ["samples": "root", "kept": "samples", "music": "root"]
        )
        let kinds = topology.fileKinds(in: ["samples": .excluded, "kept": .music])
        #expect(kinds == ["a": .excluded, "b": .music])
        let rules = SpokenWordFolderRules(folderTags: [:], sources: [descriptor("gd", .googleDrive)], taggedFileKinds: ["gd": kinds])
        #expect(rules.hasExclusions)
        #expect(rules.excludes(song("1", "a", source: "gd")))
        #expect(!rules.excludes(song("2", "b", source: "gd")))
        #expect(!rules.excludes(song("3", "c", source: "gd")))
    }

    @Test("Libraries without such a folder are passed over in one step, and taking the tag off changes the fingerprint")
    func hasExclusions() {
        #expect(!SpokenWordFolderRules.empty.hasExclusions)
        let books = rules(["/Books": .spokenWord])
        #expect(!books.hasExclusions)
        #expect(!books.excludes(song("1", "/Books/1.flac")))
        #expect(rules(["/Books": .spokenWord, "/Samples": .excluded]).hasExclusions)
        #expect(rules(["/Samples": .excluded]).fingerprint != rules(["/Samples": .music]).fingerprint)
    }

    @Test("A folder counts as excluded by its own tag or by the nearest one above it")
    func excludesFolder() {
        let inputs = SpokenWordClassificationInputs(
            overrides: [SpokenWordFolderTag.overrideKey(sourceID: "gd", path: "samples"): .excluded],
            folderRules: rules(["/Samples": .excluded, "/Samples/Set": .music])
        )
        #expect(inputs.excludesFolder("/Samples", sourceID: "nas"))
        #expect(inputs.excludesFolder("/Samples/Deep/", sourceID: "nas"))
        #expect(!inputs.excludesFolder("/Samples/Set", sourceID: "nas"))
        #expect(!inputs.excludesFolder("/Music", sourceID: "nas"))
        #expect(!inputs.excludesFolder("/Samples", sourceID: "other"))
        #expect(inputs.excludesFolder("samples", sourceID: "gd"), "folder ids carry no path: only the folder's own tag is known")
        #expect(!inputs.excludesFolder("kept", sourceID: "gd"))
    }

    @Test("A folder below an excluded one follows it, and choosing music for it is kept as its own tag")
    func menuState() {
        let tags: [String: ListeningContentKind] = ["/Samples": .excluded]
        let child = SpokenWordFolderTagState.resolve(path: "/Samples/Set", ancestors: [], sourceType: .smb, tags: tags)
        #expect(child == SpokenWordFolderTagState(own: nil, inherited: .excluded, inheritedFrom: "/Samples"))
        #expect(child.kind == .excluded)
        #expect(child.followsParent)
        #expect(child.storedTag(choosing: .music) == .music)
        #expect(child.storedTag(choosing: .excluded) == nil)
    }

    @Test("Going back to music takes the tag off, so books and podcasts inside are recognised again; choosing music once more keeps it")
    func undoing() {
        let excluded = SpokenWordFolderTagState(own: .excluded)
        #expect(excluded.storedTag(choosing: .music) == nil)
        #expect(SpokenWordFolderTagState(own: nil).storedTag(choosing: .music) == .music)
        #expect(excluded.storedTag(choosing: .spokenWord) == .spokenWord)
        #expect(excluded.storedTag(choosing: .excluded) == .excluded)
        // 上级标着别的:改回音乐是和上级不一样的选择,照旧存下来;上级就是音乐时跟着它。
        let inBooks = SpokenWordFolderTagState(own: .excluded, inherited: .spokenWord, inheritedFrom: "/Books")
        #expect(inBooks.storedTag(choosing: .music) == .music)
        #expect(inBooks.storedTag(choosing: .spokenWord) == nil)
        let inMusic = SpokenWordFolderTagState(own: .excluded, inherited: .music, inheritedFrom: "/Music")
        #expect(inMusic.storedTag(choosing: .music) == nil)
        let inExcluded = SpokenWordFolderTagState(own: .excluded, inherited: .excluded, inheritedFrom: "/Samples")
        #expect(inExcluded.storedTag(choosing: .music) == .music)
        #expect(SpokenWordFolderTagState(own: .podcast).storedTag(choosing: .music) == .music, "other tags are changed as before")
    }

    // MARK: - Playing it from the files page

    @Test("A file played from an excluded folder is heard as what it is")
    func listeningKind() {
        let tagged = SpokenWordClassificationInputs(
            overrides: ["show": .podcast],
            folderRules: rules(["/Books": .spokenWord, "/Books/Samples": .excluded, "/Samples": .excluded])
        )
        #expect(tagged.listeningKind(of: song("1", "/Samples/1.flac")) == .music)
        #expect(tagged.listeningKind(of: song("2", "/Samples/2.m4b")) == .spokenWord)
        #expect(tagged.listeningKind(of: song("3", "/Books/Samples/3.flac")) == .spokenWord, "the tag of the folder outside")
        #expect(tagged.listeningKind(of: song("show", "/Samples/4.flac")) == .podcast, "a correction still says how to play it")
        #expect(tagged.listeningKind(of: song("5", "/Books/5.flac")) == .spokenWord)
        #expect(tagged.listeningKind(songID: "3", sourceID: "nas", filePath: "/Books/Samples/3.flac", genre: nil) == .spokenWord)
        #expect(tagged.listeningKind(songID: "1", sourceID: "nas", filePath: "/Samples/1.flac", genre: nil) == .music)

        let wholeSource = SpokenWordClassificationInputs(
            folderRules: rules([SpokenWordFolderTag.wholeSourcePath: .spokenWord, "/Samples": .excluded])
        )
        #expect(wholeSource.kind(of: song("1", "/Samples/1.flac")) == .excluded)
        #expect(wholeSource.listeningKind(of: song("1", "/Samples/1.flac")) == .spokenWord)

        let withoutAmbient = SpokenWordClassificationInputs(
            folderRules: rules(["/Rain": .ambient, "/Rain/Samples": .excluded]), separatesAmbient: false
        )
        #expect(withoutAmbient.listeningKind(of: song("1", "/Rain/Samples/1.flac")) == .music)
        #expect(ListeningHistorySpacePolicy.space(of: .excluded) == .music)
    }

    // MARK: - Stored and synced

    @Test("The tag is stored as music plus a list of keys; a song never takes it, and an older version's change wins")
    func storage() {
        let overrides: [String: ListeningContentKind] = [key: .excluded, "song": .music]
        let stored = SpokenWordOverrideStorage.storedValues(overrides)
        #expect(stored == [key: "music", "song": "music"])
        let tags = SpokenWordOverrideStorage.excludedFolderTags(overrides)
        #expect(tags == [key])
        #expect(SpokenWordOverrideStorage.excludedFolderTags(["song": .excluded]).isEmpty)
        #expect(SpokenWordOverrideStorage.overrides(from: stored, podcastSongIDs: [], excludedFolderTags: tags) == overrides)
        let changedElsewhere = SpokenWordOverrideStorage.overrides(
            from: [key: "spokenWord", "song": "music"], podcastSongIDs: [], excludedFolderTags: [key, "song"]
        )
        #expect(changedElsewhere == [key: .spokenWord, "song": .music])
    }

    private func records(_ kind: ListeningContentKind?, at stamp: Date) -> SpokenWordLocalRecords {
        var ledger = SpokenWordSyncLedger(overrideChangedAt: [key: stamp])
        if kind == .excluded { ledger.excludedMarkChangedAt = [key: stamp] }
        if kind == .ambient { ledger.ambientMarkChangedAt = [key: stamp] }
        return SpokenWordLocalRecords(
            overrides: kind.map { [key: SpokenWordOverrideStorage.storedValue($0)] } ?? [:],
            ambientSongIDs: kind == .ambient ? [key] : [],
            excludedFolderTags: kind == .excluded ? [key] : [],
            ledger: ledger
        )
    }

    private func kind(in state: SpokenWordSyncState) -> ListeningContentKind? {
        let records = Policy.records(from: state)
        return SpokenWordOverrideStorage.overrides(
            from: records.overrides, podcastSongIDs: records.podcastSongIDs,
            ambientSongIDs: records.ambientSongIDs, excludedFolderTags: records.excludedFolderTags
        )[key]
    }

    @Test("Through iCloud it travels as music plus a mark, and comes back as it was")
    func syncRoundTrip() throws {
        let local = records(.excluded, at: at(10))
        let state = Policy.state(from: local)
        #expect(state.overrides[key]?.value == "music")
        #expect(state.excludedMarks[key]?.value == true)
        let data = try #require(Policy.encode(state))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["xm"] != nil)
        #expect(Policy.decode(data) == state)
        #expect(Policy.records(from: state) == local)
        #expect(kind(in: state) == .excluded)

        // 没有这种标签时文档与从前逐字相同。
        let plain = try #require(Policy.encode(Policy.state(from: records(.music, at: at(10)))))
        #expect(!String(decoding: plain, as: UTF8.self).contains("\"xm\""))
    }

    @Test("A document from a version without this tag does not undo it; a later choice on any device does")
    func mergesWithOtherDevices() throws {
        let here = Policy.state(from: records(.excluded, at: at(10)))
        // 老版本解开再推回去:不认识的那一节丢了,修正记录原样留着。
        var fromOld = here
        fromOld.excludedMarks = [:]
        #expect(kind(in: Policy.merge(here, fromOld)) == .excluded)
        #expect(kind(in: Policy.merge(fromOld, here)) == .excluded)
        #expect(kind(in: fromOld) == .music, "on that version the folder lists its songs as before")

        for (later, expected) in [
            (records(.music, at: at(20)), ListeningContentKind.music),
            (records(.spokenWord, at: at(20)), .spokenWord),
            (records(.ambient, at: at(20)), .ambient),
        ] {
            var changed = later
            changed.ledger.excludedMarkChangedAt = [key: at(20)]
            let there = Policy.state(from: changed)
            #expect(kind(in: Policy.merge(here, there)) == expected)
            #expect(Policy.merge(here, there) == Policy.merge(there, here))
        }
        var cleared = records(nil, at: at(20))
        cleared.ledger.excludedMarkChangedAt = [key: at(20)]
        #expect(kind(in: Policy.merge(here, Policy.state(from: cleared))) == nil)
    }

    @Test("Two devices that chose ambient and excluded while offline settle on the later one, on both of them")
    func ambientAgainstExcluded() {
        for (ambientAt, excludedAt, expected) in [(20.0, 10.0, ListeningContentKind.ambient), (10.0, 20.0, .excluded)] {
            let ambient = Policy.state(from: records(.ambient, at: at(ambientAt)))
            let excluded = Policy.state(from: records(.excluded, at: at(excludedAt)))
            let merged = Policy.merge(ambient, excluded)
            #expect(kind(in: merged) == expected)
            // 落选的那份在这台设备存过一次之后,再与另一台合并,结论不变。
            let settled = Policy.state(from: Policy.records(from: merged))
            #expect(kind(in: Policy.merge(settled, ambient)) == expected)
            #expect(kind(in: Policy.merge(settled, excluded)) == expected)
        }
    }

    @Test("Marks are kept while the tag is, and removals are forgotten after the usual time")
    func pruning() {
        let old = at(0)
        let now = old.addingTimeInterval(Policy.tombstoneLifetime + 60)
        let state = SpokenWordSyncState(excludedMarks: [
            key: SpokenWordSyncRegister(value: true, stamp: old), "gone": SpokenWordSyncRegister(value: nil, stamp: old),
        ])
        #expect(Policy.pruned(state, now: now).excludedMarks.keys.sorted() == [key])
        #expect(Policy.retained(state, now: now).excludedMarks.keys.sorted() == [key])
        #expect(!state.isEmpty)

        var crowded = SpokenWordSyncState()
        for index in 0..<3_000 {
            crowded.excludedMarks["\(key)/\(index)"] = SpokenWordSyncRegister(value: true, stamp: at(TimeInterval(index)))
        }
        let upload = Policy.uploadState(crowded, byteBudget: 20 * 1024)
        #expect((Policy.encode(upload)?.count ?? .max) <= 20 * 1024)
        #expect(upload.excludedMarks["\(key)/2999"] != nil, "the newest stay")
    }

    @Test("Every change of kind is stamped on the lists it enters or leaves, and on no other")
    func ledgerNotes() {
        var ledger = SpokenWordSyncLedger()
        ledger.noteKindChange(key, from: .music, to: .excluded, at: at(1))
        #expect(ledger.overrideChangedAt == [key: at(1)])
        #expect(ledger.excludedMarkChangedAt == [key: at(1)])
        #expect(ledger.ambientMarkChangedAt.isEmpty)
        ledger.noteKindChange(key, from: .excluded, to: .ambient, at: at(2))
        #expect(ledger.excludedMarkChangedAt == [key: at(2)])
        #expect(ledger.ambientMarkChangedAt == [key: at(2)])
        ledger.noteKindChange(key, from: .ambient, to: .podcast, at: at(3))
        #expect(ledger.excludedMarkChangedAt == [key: at(2)])
        #expect(ledger.ambientMarkChangedAt == [key: at(3)])
        #expect(ledger.podcastMarkChangedAt == [key: at(3)])
        ledger.noteKindChange(key, from: .podcast, to: nil, at: at(4))
        #expect(ledger.podcastMarkChangedAt == [key: at(4)])
        #expect(ledger.overrideChangedAt == [key: at(4)])
    }

    @Test("A server library that somehow carries this tag follows its source; it is not taken as not synced")
    func serverLibraryChoice() {
        let library = ServerLibraryDescriptor(id: "m", name: "Music", kind: .music)
        #expect(ServerLibraryChoice.initialChoice(
            for: library, sourceType: .navidrome, isExcluded: false, storedKind: .excluded, hasExplicitDecision: true
        ) == .followSource)
    }
}
