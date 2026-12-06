import Foundation

/// A remote `.wav` row can predate DTS-CD content classification. In that
/// case the carrier still looks like ordinary PCM to the native range decoder,
/// so an unavailable probe must fail safe to a complete-file decode path.
public enum RemoteWAVPlaybackPolicy {
    public enum ProbeOutcome: Sendable, Equatable {
        case pcm
        case dts
        case unavailable
    }

    public static func requiresCompleteFile(
        persistedFormat: AudioFormat,
        probeOutcome: ProbeOutcome
    ) -> Bool {
        guard persistedFormat == .wav else { return false }
        return probeOutcome != .pcm
    }
}

/// Caches definite RIFF PCM vs DTS-in-WAV probe results by physical file
/// identity so CUE tracks sharing one disc image (and repeated plays) never
/// re-probe the network on every track transition.
public final class RemoteWAVProbeCache: @unchecked Sendable {
    public struct Entry: Equatable, Sendable {
        public let outcome: RemoteWAVPlaybackPolicy.ProbeOutcome
        public let header: WAVEHeaderParser.AudioInfo?

        public init(
            outcome: RemoteWAVPlaybackPolicy.ProbeOutcome,
            header: WAVEHeaderParser.AudioInfo? = nil
        ) {
            self.outcome = outcome
            self.header = header
        }
    }

    public static let shared = RemoteWAVProbeCache()

    private let capacity: Int
    private let lock = NSLock()
    private var entries: [String: (entry: Entry, stamp: UInt64)] = [:]
    private var stamp: UInt64 = 0

    public init(capacity: Int = 128) {
        self.capacity = max(1, capacity)
    }

    public func entry(for key: String) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard var found = entries[key] else { return nil }
        stamp &+= 1
        found.stamp = stamp
        entries[key] = found
        return found.entry
    }

    public func store(_ entry: Entry, for key: String) {
        guard entry.outcome != .unavailable else { return }
        lock.lock()
        defer { lock.unlock() }
        stamp &+= 1
        entries[key] = (entry, stamp)
        while entries.count > capacity,
              let oldest = entries.min(by: { $0.value.stamp < $1.value.stamp }) {
            entries.removeValue(forKey: oldest.key)
        }
    }

    public func removeAll() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}
