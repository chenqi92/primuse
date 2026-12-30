import Foundation
import Testing
@testable import PrimuseKit

@Suite("Audiobook keep offline")
struct AudiobookOfflinePolicyTests {
    @Test("A book's owner id round-trips and never reads as a playlist")
    func ownerIDs() {
        let owner = AudiobookOfflinePolicy.ownerID(forBook: "book-42")
        #expect(owner == "book:book-42")
        #expect(AudiobookOfflinePolicy.bookID(fromOwnerID: owner) == "book-42")
        #expect(AudiobookOfflinePolicy.bookID(fromOwnerID: "playlist-uuid") == nil)
        #expect(AudiobookOfflinePolicy.bookID(fromOwnerID: "book:") == nil)
    }

    @Test("Book chapters keep downloading during playback; playlist songs wait")
    func downloadsDuringPlayback() {
        let book = AudiobookOfflinePolicy.ownerID(forBook: "book-42")
        #expect(AudiobookOfflinePolicy.downloadsDuringPlayback(ownerIDs: [book]))
        #expect(AudiobookOfflinePolicy.downloadsDuringPlayback(ownerIDs: ["playlist-uuid", book]))
        #expect(!AudiobookOfflinePolicy.downloadsDuringPlayback(ownerIDs: ["playlist-uuid"]))
        #expect(!AudiobookOfflinePolicy.downloadsDuringPlayback(ownerIDs: []))
    }

    @Test("The shelf's grouping wins; the remembered chapters cover a gap")
    func members() {
        #expect(AudiobookOfflinePolicy.members(current: ["a", "b", "c"], remembered: ["a", "b"]) == ["a", "b", "c"])
        // Before the shelf has grouped (startup) the book keeps its chapters
        // instead of being dropped from the offline set for a moment.
        #expect(AudiobookOfflinePolicy.members(current: [], remembered: ["a", "b"]) == ["a", "b"])
        #expect(AudiobookOfflinePolicy.members(current: [], remembered: []).isEmpty)
    }

    @Test("One downloadable chapter is enough; otherwise say why not")
    func availability() {
        #expect(AudiobookOfflinePolicy.availability([]) == .available)
        #expect(AudiobookOfflinePolicy.availability([.unsupported, .downloadable]) == .available)
        #expect(AudiobookOfflinePolicy.availability([.alreadyOnDevice, .alreadyOnDevice]) == .alreadyOnDevice)
        #expect(AudiobookOfflinePolicy.availability([.alreadyOnDevice, .unsupported]) == .unsupported)
        #expect(AudiobookOfflinePolicy.availability([.unsupported]) == .unsupported)
    }

    @Test("Progress counts each downloadable chapter once")
    func progress() {
        let progress = AudiobookOfflinePolicy.progress(
            downloadableIDs: ["a", "b", "c", "a"],
            downloadedIDs: ["a", "c", "z"]
        )
        #expect(progress == .init(downloaded: 2, total: 3))
        #expect(!progress.isComplete)
        #expect(AudiobookOfflinePolicy.progress(downloadableIDs: ["a"], downloadedIDs: ["a"]).isComplete)
        #expect(!AudiobookOfflinePolicy.progress(downloadableIDs: [], downloadedIDs: []).isComplete)
    }

    @Test("The downloaded line waits until the count is read, then shows only while unfinished")
    func progressLine() {
        let partial = AudiobookOfflinePolicy.Progress(downloaded: 2, total: 5)
        let complete = AudiobookOfflinePolicy.Progress(downloaded: 5, total: 5)
        #expect(AudiobookOfflinePolicy.showsProgressLine(isEnabled: true, progress: partial))
        #expect(!AudiobookOfflinePolicy.showsProgressLine(isEnabled: true, progress: complete))
        // The header was just rebuilt (page opened, or scrolled back to the
        // top) and the count is not read yet: no "0/5" flashing in (#413).
        #expect(!AudiobookOfflinePolicy.showsProgressLine(isEnabled: true, progress: nil))
        #expect(!AudiobookOfflinePolicy.showsProgressLine(isEnabled: false, progress: partial))
    }

    @Test func mixedBookRecordsKeepIntactOfflineBooks() throws {
        let data = Data("""
        {
            " b ": {"title":"白桦岛","songIDs":[" s ","","s"," s "]},
            "   ": {"title":"晨风","songIDs":["b"]},
            "pending": {"title":"傍晚","songIDs":[]},
            "broken": {"title":"碎云","songIDs":["a",12]},
            "other": null
        }
        """.utf8)
        let valid = AudiobookOfflinePolicy.decode(data)
        #expect(valid == [
            " b ": .init(title: "白桦岛", songIDs: [" s ", "s"]),
            "pending": .init(title: "傍晚", songIDs: [])
        ])
        let encoded = try #require(AudiobookOfflinePolicy.encode(valid))
        #expect(AudiobookOfflinePolicy.decode(encoded) == valid)
    }

    @Test func unfinishedGroupingAndBlankOwnersDoNotChangeDownloadPriority() {
        typealias Policy = AudiobookOfflinePolicy
        #expect(!Policy.downloadsDuringPlayback(ownerIDs: ["book:", "book:  ", "playlist"]))
        #expect(Policy.bookID(fromOwnerID: "book: \n") == nil)
        #expect(Policy.members(current: ["  "], remembered: ["b", "a", "b"]) == ["b", "a"])
        #expect(Policy.members(current: ["a", "", "a", "b"], remembered: ["c"]) == ["a", "b"])
        #expect(Policy.progress(downloadableIDs: [" ", "a", "a"], downloadedIDs: ["a"]) == .init(downloaded: 1, total: 1))
    }

    @Test("Records survive encoding and junk reads as none")
    func records() throws {
        let records = [
            "book-1": AudiobookOfflinePolicy.Record(title: "雾港", songIDs: ["s1", "s2"]),
            "book-2": AudiobookOfflinePolicy.Record(title: "Dustmere", songIDs: []),
        ]
        let data = try #require(AudiobookOfflinePolicy.encode(records))
        #expect(AudiobookOfflinePolicy.decode(data) == records)
        #expect(AudiobookOfflinePolicy.decode(nil).isEmpty)
        #expect(AudiobookOfflinePolicy.decode(Data("not json".utf8)).isEmpty)
        let withEmptyKey = try #require(AudiobookOfflinePolicy.encode(["": .init(title: "x", songIDs: ["s"])]))
        #expect(AudiobookOfflinePolicy.decode(withEmptyKey).isEmpty)
    }
}
