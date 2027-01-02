import Foundation
import Testing
@testable import PrimuseKit

@Suite("Undoing a single-song scrape")
struct ScrapeUndoPolicyTests {
    private typealias Fields = ScrapedMetadataMergePolicy.Fields
    private let scrapedAt = Date(timeIntervalSince1970: 1_700_000_000)

    private func fields(_ title: String, album: String? = "Harbour Notes", year: Int? = 2001) -> Fields {
        Fields(title: title, artist: "Quay Ensemble", sourceArtistNames: ["Quay", "Ensemble"], albumTitle: album, year: year)
    }

    private func record(before: Fields, after: Fields, cover: ScrapeUndoRecord.Cover? = nil,
                        lyrics: ScrapeUndoRecord.Lyrics? = nil, editedBefore: Date? = nil, editedAfter: Date? = nil,
                        coverAtSave: String? = nil, audioFile: ScrapeUndoRecord.AudioFile? = nil,
                        server: Bool = false) -> ScrapeUndoRecord {
        ScrapeUndoRecord(songID: "song", sourceID: "source", savedAt: scrapedAt, before: before, after: after,
                         editedAtBefore: editedBefore, editedAtAfter: editedAfter ?? scrapedAt,
                         coverReferenceAtSave: coverAtSave, cover: cover, lyrics: lyrics, audioFile: audioFile,
                         wroteServerTags: server)
    }

    @Test("Everything the scrape changed goes back, the edit marker included")
    func restoresThePreviousState() {
        let before = fields("Paper Lanterns")
        let after = fields("Wrong Song", album: "Wrong Album", year: 1999)
        let saved = record(before: before, after: after,
                           cover: .init(referenceBefore: "embedded-a.jpg", referenceAfter: "selected-b.jpg"))
        #expect(saved.tags == [.title, .album, .year])
        let plan = ScrapeUndoPolicy.plan(saved, fields: after, coverReference: "selected-b.jpg", editedAt: scrapedAt)
        #expect(plan.fields == before)
        #expect(plan.keptTags.isEmpty)
        #expect(plan.restoresCover)
        #expect(plan.marker == .restore(nil))
    }

    @Test("A value or cover changed again after the scrape is left alone")
    func keepsLaterEdits() {
        let after = fields("Wrong Song", album: "Wrong Album")
        let saved = record(before: fields("Paper Lanterns"), after: after,
                           cover: .init(referenceBefore: nil, referenceAfter: "selected-b.jpg"))
        var now = after
        now.title = "My Own Title"
        let plan = ScrapeUndoPolicy.plan(saved, fields: now, coverReference: "selected-mine.jpg",
                                         editedAt: scrapedAt.addingTimeInterval(60))
        #expect(plan.fields.title == "My Own Title")
        #expect(plan.fields.albumTitle == "Harbour Notes")
        #expect(plan.keptTags == [.title])
        #expect(!plan.restoresCover)
        #expect(plan.marker == .edited)
    }

    @Test("A date the scrape made more precise and an emptied field both go back")
    func restoresMissingValuesAndDates() {
        let before = Fields(title: "Paper Lanterns", year: 2024)
        var after = before
        after.releaseDateTag = 20_240_229
        after.genre = "Wrong"
        let plan = ScrapeUndoPolicy.plan(record(before: before, after: after), fields: after, coverReference: nil, editedAt: scrapedAt)
        #expect(plan.restoredTags == [.year, .genre])
        #expect(plan.fields.releaseDateTag == nil)
        #expect(plan.fields.genre == nil)
    }

    @Test("The marker matches at database precision and not further", arguments: [(0.0009, true), (0.5, false)])
    func markerPrecision(offset: TimeInterval, same: Bool) {
        let after = fields("Wrong Song")
        let earlier = Date(timeIntervalSince1970: 1_600_000_000)
        let saved = record(before: fields("Paper Lanterns"), after: after, editedBefore: earlier)
        let plan = ScrapeUndoPolicy.plan(saved, fields: after, coverReference: nil, editedAt: scrapedAt.addingTimeInterval(offset))
        #expect(plan.marker == (same ? .restore(earlier) : .edited))
    }

    @Test("Scraping again after a wrong result still undoes to the state before the first one")
    func mergesConsecutiveScrapes() {
        let first = record(before: fields("Paper Lanterns"), after: fields("Wrong One"),
                           cover: .init(referenceBefore: "embedded-a.jpg", referenceAfter: "selected-b.jpg",
                                        imageBefore: "image-a", file: .created(written: "hash-b")),
                           lyrics: .init(documentBefore: "words", fingerprintBefore: "w", fingerprintAfter: "x",
                                         source: .replaced(previous: "text", written: "x-file")))
        let second = record(before: fields("Wrong One"), after: fields("Wrong Two", album: "Other"),
                            cover: .init(referenceBefore: "selected-b.jpg", referenceAfter: "selected-c.jpg",
                                         imageBefore: "image-b", file: .replaced(previous: "hash-b", written: "hash-c")),
                            lyrics: .init(documentBefore: "wrong", fingerprintBefore: "x", fingerprintAfter: "y",
                                          source: .replaced(previous: "x-file", written: "y-file")),
                            editedBefore: scrapedAt, editedAfter: scrapedAt.addingTimeInterval(30), coverAtSave: "selected-b.jpg")
        let merged = ScrapeUndoPolicy.merged(first, second)
        #expect(merged.before == fields("Paper Lanterns"))
        #expect(merged.after == fields("Wrong Two", album: "Other"))
        #expect(merged.tags == [.title, .album])
        #expect(merged.editedAtBefore == nil)
        #expect(merged.cover?.referenceBefore == "embedded-a.jpg")
        #expect(merged.cover?.imageBefore == "image-a")
        #expect(merged.cover?.file == .created(written: "hash-c"))
        #expect(merged.lyrics?.documentBefore == "words")
        #expect(merged.lyrics?.source == .replaced(previous: "text", written: "y-file"))
        #expect(merged.storedFiles == ["image-a", "words", "text"])
    }

    @Test("A hand edit between two scrapes is what the undo returns to")
    func mergeRespectsEditsInBetween() {
        let first = record(before: fields("Paper Lanterns"), after: fields("Wrong One", album: "Wrong Album"),
                           cover: .init(referenceBefore: nil, referenceAfter: "selected-b.jpg", file: .created(written: "hash-b")))
        let second = record(before: fields("My Title", album: "Wrong Album"), after: fields("Wrong Two", album: "Wrong Album"),
                            cover: .init(referenceBefore: "selected-mine.jpg", referenceAfter: "selected-c.jpg",
                                         file: .replaced(previous: "hash-mine", written: "hash-c")),
                            editedBefore: scrapedAt.addingTimeInterval(20), coverAtSave: "selected-mine.jpg")
        let merged = ScrapeUndoPolicy.merged(first, second)
        #expect(merged.before.title == "My Title")
        #expect(merged.before.albumTitle == "Harbour Notes")
        #expect(merged.tags == [.title, .album])
        #expect(merged.cover?.referenceBefore == "selected-mine.jpg")
        #expect(merged.cover?.file == .replaced(previous: "hash-mine", written: "hash-c"))
        #expect(merged.editedAtBefore == scrapedAt.addingTimeInterval(20))
    }

    @Test("A cover-only scrape followed by a tags-only scrape keeps both parts")
    func mergeKeepsPartsTheLaterScrapeDidNotTouch() {
        let cover = ScrapeUndoRecord.Cover(referenceBefore: nil, referenceAfter: "selected-b.jpg")
        let first = record(before: fields("Paper Lanterns"), after: fields("Paper Lanterns"), cover: cover)
        #expect(first.tags.isEmpty)
        #expect(!first.isEmpty)
        let second = record(before: fields("Paper Lanterns"), after: fields("Wrong"), coverAtSave: "selected-b.jpg")
        #expect(ScrapeUndoPolicy.merged(first, second).cover == cover)
        // 中间换过封面：上一次刮的那张已经不在用，没有可撤的。
        let replaced = record(before: fields("Paper Lanterns"), after: fields("Wrong"), coverAtSave: "selected-mine.jpg")
        #expect(ScrapeUndoPolicy.merged(first, replaced).cover == nil)
    }

    @Test("The file's own tags survive a second write to the same file")
    func mergeKeepsTheFilesFirstTags() {
        let original = Fields(title: "", artist: "File Artist")
        let first = record(before: fields("Paper Lanterns"), after: fields("Wrong One"),
                           audioFile: .init(tagsBefore: original, fields: [.title], wroteCover: false))
        let second = record(before: fields("Wrong One"), after: fields("Wrong Two"),
                            audioFile: .init(tagsBefore: Fields(title: "Wrong One"), fields: [.title], wroteCover: false))
        #expect(ScrapeUndoPolicy.merged(first, second).audioFile?.tagsBefore.title == "")
    }

    @Test("A different song or source never merges")
    func otherSongsStaySeparate() {
        let first = record(before: fields("Paper Lanterns"), after: fields("Wrong"))
        var second = record(before: fields("Wrong"), after: fields("Wrong Two"))
        second.sourceID = "other"
        #expect(ScrapeUndoPolicy.merged(first, second) == second)
        #expect(ScrapeUndoPolicy.merged(nil, second) == second)
    }

    @Test("A source that could not be written keeps only that part, and a retry changes nothing else")
    func unfinishedSourceWorkCanBeRetried() throws {
        let before = fields("Paper Lanterns")
        let after = fields("Wrong Song")
        let saved = record(before: before, after: after,
                           cover: .init(referenceBefore: "embedded-a.jpg", referenceAfter: "selected-b.jpg",
                                        file: .created(written: "hash-b"), wroteServer: true),
                           lyrics: .init(fingerprintAfter: "x"),
                           audioFile: .init(tagsBefore: before, fields: [.title], wroteCover: false))
        let plan = ScrapeUndoPolicy.plan(saved, fields: after, coverReference: "selected-b.jpg", editedAt: scrapedAt)
        #expect(ScrapeUndoPolicy.remaining(saved, plan: plan, unfinished: .init(), coverReference: "embedded-a.jpg", editedAt: nil) == nil)

        let left = try #require(ScrapeUndoPolicy.remaining(
            saved, plan: plan, unfinished: .init(coverFile: true, audioFile: true),
            coverReference: "embedded-a.jpg", editedAt: nil
        ))
        #expect(left.lyrics == nil)
        #expect(left.cover?.wroteServer == false)
        #expect(left.cover?.file == .created(written: "hash-b"))
        #expect(left.written.title == "Wrong Song")
        let retry = ScrapeUndoPolicy.plan(left, fields: before, coverReference: "embedded-a.jpg", editedAt: nil)
        #expect(retry.fields == before)
        #expect(retry.restoredTags == [.title])
        #expect(retry.restoresCover)
        #expect(retry.marker == .restore(nil))
    }

    @Test("Records survive being saved and read back")
    func roundTrips() throws {
        let saved = record(before: fields("Paper Lanterns"), after: fields("Wrong"),
                           cover: .init(referenceBefore: nil, referenceAfter: "selected-b.jpg", file: .replaced(previous: "p", written: "w")),
                           lyrics: .init(fingerprintAfter: "x", choiceBefore: LyricsUserChoice(isCleared: true, updatedAt: scrapedAt),
                                         clearedBefore: true, source: .unknown),
                           audioFile: .init(tagsBefore: fields("File"), fields: [.title, .cover], wroteCover: true, coverBefore: "c"))
        let decoded = try JSONDecoder().decode(ScrapeUndoRecord.self, from: JSONEncoder().encode(saved))
        #expect(decoded == saved)
    }
}
