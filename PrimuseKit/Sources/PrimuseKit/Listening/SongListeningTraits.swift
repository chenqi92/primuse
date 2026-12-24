import Foundation

/// `Song` already carries every field the listening features read; the
/// conformance lives apart from the model so the features' own sources stay
/// free of the database layer.
extension Song: ListeningSongTraits {
    /// The same grading as the quality badge (`audioQuality`), folded to three steps.
    public var listeningQuality: ListeningAudioQuality {
        switch audioQuality {
        case .dsd, .hiRes: .hiRes
        case .lossless: .lossless
        case .standard: .lossy
        }
    }
}

// Entry points for the library's own song arrays. The generic passes are
// specialized here, inside the module, so a whole-library walk from the app
// reads `Song` fields directly instead of through protocol witnesses (about
// twice as fast on a 400K-song library).

public extension AlbumCandidateIndex {
    static func build(
        librarySongs songs: [Song],
        libraryGeneration: UInt64,
        isCancelled: () -> Bool = { false }
    ) -> AlbumCandidateIndex? {
        build(songs: songs, libraryGeneration: libraryGeneration, isCancelled: isCancelled)
    }
}

public extension ListeningIntentEngine {
    static func availability(
        librarySongs songs: [Song],
        intents: [ListeningIntent],
        history: ListeningHistoryIndex,
        libraryGeneration: UInt64,
        isCancelled: () -> Bool = { false }
    ) -> ListeningIntentAvailability? {
        availability(
            songs: songs,
            intents: intents,
            history: history,
            libraryGeneration: libraryGeneration,
            isCancelled: isCancelled
        )
    }

    static func queueSongIDs(
        for intent: ListeningIntent,
        librarySongs songs: [Song],
        history: ListeningHistoryIndex,
        seed: UInt64,
        isCancelled: () -> Bool = { false }
    ) -> [String] {
        queueSongIDs(for: intent, songs: songs, history: history, seed: seed, isCancelled: isCancelled)
    }

    static func matchingSongIDs(
        for intent: ListeningIntent,
        librarySongs songs: [Song],
        history: ListeningHistoryIndex,
        limit: Int,
        isCancelled: () -> Bool = { false }
    ) -> (ids: [String], total: Int)? {
        matchingSongIDs(for: intent, songs: songs, history: history, limit: limit, isCancelled: isCancelled)
    }
}

public extension ListeningProfile {
    static func build(
        librarySongs songs: [Song],
        history: ListeningHistoryIndex,
        isCancelled: () -> Bool = { false }
    ) -> ListeningProfile? {
        build(songs: songs, history: history, isCancelled: isCancelled)
    }
}

// Entry points for the library catalog: the same passes over the songs the
// catalog streams in library order, without materializing the whole library.
// Like the array entry points above they live in this module so the walk is
// specialized for `Song`.

public extension ListeningIntentEngine {
    /// `queueSongIDs(for:librarySongs:)` over `scope` in the catalog, leaving out `excludedIDs`.
    static func queueSongIDs(
        for intent: ListeningIntent,
        catalog: LibraryCatalog,
        scope: LibrarySongScope,
        excluding excludedIDs: Set<String> = [],
        history: ListeningHistoryIndex,
        seed: UInt64,
        isCancelled: () -> Bool = { false }
    ) throws -> [String] {
        guard var sampler = QueueSampler(for: intent, history: history, seed: seed) else { return [] }
        guard try streamSongs(catalog, scope, excluding: excludedIDs, isCancelled: isCancelled, { sampler.add($0) }) else { return [] }
        return sampler.finish()
    }

    /// `matchingSongIDs(for:librarySongs:)` over `scope` in the catalog.
    static func matchingSongIDs(
        for intent: ListeningIntent,
        catalog: LibraryCatalog,
        scope: LibrarySongScope,
        history: ListeningHistoryIndex,
        limit: Int,
        isCancelled: () -> Bool = { false }
    ) throws -> (ids: [String], total: Int)? {
        guard var collector = MatchingCollector(for: intent, history: history, limit: limit) else { return ([], 0) }
        guard try streamSongs(catalog, scope, excluding: [], isCancelled: isCancelled, { collector.add($0) }) else { return nil }
        return (collector.ids, collector.total)
    }

    /// Feeds `scope` to `body` in library order; false when cancelled.
    private static func streamSongs(
        _ catalog: LibraryCatalog,
        _ scope: LibrarySongScope,
        excluding excludedIDs: Set<String>,
        isCancelled: () -> Bool,
        _ body: (Song) -> Void
    ) throws -> Bool {
        var position = 0
        var cancelled = false
        try catalog.forEachSong(scope) { _, song in
            if position.isMultiple(of: 1_024), isCancelled() {
                cancelled = true
                return false
            }
            position += 1
            if excludedIDs.isEmpty || !excludedIDs.contains(song.id) { body(song) }
            return true
        }
        return !cancelled
    }
}

public extension ListeningProfile {
    /// `build(librarySongs:)` over `scope` in the catalog (give it the music scope).
    static func build(
        catalog: LibraryCatalog,
        scope: LibrarySongScope,
        history: ListeningHistoryIndex,
        isCancelled: () -> Bool = { false }
    ) throws -> ListeningProfile? {
        var builder = Builder(history: history)
        var position = 0
        var cancelled = false
        try catalog.forEachSong(scope) { _, song in
            if position.isMultiple(of: 1_024), isCancelled() {
                cancelled = true
                return false
            }
            position += 1
            builder.add(song)
            return true
        }
        guard !cancelled, !isCancelled() else { return nil }
        return builder.finish()
    }
}

// The background passes that read the whole library once: the listening
// profile with the intents that light up, and the albums that can be
// recommended. Each is a `LibraryCatalogWalk`, so a page change can stop it
// between two batches and it goes on from there. The `build` entry points run
// the same walk in one go; like the other catalog entry points they live in
// this module so the per-song work is specialized for `Song`.

/// The state is changed in place from batch to batch: a class, so that nothing
/// is copied when the walk stops and goes on.
private final class LightingWalkState {
    private let history: ListeningHistoryIndex
    private let curatedIntents: [ListeningIntent]
    private var tally: ListeningIntentEngine.AvailabilityTally
    private var builder: ListeningProfile.Builder
    private var position = 0

    init(intents: [ListeningIntent], curatedIntents: [ListeningIntent], history: ListeningHistoryIndex) {
        self.history = history
        self.curatedIntents = Array(curatedIntents.prefix(PersonalListeningIntentPolicy.maximumIntents))
        let tally = ListeningIntentEngine.AvailabilityTally(intents: self.curatedIntents + intents, history: history)
        self.tally = tally
        builder = ListeningProfile.Builder(
            history: history, tracksCovers: true, storesCoverSongIDs: false, coverDay: tally.coverDay
        )
    }

    func add(_ rowid: Int32, _ song: Song) {
        position += 1
        guard song.isPlayable else { return }
        let mask = tally.memo.mask(for: song.genre)
        let artistKey = builder.artistMemo.key(for: song)
        let plays = history.recentPlays > 0 ? history.recentPlayCounts[song.id] ?? 0 : 0
        let countedArtistKey = tally.needsArtistKey ? artistKey : nil
        tally.add(song, mask: mask, artistKey: countedArtistKey, plays: plays)
        builder.add(song, rowid: rowid, position: position, mask: mask, artistKey: artistKey, plays: plays)
    }

    func finish(libraryGeneration: UInt64, in catalog: LibraryCatalog) throws -> ListeningLightingResult {
        try builder.finishLighting(
            availabilityTally: tally, curatedIntents: curatedIntents, libraryGeneration: libraryGeneration,
            resolveSongIDs: { try ListeningProfile.resolveRowSongIDs($0, in: catalog) }
        )
    }
}

public extension ListeningProfile {
    /// The profile and the availability of every intent in one walk over `scope` (give it the music scope).
    static func lightingWalk(
        scope: LibrarySongScope,
        intents: [ListeningIntent],
        curatedIntents: [ListeningIntent] = [],
        history: ListeningHistoryIndex,
        libraryGeneration: UInt64
    ) -> LibraryCatalogWalk<ListeningLightingResult> {
        let state = LightingWalkState(intents: intents, curatedIntents: curatedIntents, history: history)
        return LibraryCatalogWalk(scope) { rowid, song in
            state.add(rowid, song)
        } finish: { catalog in
            try state.finish(libraryGeneration: libraryGeneration, in: catalog)
        }
    }

    /// Nil when cancelled.
    static func buildLighting(
        catalog: LibraryCatalog,
        scope: LibrarySongScope,
        intents: [ListeningIntent],
        curatedIntents: [ListeningIntent] = [],
        history: ListeningHistoryIndex,
        libraryGeneration: UInt64,
        isCancelled: () -> Bool = { false }
    ) throws -> ListeningLightingResult? {
        try lightingWalk(
            scope: scope, intents: intents, curatedIntents: curatedIntents, history: history,
            libraryGeneration: libraryGeneration
        ).advance(in: catalog, shouldStop: isCancelled)
    }
}

private final class AvailabilityWalkState {
    var tally: ListeningIntentEngine.AvailabilityTally

    init(_ tally: ListeningIntentEngine.AvailabilityTally) { self.tally = tally }
}

public extension ListeningIntentEngine {
    /// `availability(librarySongs:)` in one walk over `scope`.
    static func availabilityWalk(
        scope: LibrarySongScope,
        intents: [ListeningIntent],
        history: ListeningHistoryIndex,
        libraryGeneration: UInt64
    ) -> LibraryCatalogWalk<ListeningIntentAvailability> {
        let state = AvailabilityWalkState(AvailabilityTally(intents: intents, history: history))
        return LibraryCatalogWalk(scope) { _, song in
            state.tally.add(song)
        } finish: { _ in
            state.tally.finish(libraryGeneration: libraryGeneration)
        }
    }

    /// `availability(librarySongs:)` over `scope` in the catalog. Nil when cancelled.
    static func availability(
        catalog: LibraryCatalog,
        scope: LibrarySongScope,
        intents: [ListeningIntent],
        history: ListeningHistoryIndex,
        libraryGeneration: UInt64,
        isCancelled: () -> Bool = { false }
    ) throws -> ListeningIntentAvailability? {
        try availabilityWalk(scope: scope, intents: intents, history: history, libraryGeneration: libraryGeneration)
            .advance(in: catalog, shouldStop: isCancelled)
    }
}

private final class AlbumCandidateWalkState {
    var builder = AlbumCandidateIndex.Builder()
}

public extension AlbumCandidateIndex {
    /// `build(songs:)` in one walk over `scope`, streamed in library order without materializing the library.
    static func walk(scope: LibrarySongScope, libraryGeneration: UInt64) -> LibraryCatalogWalk<AlbumCandidateIndex> {
        let state = AlbumCandidateWalkState()
        return LibraryCatalogWalk(scope) { _, song in
            state.builder.add(song)
        } finish: { _ in
            state.builder.finish(libraryGeneration: libraryGeneration)
        }
    }

    /// Nil when cancelled. Spoken word should already be left out by `scope`.
    static func build(
        catalog: LibraryCatalog,
        scope: LibrarySongScope,
        libraryGeneration: UInt64,
        isCancelled: () -> Bool = { false }
    ) throws -> AlbumCandidateIndex? {
        try walk(scope: scope, libraryGeneration: libraryGeneration).advance(in: catalog, shouldStop: isCancelled)
    }
}
