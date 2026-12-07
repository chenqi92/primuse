import Testing
@testable import PrimuseKit

@Suite("Whole collection playback skips disliked songs")
struct WholeCollectionDislikePolicyTests {
    private func song(_ id: String) -> Song {
        Song(id: id, title: id, fileFormat: .flac, filePath: "/m/\(id).flac", sourceID: "src")
    }

    @Test("Play all drops disliked songs and keeps the order")
    func playAllSkipsDisliked() {
        let album = ["a", "b", "c", "d"].map(song)
        #expect(album.skippingDisliked(["b", "d"]).map(\.id) == ["a", "c"])
        #expect(["a", "b", "c"].skippingDisliked(["a"]) == ["b", "c"])
    }

    @Test("The tapped song plays even when it is disliked")
    func keepsTheChosenSong() {
        let album = ["a", "b", "c"].map(song)
        #expect(album.skippingDisliked(["b", "c"], keeping: "b").map(\.id) == ["a", "b"])
        #expect(["a", "b", "c"].skippingDisliked(["a", "b"], keeping: "a") == ["a", "c"])
    }

    @Test("A collection that is all disliked still plays, and no dislikes changes nothing")
    func fallsBackWhenEverythingIsDisliked() {
        let album = ["a", "b"].map(song)
        #expect(album.skippingDisliked(["a", "b"]).map(\.id) == ["a", "b"])
        #expect(["a", "b"].skippingDisliked(["a", "b"]) == ["a", "b"])
        #expect(album.skippingDisliked([]).map(\.id) == ["a", "b"])
    }
}
