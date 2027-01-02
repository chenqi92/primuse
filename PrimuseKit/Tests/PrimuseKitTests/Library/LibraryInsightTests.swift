import Foundation
import Testing
@testable import PrimuseKit

struct LibraryInsightTests {
    @Test func appleMusicEditorialNotesAreNeverWrittenBackToMusicSources() throws {
        let subject = LibraryInsightSubject.album(title: "Paper Skies", artist: "Paper Lantern", year: nil, genres: [], tracks: [])
        var record = try #require(LibraryInsightEditing.recordFromImport(summary: "Original fixture.", tags: [], subject: subject, id: "album", sourceLabel: "Apple Music", sourceURL: nil, previous: nil, now: Date()))
        #expect(!record.permitsSourceWriteback)
        record.isUserEdited = true
        #expect(!record.permitsSourceWriteback)
        record.importedFrom = "Other"
        record.importedURL = URL(string: "https://music.apple.com/us/album/example/123")
        #expect(!record.permitsSourceWriteback)
        record.importedFrom = nil
        record.importedURL = nil
        #expect(record.permitsSourceWriteback)
    }

    @Test func albumRequestIsClippedDedupedAndCapped() throws {
        let subject = LibraryInsightSubject.album(
            title: "  First   Sample ",
            artist: "試野うた",
            year: 20011,
            genres: ["J-Pop", "j-pop", "", "R&B", "A", "B", "C", "D"],
            tracks: (0..<50).map { "Track \($0)" } + [String(repeating: "x", count: 300)]
        )
        let request = try #require(LibraryInsightAIExchange.request(for: subject, languageCode: "zh-Hans"))
        #expect(request.kind == .album)
        #expect(request.artist == nil)
        let album = try #require(request.album)
        #expect(album.title == "First Sample")
        #expect(album.year == nil)
        #expect(album.genres == ["J-Pop", "R&B", "A", "B", "C"])
        #expect(album.tracks.count == 40)

        let json = LibraryInsightAIExchange.payloadJSON(request) ?? ""
        #expect(json.contains("\"language_code\":\"zh-Hans\""))
        #expect(json.contains("\"kind\":\"album\""))
        #expect(!json.contains("\"artist\":{"))
    }

    @Test func artistRequestKeepsAlbumsWithYears() throws {
        let albums = (0..<25).map { LibraryInsightSubject.AlbumReference(title: "Album \($0)", year: 1990 + $0) }
            + [.init(title: "album 1", year: nil), .init(title: " ", year: 2000)]
        let subject = LibraryInsightSubject.artist(
            name: "Shino", genres: ["Pop"], albums: albums, tracks: (0..<30).map { "Song \($0)" }
        )
        let request = try #require(LibraryInsightAIExchange.request(for: subject, languageCode: "en"))
        let artist = try #require(request.artist)
        #expect(request.album == nil)
        #expect(artist.albums.count == 20)
        #expect(artist.albums.first == .init(title: "Album 0", year: 1990))
        #expect(artist.tracks.count == 20)
    }

    @Test func missingNamesProduceNoRequest() {
        #expect(LibraryInsightAIExchange.request(
            for: .album(title: "  ", artist: "A", year: nil, genres: [], tracks: []),
            languageCode: "en") == nil)
        #expect(LibraryInsightAIExchange.request(
            for: .artist(name: "", genres: [], albums: [], tracks: []),
            languageCode: "en") == nil)
    }

    @Test func knownAnswerIsCleanedAndTagsCapped() throws {
        let output = """
        Sure:
        {"known": true, "summary": "  第一段\\u0007 介绍。\\n\\n第二段   内容。\\n第三段要并进来。",
         "tags": ["J-Pop", "j-pop", "", "R&B", "90 年代", "抒情", "都市", "多余", "\(String(repeating: "长", count: 30))"]}
        """
        let answer = try LibraryInsightAIExchange.answer(from: output)
        #expect(answer.known)
        #expect(answer.summary == "第一段 介绍。\n第二段 内容。 第三段要并进来。")
        #expect(answer.tags == ["J-Pop", "R&B", "90 年代", "抒情", "都市"])
    }

    @Test func unknownOrEmptyAnswersAreBlanked() throws {
        let unknown = try LibraryInsightAIExchange.answer(
            from: #"{"known": false, "summary": "Probably a pop album.", "tags": ["Pop"]}"#
        )
        #expect(unknown == .init(known: false, summary: "", tags: []))
        let empty = try LibraryInsightAIExchange.answer(from: #"{"known": true, "summary": "   ", "tags": ["Pop"]}"#)
        #expect(empty == .init(known: false, summary: "", tags: []))
    }

    @Test func linksAndMalformedAnswersThrow() {
        #expect(throws: LibraryInsightAIExchangeError.containsLink) {
            try LibraryInsightAIExchange.answer(from: #"{"known": true, "summary": "See https://x.com", "tags": []}"#)
        }
        #expect(throws: LibraryInsightAIExchangeError.containsLink) {
            try LibraryInsightAIExchange.answer(from: #"{"known": true, "summary": "Fine.", "tags": ["www.x.com"]}"#)
        }
        #expect(throws: LibraryInsightAIExchangeError.malformedResponse) {
            try LibraryInsightAIExchange.answer(from: "no json here")
        }
        #expect(throws: LibraryInsightAIExchangeError.malformedResponse) {
            try LibraryInsightAIExchange.answer(from: #"{"summary": "x"}"#)
        }
    }

    @Test func longSummariesCutAtSentenceEndOrEllipsis() throws {
        let sentence = String(repeating: "很", count: 99) + "。"
        let long = String(repeating: sentence, count: 7)
        let cut = try LibraryInsightAIExchange.validated(known: true, summary: long, tags: [])
        #expect(cut.summary.count == 600)
        #expect(cut.summary.hasSuffix("。"))

        let decimals = String(repeating: "Version 2.5 of Mr.Lanterns", count: 30)
        let noFalseStop = try LibraryInsightAIExchange.validated(known: true, summary: decimals, tags: [])
        #expect(noFalseStop.summary.hasSuffix("…"))

        let quoted = String(repeating: "x", count: 500) + "他说「好。」" + String(repeating: "y", count: 200)
        let keepsCloser = try LibraryInsightAIExchange.validated(known: true, summary: quoted, tags: [])
        #expect(keepsCloser.summary.hasSuffix("好。」"))

        let noStop = String(repeating: "a", count: 700)
        let hard = try LibraryInsightAIExchange.validated(known: true, summary: noStop, tags: [])
        #expect(hard.summary.count == 600)
        #expect(hard.summary.hasSuffix("…"))
    }

    @Test func recordIDsFollowFoldedNamesOnly() {
        let a = LibraryInsightSubject.album(title: "First Sample", artist: "Ｓｈｉｎｏ", year: nil, genres: [], tracks: [])
        let b = LibraryInsightSubject.album(title: " first sample", artist: "shino", year: 1999, genres: ["Pop"], tracks: ["x"])
        #expect(a.recordID() == b.recordID())
        let artist = LibraryInsightSubject.artist(name: "Shino", genres: [], albums: [], tracks: [])
        #expect(artist.recordID() != a.recordID())
        #expect(LibraryInsightAIExchange.normalizedLanguageCode("zh-HK") == "zh-Hant")
        #expect(LibraryInsightAIExchange.normalizedLanguageCode("zh_CN") == "zh-Hans")
        #expect(LibraryInsightAIExchange.normalizedLanguageCode("ja-JP") == "ja")
    }

    @Test func topGenresSplitAndRankByCount() {
        let genres = LibraryInsightSubject.topGenres(["Pop; Rock", "pop", nil, "Jazz", "Other", "Rock"], limit: 2)
        #expect(genres == ["Pop", "Rock"])
    }

    private let subject = LibraryInsightSubject.album(title: "First Sample", artist: "Shino", year: nil, genres: [], tracks: [])
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func userTextIsNormalized() {
        let summary = LibraryInsightEditing.normalizedSummary("  第一段   内容 \n\n\n  第二段\t文字 \n")
        #expect(summary == "第一段 内容\n\n第二段 文字")
        #expect(LibraryInsightEditing.tags(fromText: "流行， 九十年代、流行; R&B\n ") == ["流行", "九十年代", "R&B"])
        #expect(LibraryInsightEditing.tags(fromText: (0..<15).map { "t\($0)" }.joined(separator: ",")).count == 10)
    }

    @Test func editingOnlyTagsKeepsTheEntireImportedSummary() throws {
        let summary = String(repeating: "An introduction. ", count: 250) + "The end."
        let previous = try #require(LibraryInsightEditing.recordFromImport(
            summary: summary, tags: [], subject: subject, id: subject.recordID(),
            sourceLabel: "album.nfo", now: t0
        ))
        let edited = try #require(LibraryInsightEditing.recordAfterUserEdit(
            summary: previous.summary, tags: ["Pop"], subject: subject, id: previous.id,
            previous: previous, aiDraft: nil, now: t0
        ))
        #expect(edited.summary == summary)
        #expect(edited.tags == ["Pop"])
    }

    @Test func aiFillReplacesContentAndUnknownClearsIt() {
        let known = LibraryInsightEditing.recordAfterAIFill(
            .init(known: true, summary: "Intro.", tags: ["Pop"]),
            subject: subject, id: "album-x", providerName: "AI", languageCode: "en", previous: nil, now: t0
        )
        #expect(known.summary == "Intro.")
        #expect(known.aiKnown == true)
        #expect(!known.isUserEdited)
        #expect(known.updatedAt == t0)

        let unknown = LibraryInsightEditing.recordAfterAIFill(
            .init(known: false, summary: "", tags: []),
            subject: subject, id: "album-x", providerName: "AI", languageCode: "en", previous: known, now: t0
        )
        #expect(unknown.summary.isEmpty && unknown.tags.isEmpty)
        #expect(unknown.aiKnown == false)
        #expect(unknown.updatedAt > known.updatedAt)
    }

    @Test func userEditMarksEditedUnlessItKeepsTheAIDraft() throws {
        let draft = (answer: LibraryInsightAIExchange.Answer(known: true, summary: "Intro.", tags: ["Pop"]),
                     providerName: "AI", languageCode: "en")
        let untouched = try #require(LibraryInsightEditing.recordAfterUserEdit(
            summary: "Intro.", tags: ["Pop"], subject: subject, id: "album-x",
            previous: nil, aiDraft: draft, now: t0
        ))
        #expect(!untouched.isUserEdited)
        #expect(untouched.aiProviderName == "AI")

        let edited = try #require(LibraryInsightEditing.recordAfterUserEdit(
            summary: "My own intro.", tags: ["Pop", "pop", "Live"], subject: subject, id: "album-x",
            previous: untouched, aiDraft: nil, now: t0.addingTimeInterval(10)
        ))
        #expect(edited.isUserEdited)
        #expect(edited.tags == ["Pop", "Live"])
        #expect(edited.aiProviderName == "AI")

        let unchanged = LibraryInsightEditing.recordAfterUserEdit(
            summary: " My own intro. ", tags: ["Pop", "Live"], subject: subject, id: "album-x",
            previous: edited, aiDraft: nil, now: t0.addingTimeInterval(20)
        )
        #expect(unchanged == nil)
    }

    @Test func clearingEverythingLeavesATombstone() throws {
        let live = try #require(LibraryInsightEditing.recordAfterUserEdit(
            summary: "Mine", tags: [], subject: subject, id: "album-x", previous: nil, aiDraft: nil, now: t0
        ))
        let cleared = try #require(LibraryInsightEditing.recordAfterUserEdit(
            summary: "  ", tags: [], subject: subject, id: "album-x", previous: live, aiDraft: nil, now: t0
        ))
        #expect(cleared.isDeleted)
        #expect(!cleared.hasContent)
        #expect(cleared.updatedAt > live.updatedAt)
        #expect(LibraryInsightEditing.recordAfterUserEdit(
            summary: "", tags: [], subject: subject, id: "album-x", previous: nil, aiDraft: nil, now: t0
        ) == nil)
        let deleted = LibraryInsightEditing.tombstone(of: live, now: t0)
        #expect(deleted.isDeleted && deleted.summary.isEmpty)
    }

    @Test func importedIntrosAreLabelledAndWorthKeeping() throws {
        let imported = try #require(LibraryInsightEditing.recordFromImport(
            summary: " From the file. ", tags: ["Pop"], subject: subject, id: "album-x",
            sourceLabel: "album.nfo", now: t0
        ))
        #expect(imported.importedFrom == "album.nfo")
        #expect(!imported.isUserEdited)
        #expect(imported.isWorthKeeping)
        #expect(LibraryInsightEditing.recordFromImport(
            summary: "", tags: [], subject: subject, id: "album-x", sourceLabel: "x", now: t0
        ) == nil)
        let edited = try #require(LibraryInsightEditing.recordAfterUserEdit(
            summary: "Changed.", tags: [], subject: subject, id: "album-x",
            previous: imported, aiDraft: nil, now: t0
        ))
        #expect(edited.isUserEdited)
        #expect(edited.importedFrom == "album.nfo")
        let ai = LibraryInsightEditing.recordAfterAIFill(
            .init(known: true, summary: "AI.", tags: []), subject: subject, id: "album-x",
            providerName: "AI", languageCode: "en", previous: edited, now: t0
        )
        #expect(ai.importedFrom == nil)
        #expect(!ai.isWorthKeeping)
    }

    @Test func mergeKeepsTheNewestVersionPerRecord() {
        func record(_ id: String, _ summary: String, _ at: TimeInterval, deleted: Bool = false) -> LibraryInsightRecord {
            LibraryInsightRecord(
                id: id, kind: .album, albumTitle: id, artistName: "A", summary: summary, tags: [],
                isUserEdited: true, updatedAt: t0.addingTimeInterval(at),
                deletedAt: deleted ? t0.addingTimeInterval(at) : nil
            )
        }
        let local = [record("a", "old", 1), record("b", "local only", 1), record("c", "", 5, deleted: true)]
        let incoming = [record("a", "new", 2), record("c", "revived", 3), record("d", "remote only", 1)]
        let merged = LibraryInsightEditing.merged(local, incoming)
        #expect(merged.map(\.id) == ["a", "b", "c", "d"])
        #expect(merged[0].summary == "new")
        #expect(merged[2].isDeleted)
        let tieA = record("x", "aaa", 1)
        let tieB = record("x", "bbb", 1)
        #expect(LibraryInsightEditing.winner(tieA, tieB) == LibraryInsightEditing.winner(tieB, tieA))
    }
}

struct LibraryInsightBatchPolicyTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func builtInAsksOneAtATimeWithSpacing() {
        #expect(LibraryInsightBatchPolicy.concurrency(usesBuiltIn: true) == 1)
        #expect(LibraryInsightBatchPolicy.minimumSpacing(usesBuiltIn: true) == 2)
        #expect(LibraryInsightBatchPolicy.concurrency(usesBuiltIn: false) == 2)
        #expect(LibraryInsightBatchPolicy.minimumSpacing(usesBuiltIn: false) == 0)
    }

    @Test func onlySubjectsWithoutAnyRecordAreFilled() {
        let unknown = LibraryInsightRecord(
            id: "a", kind: .album, albumTitle: "A", artistName: "B", summary: "", tags: [],
            aiKnown: false, isUserEdited: false, updatedAt: now
        )
        let tombstone = LibraryInsightEditing.tombstone(of: unknown, now: now)
        #expect(LibraryInsightBatchPolicy.needsFill(nil))
        #expect(!LibraryInsightBatchPolicy.needsFill(unknown))
        #expect(!LibraryInsightBatchPolicy.needsFill(tombstone))
    }

    @Test func quotaAndUnavailableStopTheBatch() {
        for failure in [LibraryInsightBatchPolicy.Failure.quotaExhausted, .unavailable] {
            let step = LibraryInsightBatchPolicy.step(after: failure, attempt: 1, retryAt: nil, now: now)
            #expect(step == .stop)
        }
    }

    @Test func rateLimitWaitsForTheServiceThenGivesUp() {
        let soon = LibraryInsightBatchPolicy.step(
            after: .rateLimited, attempt: 1, retryAt: now.addingTimeInterval(12), now: now
        )
        #expect(soon == .retry(after: 12))
        let unspecified = LibraryInsightBatchPolicy.step(after: .rateLimited, attempt: 2, retryAt: nil, now: now)
        #expect(unspecified == .retry(after: 30))
        let tooLong = LibraryInsightBatchPolicy.step(
            after: .rateLimited, attempt: 1, retryAt: now.addingTimeInterval(3_600), now: now
        )
        #expect(tooLong == .stop)
        let tooOften = LibraryInsightBatchPolicy.step(after: .rateLimited, attempt: 5, retryAt: nil, now: now)
        #expect(tooOften == .stop)
    }

    @Test func busyAndNetworkBackOffThenSkip() {
        let first = LibraryInsightBatchPolicy.step(after: .busy, attempt: 1, retryAt: nil, now: now)
        #expect(first == .retry(after: 4))
        let second = LibraryInsightBatchPolicy.step(after: .network, attempt: 2, retryAt: nil, now: now)
        #expect(second == .retry(after: 6))
        let honoursServer = LibraryInsightBatchPolicy.step(
            after: .busy, attempt: 1, retryAt: now.addingTimeInterval(9), now: now
        )
        #expect(honoursServer == .retry(after: 9))
        let exhausted = LibraryInsightBatchPolicy.step(after: .busy, attempt: 3, retryAt: nil, now: now)
        #expect(exhausted == .skip)
        let itemFailed = LibraryInsightBatchPolicy.step(after: .itemFailed, attempt: 1, retryAt: nil, now: now)
        #expect(itemFailed == .skip)
    }

    @Test func remainingIntrosTakesTheTightestLimit() {
        let free = LibraryInsightBuiltInAllowance(
            featureRequests: 4, featureLimit: 30,
            requests: 20, requestLimit: 300,
            credits: 9_000, creditLimit: 30_000
        )
        #expect(free.remainingIntros == 6)
        let monthly = LibraryInsightBuiltInAllowance(
            featureRequests: 0, featureLimit: 200,
            credits: 0, creditLimit: 1_500_000,
            periodFeatureRequests: 98, periodFeatureLimit: 100
        )
        #expect(monthly.remainingIntros == 2)
        let spent = LibraryInsightBuiltInAllowance(featureRequests: 31, featureLimit: 30)
        #expect(spent.remainingIntros == 0)
        #expect(LibraryInsightBuiltInAllowance().remainingIntros == nil)
    }
}

/// 电视上手写简介的本机备份:快照被系统清掉之后放得回来,旧的不会盖住后来的改动或删除。
struct LibraryInsightRecoveryTests {
    /// 一台设备的偏好设置;每次 `open()` 等于重新启动一次 App。
    private final class Device {
        let suite = "LibraryInsightRecoveryTests.\(UUID().uuidString)"
        let key = "recovery"
        let defaults: UserDefaults

        init() { defaults = UserDefaults(suiteName: suite)! }
        deinit { defaults.removePersistentDomain(forName: suite) }

        func open() -> LibraryInsightRecovery { LibraryInsightRecovery(defaults: defaults, domain: suite, key: key) }
        var storedBytes: Int { defaults.data(forKey: key)?.count ?? 0 }
    }

    private static let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func record(
        _ id: String, _ summary: String, at seconds: TimeInterval, edited: Bool = true, deleted: Bool = false
    ) -> LibraryInsightRecord {
        let date = Self.start.addingTimeInterval(seconds)
        return LibraryInsightRecord(
            id: id, kind: .album, albumTitle: "Paper Skies", artistName: "Paper Lantern", summary: summary,
            tags: summary.isEmpty ? [] : ["Folk"], isUserEdited: edited, updatedAt: date, deletedAt: deleted ? date : nil
        )
    }

    /// 快照按 ISO 8601 存,时间只到秒。
    private func throughSnapshot(_ records: [LibraryInsightRecord]) throws -> [LibraryInsightRecord] {
        let (encoder, decoder) = (JSONEncoder(), JSONDecoder())
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([LibraryInsightRecord].self, from: encoder.encode(records))
    }

    /// 压不动的文字,用来顶到压缩后的上限。
    private func noise(_ count: Int, seed: UInt64) -> String {
        var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        return String((0..<count).map { _ -> Character in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Character(UnicodeScalar(UInt8(33 + (state >> 33) % 94)))
        })
    }

    @Test func manualIntroductionComesBackAfterTheSnapshotIsPurged() {
        let device = Device()
        let mine = record("a", "Written on the TV", at: 10.5)
        var first = device.open()
        first.note(mine)

        var relaunched = device.open()
        #expect(relaunched.reconcile(with: []) == [mine])
        #expect(relaunched.reconcile(with: [mine]).isEmpty)
    }

    @Test func deletionsAndReplacementsAreNeverUndone() throws {
        let device = Device()
        var recovery = device.open()
        let deleted = record("deleted", "Old words", at: 10)
        let tombstone = record("deleted", "", at: 20, deleted: true)
        let replaced = record("replaced", "Old words", at: 10)
        let generated = record("replaced", "Generated later", at: 20, edited: false)
        for value in [deleted, replaced, tombstone, generated] { recovery.note(value) }
        // 迟到的旧版本不能把新版本换掉。
        recovery.note(deleted)
        recovery.note(replaced)

        var relaunched = device.open()
        #expect(relaunched.reconcile(with: []) == [tombstone, generated])
        #expect(relaunched.reconcile(with: try throughSnapshot([deleted, replaced])) == [tombstone, generated])
    }

    @Test func onlyHandwrittenIntroductionsStartBeingKept() {
        let device = Device()
        var recovery = device.open()
        let generated = record("ai", "Generated", at: 10, edited: false)
        recovery.note(generated)
        #expect(recovery.reconcile(with: [generated]).isEmpty)
        #expect(recovery.records.isEmpty)
        #expect(device.storedBytes == 0)
    }

    @Test func introductionsFromBeforeTheUpdateAreAdopted() throws {
        let device = Device()
        let library = try throughSnapshot([
            record("legacy", "Written in an older version", at: 10), record("ai", "Generated", at: 10, edited: false),
            record("gone", "", at: 12, deleted: true)
        ])
        var recovery = device.open()
        #expect(recovery.reconcile(with: library).isEmpty)

        var relaunched = device.open()
        #expect(relaunched.reconcile(with: []).map(\.id) == ["gone", "legacy"])
    }

    @Test func snapshotSecondsAreNotMistakenForAnotherVersion() throws {
        let device = Device()
        var recovery = device.open()
        let values = [record("a", "Same words", at: 10.75), record("b", "", at: 11.25, deleted: true)]
        for value in values { recovery.note(value) }
        #expect(recovery.reconcile(with: try throughSnapshot(values)).isEmpty)
        #expect(recovery.records == values)
        // 同一秒里又改了一次,而快照还停在前一次:以后一次为准。
        let again = record("a", "Changed in the same second", at: 10.9)
        recovery.note(again)
        #expect(recovery.reconcile(with: try throughSnapshot(values)) == [again])
    }

    @Test func newerVersionFromAnotherDeviceReplacesTheKeptOne() throws {
        let device = Device()
        var recovery = device.open()
        recovery.note(record("edited", "TV words", at: 10))
        recovery.note(record("removed", "TV words", at: 10))
        let synced = try throughSnapshot([
            record("edited", "Phone words", at: 30), record("removed", "", at: 30, deleted: true)
        ])
        #expect(recovery.reconcile(with: synced).isEmpty)

        var relaunched = device.open()
        #expect(relaunched.reconcile(with: []) == synced)
    }

    @Test func automaticTextFromElsewhereDoesNotReplaceTheKeptWords() {
        let device = Device()
        var recovery = device.open()
        let mine = record("mine", "TV words", at: 10)
        let gone = record("gone", "", at: 10, deleted: true)
        recovery.note(mine)
        recovery.note(gone)
        let restored = recovery.reconcile(with: [
            record("mine", "Generated on the phone", at: 50, edited: false),
            record("gone", "Imported on the phone", at: 50, edited: false)
        ])
        #expect(restored.map(\.summary) == ["", "TV words"])
        #expect(restored.map(\.isDeleted) == [true, false])
        #expect(restored.allSatisfy { $0.updatedAt > Self.start.addingTimeInterval(50) })
    }

    @Test func cloudDeliveriesAreStoredTogetherAndRankBelowThisDevicesEdits() {
        let device = Device()
        var recovery = device.open()
        recovery.note(record("phone", "Phone words", at: 10), isLocal: false)
        #expect(device.storedBytes == 0)
        recovery.flush()
        #expect(device.open().records.map(\.id) == ["phone"])
        #expect(!device.open().isLocal("phone"))
        recovery.note(record("phone", "Edited on the TV", at: 20))
        #expect(device.open().isLocal("phone"))
    }

    @Test func countLimitKeepsThisDevicesEditsThenTheNewest() {
        let device = Device()
        var recovery = device.open()
        let mine = record("tv", "Only on this TV", at: 0)
        recovery.note(mine)
        let synced = (1...300).map { record("phone-\($0)", "Phone words \($0)", at: Double($0)) }
        #expect(recovery.reconcile(with: synced + [mine]).isEmpty)

        let kept = device.open().records
        #expect(kept.count == LibraryInsightRecovery.maximumEntries)
        #expect(kept.contains(mine))
        #expect(kept.contains(synced[299]))
        #expect(!kept.contains(synced[0]))
    }

    @Test func storedCopyStaysWithinItsBudgetAndKeepsTheNewest() {
        let device = Device()
        let library = (1...80).map { record("\($0)", noise(4_000, seed: UInt64($0)), at: Double($0)) }
        var recovery = device.open()
        #expect(recovery.reconcile(with: library).isEmpty)

        let kept = device.open().records
        #expect(device.storedBytes <= LibraryInsightRecovery.maximumStoredBytes)
        #expect(device.storedBytes > LibraryInsightRecovery.maximumStoredBytes / 2)
        #expect(Set(kept.map(\.id)) == Set(library.suffix(kept.count).map(\.id)))
        #expect(recovery.records == kept)

        // 放不下的旧内容以后不再重试;更新的手写简介照样收进来。
        let stored = device.defaults.data(forKey: device.key)
        var relaunched = device.open()
        #expect(relaunched.reconcile(with: library).isEmpty)
        #expect(device.defaults.data(forKey: device.key) == stored)
        let latest = record("latest", "Newest words", at: 500)
        #expect(relaunched.reconcile(with: library + [latest]).isEmpty)
        #expect(device.open().records.contains(latest))
        #expect(device.storedBytes <= LibraryInsightRecovery.maximumStoredBytes)
    }

    @Test func otherSettingsAreCountedBeforeWriting() throws {
        let device = Device()
        let limit = LibraryInsightRecovery.maximumDefaultsBytes
        let old = record("a", "Old words", at: 10)
        var recovery = device.open()
        recovery.note(old)
        #expect(device.storedBytes > 0)

        // 剩得不多:只用剩下的那点。
        device.defaults.set(Data(repeating: 7, count: limit - 20_000), forKey: "other")
        let newer = (1...40).map { record("n\($0)", noise(2_000, seed: UInt64($0)), at: Double(20 + $0)) }
        #expect(recovery.reconcile(with: [old] + newer).isEmpty)
        let domain = try #require(device.defaults.persistentDomain(forName: device.suite))
        let total = try PropertyListSerialization.data(fromPropertyList: domain, format: .binary, options: 0).count
        #expect(device.storedBytes > 0)
        #expect(total <= limit + 1_024)
        #expect(recovery.records.contains(old))
        #expect(recovery.records.contains { $0.id == "n40" })
        #expect(!recovery.records.contains { $0.id == "n1" })

        // 一点不剩:宁可不留,也不能留着删除之前的旧内容。
        device.defaults.set(Data(repeating: 7, count: limit + 1), forKey: "other")
        recovery.note(record("a", "", at: 100, deleted: true))
        var relaunched = device.open()
        #expect(device.storedBytes == 0)
        #expect(relaunched.reconcile(with: []).isEmpty)
    }

    @Test func oversizedOrDamagedCopiesNeverBringBackOldWords() {
        let device = Device()
        var recovery = device.open()
        recovery.note(record("a", "Old words", at: 10))
        recovery.note(record("a", String(repeating: "x", count: LibraryInsightRecovery.maximumRecordBytes), at: 20))
        #expect(device.open().records.isEmpty)

        device.defaults.set(Data("not a recovery copy".utf8), forKey: device.key)
        var damaged = device.open()
        #expect(damaged.reconcile(with: []).isEmpty)
        let fresh = record("b", "New words", at: 30)
        damaged.note(fresh)
        #expect(device.open().records == [fresh])
    }
}

/// 手写简介经 iCloud 在几台设备之间来回。这里用内存里的「云端」走和 `CloudKitSyncService` 一样的判断。
struct LibraryInsightSyncTests {
    private final class Cloud { var records: [String: LibraryInsightRecord] = [:] }

    private final class Device {
        var library: [String: LibraryInsightRecord] = [:]
        var ledger = LibraryInsightSyncLedger()
        /// 本机记着 iCloud 上有的记录(旧版本没认出内容,也会记下)。
        var seenIDs: Set<String> = []
        var isOnline = true
        private(set) var uploaded: [String] = []
        let cloud: Cloud

        init(_ cloud: Cloud) { self.cloud = cloud }

        func save(_ record: LibraryInsightRecord) {
            guard let existing = library[record.id] else { library[record.id] = record; return }
            if LibraryInsightEditing.winner(existing, record) == record { library[record.id] = record }
        }

        func receive(_ remote: LibraryInsightRecord) {
            let local = library[remote.id]
            let kept = LibraryInsightEditing.mergingCloud(
                remote, into: local, knowsRemote: ledger.holds(remote),
                localIsUnsent: local.map { ledger.isUnsent($0) } ?? false
            )
            save(kept)
            #expect(library[remote.id] == kept)
            ledger.note(remote)
        }

        func sync() {
            guard isOnline else { return }
            for (id, remote) in cloud.records.sorted(by: { $0.key < $1.key }) {
                seenIDs.insert(id)
                receive(remote)
            }
            uploaded = ledger.plan(library: Array(library.values), cloudIDs: seenIDs).uploads
            for id in uploaded {
                cloud.records[id] = library[id]
                ledger.note(library[id]!)
            }
        }

        /// 落盘再打开:时间只剩到秒。
        func relaunch() throws {
            let (encoder, decoder) = (JSONEncoder(), JSONDecoder())
            encoder.dateEncodingStrategy = .iso8601
            decoder.dateDecodingStrategy = .iso8601
            library = try decoder.decode([String: LibraryInsightRecord].self, from: encoder.encode(library))
            ledger = try JSONDecoder().decode(LibraryInsightSyncLedger.self, from: JSONEncoder().encode(ledger))
        }
    }

    private static let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func record(
        _ summary: String, at seconds: TimeInterval, id: String = "album-1", edited: Bool = true, deleted: Bool = false
    ) -> LibraryInsightRecord {
        let date = Self.start.addingTimeInterval(seconds)
        return LibraryInsightRecord(
            id: id, kind: .album, albumTitle: "Paper Skies", artistName: "Paper Lantern", summary: summary, tags: [],
            isUserEdited: edited, updatedAt: date, deletedAt: deleted ? date : nil
        )
    }

    private func settle(_ devices: Device...) {
        for _ in 0..<3 { devices.forEach { $0.sync() } }
        for device in devices { #expect(device.uploaded.isEmpty, "nothing is left to send once everyone agrees") }
    }

    @Test func anEditOnAnyDeviceReachesTheOthers() throws {
        let cloud = Cloud()
        let (tv, phone, mac) = (Device(cloud), Device(cloud), Device(cloud))
        for (index, writer) in [tv, phone, mac].enumerated() {
            writer.save(record("Words \(index)", at: Double(index) * 10 + 0.4, id: "album-\(index)"))
        }
        settle(tv, phone, mac)
        for device in [tv, phone, mac] { #expect(device.library == cloud.records) }
        #expect(cloud.records.count == 3)
        for device in [tv, phone, mac] { try device.relaunch() }
        settle(tv, phone, mac)
        #expect(tv.uploaded.isEmpty)
    }

    @Test func onlyHandwrittenAndDeletedIntroductionsFromBeforeTheUpdateAreSent() {
        let tv = Device(Cloud())
        tv.save(record("Written long ago", at: 1, id: "mine"))
        tv.save(record("", at: 1, id: "gone", deleted: true))
        tv.save(record("Generated", at: 1, id: "ai", edited: false))
        tv.sync()
        #expect(tv.uploaded == ["gone", "mine"])
        #expect(tv.cloud.records["ai"] == nil)
    }

    @Test func offlineEditsStayOwedUntilTheyAreConfirmed() throws {
        let cloud = Cloud()
        let (tv, phone) = (Device(cloud), Device(cloud))
        tv.isOnline = false
        tv.save(record("Written offline", at: 10.6))
        tv.sync()
        try tv.relaunch()
        #expect(tv.ledger.plan(library: Array(tv.library.values), cloudIDs: []).uploads == ["album-1"])
        tv.isOnline = true
        settle(tv, phone)
        #expect(phone.library["album-1"]?.summary == "Written offline")
    }

    @Test func aPurgedOrRolledBackLibraryIsRefilledAndNeverTreatedAsADeletion() {
        let cloud = Cloud()
        let (tv, phone) = (Device(cloud), Device(cloud))
        let first = record("First words", at: 10)
        tv.save(first)
        settle(tv, phone)
        tv.save(record("Second words", at: 20))
        settle(tv, phone)

        // 只有曲库没了,账本还在:按名单取回,不传也不删。
        tv.library = [:]
        var plan = tv.ledger.plan(library: [], cloudIDs: tv.seenIDs)
        #expect(plan.uploads.isEmpty)
        #expect(plan.fetches == ["album-1"])
        // 退回旧快照:取新的,不把旧的传上去。
        tv.library = ["album-1": first]
        plan = tv.ledger.plan(library: [first], cloudIDs: tv.seenIDs)
        #expect(plan.uploads.isEmpty)
        #expect(plan.fetches == ["album-1"])
        settle(tv, phone)
        #expect(tv.library["album-1"]?.summary == "Second words")
        // 整个 Caches 都没了。
        (tv.library, tv.ledger, tv.seenIDs) = ([:], LibraryInsightSyncLedger(), [])
        settle(tv, phone)
        #expect(tv.library["album-1"]?.summary == "Second words")
        #expect(cloud.records["album-1"]?.summary == "Second words")
    }

    @Test func deletionsReachEveryDeviceAndOldCopiesDoNotReviveThem() {
        let cloud = Cloud()
        let (tv, phone, late) = (Device(cloud), Device(cloud), Device(cloud))
        let words = record("Short lived", at: 10)
        tv.save(words)
        settle(tv, phone)
        phone.save(LibraryInsightEditing.tombstone(of: words, now: Self.start.addingTimeInterval(20)))
        // 一台很久没开的设备还留着旧的,另一台没见过删除、刚自动导入了一份。
        late.save(words)
        let importer = Device(cloud)
        settle(phone, tv)
        importer.save(record("Imported from the server", at: 90, edited: false))
        settle(phone, tv, late, importer)
        for device in [tv, phone, late, importer] { #expect(device.library["album-1"]?.isDeleted == true) }
        // 知道删了之后再写,才算数。
        importer.save(record("Written again", at: 200))
        settle(importer, tv, phone, late)
        #expect(late.library["album-1"]?.summary == "Written again")
    }

    @Test func automaticTextNeverWinsOverWordsItHadNotSeen() {
        let cloud = Cloud()
        let (tv, phone) = (Device(cloud), Device(cloud))
        tv.save(record("Written on the TV", at: 10))
        phone.save(record("Generated later", at: 500, edited: false))
        settle(tv, phone)
        for device in [tv, phone] { #expect(device.library["album-1"]?.summary == "Written on the TV") }
        // 用户在手机上看着这段文字点了重新生成:照他的意思换掉。
        phone.save(record("Generated on purpose", at: 900, edited: false))
        settle(phone, tv)
        for device in [tv, phone] { #expect(device.library["album-1"]?.summary == "Generated on purpose") }
        // 退回旧快照的设备不会把换掉之前的又带回来。
        tv.library["album-1"] = record("Written on the TV", at: 10)
        settle(tv, phone)
        #expect(cloud.records["album-1"]?.summary == "Generated on purpose")
    }

    @Test func twoOfflineEditsSettleOnTheLaterOne() {
        let cloud = Cloud()
        let (tv, mac) = (Device(cloud), Device(cloud))
        tv.save(record("Earlier", at: 10))
        mac.save(record("Later", at: 40))
        settle(tv, mac)
        for device in [tv, mac] { #expect(device.library["album-1"]?.summary == "Later") }
    }

    @Test func recordsAnOlderVersionSkippedAreReadBeforeAnythingIsSent() {
        let cloud = Cloud()
        let (tv, phone) = (Device(cloud), Device(cloud))
        tv.save(record("Written on the TV", at: 10))
        tv.sync()
        // 旧版本只记下了有这条记录;升级后本机也有一份自己的。
        phone.seenIDs = ["album-1"]
        phone.save(record("Written on the phone", at: 5))
        let plan = phone.ledger.plan(library: Array(phone.library.values), cloudIDs: phone.seenIDs)
        #expect(plan.uploads.isEmpty)
        #expect(plan.fetches == ["album-1"])
        settle(phone, tv)
        #expect(phone.library["album-1"]?.summary == "Written on the TV")
    }

    @Test func anotherSnapshotsAutomaticTextLeavesHandwrittenAndDeletedOnesAlone() {
        let merged = LibraryInsightEditing.merged(
            [record("Mine", at: 1, id: "a"), record("", at: 1, id: "b", deleted: true), record("Old AI", at: 1, id: "c", edited: false)],
            [record("AI", at: 9, id: "a", edited: false), record("AI", at: 9, id: "b", edited: false),
             record("New AI", at: 9, id: "c", edited: false)]
        )
        #expect(merged.map(\.summary) == ["Mine", "", "New AI"])
        #expect(LibraryInsightEditing.merged([record("Mine", at: 1)], [record("", at: 9, deleted: true)])[0].isDeleted)
    }

    @Test func cloudRecordsRoundTripAndOlderVersionsCannotMistakeThem() throws {
        let original = record("Full text\n\nSecond paragraph", at: 10.25)
        let key = try #require(LibraryInsightCloudRecord.key(for: original.id))
        let payload = try #require(LibraryInsightCloudRecord.payload(for: original))
        #expect(LibraryInsightCloudRecord.record(from: payload, key: key) == original)
        #expect(LibraryInsightCloudRecord.record(from: payload, key: LibraryInsightCloudRecord.prefix + "album-2") == nil)
        #expect(LibraryInsightCloudRecord.record(from: Data("{}".utf8), key: key) == nil)
        #expect(LibraryInsightCloudRecord.id(fromKey: "album:1") == nil)
        #expect(LibraryInsightCloudRecord.key(for: "专辑") == nil)
        // 旧版本按评分评论解这类记录,缺 `subject` 就解不开、略过。
        let fields = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect(fields["subject"] == nil)
        let huge = record(String(repeating: "x", count: LibraryInsightCloudRecord.maximumPayloadBytes), at: 1)
        #expect(LibraryInsightCloudRecord.payload(for: huge) == nil)
    }
}
