import Foundation
import Testing
@testable import PrimuseKit

/// 文件夹标成「其他」(#651):只说里面的歌列在哪儿(只在目录里),不说怎么听。单曲更正压过它,它压过环境音规则和文件自己说的;
/// 存盘、上 iCloud 时写成音乐另带一份清单,没有这一项的版本照旧读得懂,也不会把它弄丢。
@Suite("Folders whose songs are listed only there")
struct SpokenWordFolderOnlyTests {
    private typealias Policy = SpokenWordSyncPolicy
    private let key = SpokenWordFolderTag.overrideKey(sourceID: "nas", path: "/Takes")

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

    @Test("The nearest folder tag decides, above file names and below corrections")
    func nearestTagDecides() {
        let inputs = SpokenWordClassificationInputs(
            overrides: ["fixed": .spokenWord],
            folderRules: rules(["/Music": .music, "/Music/Takes": .folderOnly, "/Music/Takes/Set": .spokenWord])
        )
        var verdicts: [String: ListeningContentKind] = [:]
        for (id, path, expected) in [
            ("one", "/Music/1.flac", ListeningContentKind.music),
            ("take", "/Music/Takes/1.flac", .folderOnly),
            ("part", "/Music/Takes/Deep/2.m4b", .folderOnly),
            ("set", "/Music/Takes/Set/3.flac", .spokenWord),
            ("alike", "/Music/Takes2/4.flac", .music),
            ("fixed", "/Music/Takes/5.flac", .spokenWord),
        ] {
            #expect(inputs.kind(of: song(id, path)) == expected, "\(path)")
            #expect(inputs.kind(songID: id, sourceID: "nas", filePath: path, genre: nil) == expected, "\(path)")
            #expect(
                inputs.kind(songID: id, sourceID: "nas", filePath: path, genre: nil, genreVerdicts: &verdicts) == expected, "\(path)"
            )
            #expect(!inputs.folderRules.excludes(song(id, path)), "\(path) stays in the library")
        }
        #expect(!inputs.folderRules.hasExclusions)
        #expect(!inputs.excludesFolder("/Music/Takes", sourceID: "nas"))
        #expect(!inputs.isLibraryMusic(song("take", "/Music/Takes/1.flac")))
        #expect(rules(["/Takes": .folderOnly]).fingerprint != rules(["/Takes": .music]).fingerprint)
        #expect(rules(["/Takes": .folderOnly]).fingerprint != rules(["/Takes": .excluded]).fingerprint)
    }

    @Test("Ambient rules do not move the songs of such a folder to the ambient sounds")
    func ambientRulesStayOut() {
        let inputs = SpokenWordClassificationInputs(
            folderRules: rules(["/Takes": .folderOnly]),
            ambientRules: AmbientSoundRules(groups: [
                SmartPlaylistRuleGroup(rules: [SmartPlaylistRule(field: .title, op: .contains, value: "rain")]),
            ])
        )
        #expect(inputs.kind(of: song("rain", "/Elsewhere/rain.flac")) == .ambient)
        #expect(inputs.kind(of: song("rain", "/Takes/rain.flac")) == .folderOnly)
        #expect(inputs.listeningKind(of: song("rain", "/Takes/rain.flac")) == .ambient)
    }

    @Test("On a drive addressed by file id the folders come from the scan, and the nearest tag still decides")
    func cloudDrive() {
        let topology = SpokenWordFolderTopology(
            fileParents: ["a": "takes", "b": "kept", "c": "music"],
            directoryParents: ["takes": "root", "kept": "takes", "music": "root"]
        )
        let kinds = topology.fileKinds(in: ["takes": .folderOnly, "kept": .music])
        #expect(kinds == ["a": .folderOnly, "b": .music])
        let inputs = SpokenWordClassificationInputs(folderRules: SpokenWordFolderRules(
            folderTags: [:], sources: [descriptor("gd", .googleDrive)], taggedFileKinds: ["gd": kinds]
        ))
        #expect(inputs.kind(of: song("1", "a", source: "gd")) == .folderOnly)
        #expect(inputs.kind(of: song("2", "b", source: "gd")) == .music)
        #expect(inputs.kind(of: song("3", "c", source: "gd")) == .music)
        #expect(inputs.listeningKind(of: song("1", "a", source: "gd")) == .music)
    }

    @Test("A folder below follows it; going back to music takes the tag off, so books inside are recognised again")
    func menuState() {
        let child = SpokenWordFolderTagState.resolve(
            path: "/Takes/Set", ancestors: [], sourceType: .smb, tags: ["/Takes": .folderOnly]
        )
        #expect(child == SpokenWordFolderTagState(own: nil, inherited: .folderOnly, inheritedFrom: "/Takes"))
        #expect(child.storedTag(choosing: .music) == .music)
        #expect(child.storedTag(choosing: .folderOnly) == nil)

        let tagged = SpokenWordFolderTagState(own: .folderOnly)
        #expect(tagged.storedTag(choosing: .music) == nil)
        #expect(tagged.storedTag(choosing: .excluded) == .excluded)
        #expect(SpokenWordFolderTagState(own: .excluded).storedTag(choosing: .folderOnly) == .folderOnly)
        let inBooks = SpokenWordFolderTagState(own: .folderOnly, inherited: .spokenWord, inheritedFrom: "/Books")
        #expect(inBooks.storedTag(choosing: .music) == .music)
        #expect(inBooks.storedTag(choosing: .spokenWord) == nil)
    }

    // MARK: - Playing it

    @Test("A song played from such a folder is heard as what it is")
    func listeningKind() {
        let tagged = SpokenWordClassificationInputs(
            overrides: ["show": .podcast],
            folderRules: rules(["/Books": .spokenWord, "/Books/Takes": .folderOnly, "/Takes": .folderOnly, "/Takes/Old": .excluded])
        )
        #expect(tagged.listeningKind(of: song("1", "/Takes/1.flac")) == .music)
        #expect(tagged.listeningKind(of: song("2", "/Takes/2.m4b")) == .spokenWord)
        #expect(tagged.listeningKind(of: song("3", "/Books/Takes/3.flac")) == .spokenWord, "the tag of the folder outside")
        #expect(tagged.listeningKind(of: song("show", "/Takes/4.flac")) == .podcast, "a correction still says how to play it")
        #expect(tagged.listeningKind(of: song("5", "/Takes/Old/5.flac")) == .music, "neither tag says how to play it")
        #expect(tagged.listeningKind(songID: "3", sourceID: "nas", filePath: "/Books/Takes/3.flac", genre: nil) == .spokenWord)
        #expect(tagged.listeningKind(songID: "1", sourceID: "nas", filePath: "/Takes/1.flac", genre: nil) == .music)

        let wholeSource = SpokenWordClassificationInputs(
            folderRules: rules([SpokenWordFolderTag.wholeSourcePath: .folderOnly, "/Books": .spokenWord])
        )
        #expect(wholeSource.kind(of: song("1", "/1.flac")) == .folderOnly)
        #expect(wholeSource.listeningKind(of: song("1", "/1.flac")) == .music)
        #expect(wholeSource.kind(of: song("2", "/Books/2.flac")) == .spokenWord)

        let withoutAmbient = SpokenWordClassificationInputs(
            folderRules: rules(["/Rain": .ambient, "/Rain/Takes": .folderOnly]), separatesAmbient: false
        )
        #expect(withoutAmbient.listeningKind(of: song("1", "/Rain/Takes/1.flac")) == .music)
        #expect(ListeningHistorySpacePolicy.space(of: .folderOnly) == .music)
    }

    // MARK: - Stored and synced

    @Test("The tag is stored as music plus a list of keys; a song never takes it, and an older version's change wins")
    func storage() {
        let overrides: [String: ListeningContentKind] = [key: .folderOnly, "song": .music]
        let stored = SpokenWordOverrideStorage.storedValues(overrides)
        #expect(stored == [key: "music", "song": "music"])
        let tags = SpokenWordOverrideStorage.folderOnlyTags(overrides)
        #expect(tags == [key])
        #expect(SpokenWordOverrideStorage.excludedFolderTags(overrides).isEmpty)
        #expect(SpokenWordOverrideStorage.folderOnlyTags(["song": .folderOnly]).isEmpty)
        #expect(SpokenWordOverrideStorage.overrides(from: stored, podcastSongIDs: [], folderOnlyTags: tags) == overrides)
        let changedElsewhere = SpokenWordOverrideStorage.overrides(
            from: [key: "spokenWord", "song": "music"], podcastSongIDs: [], folderOnlyTags: [key, "song"]
        )
        #expect(changedElsewhere == [key: .spokenWord, "song": .music])
    }

    /// 这个文件夹在 `stamp` 从 `old` 改成了 `kind`(nil:没有标签)。
    private func records(
        _ kind: ListeningContentKind?, from old: ListeningContentKind? = nil, at stamp: Date
    ) -> SpokenWordLocalRecords {
        var ledger = SpokenWordSyncLedger()
        ledger.noteKindChange(key, from: old, to: kind, at: stamp)
        return SpokenWordLocalRecords(
            overrides: kind.map { [key: SpokenWordOverrideStorage.storedValue($0)] } ?? [:],
            podcastSongIDs: kind == .podcast ? [key] : [],
            ambientSongIDs: kind == .ambient ? [key] : [],
            excludedFolderTags: kind == .excluded ? [key] : [],
            folderOnlyTags: kind == .folderOnly ? [key] : [],
            ledger: ledger
        )
    }

    private func kind(in state: SpokenWordSyncState) -> ListeningContentKind? {
        let records = Policy.records(from: state)
        return SpokenWordOverrideStorage.overrides(
            from: records.overrides, podcastSongIDs: records.podcastSongIDs, ambientSongIDs: records.ambientSongIDs,
            excludedFolderTags: records.excludedFolderTags, folderOnlyTags: records.folderOnlyTags
        )[key]
    }

    @Test("Through iCloud it travels as music plus a mark, and comes back as it was")
    func syncRoundTrip() throws {
        let local = records(.folderOnly, at: at(10))
        let state = Policy.state(from: local)
        #expect(state.overrides[key]?.value == "music")
        #expect(state.folderOnlyMarks[key]?.value == true)
        let data = try #require(Policy.encode(state))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["fm"] != nil)
        #expect(Policy.decode(data) == state)
        #expect(Policy.records(from: state) == local)
        #expect(kind(in: state) == .folderOnly)

        // 没有这种标签时文档与从前逐字相同。
        let plain = try #require(Policy.encode(Policy.state(from: records(.music, at: at(10)))))
        #expect(!String(decoding: plain, as: UTF8.self).contains("\"fm\""))
    }

    @Test("A document from a version without this tag does not undo it; a later choice on any device does")
    func mergesWithOtherDevices() {
        let here = Policy.state(from: records(.folderOnly, at: at(10)))
        // 老版本解开再推回去:不认识的那一节丢了,修正记录原样留着。
        var fromOld = here
        fromOld.folderOnlyMarks = [:]
        #expect(kind(in: Policy.merge(here, fromOld)) == .folderOnly)
        #expect(kind(in: Policy.merge(fromOld, here)) == .folderOnly)
        #expect(kind(in: fromOld) == .music, "on that version the folder lists its songs as before")

        let choices: [ListeningContentKind?] = [.music, .spokenWord, .podcast, .ambient, .excluded, nil]
        for later in choices {
            let there = Policy.state(from: records(later, from: .folderOnly, at: at(20)))
            #expect(kind(in: Policy.merge(here, there)) == later)
            #expect(Policy.merge(here, there) == Policy.merge(there, here))
        }
    }

    @Test("Devices that chose ambient, this and excluded while offline all settle on the latest choice")
    func threeWay() {
        let kinds: [ListeningContentKind] = [.ambient, .folderOnly, .excluded]
        for first in kinds {
            for second in kinds where second != first {
                let states = [
                    Policy.state(from: records(first, at: at(10))), Policy.state(from: records(second, at: at(20))),
                ]
                let merged = Policy.merge(states[0], states[1])
                #expect(kind(in: merged) == second, "\(first) then \(second)")
                // 在这台设备存过一次之后,再与任何一台合并,结论不变。
                let settled = Policy.state(from: Policy.records(from: merged))
                for state in states { #expect(kind(in: Policy.merge(settled, state)) == second, "\(first) then \(second), saved") }

                let third = kinds.first { $0 != first && $0 != second }!
                let latest = Policy.state(from: records(third, at: at(30)))
                #expect(kind(in: Policy.merge(merged, latest)) == third)
                #expect(kind(in: Policy.merge(latest, settled)) == third)
            }
        }
    }

    @Test("Marks are kept while the tag is, and removals are forgotten after the usual time")
    func pruning() {
        let old = at(0)
        let now = old.addingTimeInterval(Policy.tombstoneLifetime + 60)
        let state = SpokenWordSyncState(folderOnlyMarks: [
            key: SpokenWordSyncRegister(value: true, stamp: old), "gone": SpokenWordSyncRegister(value: nil, stamp: old),
        ])
        #expect(Policy.pruned(state, now: now).folderOnlyMarks.keys.sorted() == [key])
        #expect(Policy.retained(state, now: now).folderOnlyMarks.keys.sorted() == [key])
        #expect(!state.isEmpty)

        var crowded = SpokenWordSyncState()
        for index in 0..<3_000 {
            crowded.folderOnlyMarks["\(key)/\(index)"] = SpokenWordSyncRegister(value: true, stamp: at(TimeInterval(index)))
        }
        let upload = Policy.uploadState(crowded, byteBudget: 20 * 1024)
        #expect((Policy.encode(upload)?.count ?? .max) <= 20 * 1024)
        #expect(upload.folderOnlyMarks["\(key)/2999"] != nil, "the newest stay")
    }

    @Test("Every change of kind is stamped on the lists it enters or leaves, and on no other")
    func ledgerNotes() {
        var ledger = SpokenWordSyncLedger()
        ledger.noteKindChange(key, from: .music, to: .folderOnly, at: at(1))
        #expect(ledger.overrideChangedAt == [key: at(1)])
        #expect(ledger.folderOnlyMarkChangedAt == [key: at(1)])
        #expect(ledger.excludedMarkChangedAt.isEmpty)
        ledger.noteKindChange(key, from: .folderOnly, to: .excluded, at: at(2))
        #expect(ledger.folderOnlyMarkChangedAt == [key: at(2)])
        #expect(ledger.excludedMarkChangedAt == [key: at(2)])
        ledger.noteKindChange(key, from: .excluded, to: .podcast, at: at(3))
        #expect(ledger.folderOnlyMarkChangedAt == [key: at(2)])
        #expect(ledger.podcastMarkChangedAt == [key: at(3)])
    }

    @Test("A server library that somehow carries this tag follows its source; it is not taken as not synced")
    func serverLibraryChoice() {
        let library = ServerLibraryDescriptor(id: "m", name: "Music", kind: .music)
        #expect(ServerLibraryChoice.initialChoice(
            for: library, sourceType: .navidrome, isExcluded: false, storedKind: .folderOnly, hasExplicitDecision: true
        ) == .followSource)
    }
}
