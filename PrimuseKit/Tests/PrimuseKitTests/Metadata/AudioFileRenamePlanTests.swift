import Foundation
import Testing
@testable import PrimuseKit

struct AudioFileRenamePlanTests {
    private func entries(_ names: [String]) -> [AudioFileRenamePlan.Entry] {
        names.map { .init(name: $0, path: "/Music/\($0)") }
    }

    @Test func movesAudioAndItsCompanionsButKeepsAlbumArtwork() throws {
        let plan = try AudioFileRenamePlan(audioPath: "/Music/old.FLAC", stem: "歌手 - 새 노래",
            entries: entries(["old.FLAC", "old.lrc", "old-cover.jpg", "old-back.png", "old.mp4", "cover.jpg", "folder.jpg", "other.lrc"]))
        #expect(plan.moves.count == 5)
        #expect(plan.moves.last?.to == "/Music/歌手 - 새 노래.FLAC")
        #expect(plan.moves.contains { $0.to == "/Music/歌手 - 새 노래.lrc" })
        #expect(!plan.moves.contains { $0.from == "/Music/cover.jpg" })
    }

    @Test(arguments: ["", "..", "a/b", "a\\b", "a:b", "a?b", ".hidden", "name.", " name", "a\nname", String(repeating: "曲", count: 90)])
    func rejectsInvalidNames(_ stem: String) {
        #expect(throws: AudioFileRenamePlan.Failure.invalidName) {
            try AudioFileRenamePlan.fileName(stem: stem, original: "old.flac")
        }
    }

    @Test(arguments: ["new.flac", "NEW.FLAC", "new.lrc"])
    func refusesAudioOrSidecarCollisions(_ occupied: String) {
        #expect(throws: AudioFileRenamePlan.Failure.collision) {
            try AudioFileRenamePlan(audioPath: "/Music/old.flac", stem: "new",
                entries: entries(["old.flac", "old.lrc", occupied]))
        }
    }

    @Test func rejectsDirectoriesAtDestinationAndCanonicalUnicodeCollision() {
        #expect(throws: AudioFileRenamePlan.Failure.collision) {
            try AudioFileRenamePlan(audioPath: "/Music/old.flac", stem: "new", entries: entries(["old.flac"]) + [.init(name: "new.flac", path: "/Music/new.flac", isDirectory: true)])
        }
        #expect(throws: AudioFileRenamePlan.Failure.collision) {
            try AudioFileRenamePlan(audioPath: "/Music/old.flac", stem: "café", entries: entries(["old.flac", "cafe\u{301}.flac"]))
        }
    }

    @Test func protectsCueReferencesAndSharedSidecars() {
        #expect(throws: AudioFileRenamePlan.Failure.cue) {
            try AudioFileRenamePlan(audioPath: "/Music/old.flac", stem: "new", entries: entries(["old.flac", "album.cue"]))
        }
        #expect(throws: AudioFileRenamePlan.Failure.sharedSidecars) {
            try AudioFileRenamePlan(audioPath: "/Music/old.flac", stem: "new", entries: entries(["old.flac", "old.mp3", "old.lrc"]))
        }
    }

    @Test func keepsExtensionAndAllowsUnchangedNames() throws {
        #expect(try AudioFileRenamePlan.fileName(stem: "new.mp3", original: "old.FLAC") == "new.mp3.FLAC")
        #expect(try AudioFileRenamePlan(audioPath: "/Music/old.flac", stem: "old", entries: entries(["old.flac", "album.cue"])).moves.isEmpty)
    }

    @Test func generatesNamesFromCurrentTagsWithoutLosingUnicode() {
        #expect(AudioFileRenamePlan.suggestedStem(title: "中文 (한국어)", artist: "Artist") == "Artist - 中文 (한국어)")
        #expect(AudioFileRenamePlan.suggestedStem(title: "Track", artist: "", track: 2) == "02 - Track")
        #expect(AudioFileRenamePlan.suggestedStem(title: "A/B: C", artist: "") == "A B  C")
    }

    // Swift `==` treats these two spellings as equal; a byte-preserving server keeps both as separate files.
    private static let nfc = "caf\u{E9}", nfd = "cafe\u{301}"
    private static let spellings = [[nfc, nfd], [nfd, nfc]]

    private func bytes(_ text: String?) -> [UInt8] { Array((text ?? "").utf8) }

    @Test(arguments: spellings) func renamesOnlyTheRequestedCanonicalTwin(_ names: [String]) throws {
        for listed in [names, names.reversed()] {
            let plan = try AudioFileRenamePlan(audioPath: "/Music/\(names[0]).flac", stem: "new",
                entries: entries(listed.map { $0 + ".flac" } + ["cover.jpg", "other.lrc"]))
            #expect(plan.moves.count == 1)
            #expect(bytes(plan.audioMove?.from) == bytes("/Music/\(names[0]).flac"))
            #expect(plan.audioMove?.to == "/Music/new.flac")
        }
    }

    @Test(arguments: spellings) func refusesARequestedFileListedOnlyInTheOtherSpelling(_ names: [String]) {
        for stem in ["new", names[0]] {
            #expect(throws: AudioFileRenamePlan.Failure.missingFile) {
                try AudioFileRenamePlan(audioPath: "/Music/\(names[0]).flac", stem: stem,
                    entries: entries([names[1] + ".flac", names[0] + ".lrc"]))
            }
        }
    }

    @Test(arguments: [".lrc", ".TTML", ".jpg", "-cover.jpg", "-back.png", ".mp4"])
    func refusesToTakeACompanionSharedWithACanonicalTwin(_ suffix: String) {
        for names in Self.spellings {
            for companions in [[names[0]], [names[1]], names] {
                #expect(throws: AudioFileRenamePlan.Failure.sharedSidecars) {
                    try AudioFileRenamePlan(audioPath: "/Music/\(names[0]).flac", stem: "new",
                        entries: entries(names.map { $0 + ".flac" } + companions.map { $0 + suffix }))
                }
            }
        }
    }

    @Test(arguments: spellings) func treatsACanonicalTwinAsAnOccupiedDestination(_ names: [String]) {
        #expect(throws: AudioFileRenamePlan.Failure.collision) {
            try AudioFileRenamePlan(audioPath: "/Music/\(names[0]).flac", stem: "CAF\u{C9}",
                entries: entries(names.map { $0 + ".flac" }))
        }
    }

    @Test(arguments: ["old.m4b", "OLD.tta", "old.strm"])
    func refusesToTakeACompanionSharedWithAnyPlayableFormat(_ other: String) throws {
        for companion in ["old.lrc", "old.jpg", "old-cover.jpg"] {
            #expect(throws: AudioFileRenamePlan.Failure.sharedSidecars) {
                try AudioFileRenamePlan(audioPath: "/Music/old.flac", stem: "new", entries: entries(["old.flac", other, companion]))
            }
        }
        let alone = try AudioFileRenamePlan(audioPath: "/Music/old.flac", stem: "new", entries: entries(["old.flac", other, "cover.jpg"]))
        #expect(alone.moves.map(\.from) == ["/Music/old.flac"])
    }

    @Test func refusesACoverThatIsAlsoTheSameNameCoverOfAnotherTrack() throws {
        let names = ["old.flac", "old-cover.flac"]
        for requested in names {
            #expect(throws: AudioFileRenamePlan.Failure.sharedSidecars) {
                try AudioFileRenamePlan(audioPath: "/Music/" + requested, stem: "new", entries: entries(names + ["old-cover.jpg"]))
            }
        }
        let plan = try AudioFileRenamePlan(audioPath: "/Music/old-cover.flac", stem: "new", entries: entries(names + ["old-cover.lrc"]))
        #expect(plan.moves.map(\.to) == ["/Music/new.lrc", "/Music/new.flac"])
    }

    @Test func keepsThePictureNamedAfterTheFolderForItsOtherTracks() throws {
        func moved(in folder: String) throws -> [String] {
            try AudioFileRenamePlan(audioPath: "\(folder)/Blue.flac", stem: "new",
                entries: ["Blue.flac", "Blue.jpg", "Blue.lrc", "02.flac"].map { .init(name: $0, path: "\(folder)/\($0)") }).moves.map(\.from)
        }
        #expect(try moved(in: "/Music/Blue") == ["/Music/Blue/Blue.lrc", "/Music/Blue/Blue.flac"])
        #expect(try moved(in: "/Music/Other") == ["/Music/Other/Blue.jpg", "/Music/Other/Blue.lrc", "/Music/Other/Blue.flac"])
    }

    @Test func movesACompanionSpelledDifferentlyWhenNoOtherTrackReadsIt() throws {
        let plan = try AudioFileRenamePlan(audioPath: "/Music/\(Self.nfc).flac", stem: "new",
            entries: entries([Self.nfc + ".flac", Self.nfd + ".lrc", "other.flac"]))
        #expect(bytes(plan.moves.first?.from) == bytes("/Music/\(Self.nfd).lrc"))
        #expect(plan.moves.map(\.to) == ["/Music/new.lrc", "/Music/new.flac"])
    }
}
