import Foundation

/// MusicKit can resume a recently skipped occurrence at its previous time.
/// Native entry identifiers can be reminted during an edit, so track the
/// original Primuse queue occurrence within one playback request.
public struct AppleMusicReturnPositionPolicy: Sendable {
    private struct Sample: Sendable {
        let id: UUID
        let time: TimeInterval
        let uptime: TimeInterval
    }

    private var active: Sample?
    private var departures: [Sample] = []
    private var returning: Sample?
    private var correction: Sample?

    public init() {}

    /// A seek can take a moment to reach the native clock. A queue replacement
    /// in that window must not write the old position back over it.
    public func isCorrecting(_ id: UUID, at uptime: TimeInterval) -> Bool {
        guard let correction else { return false }
        return correction.id == id && uptime - correction.uptime < 1.5
    }

    public mutating func observe(
        entryID: UUID, time: TimeInterval, at uptime: TimeInterval, crossfade: TimeInterval,
        isPlaying: Bool = true
    ) -> Bool {
        let validClock = isPlaying && time.isFinite && time >= 0
        let sample = Sample(id: entryID, time: validClock ? time : 0, uptime: uptime)
        guard let previous = active else {
            active = sample
            return false
        }
        if previous.id == entryID {
            guard validClock else { return false }
            if isCorrecting(entryID, at: uptime), time > 3 { return false }
        } else {
            // The lock screen can skip through paused entries between two playing samples.
            let old = departures.last { $0.id == entryID }
            departures.removeAll { $0.id == entryID || $0.id == previous.id || uptime - $0.uptime > 90 }
            if previous.time > 3 {
                if departures.count >= 16 { departures.removeFirst() }
                departures.append(previous)
            }
            returning = nil
            if let old, uptime - old.uptime <= 90 {
                returning = Sample(id: entryID, time: old.time, uptime: uptime)
            }
        }
        active = sample
        correction = nil
        // A long gap can hide an entire transition or a user seek. Do not
        // rewind music that has genuinely played while observations were suspended.
        guard uptime - previous.uptime <= 3 else {
            departures.removeAll()
            returning = nil
            return false
        }
        // Entry and clock need not arrive together. Keep the return eligible
        // briefly if the first reading is paused or still zero.
        guard let candidate = returning else { return false }
        guard uptime - candidate.uptime <= 1.5 else {
            returning = nil
            return false
        }
        guard validClock, time > max(3, crossfade + 1) else { return false }
        returning = nil
        guard time >= candidate.time - 2, time <= candidate.time + 8 else { return false }
        active = Sample(id: entryID, time: 0, uptime: uptime)
        correction = active
        return true
    }
}

/// Pure policy for deciding whether a MusicKit queue snapshot may replace
/// Primuse's canonical playback queue.
public enum AppleMusicQueueMirrorPolicy {
    /// Local-library entries can expose display metadata without a Song item.
    /// Resolve only an unambiguous identity; an entry ID is not a music item ID.
    public static func songID(
        resolvedIdentity: AppleMusicTrackIdentity?,
        entryTitle: String,
        entrySubtitle: String?,
        identities: AppleMusicTrackIdentityIndex
    ) -> String? {
        identities.canonicalID(for: resolvedIdentity ?? AppleMusicTrackIdentity(
            itemID: "", title: entryTitle, artist: entrySubtitle
        ))
    }

    /// A filtered native queue can identify a unique song without resolving
    /// every entry. Repeated occurrences still require the full order mapping.
    public static func uniqueEntryID(
        songID: String?, expectedSongIDs: [String], queueEntryIDs: [UUID]
    ) -> UUID? {
        guard let songID, expectedSongIDs.count == queueEntryIDs.count,
              let index = expectedSongIDs.firstIndex(of: songID),
              !expectedSongIDs[(index + 1)...].contains(songID) else { return nil }
        return queueEntryIDs[index]
    }

    /// Bind repeated occurrences only after the complete song order matches.
    /// Other unresolved entries must not block a uniquely identified song.
    public static func resolvedEntryIDs(
        nativeEntryIDs: [String],
        nativeSongIDs: [String?],
        expectedSongIDs: [String],
        queueEntryIDs: [UUID]
    ) -> [String: UUID]? {
        guard !queueEntryIDs.isEmpty,
              nativeEntryIDs.count == nativeSongIDs.count,
              expectedSongIDs.count == queueEntryIDs.count,
              Set(nativeEntryIDs).count == nativeEntryIDs.count,
              Set(queueEntryIDs).count == queueEntryIDs.count else { return nil }
        if nativeSongIDs.count == expectedSongIDs.count,
           zip(nativeSongIDs, expectedSongIDs).allSatisfy({ $0 == $1 }) {
            return Dictionary(uniqueKeysWithValues: zip(nativeEntryIDs, queueEntryIDs))
        }
        var resolved: [String: UUID] = [:]
        let nativeOccurrences = Dictionary(grouping: nativeSongIDs.compactMap { $0 }, by: { $0 })
        let expectedOccurrences = Dictionary(grouping: zip(expectedSongIDs, queueEntryIDs), by: { $0.0 })
        for (nativeID, songID) in zip(nativeEntryIDs, nativeSongIDs) {
            guard let songID, nativeOccurrences[songID]?.count == 1,
                  let occurrences = expectedOccurrences[songID], occurrences.count == 1 else { continue }
            resolved[nativeID] = occurrences[0].1
        }
        return resolved.isEmpty ? nil : resolved
    }

    public static func isActiveSession(
        sessionGeneration: UInt64,
        activeGeneration: UInt64,
        isCancelled: Bool
    ) -> Bool {
        sessionGeneration == activeGeneration && !isCancelled
    }

    public static func shouldApplySnapshot(
        sessionGeneration: UInt64,
        activeGeneration: UInt64,
        isCancelled: Bool,
        primuseOwnsCanonicalQueue: Bool,
        snapshotCount: Int
    ) -> Bool {
        isActiveSession(
            sessionGeneration: sessionGeneration,
            activeGeneration: activeGeneration,
            isCancelled: isCancelled
        )
            && !primuseOwnsCanonicalQueue
            && snapshotCount > 0
    }
}
