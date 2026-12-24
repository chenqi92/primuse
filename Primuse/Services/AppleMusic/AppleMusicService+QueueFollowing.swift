import Foundation
import MusicKit
import PrimuseKit

/// Which row of Primuse's queue the system player is on. The matching itself
/// is `AppleMusicQueueFollower`; this hands it what MusicKit lists.
extension AppleMusicService {
    typealias SystemQueueEntry = MusicKit.MusicPlayer.Queue.Entry
    /// How often a start looks again, 50 ms apart, when the list is behind the current entry.
    private static let looksForStart = 10

    static func song(in entry: SystemQueueEntry) -> MusicKit.Song? {
        if case .song(let song) = entry.item { return song }
        return entry.transientItem as? MusicKit.Song
    }

    static func described(_ entry: SystemQueueEntry) -> AppleMusicQueueFollower.Entry {
        AppleMusicQueueFollower.Entry(
            id: entry.id, song: song(in: entry).map(AppleMusicLibraryService.trackIdentity),
            title: entry.title, subtitle: entry.subtitle
        )
    }

    /// `entryIDs` are Primuse's queue rows; without them MusicKit plays a list of its own.
    func setManagedQueue(
        songs: [MusicKit.Song], entryIDs: [UUID]?, entries: [SystemQueueEntry], startingAt index: Int
    ) {
        installedManagedQueue.reset()
        queueFollower = entryIDs.flatMap { entryIDs in
            AppleMusicQueueFollower(
                songs: songs.map(AppleMusicLibraryService.trackIdentity), entryIDs: entryIDs,
                nativeEntryIDs: entries.map(\.id), startingAt: index
            )
        }
        managedQueueSongs = songs
    }

    func matchManagedQueue(isPoll: Bool = false) {
        guard queueFollower != nil else { return }
        let entries = Array(ApplicationMusicPlayer.shared.queue.entries)
        queueFollower?.matchQueue(nativeIDs: entries.map(\.id), isPoll: isPoll) { Self.described(entries[$0]) }
    }

    /// After a queue was handed over: the entry of the row it starts at. When no entry can be
    /// matched to that row, it is the one MusicKit starts with. MusicKit can have the current entry
    /// before the list. A song that is queued more than once then waits a moment for the list, which
    /// tells the copies apart, for as long as the start `isWanted`.
    func matchInstalledQueue(while isWanted: () -> Bool) async -> SystemQueueEntry? {
        guard queueFollower != nil else { return nil }
        for looksLeft in (0...Self.looksForStart).reversed() {
            matchManagedQueue()
            let current = ApplicationMusicPlayer.shared.queue.currentEntry
            let entries = Array(ApplicationMusicPlayer.shared.queue.entries)
            switch queueFollower?.start(
                with: current.map { Self.described($0) }, among: entries.map(\.id), canWait: looksLeft > 0
            ) {
            case .current:
                matchManagedQueue()
                return current
            case .listed(let id):
                return entries.first { $0.id == id }
            case .undecided:
                try? await Task.sleep(for: .milliseconds(50))
                guard isWanted() else { return nil }
            case .unknown, nil:
                return nil
            }
        }
        return nil
    }

    func followedPosition(of current: SystemQueueEntry?) -> AppleMusicQueueFollower.Position {
        guard let current, queueFollower != nil else { return .unknown }
        let position = queueFollower?.follow(
            current.id, among: ApplicationMusicPlayer.shared.queue.entries.map(\.id)
        ) { Self.described(current) }
        return position ?? .unknown
    }

    func followedEntryID(of current: SystemQueueEntry?) -> UUID? {
        let position = followedPosition(of: current)
        return queueFollower?.entryID(at: position)
    }

    /// The song to show for an entry nothing in Primuse stands for. Nil when the entry only names
    /// the song Primuse already has for it.
    func songStandingIn(
        for entry: AppleMusicQueueFollower.Entry, artworkURL: () -> String?, in library: AppleMusicLibraryService
    ) -> PrimuseKit.Song? {
        if let nowPlayingSong {
            if entry.names(AppleMusicLibraryService.trackIdentity(nowPlayingSong)) { return nil }
            // One song was handed over. However MusicKit writes its title, nothing else can play.
            if queueFollower == nil, managedQueueSongs.count == 1 { return nil }
        }
        let count = ApplicationMusicPlayer.shared.queue.entries.count
        plog("Apple Music plays an entry outside the queue; showing its name "
            + "rows=\(queueFollower?.songIDs.count ?? 0) entries=\(count)")
        return library.song(namedByEntry: entry.title, subtitle: entry.subtitle, artworkURL: artworkURL())
    }

    func rememberInstalledManagedQueue(attemptID: UUID) {
        guard let queueFollower else { return }
        let nativeEntryIDs = ApplicationMusicPlayer.shared.queue.entries.map(\.id)
        installedManagedQueue.complete(
            attemptID: attemptID, songIDs: queueFollower.songIDs, entryIDs: queueFollower.entryIDs,
            nativeEntryIDs: nativeEntryIDs
        )
        #if DEBUG && os(iOS)
        if PlayerUIUpdateDiagnostics.isEnabled {
            plog("UIProbe managedQueue installed requested=\(queueFollower.entryIDs.count) accepted=\(nativeEntryIDs.count)")
        }
        #endif
    }

    /// Primuse cleared its queue: MusicKit keeps the entry that plays and nothing after it.
    func retainCurrentManagedQueueEntry() {
        installedManagedQueue.reset()
        matchManagedQueue()
        guard let current = ApplicationMusicPlayer.shared.queue.currentEntry,
              case .row(let row) = followedPosition(of: current),
              managedQueueSongs.indices.contains(row) else { return }
        managedQueueSongs = [managedQueueSongs[row]]
        queueFollower?.keepOnly(row: row, native: current.id)
        ApplicationMusicPlayer.shared.queue.entries = [current]
        prepareForPrimuseManagedQueue()
    }
}
