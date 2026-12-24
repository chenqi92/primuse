import Foundation
import Testing
@testable import PrimuseKit

/// Stands in for `ApplicationMusicPlayer`: it takes a queue, renumbers the
/// entries while it resolves them, moves on by itself, and says as little
/// about an entry as the real one does.
private struct SystemPlayer {
    private struct Slot {
        let song: AppleMusicTrackIdentity
        var id: String
        var title: String
        var subtitle: String?
    }

    /// Catalog songs come with a song behind the entry, media-library files do not.
    var namesSongs = false
    /// Between two songs MusicKit can name no current entry at all.
    var namesCurrentEntry = true
    private var slots: [Slot] = []
    private var current = 0
    private(set) var renumberings = 0
    /// What the list still holds while it is behind the current entry.
    private var oldIDs: [String]?
    private var waitsForList = 0

    /// Installs `songs` and starts at `row`. Songs in `leavingOut` are not playable here.
    init(songs: [AppleMusicTrackIdentity], startingAt row: Int, leavingOut: Set<String> = []) {
        slots = songs.map { Slot(song: $0, id: UUID().uuidString, title: $0.title, subtitle: $0.artist) }
        current = songs[..<row].filter { !leavingOut.contains($0.itemID) }.count
        slots.removeAll { leavingOut.contains($0.song.itemID) }
    }

    var ids: [String] { oldIDs ?? slots.map(\.id) }
    var currentID: String? { namesCurrentEntry ? slots[current].id : nil }
    var currentEntry: AppleMusicQueueFollower.Entry? { namesCurrentEntry ? entry(current) : nil }
    var audible: AppleMusicTrackIdentity { slots[current].song }
    var position: Int { current }

    func entry(_ index: Int) -> AppleMusicQueueFollower.Entry {
        let slot = slots[index]
        return .init(id: slot.id, song: namesSongs ? slot.song : nil, title: slot.title, subtitle: slot.subtitle)
    }

    /// Resolving gives every entry a new identifier.
    mutating func renumber() {
        renumberings += 1
        for index in slots.indices { slots[index].id = "\(renumberings)-\(index)" }
    }

    /// Gets ready to play. The current entry is resolved at once, the list `waits` moments later.
    mutating func prepare(atFirstCopy: Bool = false, listedAfter waits: Int = 0) {
        let before = ids
        if atFirstCopy { current = firstCopy(of: audible) }
        renumber()
        oldIDs = waits > 0 ? before : nil
        waitsForList = waits
    }

    mutating func wait() {
        waitsForList -= 1
        if waitsForList <= 0 { oldIDs = nil }
    }

    /// An entry of the old list only names its song, and the first copy of it plays.
    mutating func select(_ id: String) {
        if let index = oldIDs?.firstIndex(of: id) {
            current = firstCopy(of: slots[index].song)
        } else if let index = slots.firstIndex(where: { $0.id == id }) {
            current = index
        }
    }

    private func firstCopy(of song: AppleMusicTrackIdentity) -> Int {
        slots.firstIndex { $0.song == song } ?? current
    }

    mutating func call(_ index: Int, _ title: String, by subtitle: String? = nil) {
        slots[index].title = title
        slots[index].subtitle = subtitle
    }

    mutating func shareIdentifiers() {
        for index in slots.indices { slots[index].id = "entry" }
    }

    mutating func skip(_ steps: Int = 1) { current += steps }

    /// From here on only the playing entry and what follows it are listed.
    mutating func dropHistory() {
        slots.removeFirst(current)
        current = 0
    }

    mutating func shuffleNatively(startingWith index: Int) {
        let playing = slots.remove(at: index)
        slots = [playing] + slots.reversed()
        current = 0
    }
    mutating func play(_ song: AppleMusicTrackIdentity) {
        slots[current] = Slot(song: song, id: UUID().uuidString, title: song.title, subtitle: song.artist)
    }
}

/// Primuse's half of a poll: its queue, the row it is on and the song it shows.
private struct Screen {
    let queue: [(id: UUID, song: AppleMusicTrackIdentity)]
    var follower: AppleMusicQueueFollower
    private(set) var index: Int
    private(set) var title: String
    private(set) var entryReads = 0

    /// `order` is the playing order handed to the system; `row` counts in it.
    init(
        _ queue: [AppleMusicTrackIdentity], order: [Int]? = nil, startingAt row: Int, player: inout SystemPlayer,
        isPrepared: Bool = true
    ) throws {
        let queue = queue.map { (id: UUID(), song: $0) }
        let order = order ?? Array(queue.indices)
        self.queue = queue
        follower = try #require(AppleMusicQueueFollower(
            songs: order.map { queue[$0].song }, entryIDs: order.map { queue[$0].id },
            nativeEntryIDs: player.ids.count == order.count ? player.ids : [], startingAt: row
        ))
        index = order[row]
        title = queue[order[row]].song.title
        if isPrepared { player.renumber() }
    }

    /// What the App does once the queue is ready to play: it looks up to `looks` times more
    /// while the follower wants to see the list first. Returns how often it did.
    mutating func start(_ player: inout SystemPlayer, looks: Int = 10) -> Int {
        for left in (0...looks).reversed() {
            follower.matchQueue(nativeIDs: player.ids) { player.entry($0) }
            switch follower.start(with: player.currentEntry, among: player.ids, canWait: left > 0) {
            case .undecided:
                player.wait()
                continue
            case .listed(let id):
                player.select(id)
            case .current, .unknown:
                break
            }
            return looks - left
        }
        return looks
    }

    mutating func poll(_ player: SystemPlayer) {
        var reads = 0
        follower.matchQueue(nativeIDs: player.ids, isPoll: true) { reads += 1; return player.entry($0) }
        entryReads += reads
        let position = follower.follow(player.currentID, among: player.ids) { player.entry(player.position) }
        if let id = follower.entryID(at: position), let row = queue.firstIndex(where: { $0.id == id }) {
            index = row
            title = queue[row].song.title
        } else if position == .unlisted {
            title = player.entry(player.position).title
        }
    }
}

private func song(
    _ name: String, by artist: String = "Lantern Choir", album: String? = nil, lasting duration: TimeInterval = 200
) -> AppleMusicTrackIdentity {
    .init(itemID: "\(name)-\(artist)-\(album ?? "")", title: name, artist: artist, album: album, duration: duration)
}

@Suite("Apple Music queue follower")
struct AppleMusicQueueFollowerTests {
    @Test("The next song is shown when the system moves on by itself")
    func followsNormalAdvance() throws {
        let songs = (0..<6).map { song("Paper Boat \($0)") }
        var player = SystemPlayer(songs: songs, startingAt: 1)
        // One title MusicKit writes in its own way.
        player.call(3, "Track 04")
        var screen = try Screen(songs, startingAt: 1, player: &player)
        for row in 1..<6 {
            screen.poll(player)
            #expect(screen.index == row)
            #expect(screen.title == player.audible.title)
            if row < 5 { player.skip() }
        }
    }

    @Test("A long queue of repeated songs keeps following when one entry has another name")
    func followsRepeatedSongsPastAnUnnamedEntry() throws {
        // 505 songs twice in a row, cut at the 1,000-row window, started at row 20.
        let library = (0..<505).map { song("Paper Boat \($0)") }
        let songs = Array((library + library).prefix(1_000))
        var player = SystemPlayer(songs: songs, startingAt: 20)
        player.call(700, "Track 07")
        var screen = try Screen(songs, startingAt: 20, player: &player)
        for row in 20..<120 {
            screen.poll(player)
            #expect(screen.index == row)
            #expect(screen.title == player.audible.title)
            player.skip()
        }
        // Every entry was read once, not on every poll.
        #expect(screen.entryReads == 1_000)
        #expect(screen.follower.matchedCount == 1_000)

        // The entry with the other name is still its own row.
        player.skip(700 - player.position)
        screen.poll(player)
        #expect(screen.index == 700)
    }

    @Test("Skipping several songs from the lock screen lands on the song that plays", arguments: [3, 7, -4])
    func followsSeveralSkips(steps: Int) throws {
        let songs = (0..<20).map { song("Paper Boat \($0 % 9)") }
        var player = SystemPlayer(songs: songs, startingAt: 8)
        player.call(19, "Track 20")
        var screen = try Screen(songs, startingAt: 8, player: &player)
        screen.poll(player)
        player.skip(steps)
        screen.poll(player)
        #expect(screen.index == 8 + steps)
        #expect(screen.title == player.audible.title)
    }

    @Test("In shuffled order the row is the one in Primuse's own queue")
    func followsShuffleOrder() throws {
        let queue = (0..<8).map { song("Paper Boat \($0 % 5)") }
        let order = [5, 2, 7, 0, 3, 6, 1, 4]
        var player = SystemPlayer(songs: order.map { queue[$0] }, startingAt: 2)
        player.call(1, "Track 02")
        var screen = try Screen(queue, order: order, startingAt: 2, player: &player)
        for row in 2..<order.count {
            screen.poll(player)
            #expect(screen.index == order[row])
            #expect(screen.title == player.audible.title)
            if row + 1 < order.count { player.skip() }
        }
    }

    @Test("Each copy of a repeated song is its own row", arguments: [false, true])
    func followsDuplicates(namesSongs: Bool) throws {
        let a = song("Paper Boat"), b = song("Tin Kite"), c = song("Salt Road")
        let songs = [a, b, a, a, c, a]
        var player = SystemPlayer(songs: songs, startingAt: 0)
        player.namesSongs = namesSongs
        player.call(4, "Track 05")
        var screen = try Screen(songs, startingAt: 0, player: &player)
        var rows: [Int] = []
        for row in songs.indices {
            screen.poll(player)
            rows.append(screen.index)
            #expect(screen.title == player.audible.title)
            if row + 1 < songs.count { player.skip() }
        }
        #expect(rows == [0, 1, 2, 3, 4, 5])
        player.skip(-3)
        screen.poll(player)
        #expect(screen.index == 2)
    }

    @Test("While the system names no entry the song stays, then the one that plays is shown")
    func holdsWithoutAnEntryThenFollows() throws {
        let songs = (0..<10).map { song("Paper Boat \($0 % 4)") }
        var player = SystemPlayer(songs: songs, startingAt: 2)
        player.call(9, "Track 10")
        var screen = try Screen(songs, startingAt: 2, player: &player)
        screen.poll(player)
        player.skip(3)
        player.namesCurrentEntry = false
        for _ in 0..<4 {
            screen.poll(player)
            #expect(screen.index == 2)
            #expect(screen.title == "Paper Boat 2")
        }
        player.namesCurrentEntry = true
        // MusicKit can come back with new identifiers too.
        player.renumber()
        screen.poll(player)
        #expect(screen.index == 5)
        #expect(screen.title == player.audible.title)
    }

    @Test("Songs the system left out do not shift the ones it plays", arguments: [false, true])
    func followsAroundUnplayableSongs(namesSongs: Bool) throws {
        let library = (0..<12).map { song("Paper Boat \($0)") }
        let songs = library + library.prefix(9) + library.suffix(5)
        let missing: Set<String> = [library[3].itemID, library[7].itemID]
        var player = SystemPlayer(songs: songs, startingAt: 4, leavingOut: missing)
        player.namesSongs = namesSongs
        var screen = try Screen(songs, startingAt: 4, player: &player)
        for row in songs.indices where row >= 4 && !missing.contains(songs[row].itemID) {
            screen.poll(player)
            #expect(screen.index == row)
            #expect(screen.title == player.audible.title)
            if player.position + 1 < player.ids.count { player.skip() }
        }
    }

    @Test("Every copy keeps its row when each song is queued twice and two are left out")
    func matchesWholeQueueAroundGaps() throws {
        let library = (0..<40).map { song("Paper Boat \($0)") }
        let songs = library + library
        let missing: Set<String> = [library[6].itemID, library[7].itemID]
        let ids = songs.map { _ in UUID() }
        let player = SystemPlayer(songs: songs, startingAt: 0, leavingOut: missing)
        var follower = try #require(AppleMusicQueueFollower(
            songs: songs, entryIDs: ids, nativeEntryIDs: [], startingAt: 0
        ))
        follower.matchQueue(nativeIDs: player.ids) { player.entry($0) }
        let expected = songs.indices.filter { !missing.contains(songs[$0].itemID) }
        #expect(player.ids.map { follower.row(ofNative: $0) } == expected)
    }

    @Test("A place counted from the playing entry is not taken for a row number")
    func followsAListWithoutHistory() throws {
        let songs = (0..<36).map { song("Paper Boat \($0 % 12)") }
        var player = SystemPlayer(songs: songs, startingAt: 14)
        var screen = try Screen(songs, startingAt: 14, player: &player)
        for row in 14..<24 {
            player.dropHistory()
            player.renumber()
            screen.poll(player)
            #expect(screen.index == row)
            #expect(screen.title == player.audible.title)
            player.skip()
        }
    }

    @Test("Entries without any name follow their place")
    func followsUnnamedEntries() throws {
        let songs = (0..<9).map { song("Paper Boat \($0)") }
        var player = SystemPlayer(songs: songs, startingAt: 0)
        for index in 1..<9 { player.call(index, " ") }
        var screen = try Screen(songs, startingAt: 0, player: &player)
        for row in songs.indices {
            screen.poll(player)
            #expect(screen.index == row)
            if row + 1 < songs.count { player.skip() }
        }
    }

    @Test("Something the queue does not hold is shown as the system calls it")
    func showsUnlistedEntry() throws {
        let songs = (0..<6).map { song("Paper Boat \($0)") }
        var player = SystemPlayer(songs: songs, startingAt: 1)
        player.namesSongs = true
        var screen = try Screen(songs, startingAt: 1, player: &player)
        screen.poll(player)
        player.skip()
        let expected = player.audible
        player.play(song("Glass Harbour", by: "North Pier", lasting: 95))
        screen.poll(player)
        #expect(screen.title == "Glass Harbour")
        // The queue position stays where it was until a row plays again.
        #expect(screen.index == 1)
        player.play(expected)
        screen.poll(player)
        #expect(screen.index == 2)
        #expect(screen.title == expected.title)
    }

    @Test("A queue Primuse did not install is shown as it plays, even when it is as long")
    func showsAnotherQueue() throws {
        let songs = (0..<6).map { song("Paper Boat \($0)") }
        var player = SystemPlayer(songs: songs, startingAt: 1)
        var screen = try Screen(songs, startingAt: 1, player: &player)
        screen.poll(player)
        var other = SystemPlayer(songs: (0..<6).map { song("Glass Harbour \($0)", by: "North Pier") }, startingAt: 3)
        for _ in 0..<2 {
            screen.poll(other)
            #expect(screen.title == other.audible.title)
            #expect(screen.index == 1)
            other.skip()
        }
    }

    @Test("A song the system writes in another script is still the row at its place")
    func recognizesAnotherScriptByLength() throws {
        let songs = (0..<4).map { song("纸船\($0)", by: "林间信号", lasting: 200 + Double($0) * 40) }
        var player = SystemPlayer(songs: songs, startingAt: 0)
        var screen = try Screen(songs, startingAt: 0, player: &player)
        player.namesSongs = true
        player.play(song("紙船0", by: "林間信號", lasting: 201))
        for row in songs.indices {
            screen.poll(player)
            #expect(screen.index == row)
            #expect(screen.title == songs[row].title)
            if row + 1 < songs.count {
                player.skip()
                player.play(song("紙船\(row + 1)", by: "林間信號", lasting: 201 + Double(row + 1) * 40))
            }
        }
    }

    @Test("A title without letters is matched as it is written")
    func matchesTitlesWithoutLetters() throws {
        let songs = [song("?"), song("Paper Boat"), song("★"), song("?!"), song("★"), song("…")]
        var player = SystemPlayer(songs: songs, startingAt: 0)
        var screen = try Screen(songs, startingAt: 0, player: &player)
        for row in songs.indices {
            screen.poll(player)
            #expect(screen.index == row)
            if row + 1 < songs.count { player.skip() }
        }
    }

    @Test("A title the queue holds by another artist is not that row")
    func keepsSameTitleByAnotherArtistApart() throws {
        let songs = [song("Intro"), song("Paper Boat"), song("Tin Kite"), song("Salt Road")]
        var player = SystemPlayer(songs: songs, startingAt: 1)
        var screen = try Screen(songs, startingAt: 1, player: &player)
        screen.poll(player)
        player.skip()
        player.play(song("Intro", by: "North Pier"))
        screen.poll(player)
        #expect(screen.index == 1)
        #expect(screen.title == "Intro")
    }

    @Test("Catalog entries are the library rows they stand for")
    func matchesCatalogAndLibraryIdentifiers() throws {
        let rows = (0..<4).map { index in
            AppleMusicTrackIdentity(
                itemID: "i.row\(index)", alternateIDs: ["90\(index)"], title: "纸船 \(index)", artist: "林间信号"
            )
        }
        let follower = AppleMusicQueueFollower(
            songs: rows, entryIDs: rows.map { _ in UUID() }, nativeEntryIDs: [], startingAt: 0
        )
        var subject = try #require(follower)
        let position = subject.follow("n2", among: ["n2"]) {
            .init(id: "n2", song: .init(itemID: "902", title: "紙船 2", artist: "林間信號"), title: "紙船 2")
        }
        #expect(position == .row(2))
        #expect(subject.entryID(ofNative: "n2") == subject.entryIDs[2])
    }

    @Test("Two versions with the same name are told apart by their place")
    func separatesVersionsByPlace() throws {
        let studio = song("Tin Kite", album: "Harbour"), live = song("Tin Kite", album: "Live at the Pier")
        let songs = [studio, song("Paper Boat"), live, song("Salt Road"), studio]
        var player = SystemPlayer(songs: songs, startingAt: 0)
        var screen = try Screen(songs, startingAt: 0, player: &player)
        for row in songs.indices {
            screen.poll(player)
            #expect(screen.index == row)
            if row + 1 < songs.count { player.skip() }
        }
    }

    @Test("When the system plays in its own order the name decides, not the place")
    func followsNativeOrderByName() throws {
        let songs = (0..<12).map { song("Paper Boat \($0)") }
        var player = SystemPlayer(songs: songs, startingAt: 4)
        player.shuffleNatively(startingWith: 4)
        var screen = try Screen(songs, startingAt: 4, player: &player)
        for _ in 0..<11 {
            screen.poll(player)
            #expect(screen.title == player.audible.title)
            #expect(songs[screen.index] == player.audible)
            player.skip()
        }
    }

    @Test("Identifiers that several entries share are never remembered")
    func ignoresSharedIdentifiers() throws {
        let songs = [song("Paper Boat"), song("Tin Kite"), song("Paper Boat"), song("Salt Road")]
        var player = SystemPlayer(songs: songs, startingAt: 0)
        var screen = try Screen(songs, startingAt: 0, player: &player)
        player.shareIdentifiers()
        for _ in songs.indices {
            screen.poll(player)
            #expect(screen.title == player.audible.title)
            if player.position + 1 < songs.count { player.skip() }
        }
    }

    @Test("A queue that cannot be matched is not read again on every poll")
    func spacesOutPasses() throws {
        let songs = (0..<50).map { song("Paper Boat \($0)") }
        var player = SystemPlayer(songs: songs, startingAt: 0)
        for index in 1..<50 { player.call(index, "Track \(index)") }
        var screen = try Screen(songs, startingAt: 0, player: &player)
        for _ in 0..<600 { screen.poll(player) }
        #expect(screen.entryReads < 50 * 20)
        player.skip()
        screen.poll(player)
        #expect(screen.title == "Track 1")
    }

    @Test("A repeated song starts at the copy asked for although the system has another one ready", arguments: [1, 4, 10])
    func startsAtTheRequestedCopy(listedAfter waits: Int) throws {
        // 505 songs twice in a row, cut at the 1,000-row window, started at a second copy.
        let library = (0..<505).map { song("Paper Boat \($0)") }
        let songs = Array((library + library).prefix(1_000))
        var player = SystemPlayer(songs: songs, startingAt: 600)
        var screen = try Screen(songs, startingAt: 600, player: &player, isPrepared: false)
        player.prepare(atFirstCopy: true, listedAfter: waits)
        #expect(player.position == 95)
        let looks = screen.start(&player)
        #expect(looks == waits)
        #expect(player.position == 600)
        for row in 600..<606 {
            screen.poll(player)
            #expect(screen.index == row)
            #expect(screen.title == player.audible.title)
            player.skip()
        }
    }

    @Test("When the list stays behind, what the system has ready plays and is shown once it is listed", arguments: [false, true])
    func keepsTheReadyCopyWhenTheListIsLate(atFirstCopy: Bool) throws {
        let library = (0..<30).map { song("Paper Boat \($0)") }
        let songs = library + library
        var player = SystemPlayer(songs: songs, startingAt: 41)
        var screen = try Screen(songs, startingAt: 41, player: &player, isPrepared: false)
        player.prepare(atFirstCopy: atFirstCopy, listedAfter: 12)
        let ready = player.position
        let looks = screen.start(&player)
        #expect(looks == 10)
        // An entry of the old list would have been the first copy.
        #expect(player.position == ready)
        screen.poll(player)
        #expect(screen.title == player.audible.title)
        for _ in 0..<2 { player.wait() }
        for _ in 0..<3 {
            screen.poll(player)
            #expect(screen.index == player.position)
            #expect(screen.title == player.audible.title)
            player.skip()
        }
    }

    @Test("A song that is queued once starts without waiting for the list")
    func startsAtOnceWithoutCopies() throws {
        let songs = (0..<40).map { song("Paper Boat \($0)") }
        var player = SystemPlayer(songs: songs, startingAt: 25)
        var screen = try Screen(songs, startingAt: 25, player: &player, isPrepared: false)
        player.prepare(listedAfter: 5)
        let looks = screen.start(&player)
        #expect(looks == 0)
        #expect(player.position == 25)
        screen.poll(player)
        #expect(screen.index == 25)
    }

    @Test("A new list is not waited for because the current entry is missing from it")
    func startsFromANewListWithoutTheCurrentEntry() throws {
        let library = (0..<30).map { song("Paper Boat \($0)") }
        let songs = library + library
        var player = SystemPlayer(songs: songs, startingAt: 41)
        var screen = try Screen(songs, startingAt: 41, player: &player, isPrepared: false)
        player.prepare(atFirstCopy: true)
        screen.follower.matchQueue(nativeIDs: player.ids) { player.entry($0) }
        let current = AppleMusicQueueFollower.Entry(id: "elsewhere", title: "Paper Boat 11", subtitle: "Lantern Choir")
        let start = screen.follower.start(with: current, among: player.ids, canWait: true)
        #expect(start == .listed(player.ids[41]))
    }

    @Test("Two versions of one name wait for the list as copies do")
    func startsAtTheRequestedVersion() throws {
        let studio = song("Tin Kite", album: "Harbour"), live = song("Tin Kite", album: "Live at the Pier")
        let songs = [song("Paper Boat"), studio, song("Salt Road"), live]
        var player = SystemPlayer(songs: songs, startingAt: 3)
        var screen = try Screen(songs, startingAt: 3, player: &player, isPrepared: false)
        player.prepare(listedAfter: 2)
        player.skip(-2)
        let looks = screen.start(&player)
        #expect(looks == 2)
        #expect(player.position == 3)
        screen.poll(player)
        #expect(screen.index == 3)
    }

    @Test("A copy that was only guessed does not hold back the list")
    func correctsAGuessedCopy() throws {
        let library = (0..<40).map { song("Paper Boat \($0)") }
        let songs = library + library
        let missing: Set<String> = [library[6].itemID, library[7].itemID]
        var follower = try #require(AppleMusicQueueFollower(
            songs: songs, entryIDs: songs.map { _ in UUID() }, nativeEntryIDs: [], startingAt: 50
        ))
        var player = SystemPlayer(songs: songs, startingAt: 10, leavingOut: missing)
        player.prepare(listedAfter: 1)
        // The nearest copy, for as long as the list does not hold the entry.
        let guess = follower.follow(player.currentID, among: player.ids) { player.entry(player.position) }
        #expect(guess == .row(50))
        #expect(follower.matchedCount == 0)
        player.wait()
        follower.matchQueue(nativeIDs: player.ids) { player.entry($0) }
        #expect(follower.matchedCount == player.ids.count)
        let position = follower.follow(player.currentID, among: player.ids) { player.entry(player.position) }
        #expect(position == .row(10))
    }

    @Test("A queue of one stays its song however often the system renames it")
    func keepsTheOnlySong() throws {
        let songs = [song("纸船", by: "林间信号")]
        var player = SystemPlayer(songs: songs, startingAt: 0)
        player.call(0, "Paper Boat", by: "Woodland Signal")
        var screen = try Screen(songs, startingAt: 0, player: &player, isPrepared: false)
        player.prepare()
        let looks = screen.start(&player)
        #expect(looks == 0)
        for _ in 0..<3 {
            screen.poll(player)
            #expect(screen.index == 0)
            #expect(screen.title == "纸船")
            player.renumber()
        }

        // A length that cannot be the song's is something else.
        player.namesSongs = true
        player.play(song("Glass Harbour", by: "North Pier", lasting: 95))
        screen.poll(player)
        #expect(screen.title == "Glass Harbour")
    }

    @Test("The entry the system starts with is the row it was told to start at")
    func beginsAtTheRequestedRow() throws {
        let songs = (0..<5).map { song("Paper Boat \($0)") }
        let ids = songs.map { _ in UUID() }
        var follower = try #require(AppleMusicQueueFollower(
            songs: songs, entryIDs: ids, nativeEntryIDs: [], startingAt: 3
        ))
        let native = (0..<5).map { "n\($0)" }
        // Nothing is named yet, so nothing can be matched.
        follower.matchQueue(nativeIDs: native) { .init(id: native[$0], title: "") }
        #expect(follower.matchedCount == 0)
        let start = follower.start(with: .init(id: "n3", title: ""), among: native, canWait: true)
        #expect(start == .current)
        follower.matchQueue(nativeIDs: native) { .init(id: native[$0], title: "") }
        #expect(native.map { follower.entryID(ofNative: $0) } == ids)
    }

    @Test("When the system starts with another song, that song is shown")
    func beginsWithAnotherSong() throws {
        // The third song cannot be played, so the system starts with the fourth.
        let songs = (0..<5).map { song("Paper Boat \($0)") }
        var follower = try #require(AppleMusicQueueFollower(
            songs: songs, entryIDs: songs.map { _ in UUID() }, nativeEntryIDs: [], startingAt: 2
        ))
        let native = ["n0", "n1", "n3", "n4"]
        let current = AppleMusicQueueFollower.Entry(id: "n3", title: "Paper Boat 3", subtitle: "Lantern Choir")
        let start = follower.start(with: current, among: native, canWait: true)
        #expect(start == .unknown)
        let position = follower.follow("n3", among: native) { current }
        #expect(position == .row(3))

        // A song of another length is not the one asked for under another name.
        let foreign = AppleMusicQueueFollower.Entry(
            id: "x", song: song("Glass Harbour", by: "North Pier", lasting: 95), title: "Glass Harbour"
        )
        let foreignStart = follower.start(with: foreign, among: ["x"] + native, canWait: true)
        #expect(foreignStart == .unknown)
        #expect(follower.row(ofNative: "x") == nil)
    }

    @Test("Clearing the queue leaves the row that plays")
    func keepsOnlyThePlayingRow() throws {
        let songs = (0..<3).map { song("Paper Boat \($0)") }
        let ids = songs.map { _ in UUID() }
        var follower = try #require(AppleMusicQueueFollower(
            songs: songs, entryIDs: ids, nativeEntryIDs: ["a", "b", "c"], startingAt: 1
        ))
        follower.keepOnly(row: 1, native: "b")
        #expect(follower.songIDs == [songs[1].itemID])
        let position = follower.follow("b", among: ["b"]) { .init(id: "b", title: "") }
        #expect(position == .row(0))
        #expect(follower.entryID(at: position) == ids[1])
        #expect(follower.row(ofNative: "c") == nil)
    }

    @Test("Rows without their own identity cannot be followed")
    func rejectsInvalidQueues() {
        let songs = [song("Paper Boat"), song("Tin Kite")]
        let id = UUID()
        #expect(AppleMusicQueueFollower(songs: [], entryIDs: [], nativeEntryIDs: [], startingAt: 0) == nil)
        #expect(AppleMusicQueueFollower(songs: songs, entryIDs: [id], nativeEntryIDs: [], startingAt: 0) == nil)
        #expect(AppleMusicQueueFollower(songs: songs, entryIDs: [id, id], nativeEntryIDs: [], startingAt: 0) == nil)
        #expect(AppleMusicQueueFollower(
            songs: songs, entryIDs: [id, UUID()], nativeEntryIDs: [], startingAt: 2
        ) == nil)
    }
}
