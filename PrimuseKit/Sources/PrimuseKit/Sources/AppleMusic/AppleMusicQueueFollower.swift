import Foundation

/// Follows the system player through the queue Primuse handed to it.
///
/// MusicKit renumbers the entries while it resolves a queue, and an entry of a
/// media-library file carries a title and a subtitle but no song. A song that
/// occurs once can be told by name. For the rest the order settles it: MusicKit
/// keeps the order it was given and at most leaves out songs it cannot play.
/// An entry that is none of the installed songs is reported as such, so the
/// player can show what the system calls it instead of the song before it.
public struct AppleMusicQueueFollower: Sendable {
    /// One queue entry as MusicKit describes it.
    public struct Entry: Equatable, Sendable {
        public let id: String
        /// The song behind the entry, when MusicKit names one.
        public let song: AppleMusicTrackIdentity?
        public let title: String
        public let subtitle: String?

        public init(id: String, song: AppleMusicTrackIdentity? = nil, title: String, subtitle: String? = nil) {
            self.id = id
            self.song = song
            self.title = title
            self.subtitle = subtitle
        }

        /// Whether what MusicKit shows for the entry is `song`.
        public func names(_ song: AppleMusicTrackIdentity) -> Bool {
            let found = AppleMusicTrackIdentityIndex([song]).plausibleIDs(for: self.song ?? displayed)
            return found.agrees && !found.ids.isEmpty
        }

        fileprivate var displayed: AppleMusicTrackIdentity {
            AppleMusicTrackIdentity(itemID: "", title: title, artist: subtitle)
        }

        fileprivate var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
        fileprivate var hasTitle: Bool { !trimmedTitle.isEmpty }
    }

    public enum Position: Equatable, Sendable {
        /// This row of the installed queue plays.
        case row(Int)
        /// Something the installed queue does not hold plays.
        case unlisted
        /// MusicKit does not say what plays.
        case unknown
    }

    /// Which entry the row a queue was told to start at has.
    public enum Start: Equatable, Sendable {
        /// The current entry is that row.
        case current
        /// This listed entry is that row; it has to be selected.
        case listed(String)
        /// Several rows go by that name and the list is still the old one.
        case undecided
        /// No entry can be matched to that row.
        case unknown
    }

    private struct Match {
        let rows: [Int]
        /// How many different songs `rows` stands for.
        let songCount: Int
        /// False when nothing but the title agrees.
        let isConfirmed: Bool
    }

    private static let longestPollGap = 64

    // crash-pattern: allow song-id-collection-property song IDs of the queue handed to MusicKit, bounded by QueueWindowPolicy
    public private(set) var songIDs: [String]
    public private(set) var entryIDs: [UUID]
    /// The rows of the installed queue, bounded by `QueueWindowPolicy`.
    private var songs: [AppleMusicTrackIdentity]
    private let identities: AppleMusicTrackIdentityIndex
    private var rowsBySongID: [String: [Int]]
    private var rowsByNativeID: [String: Int] = [:]
    /// The row playback was last seen on.
    private var lastRow: Int
    /// The row MusicKit was told to start at, and what its entry was handed over with.
    private var startRow: Int
    private var startID: String?
    /// Whether the last full pass found the installed order; nil without evidence.
    private var keepsOrder: Bool?
    private var scannedNativeIDs: [String] = []
    private var pollsUntilScan = 0
    private var pollGap = 1

    /// `nativeEntryIDs` are the identifiers the entries carry when they are
    /// handed over. MusicKit is told to start at `row`.
    public init?(
        songs: [AppleMusicTrackIdentity], entryIDs: [UUID], nativeEntryIDs: [String], startingAt row: Int
    ) {
        guard songs.indices.contains(row), songs.count == entryIDs.count,
              Set(entryIDs).count == entryIDs.count else { return nil }
        songIDs = songs.map(\.itemID)
        self.entryIDs = entryIDs
        self.songs = songs
        identities = AppleMusicTrackIdentityIndex(songs)
        rowsBySongID = Dictionary(grouping: songs.indices, by: { songs[$0].itemID })
        lastRow = row
        startRow = row
        if nativeEntryIDs.count == songs.count, Set(nativeEntryIDs).count == songs.count {
            rowsByNativeID = Dictionary(uniqueKeysWithValues: zip(nativeEntryIDs, songs.indices))
            startID = nativeEntryIDs[row]
        }
    }

    /// How many native entries are matched to a row.
    public var matchedCount: Int { rowsByNativeID.count }

    public func row(ofNative id: String) -> Int? { rowsByNativeID[id] }

    public func entryID(ofNative id: String) -> UUID? { rowsByNativeID[id].map { entryIDs[$0] } }

    public func entryID(at position: Position) -> UUID? {
        guard case .row(let row) = position else { return nil }
        return entryIDs[row]
    }

    // MARK: - The entry that plays

    /// Where the entry MusicKit calls current is in the installed queue.
    /// `nativeIDs` and `entry` are only read for an entry not matched before.
    public mutating func follow(
        _ currentID: String?, among nativeIDs: @autoclosure () -> [String], entry: () -> Entry
    ) -> Position {
        guard let currentID else { return .unknown }
        return locate(currentID, among: nativeIDs, entry: entry).position
    }

    /// `isCertain` is false for the nearest of several rows the entry can be.
    /// Such a row is not remembered: the list can still tell which one it is.
    private mutating func locate(
        _ currentID: String, among nativeIDs: () -> [String], entry: () -> Entry
    ) -> (position: Position, isCertain: Bool) {
        if let row = rowsByNativeID[currentID] {
            lastRow = row
            return (.row(row), true)
        }
        let nativeIDs = nativeIDs()
        let index = nativeIDs.firstIndex(of: currentID)
        // An identifier that two entries share tells neither of them.
        let isShared = index != nativeIDs.lastIndex(of: currentID)
        let found = position(of: entry(), at: isShared ? nil : index, among: nativeIDs)
        guard case .row(let row) = found.position else { return found }
        lastRow = row
        if found.isCertain, !isShared { rowsByNativeID[currentID] = row }
        return found
    }

    /// MusicKit has the queue ready with `current`. That can be another copy of
    /// a repeated song, and it can come before the list, which is what tells
    /// the copies apart. `canWait` says that the caller asks again in a moment.
    public mutating func start(with current: Entry?, among nativeIDs: [String], canWait: Bool) -> Start {
        let listed = nativeIDs.first { rowsByNativeID[$0] == startRow }
        var position = Position.unknown
        if let current {
            let isBeforeTheList = !nativeIDs.contains(current.id) && (listed == nil || listed == startID)
            if isBeforeTheList, canWait, sharesItsName(startRow) { return .undecided }
            let found = locate(current.id, among: { nativeIDs }, entry: { current })
            if found.isCertain, found.position == .row(startRow) { return .current }
            // The list did not come. An entry of the old one stands for the first copy of its
            // song, so what MusicKit has ready stays when it goes by the right name.
            if isBeforeTheList, match(current).rows.contains(startRow) {
                lastRow = startRow
                return .current
            }
            position = found.position
        }
        if let listed {
            lastRow = startRow
            return .listed(listed)
        }
        if case .row(let row) = position { return row == startRow ? .current : .unknown }
        // An entry nothing else can name is the row MusicKit was told to start at.
        guard let current, canBe(current, row: startRow) != false else { return .unknown }
        rowsByNativeID[current.id] = startRow
        lastRow = startRow
        return .current
    }

    /// Whether another row is the same song or goes by the same name.
    private func sharesItsName(_ row: Int) -> Bool {
        if let copies = rowsBySongID[songIDs[row]], copies.count > 1 { return true }
        return match(Entry(id: "", title: songs[row].title, subtitle: songs[row].artist)).rows.count > 1
    }

    /// Primuse dropped the rest of its queue; only this row is left.
    public mutating func keepOnly(row: Int, native id: String) {
        guard songIDs.indices.contains(row) else { return }
        songIDs = [songIDs[row]]
        entryIDs = [entryIDs[row]]
        songs = [songs[row]]
        rowsBySongID = [songIDs[0]: [0]]
        rowsByNativeID = [id: 0]
        lastRow = 0
        startRow = 0
        startID = nil
        keepsOrder = nil
        scannedNativeIDs = []
    }

    private func position(
        of entry: Entry, at index: Int?, among nativeIDs: [String]
    ) -> (position: Position, isCertain: Bool) {
        // A queue of one song holds nothing else, however MusicKit writes its title.
        if songIDs.count == 1, nativeIDs.count <= 1, canBe(entry, row: 0) != false { return (.row(0), true) }
        let match = match(entry)
        if let index, let reachable = reachableRows(at: index, among: nativeIDs) {
            let rows = match.rows.filter { reachable.contains($0) }
            if let row = nearest(to: lastRow, in: rows) { return (.row(row), rows.count == 1) }
            // The place alone tells the row when nothing speaks against it.
            if match.rows.isEmpty, reachable.count == 1 {
                let placeIsKept = nativeIDs.count < songIDs.count
                    || (entry.hasTitle ? keepsOrder == true : keepsOrder != false)
                if canBe(entry, row: reachable.lowerBound) ?? placeIsKept { return (.row(reachable.lowerBound), true) }
            }
        }
        if match.isConfirmed, match.songCount == 1, let row = nearest(to: lastRow, in: match.rows) {
            return (.row(row), match.rows.count == 1)
        }
        return (entry.hasTitle ? .unlisted : .unknown, false)
    }

    /// The rows the entry at `index` can stand for. Songs MusicKit left out
    /// move the rest towards the front, and an entry matched on either side
    /// limits by how much.
    private func reachableRows(at index: Int, among nativeIDs: [String]) -> ClosedRange<Int>? {
        let leftOut = songIDs.count - nativeIDs.count
        guard leftOut >= 0 else { return nil }
        guard leftOut > 0 else { return index...index }
        var lower = index
        var upper = index + leftOut
        if let before = nativeIDs[..<index].lastIndex(where: { rowsByNativeID[$0] != nil }),
           let row = rowsByNativeID[nativeIDs[before]] {
            lower = max(lower, row + index - before)
        }
        if let after = nativeIDs[(index + 1)...].firstIndex(where: { rowsByNativeID[$0] != nil }),
           let row = rowsByNativeID[nativeIDs[after]] {
            upper = min(upper, row - (after - index))
        }
        return lower <= upper ? lower...upper : nil
    }

    /// Playback moves forward far more often than back.
    private func nearest(to row: Int, in rows: [Int]) -> Int? {
        rows.min { (abs($0 - row), $0 < row ? 1 : 0) < (abs($1 - row), $1 < row ? 1 : 0) }
    }

    /// Whether an entry that names none of the songs can still be the one at
    /// `row`: MusicKit may write a title in another script, and a title without
    /// letters cannot be looked up. Nil when neither title nor length tells.
    private func canBe(_ entry: Entry, row: Int) -> Bool? {
        if entry.hasTitle,
           entry.trimmedTitle == songs[row].title.trimmingCharacters(in: .whitespacesAndNewlines) { return true }
        guard let length = entry.song?.duration, length > 0,
              let expected = songs[row].duration, expected > 0 else { return nil }
        // Library and catalog lengths of one song can be a few seconds apart.
        let difference = abs(length - expected)
        return difference <= 2.5 ? true : (difference > 10 ? false : nil)
    }

    private func match(_ entry: Entry) -> Match {
        var found = identities.plausibleIDs(for: entry.song ?? entry.displayed)
        if found.ids.isEmpty, entry.song != nil { found = identities.plausibleIDs(for: entry.displayed) }
        return Match(
            rows: found.ids.flatMap { rowsBySongID[$0] ?? [] }.sorted(),
            songCount: found.ids.count, isConfirmed: found.agrees
        )
    }

    // MARK: - The whole queue

    /// Matches the entries MusicKit lists to the installed rows; each entry
    /// not matched yet is read once per pass. Polls leave growing gaps between
    /// passes over a list that stays as it is: reading an entry can query the
    /// media library, and `follow` finds the playing entry without a pass.
    public mutating func matchQueue(nativeIDs: [String], isPoll: Bool = false, entryAt: (Int) -> Entry) {
        guard nativeIDs.contains(where: { rowsByNativeID[$0] == nil }) else { return }
        if isPoll, nativeIDs == scannedNativeIDs {
            guard pollsUntilScan == 0 else {
                pollsUntilScan -= 1
                return
            }
        } else {
            pollGap = 1
        }
        scannedNativeIDs = nativeIDs
        pollsUntilScan = pollGap
        pollGap = min(pollGap * 2, Self.longestPollGap)
        guard Set(nativeIDs).count == nativeIDs.count else { return }
        // Entries MusicKit no longer lists would pile up over a long session.
        let known = rowsByNativeID
        rowsByNativeID = [:]
        for id in nativeIDs { rowsByNativeID[id] = known[id] }
        let open = nativeIDs.indices.filter { known[nativeIDs[$0]] == nil }.map { (index: $0, entry: entryAt($0)) }
        if !matchByOrder(open, in: nativeIDs), !matchAroundGaps(open, in: nativeIDs) {
            matchBySong(open, in: nativeIDs)
        }
    }

    /// The list is as long as the installed queue and its entries are where
    /// they were put, so every entry is the row at its place. An entry MusicKit
    /// calls by another name must not leave the others unmatched.
    private mutating func matchByOrder(_ open: [(index: Int, entry: Entry)], in nativeIDs: [String]) -> Bool {
        guard nativeIDs.count == songIDs.count else {
            keepsOrder = nil
            return false
        }
        var agreeing = 0
        var unnamed = 0
        var strangers: Set<Int> = []
        var moved: [Int: Int] = [:]
        for index in nativeIDs.indices {
            guard let row = rowsByNativeID[nativeIDs[index]] else { continue }
            if songIDs[row] == songIDs[index] { agreeing += 1 } else { moved[index] = row }
        }
        for (index, entry) in open {
            let match = match(entry)
            if match.rows.contains(index) {
                agreeing += 1
            } else if match.isConfirmed, let row = nearest(to: index, in: match.rows) {
                moved[index] = row
            } else if let isRow = match.rows.isEmpty ? canBe(entry, row: index) : false {
                if isRow { agreeing += 1 } else { strangers.insert(index) }
            } else if entry.hasTitle {
                unnamed += 1
            }
        }
        let unmatched = unnamed + strangers.count
        guard agreeing + moved.count + unmatched > 0 else {
            keepsOrder = nil
            return false
        }
        let isKept = agreeing >= max(1, unmatched) && moved.count * 10 <= agreeing
        keepsOrder = isKept
        guard isKept else { return false }
        for index in nativeIDs.indices where !strangers.contains(index) {
            rowsByNativeID[nativeIDs[index]] = moved[index] ?? index
        }
        return true
    }

    /// MusicKit left songs out but kept the order of the rest. Placing the
    /// entries as far to the front as their names allow, then as far to the
    /// back, gives the same row twice wherever only one row is possible.
    private mutating func matchAroundGaps(_ open: [(index: Int, entry: Entry)], in nativeIDs: [String]) -> Bool {
        guard nativeIDs.count < songIDs.count else { return false }
        // No rows: the entry has no usable name and can be any of them.
        var choices = nativeIDs.map { id in rowsByNativeID[id].map { [$0] } ?? [] }
        var unnamed: [Int: Entry] = [:]
        for (index, entry) in open {
            choices[index] = match(entry).rows
            if choices[index].isEmpty { unnamed[index] = entry }
        }
        var front: [Int] = []
        for rows in choices {
            let first = (front.last ?? -1) + 1
            guard first < songIDs.count,
                  let row = rows.isEmpty ? first : rows.first(where: { $0 >= first }) else { return false }
            front.append(row)
        }
        var next = songIDs.count
        for index in nativeIDs.indices.reversed() {
            let last = next - 1
            guard last >= front[index],
                  let row = choices[index].isEmpty ? last : choices[index].last(where: { $0 <= last }) else { return false }
            if row == front[index], unnamed[index].flatMap({ canBe($0, row: row) }) != false {
                rowsByNativeID[nativeIDs[index]] = row
            }
            next = row
        }
        return true
    }

    /// The order cannot be relied on: only a song that occurs once is certain.
    private mutating func matchBySong(_ open: [(index: Int, entry: Entry)], in nativeIDs: [String]) {
        var nativeSongIDs = nativeIDs.map { id in rowsByNativeID[id].map { songIDs[$0] } }
        for (index, entry) in open {
            nativeSongIDs[index] = AppleMusicQueueMirrorPolicy.songID(
                resolvedIdentity: entry.song, entryTitle: entry.title, entrySubtitle: entry.subtitle,
                identities: identities
            )
        }
        guard let resolved = AppleMusicQueueMirrorPolicy.resolvedEntryIDs(
            nativeEntryIDs: nativeIDs, nativeSongIDs: nativeSongIDs,
            expectedSongIDs: songIDs, queueEntryIDs: entryIDs
        ) else { return }
        let rows = Dictionary(uniqueKeysWithValues: zip(entryIDs, entryIDs.indices))
        for (nativeID, entryID) in resolved { rowsByNativeID[nativeID] = rows[entryID] }
    }
}
