import Foundation
import Testing
@testable import PrimuseKit

/// 同一个文件夹里的歌只拿路径比一次标签:答案与每首都拿整条路径去比的一字不差,怪名字、怪路径也一样;换了标签就是另一份规则,
/// 从前的答案带不过去。
@Suite("Folder tags are matched once per folder")
struct SpokenWordFolderAnswersTests {
    /// 一种按原样比路径,一种先解码、统一写法再比。
    private static let sources = [
        LibraryFolderSourceDescriptor(source: MusicSource(id: "native", name: "native", type: .smb)),
        LibraryFolderSourceDescriptor(source: MusicSource(id: "legacy", name: "legacy", type: .nfs)),
    ]

    private static func rules(_ tags: [String: ListeningContentKind]) -> SpokenWordFolderRules {
        SpokenWordFolderRules(folderTags: ["native": tags, "legacy": tags], sources: sources)
    }

    private static func song(_ path: String, in sourceID: String) -> Song {
        Song(id: path, title: "Track", duration: 60, fileFormat: .flac, filePath: path, sourceID: sourceID)
    }

    @Test("The two sources of these tests compare paths in the two ways there are")
    func encodings() {
        #expect(Self.sources.map(\.pathEncoding) == [.native, .legacyNormalized])
    }

    @Test("Every song gets the answer its whole path gives, whatever was asked before it")
    func sameAnswerAsTheWholePath() throws {
        let folders = [
            "", "/", "//", "/Music", "/Music/", "Music", "/music/live", "/Music/Live.2019", "/Music/Live.2019/CD 1", "/Music/Live",
            "/Music/./Live", "/Music/../Live", "/音乐/现场", "/音乐/现场/第一场", "/Cafe\u{301}", "/Caf\u{E9}", "/Users", "/Users/ada",
            "/tmp", "/private/var/folders", "/Library", "/Library/Caches", "/Caf%C3%A9", "/Music%2FLive", "/Broken%E6", "/What?",
            "/Tag#1", "/a@b", "Music\\Live", "\\\\nas\\Music", "smb://nas/Music", "note:", "C:", "/C:", " /Music", "/Music/\u{600}",
        ]
        let names = [
            "1.flac", "02 - Song.mp3", "歌.flac", "1.2019", "Live.2019", "LIVE.2019", "现场.2019", "x.CUE", "noending", "Live", "cache",
            "Caches", ".cache", ".", "..", "...", "a?.flac", "a#1.flac", "100%.flac", "%2e%2e.flac", "a%20b.flac", "a@b.flac",
            "a\\b.flac", "\u{301}a.flac", "a\u{200B}b.flac", "a\u{0}.flac", "a\n.flac", "a.flac ", "a:b.flac", "Application Support",
            "folders", "C:", "\u{903}x.flac", "Live.2019 ",
        ]
        let tags: [String: ListeningContentKind] = [
            "/Music": .music, "/Music/Live.2019": .excluded, "/Music/Live": .podcast, "/音乐/现场": .excluded, "/Café": .spokenWord,
            "/Music/1.2019": .ambient, "/Music/noending": .excluded, "/Users/ada": .podcast, "/": .spokenWord,
        ]
        for tags in [tags, tags.filter { $0.key != "/" }] {
            let rules = Self.rules(tags)
            var rng = CatalogTestRandom(seed: 651)
            var paths = folders.flatMap { folder in names.map { folder + "/" + $0 } } + names
            for round in 0..<3 {
                for sourceID in ["native", "legacy"] {
                    let policy = try #require(rules.policies[sourceID])
                    for path in paths {
                        let direct = rules.matchedKind(sourceID: sourceID, filePath: path, policy: policy)
                        #expect(
                            rules.kind(sourceID: sourceID, filePath: path) == direct,
                            "\(sourceID) round \(round) \(path.debugDescription)"
                        )
                        #expect(rules.excludes(Self.song(path, in: sourceID)) == (direct == .excluded), "\(path.debugDescription)")
                    }
                }
                paths = paths.map { ($0, rng.next()) }.sorted { $0.1 < $1.1 }.map(\.0)
            }
        }
    }

    @Test("A batch costs one match per folder; asking again costs none, and other tags start over")
    func countsMatches() {
        let songs = (0..<1_200).map { Self.song("/音乐/专辑 \($0 / 12)/\($0 % 12 + 1) 某一首歌.flac", in: "native") }
        func excludedCount(_ rules: SpokenWordFolderRules) -> (value: Int, matches: Int) {
            SpokenWordFolderMatches.during { songs.filter(rules.excludes).count }
        }
        let rules = Self.rules(["/音乐/专辑 7": .excluded, "/音乐/专辑 8": .podcast])
        let first = excludedCount(rules)
        #expect(first.value == 12)
        #expect(first.matches == 100)
        let copy = rules
        let again = excludedCount(copy)
        #expect(again.value == 12)
        #expect(again.matches == 0, "copies of the same tags share what was worked out")

        let changed = excludedCount(Self.rules(["/音乐/专辑 7": .music, "/音乐/专辑 8": .excluded, "/音乐/专辑 9": .excluded]))
        #expect(changed.value == 24)
        #expect(changed.matches == 100)
        #expect(Self.rules(["/A": .excluded]) == Self.rules(["/A": .excluded]), "what was worked out is not part of the tags")
    }

    @Test("More folders than are remembered still give the right answers")
    func manyFolders() {
        let rules = Self.rules(["/Archive/40": .excluded, "/Archive/4999": .excluded])
        let songs = (0..<10_000).map { Self.song("/Archive/\($0 % 5_000)/\($0).flac", in: "native") }
        #expect(Set(songs.filter(rules.excludes).map(\.filePath)) == [
            "/Archive/40/40.flac", "/Archive/40/5040.flac", "/Archive/4999/4999.flac", "/Archive/4999/9999.flac",
        ])
    }
}
