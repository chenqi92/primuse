import CryptoKit
import Foundation

/// A source's strongest truthful server-side listening-statistics capability.
public enum ServerListeningStatsCapability: String, Codable, Equatable, Sendable {
    /// The service has no reliable read API for authoritative listening data.
    case unavailable
    /// The service exposes per-track cumulative counters and an optional last-played date.
    case aggregate
    /// The service exposes individual play timestamps and can fall back to cumulative counters.
    case eventHistoryWithAggregateFallback
}

public extension MusicSourceType {
    var serverListeningStatsCapability: ServerListeningStatsCapability {
        switch self {
        case .airsonic, .gonic, .zspace, .songloft,
             .jellyfin, .emby:
            return .aggregate
        case .subsonic, .navidrome, .plex:
            return .eventHistoryWithAggregateFallback
        case .synology, .qnap, .ugreen, .fnos,
             .webdav, .openList, .smb, .ftp, .sftp, .nfs, .upnp, .s3,
             .fnMusic, .daoliyu, .audiobookshelf, .synologyAudioStation, .tingReader,
             .baiduPan, .aliyunDrive, .googleDrive, .oneDrive,
             .dropbox, .drime, .pan115, .pan123, .guangya, .pcloud, .infiniCloud,
             .appleMusic, .local, .appleMusicLibrary:
            return .unavailable
        }
    }
}

public enum ServerListeningStatsTemporalDetail: String, Codable, Equatable, Sendable {
    /// Only per-track counters retained by the service are known.
    case aggregate
    /// Each play has a server-provided timestamp.
    case events
}

public enum ServerListeningStatsDurationAvailability: String, Codable, Equatable, Sendable {
    /// The source does not expose the amount of audio actually listened to.
    case unavailable
    /// Each event includes an authoritative listened duration.
    case actual
}

public struct ServerListeningContent: Codable, Equatable, Sendable {
    public let songID: String
    public let filePath: String
    public let genre: String?
    public let serverLibraryID: String?

    public init(songID: String, filePath: String, genre: String? = nil, serverLibraryID: String? = nil) {
        self.songID = songID
        self.filePath = filePath
        self.genre = genre
        self.serverLibraryID = serverLibraryID
    }
}

public struct ServerListeningTrackAggregate: Codable, Equatable, Sendable {
    public let remoteTrackID: String
    public let title: String
    public let artist: String?
    public let album: String?
    public let playCount: Int
    public let lastPlayedAt: Date?
    public let content: ServerListeningContent?

    public init(
        remoteTrackID: String,
        title: String,
        artist: String? = nil,
        album: String? = nil,
        playCount: Int,
        lastPlayedAt: Date? = nil,
        content: ServerListeningContent? = nil
    ) {
        self.remoteTrackID = remoteTrackID
        self.title = title
        self.artist = artist
        self.album = album
        self.playCount = max(0, playCount)
        self.lastPlayedAt = lastPlayedAt
        self.content = content
    }
}

public struct ServerListeningEvent: Codable, Equatable, Sendable {
    public let id: String
    public let remoteTrackID: String
    public let title: String
    public let artist: String?
    public let album: String?
    public let playedAt: Date
    public let listenedSeconds: TimeInterval?
    public let content: ServerListeningContent?

    public init(
        id: String,
        remoteTrackID: String,
        title: String,
        artist: String? = nil,
        album: String? = nil,
        playedAt: Date,
        listenedSeconds: TimeInterval? = nil,
        content: ServerListeningContent? = nil
    ) {
        self.id = id
        self.remoteTrackID = remoteTrackID
        self.title = title
        self.artist = artist
        self.album = album
        self.playedAt = playedAt
        self.listenedSeconds = listenedSeconds.map { max(0, $0) }
        self.content = content
    }
}

/// A fully collected, account-scoped response returned by one connector.
public struct ServerListeningStatsPayload: Codable, Equatable, Sendable {
    public let accountFingerprint: String
    public let temporalDetail: ServerListeningStatsTemporalDetail
    public let durationAvailability: ServerListeningStatsDurationAvailability
    public let tracks: [ServerListeningTrackAggregate]
    public let events: [ServerListeningEvent]
    /// Optional cumulative counter alongside a potentially shorter event history.
    /// This is never distributed across dates or used to synthesize missing plays.
    public let allTimePlayCount: Int?
    /// Per-track counters allow content filtering without estimating totals from a shorter event window.
    public let cumulativeTracks: [ServerListeningTrackAggregate]?

    public init(
        accountFingerprint: String,
        temporalDetail: ServerListeningStatsTemporalDetail,
        durationAvailability: ServerListeningStatsDurationAvailability = .unavailable,
        tracks: [ServerListeningTrackAggregate] = [],
        events: [ServerListeningEvent] = [],
        allTimePlayCount: Int? = nil,
        cumulativeTracks: [ServerListeningTrackAggregate]? = nil
    ) {
        self.accountFingerprint = accountFingerprint
        self.temporalDetail = temporalDetail
        self.durationAvailability = durationAvailability
        self.tracks = tracks
        self.events = events
        self.allTimePlayCount = allTimePlayCount
        self.cumulativeTracks = cumulativeTracks
    }

    public var isStructurallyValid: Bool {
        guard !accountFingerprint.isEmpty,
              allTimePlayCount.map({ $0 >= 0 }) ?? true else { return false }
        switch temporalDetail {
        case .aggregate:
            return events.isEmpty && durationAvailability == .unavailable && allTimePlayCount == nil
        case .events:
            guard tracks.isEmpty else { return false }
            if durationAvailability == .actual {
                return events.allSatisfy { $0.listenedSeconds != nil }
            }
            return events.allSatisfy { $0.listenedSeconds == nil }
        }
    }
}

/// A cacheable server snapshot. The configuration and account fingerprints prevent
/// records from being reused across edited sources or different server accounts.
public struct ServerListeningStatsSnapshot: Codable, Equatable, Sendable, Identifiable {
    public var id: String { sourceID + ":" + configurationFingerprint }

    public let sourceID: String
    public let sourceType: MusicSourceType
    public let configurationFingerprint: String
    public let fetchedAt: Date
    public let payload: ServerListeningStatsPayload

    public init(
        sourceID: String,
        sourceType: MusicSourceType,
        configurationFingerprint: String,
        fetchedAt: Date,
        payload: ServerListeningStatsPayload
    ) {
        self.sourceID = sourceID
        self.sourceType = sourceType
        self.configurationFingerprint = configurationFingerprint
        self.fetchedAt = fetchedAt
        self.payload = payload
    }

    public func isValid(for source: MusicSource) -> Bool {
        sourceID == source.id
            && sourceType == source.type
            && configurationFingerprint == ServerListeningStatsFingerprint.configuration(for: source)
            && payload.isStructurallyValid
            && source.type.serverListeningStatsCapability != .unavailable
            && capabilityAcceptsPayload
    }

    private var capabilityAcceptsPayload: Bool {
        switch sourceType.serverListeningStatsCapability {
        case .unavailable:
            return false
        case .aggregate:
            return payload.temporalDetail == .aggregate
        case .eventHistoryWithAggregateFallback:
            return true
        }
    }
}

public enum ServerListeningStatsRange: String, Codable, CaseIterable, Identifiable, Sendable {
    case week
    case month
    case year
    case all

    public var id: String { rawValue }

    public func startDate(relativeTo now: Date, calendar: Calendar = .current) -> Date? {
        switch self {
        case .week: return calendar.dateInterval(of: .weekOfYear, for: now)?.start
        case .month: return calendar.dateInterval(of: .month, for: now)?.start
        case .year: return calendar.dateInterval(of: .year, for: now)?.start
        case .all: return nil
        }
    }
}

public enum ServerListeningStatsFingerprint {
    public static func configuration(for source: MusicSource) -> String {
        let connectionJSON: String
        if let configuration = source.connectionConfiguration,
           let data = try? sortedEncoder.encode(configuration) {
            connectionJSON = String(decoding: data, as: UTF8.self)
        } else {
            connectionJSON = ""
        }
        return hash(components: [
            source.id,
            source.type.rawValue,
            normalized(source.host),
            source.port.map(String.init) ?? "",
            source.useSsl ? "1" : "0",
            normalized(source.username),
            normalized(source.basePath),
            source.authType.rawValue,
            connectionJSON,
            source.modifiedAt.timeIntervalSince1970.description,
        ])
    }

    public static func account(
        service: String,
        endpoint: String,
        accountIdentifier: String
    ) -> String {
        hash(components: [
            normalized(service),
            normalized(endpoint),
            normalized(accountIdentifier),
        ])
    }

    public static func hash(components: [String]) -> String {
        let canonical = components.joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func normalized(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }

    private static let sortedEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}
