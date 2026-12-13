import CryptoKit
import Foundation

public protocol ListeningHistorySyncEvent: Codable, Identifiable, Sendable where ID == String {
    var playedAt: Date { get }
}

/// The recent singleton stays readable by older clients. Archive records use an
/// object, never a top-level array, because old readers assume every array is
/// the singleton. Only confirmed archive records retire pending database rows.
public enum ListeningHistorySync {
    public static let singleton = "primuse.listeningStats.singleton"
    public static let prefix = "primuse.listeningStats.v2."
    public static let tailLimit = 256
    public static let pageLimit = 512
    public static let batchLimit = 4
    public static let byteLimit = 900_000

    public struct Page<Event: ListeningHistorySyncEvent>: Sendable {
        public let id: String
        public let entries: [Event]
        public let payload: Data
    }

    private struct Envelope<Event: ListeningHistorySyncEvent>: Codable {
        let version: Int
        let entries: [Event]
    }

    public enum Failure: Error { case oversizedEvent, invalidPage }

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    private static func month(_ date: Date) -> Int {
        let parts = utc.dateComponents([.year, .month], from: date)
        return (parts.year ?? 0) * 100 + (parts.month ?? 0)
    }

    /// The newest instant lets a clear replace whole, obsolete pages with
    /// tombstones using only their record names. Never put song IDs in a name.
    private static func id<Event: ListeningHistorySyncEvent>(_ entries: [Event]) throws -> String {
        guard let newest = entries.first?.playedAt else { throw Failure.invalidPage }
        let encoded = try JSONEncoder().encode(entries.map(\.id))
        let digest = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
        let instant = String(newest.timeIntervalSince1970.bitPattern, radix: 16)
        return "\(prefix)\(month(newest)).\(instant).\(digest)"
    }

    public static func isObsolete(_ id: String, clearedAt: Date?) -> Bool {
        guard let clearedAt, id.hasPrefix(prefix) else { return false }
        let parts = id.dropFirst(prefix.count).split(separator: ".")
        guard parts.count == 3, Int(parts[0]) != nil,
              let bits = UInt64(parts[1], radix: 16), parts[2].count == 64 else { return false }
        let seconds = TimeInterval(bitPattern: bits)
        return seconds.isFinite && seconds < clearedAt.timeIntervalSince1970
    }

    /// Input is one bounded pending page in (playedAt, id) descending order.
    /// Leave an open month in the singleton only while *all* its pending rows
    /// fit there. Imported or displaced rows must be archived immediately.
    public static func pages<Event: ListeningHistorySyncEvent>(
        pending: [Event], tail: [Event], clearedAt: Date?, now: Date = Date(),
        byteLimit: Int = byteLimit
    ) throws -> [Page<Event>] {
        var seen = Set<String>()
        let currentMonth = month(now)
        let tailIDs = Set(tail.prefix(tailLimit).map(\.id))
        let cutoff = (clearedAt ?? .distantPast).timeIntervalSinceReferenceDate
        let usable = pending.prefix(pageLimit * batchLimit).filter {
            $0.playedAt.timeIntervalSinceReferenceDate >= cutoff && seen.insert($0.id).inserted
        }
        var remaining = usable[...]
        var result: [Page<Event>] = []
        while let first = remaining.first, result.count < batchLimit {
            let key = month(first.playedAt)
            let group = remaining.prefix(pageLimit).prefix { month($0.playedAt) == key }
            if key == currentMonth, group.count < tailLimit, group.allSatisfy({ tailIDs.contains($0.id) }) {
                remaining = remaining.dropFirst(group.count)
                continue
            }
            var entries = Array(group)
            var data = try encode(entries)
            while data.count > byteLimit {
                guard entries.count > 1 else { throw Failure.oversizedEvent }
                entries = Array(entries.prefix(entries.count / 2))
                data = try encode(entries)
            }
            result.append(Page(id: try id(entries), entries: entries, payload: data))
            remaining = remaining.dropFirst(entries.count)
        }
        return result
    }

    public static func encode<Event: ListeningHistorySyncEvent>(_ entries: [Event]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let raw = try encoder.encode(Envelope(version: 2, entries: entries))
        return try (raw as NSData).compressed(using: .zlib) as Data
    }

    public static func decode<Event: ListeningHistorySyncEvent>(
        _ payload: Data, id recordID: String, clearedAt: Date?, as: Event.Type
    ) throws -> [Event] {
        guard payload.count <= byteLimit else { throw Failure.invalidPage }
        let raw = try (Data(payload) as NSData).decompressed(using: .zlib) as Data
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let envelope = try decoder.decode(Envelope<Event>.self, from: raw)
        let entries = envelope.entries
        guard envelope.version == 2, entries.count <= pageLimit else { throw Failure.invalidPage }
        if entries.isEmpty {
            guard isObsolete(recordID, clearedAt: clearedAt) else { throw Failure.invalidPage }
        } else {
            guard try id(entries) == recordID else { throw Failure.invalidPage }
        }
        return entries
    }
}
