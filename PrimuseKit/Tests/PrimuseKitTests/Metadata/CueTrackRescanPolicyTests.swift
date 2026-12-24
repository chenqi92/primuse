import Foundation
import Testing
@testable import PrimuseKit

@Suite("CUE track rescan policy")
struct CueTrackRescanPolicyTests {
    private static func track(
        _ number: Int, id: String? = nil, start: TimeInterval? = nil, sheet: String = "/Sample/Sample.cue", numbered: Int? = nil
    ) -> Song {
        Song(id: id ?? "track-\(number)", title: "Sample Track \(number)", albumTitle: "Sample Album", artistName: "Sample Band",
             albumArtistName: "Sample Band", trackNumber: numbered ?? number, duration: number == 8 ? 0 : 200, fileFormat: .wav,
             filePath: "/Sample/Sample.wav", sourceID: "source", fileSize: 280_955_852,
             lastModified: Date(timeIntervalSince1970: 1_700_000_000), dateAdded: Date(timeIntervalSince1970: 1_700_000_500),
             cueSheetPath: sheet, cueStartTime: start ?? Double(number - 1) * 200, cueEndTime: number == 8 ? nil : Double(number) * 200)
    }

    private static let sheet: [Song] = (1...8).map { CueTrackRescanPolicyTests.track($0) }

    /// 曲库里的轨号被改过(手动编辑、刮削按另一个版本写的):按切点认,八轨还是八轨,各是各的行。
    @Test("Renumbered rows keep one row per track")
    func renumberedRowsStayApart() {
        let renumberings: [(String, (Int) -> Int)] = [
            ("shifted up", { $0 + 1 }), ("shifted down", { $0 - 1 }), ("reversed", { 9 - $0 }),
            ("swapped by a scrape", { $0 == 5 ? 8 : $0 == 8 ? 3 : $0 }), ("all the same", { _ in 1 }),
        ]
        for (label, renumbered) in renumberings {
            let stored = (1...8).map { Self.track($0, numbered: renumbered($0)) }
            let rows = CueTrackRescanPolicy.storedRows(for: Self.sheet, among: stored.reversed())
            #expect(rows.compactMap { $0?.id } == Self.sheet.map(\.id), "\(label)")
        }
    }

    @Test("A renamed or recut sheet keeps its rows and a new track gets none")
    func renamedAndRecutSheets() {
        let renamed = (1...8).map { Self.track($0, id: "new-\($0)", sheet: "/Sample/Renamed.cue") }
        #expect(CueTrackRescanPolicy.storedRows(for: renamed, among: Self.sheet).compactMap { $0?.id } == Self.sheet.map(\.id))

        // 切点整体挪了一点:ID 照轨号算,还是原来那几行。
        let recut = (1...8).map { Self.track($0, start: Double($0 - 1) * 200 + ($0 == 1 ? 0 : 0.5)) }
        #expect(CueTrackRescanPolicy.storedRows(for: recut, among: Self.sheet).compactMap { $0?.id } == Self.sheet.map(\.id))

        // 曲库里只有前七轨:第八轨是新的,不去占别的行。
        let rows = CueTrackRescanPolicy.storedRows(for: Self.sheet, among: Array(Self.sheet.prefix(7)))
        #expect(rows.prefix(7).allSatisfy { $0 != nil })
        #expect(rows[7] == nil)
        // 一行只给一轨。
        let twins = [Self.track(3, id: "a", start: 10), Self.track(3, id: "b", start: 20)]
        #expect(CueTrackRescanPolicy.storedRows(for: twins, among: [Self.track(3)]).compactMap { $0 }.count <= 1)
    }

    private static let firstSevenIDs: [String?] = (1...7).map { "track-\($0)" }

    /// 旧版本重扫过轨号改过的专辑之后留在曲库里的样子:每一行挪到了隔壁那一轨的切点上,改过的轨号和标题还是原来的,
    /// 最后一轨没有了,第一行在扫描索引里还记了两次。
    private static func displaced(titled title: (Int) -> String = { "Sample Track \($0)" }) -> [Song] {
        let rows = (1...7).map { number -> Song in
            var row = track(number + 1, id: "track-\(number)")
            row.title = title(number)
            row.userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_000_100)
            return row
        }
        return [rows[0]] + rows
    }

    @Test("Rows the old version moved to a neighbouring cut go back to the track they were made for")
    func displacedRowsAreRecovered() {
        let rows = CueTrackRescanPolicy.storedRows(for: Self.sheet, among: Self.displaced())
        #expect(rows.map { $0?.id } == Self.firstSevenIDs + [nil])
        #expect(rows.compactMap { $0?.title } == Self.sheet.prefix(7).map(\.title))
        // 认回来以后再扫,还是这几行,切点也对上了。
        var healed: [Song] = []
        for (row, track) in zip(rows, Self.sheet) {
            healed.append(row.map { CueTrackRescanPolicy.replacement(existing: $0, rebuilt: track) } ?? track)
        }
        #expect(healed.map(\.cueStartTime) == Self.sheet.map(\.cueStartTime))
        #expect(CueTrackRescanPolicy.storedRows(for: Self.sheet, among: healed).compactMap { $0?.id } == Self.sheet.map(\.id))
    }

    @Test("A title that says nothing about the track leaves the row where its audio is")
    func displacedRowsNeedATellingTitle() {
        // 用户后来照着听到的把标题改对了:行留在它的切点上,缺的是第一轨。
        let corrected = Self.displaced { "My Sample \($0 + 1)" }
        #expect(CueTrackRescanPolicy.storedRows(for: Self.sheet, among: corrected).map { $0?.id } == [nil] + Self.firstSevenIDs)

        // 标题只有编号、最前面补了一轨:原来的第一轨现在是第二轨。没改过标签的行跟着切点走,不跟着「第几轨」。
        let beforeTheInsertion = (1...7).map { Self.track($0, start: Double($0) * 200) }
        let rows = CueTrackRescanPolicy.storedRows(for: Self.sheet, among: beforeTheInsertion)
        #expect(rows.map { $0?.id } == [nil] + Self.firstSevenIDs)

        // 标题真有名字时,切点整个改过的表也按名字认,没改过标签的也一样。
        func named(_ number: Int, start: TimeInterval) -> Song {
            var song = Self.track(number, start: start)
            song.title = ["Harbor", "Cedar", "Lantern"][number - 1]
            return song
        }
        let recut = [named(1, start: 0), named(2, start: 200), named(3, start: 300)]
        let stored = [named(1, start: 0), named(2, start: 100), named(3, start: 200)]
        #expect(CueTrackRescanPolicy.storedRows(for: recut, among: stored).compactMap { $0?.title } == ["Harbor", "Cedar", "Lantern"])
    }

    private struct SheetTrack: ScannedCueTrack {
        let cuePath: String
        var cueName: String { (cuePath as NSString).lastPathComponent }
        let usedFallback = false
        let track: CueTrack
    }

    @Test("A second sheet with the same cuts does not double an album whose own sheet could not be read")
    func sameCutsAreNotAddedTwice() {
        func readable(_ path: String, starts: [TimeInterval]) -> [SheetTrack] {
            starts.enumerated().map { offset, start in
                let end = offset + 1 < starts.count ? starts[offset + 1] : nil
                return SheetTrack(cuePath: path, track: CueTrack(number: offset + 1, type: "AUDIO", startTime: start, endTime: end))
            }
        }
        // 曲库里最后一轨的终点已经填上整轨的总长。
        let kept = (1...8).map { number -> Song in
            var song = Self.track(number)
            song.cueEndTime = number < 8 ? Double(number) * 200 : 1_592.72
            return song
        }
        let twin = readable("/Sample/Disc.utf8.cue", starts: (0..<8).map { Double($0) * 200 })
        #expect(CueSheet.tracks(twin, notCutBy: kept).isEmpty)
        #expect(CueSheet.tracks(twin, notCutBy: Array(kept.prefix(7))).map(\.track.number) == [8], "only what the library lacks is added")
        #expect(CueSheet.tracks(twin, notCutBy: []).count == 8)

        // 切法不同的表照样全要,起点碰巧相同的也不去掉;只有一轨的整张表不占别的表的第一轨。
        let medley = readable("/Sample/Medley.cue", starts: [0, 600, 1_200])
        #expect(CueSheet.tracks(medley, notCutBy: kept).count == 3)
        #expect(CueSheet.tracks(twin + medley, notCutBy: kept).map(\.cuePath) == medley.map(\.cuePath))
        var whole = Self.track(1)
        whole.cueEndTime = nil
        #expect(CueSheet.tracks(twin, notCutBy: [whole]).count == 8)
    }

    @Test("Disc image tracks share a start time and are told apart by their own number")
    func discImageTracks() {
        func disc(_ number: Int, id: String) -> Song {
            Song(id: id, title: "Sample \(number)", fileFormat: .sacdISO, filePath: "/Sample.iso", sourceID: "source",
                 cueSheetPath: "/Sample.iso", cueStartTime: 0, sacdTrackNumber: number)
        }
        let stored = (1...3).map { disc($0, id: "stored-\($0)") }
        let rows = CueTrackRescanPolicy.storedRows(for: (1...3).map { disc($0, id: "new-\($0)") }, among: stored.reversed())
        #expect(rows.compactMap { $0?.id } == stored.map(\.id))
    }

    /// 一个文件夹里两张盘、三份表。
    @Test("Only tracks cut by an unread sheet are kept, unless their sheet may just have been renamed")
    func unreadSheetsKeepTheirOwnTracks() {
        func track(_ disc: String, sheet: String) -> Song {
            Song(id: disc, title: "Sample", fileFormat: .wav, filePath: "/Discs/\(disc).wav", sourceID: "source",
                 cueSheetPath: "/Discs/\(sheet).cue", cueStartTime: 0)
        }
        func kept(_ song: Song, _ sheets: UnreadCueSheets, at path: String? = nil) -> String? {
            sheets.sheetToKeep(for: song, imagePath: path ?? song.filePath)
        }
        let one = track("One", sheet: "One"), two = track("Two", sheet: "Two")
        // 第三份表的内容一直解析不了:第一张盘的表删掉了就并回一首,第二张不受影响。
        let broken = UnreadCueSheets(broken: ["/Discs/Old.cue"], listed: ["/Discs/Old.cue", "/Discs/Two.cue"])
        #expect(kept(one, broken) == nil)
        #expect(kept(two, broken) == nil)
        // 第二张盘自己的表没读出来。
        let unread = UnreadCueSheets(unread: ["/Discs/Two.cue"], listed: ["/Discs/One.cue", "/Discs/Two.cue"])
        #expect(kept(two, unread) == "/Discs/Two.cue")
        #expect(kept(one, unread) == nil, "a sheet that was read and no longer cuts this disc is believed")
        #expect(unread.unreadSheet(cutting: one, imagePath: one.filePath) == nil)
        // 第一张盘的表不在了,又有一份没读到内容:可能只是改了名,读到之前先留着。
        let renamed = UnreadCueSheets(unread: ["/Discs/One (fixed).cue"], listed: ["/Discs/One (fixed).cue", "/Discs/Two.cue"])
        #expect(kept(one, renamed) == "/Discs/One.cue")
        #expect(kept(two, renamed) == nil)
        #expect(renamed.unreadSheet(cutting: one, imagePath: one.filePath) == nil, "a readable sheet that cuts the disc wins")
        // 整个文件夹挪过位置:按文件名认,并跟上新路径。
        let moved = UnreadCueSheets(broken: ["/Moved/One.cue"], listed: ["/Moved/One.cue"])
        #expect(kept(one, moved, at: "/Moved/One.wav") == "/Moved/One.cue")
        #expect(kept(two, moved, at: "/Moved/Two.wav") == nil)
        #expect(UnreadCueSheets(listed: ["/Discs/One.cue"]).isEmpty)
    }

    /// 表里没写专辑:旧版本重扫后前七轨退回没有专辑,只有重读过的最后一轨有,一张盘分在两处。
    @Test("Tracks of one sheet share the album its image was tagged with")
    func imageTagsAreShared() {
        let rebuilt = Self.sheet.map { song in
            var bare = song
            bare.albumTitle = nil
            bare.albumArtistName = nil
            bare.artistName = nil
            return bare
        }
        func shared(_ stored: [Song], in tracks: [Song]) -> [Song] {
            var incoming = tracks
            let rows: [Song?] = tracks.indices.map { $0 < stored.count ? stored[$0] : nil }
            CueTrackRescanPolicy.shareImageTags(in: &incoming, stored: rows)
            return incoming
        }
        var tagged = rebuilt[7]
        tagged.albumTitle = "Tagged Album"
        tagged.albumArtistName = "Tagged Band"
        let unread = Array(rebuilt.prefix(7))
        let split = unread + [tagged]
        let joined = shared(split, in: rebuilt)
        #expect(joined.compactMap(\.albumTitle) == Array(repeating: "Tagged Album", count: 8))
        #expect(joined.compactMap(\.albumArtistName) == Array(repeating: "Tagged Band", count: 8))
        #expect(!CueTrackRescanPolicy.keepsStoredRow(existing: rebuilt[0], rebuilt: joined[0]))
        #expect(CueTrackRescanPolicy.keepsStoredRow(existing: tagged, rebuilt: joined[7]))
        // 新找到的一轨(曲库里还没有它的行)直接归进已经读过的那张专辑。
        #expect(shared(Array(repeating: tagged, count: 7), in: rebuilt)[7].albumTitle == "Tagged Album")

        // 整轨换过、用户自己改的、几轨说法不一的都不拿来补。
        var replaced = tagged
        replaced.fileSize = 1_000
        var edited = tagged
        edited.userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_000_900)
        var other = tagged
        other.albumTitle = "Other Album"
        let disagreeing: [Song] = [other] + Array(unread.dropFirst()) + [tagged]
        for stored in [unread + [replaced], unread + [edited], disagreeing] {
            #expect(shared(stored, in: rebuilt).compactMap(\.albumTitle).isEmpty)
        }
        // 表里写了的以表为准。
        #expect(shared(split, in: Self.sheet).compactMap(\.albumTitle) == Array(repeating: "Sample Album", count: 8))
    }

    @Test("Only a replaced image, a moved cut or changed sheet text replaces a stored row")
    func storedRowSurvivesTagsAndEdits() {
        var rebuilt = Self.track(8)
        rebuilt.artistName = nil
        rebuilt.albumArtistName = nil
        rebuilt.albumTitle = nil
        // CUE 没写的这几项是读标签补上的;最后一轨的时长也是读出来的。
        var stored = Self.track(8)
        stored.duration = 202.72
        #expect(CueTrackRescanPolicy.keepsStoredRow(existing: stored, rebuilt: rebuilt))

        var edited = stored
        edited.title = "My Own Title"
        edited.trackNumber = 18
        edited.userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_000_900)
        #expect(CueTrackRescanPolicy.keepsStoredRow(existing: edited, rebuilt: rebuilt))

        var retitled = rebuilt
        retitled.title = "Sample Track 8 (Live)"
        #expect(!CueTrackRescanPolicy.keepsStoredRow(existing: stored, rebuilt: retitled))
        // 只改了字:换成新的一行,时长和入库时间留着。
        let replacement = CueTrackRescanPolicy.replacement(existing: stored, rebuilt: retitled)
        #expect(replacement.title == "Sample Track 8 (Live)")
        #expect(replacement.duration == 202.72)
        #expect(replacement.dateAdded == stored.dateAdded)

        var recut = rebuilt
        recut.cueStartTime = 1_410
        #expect(!CueTrackRescanPolicy.keepsStoredRow(existing: stored, rebuilt: recut))
        #expect(CueTrackRescanPolicy.replacement(existing: stored, rebuilt: recut).duration == 0)
        var replaced = rebuilt
        replaced.fileSize = 1_000
        #expect(!CueTrackRescanPolicy.keepsStoredRow(existing: stored, rebuilt: replaced))
        #expect(CueTrackRescanPolicy.replacement(existing: stored, rebuilt: replaced).duration == 0)
    }
}
