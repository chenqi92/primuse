import Foundation
import Testing
@testable import PrimuseKit

@Suite("Speed and key for a whole playlist or album")
struct CollectionSpeedPitchTests {
    typealias Policy = SongSpeedPitchSyncPolicy

    private let fast = MusicSpeedPitch(independentRate: 1.25, pitchSemitones: 2)
    private let slow = MusicSpeedPitch(independentRate: 0.8)
    private let evening = SpeedPitchCollection.playlist("evening")

    private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    private func state(
        _ value: MusicSpeedPitch?, for collection: SpeedPitchCollection, name: String = "Evening Walk", at seconds: TimeInterval,
        in state: SongSpeedPitchSyncState = .empty
    ) throws -> SongSpeedPitchSyncState {
        try #require(Policy.setting(value, for: collection, name: name, in: state, now: date(seconds)))
    }

    @Test("A playlist and an album with the same id are kept apart, and a key reads back whole")
    func keys() {
        #expect(SpeedPitchCollection.playlist("x").key != SpeedPitchCollection.album("x").key)
        for collection in [SpeedPitchCollection.playlist("source:42"), .album("a")] {
            #expect(SpeedPitchCollection(key: collection.key) == collection)
        }
        for broken in ["", "p", "p:", "z:1", ":1"] { #expect(SpeedPitchCollection(key: broken) == nil, "\(broken)") }
    }

    @Test("Only a playlist or an album that was played from can have its own speed")
    func origins() {
        #expect(SpeedPitchCollection(RecentPlaybackItem(kind: .playlist, entityID: "p")) == .playlist("p"))
        #expect(SpeedPitchCollection(RecentPlaybackItem(kind: .album, entityID: "a")) == .album("a"))
        #expect(SpeedPitchCollection(RecentPlaybackItem(kind: .artist, entityID: "a")) == nil)
        #expect(SpeedPitchCollection(nil) == nil)
    }

    @Test("Playlists and albums are saved next to the songs, and an older app still reads its songs")
    func storage() throws {
        struct OlderApp: Decodable { var r: [String: SongSpeedPitchRecord] }
        let song = SongSpeedPitchRecord(value: slow, updatedAt: date(5), title: "Paper Lanterns", artist: "Quiet Band", songDuration: 200)
        let songsOnly = SongSpeedPitchSyncState(records: ["song": song])
        let plain = try #require(Policy.encode(songsOnly))
        #expect(!String(decoding: plain, as: UTF8.self).contains("\"c\""), "Nothing changes for someone who never set one.")

        let both = try state(fast, for: evening, at: 10, in: songsOnly)
        let data = try #require(Policy.encode(both))
        #expect(Policy.decode(data) == both)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        #expect(try decoder.decode(OlderApp.self, from: data).r.keys.sorted() == ["song"])
        #expect(Policy.decode(plain) == songsOnly)
    }

    @Test("The later change wins on both devices, including switching it off")
    func merging() throws {
        let on = try state(fast, for: evening, at: 10)
        let off = try state(nil, for: evening, name: "", at: 20, in: on)
        #expect(off.collections[evening.key]?.title == "Evening Walk", "Switched off elsewhere, it keeps its name.")
        #expect(Policy.merge(on, off) == off)
        #expect(Policy.merge(off, on) == off)
        #expect(Policy.listedCollections(off).isEmpty)
        #expect(Policy.setting(nil, for: evening, name: "", in: off, now: date(30)) == nil, "Nothing left to change.")

        // An older app pushed the songs without the playlists: a device that has them puts them back.
        #expect(Policy.brings(on, to: .empty))
        #expect(Policy.merge(on, .empty) == on)
    }

    @Test("The newest one is listed first, and only so many are kept")
    func limits() throws {
        var all = SongSpeedPitchSyncState.empty
        for index in 0 ..< Policy.collectionCapacity + 5 {
            all = try state(fast, for: .playlist("p\(index)"), name: String(repeating: "n", count: 400), at: TimeInterval(index + 1), in: all)
        }
        #expect(all.collections.count == Policy.collectionCapacity)
        #expect(all.collections[SpeedPitchCollection.playlist("p0").key] == nil)
        #expect(Policy.listedCollections(all).first?.collection == .playlist("p\(Policy.collectionCapacity + 4)"))

        // Full of both, the upload still fits and gives up songs, not playlists.
        for index in 0 ..< Policy.capacity {
            all.records["song-\(index)"] = SongSpeedPitchRecord(
                value: fast, updatedAt: date(TimeInterval(index + 1)),
                title: String(repeating: "t", count: 200), artist: "Quiet Band", songDuration: 200
            )
        }
        let upload = Policy.uploadState(all)
        #expect(try #require(Policy.encode(upload)).count <= Policy.uploadByteBudget)
        #expect(upload.collections == all.collections)
        #expect(!upload.records.isEmpty && upload.records.count < all.records.count)
    }
}
