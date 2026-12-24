import Foundation
import os

public enum SongloftPlaybackContext {
    private static let active = OSAllocatedUnfairLock<(String, Int64, Int64)?>(initialState: nil)
    public static func playlistID(sourceID: String, trackID: Int64) -> Int64? {
        active.withLock { value in
            guard let (source, track, playlist) = value, source == sourceID, track == trackID else { return nil }
            return playlist
        }
    }
    public static func set(sourceID: String, trackID: Int64, playlistID: Int64) {
        active.withLock { $0 = (sourceID, trackID, playlistID) }
    }
    public static func reset() { active.withLock { $0 = nil } }

    public static func mirror(_ id: String?) -> (source: String, playlist: Int64)? {
        guard let id, id.hasPrefix(ServerPlaylistIdentity.playlistIDPrefix),
              let dot = id.lastIndex(of: "."), let playlist = Int64(id[id.index(after: dot)...]), playlist > 0 else { return nil }
        let source = String(id[..<dot].dropFirst(ServerPlaylistIdentity.playlistIDPrefix.count))
        return source.isEmpty ? nil : (source, playlist)
    }
}

public struct SongloftProgress: Decodable, Sendable, Equatable {
    public struct Item: Decodable, Sendable, Equatable { public let id: Int64 }
    public let song: Item?
    public let positionMs: Int64
    public let playMode: String
    public let completed: Bool
    public let invalid: Bool
    public let version: Int64
    public let updatedAt: String?

    public var position: Double { Double(max(0, positionMs)) / 1_000 }
    public var resumableTrack: Int64? {
        guard !invalid, !completed, let id = song?.id, id > 0 else { return nil }
        return id
    }
}

public struct SongloftProgressWrite: Codable, Sendable, Equatable {
    public let version: Int64
    public let songID: Int64
    public let positionMs: Int64
    public let playMode: String?
    public let completed: Bool
    enum CodingKeys: String, CodingKey {
        case version, songID = "song_id", positionMs = "position_ms", playMode = "play_mode", completed
    }

    fileprivate init(version: Int64, replacingVersionOf other: Self) {
        self.version = version
        songID = other.songID
        positionMs = other.positionMs
        playMode = other.playMode
        completed = other.completed
    }

    public init?(version: Int64, songID: Int64, seconds: Double, playMode: String? = nil, completed: Bool = false) {
        guard version >= 0, songID > 0, seconds >= 0, seconds.isFinite,
              let ms = Int64(exactly: (seconds * 1_000).rounded()) else { return nil }
        self.version = version
        self.songID = songID
        positionMs = ms
        self.playMode = playMode
        self.completed = completed
    }
}

public protocol SongloftProgressAccess: Sendable {
    func playlistProgress(id: Int64) async throws -> SongloftProgress
    func setPlaylistProgress(id: Int64, update: SongloftProgressWrite) async throws -> SongloftProgress
    func clearPlaylistProgress(id: Int64) async throws
}

extension SongloftServiceClient: SongloftProgressAccess {
    public func playlistProgress(id: Int64) async throws -> SongloftProgress {
        guard id > 0 else { throw SongloftServiceError.invalidResponse }
        let result: SongloftProgress = try await json(path: "/playlists/\(id)/playback-progress")
        guard result.version >= 0, result.positionMs >= 0 else { throw SongloftServiceError.invalidResponse }
        return result
    }

    public func setPlaylistProgress(id: Int64, update: SongloftProgressWrite) async throws -> SongloftProgress {
        guard id > 0 else { throw SongloftServiceError.invalidResponse }
        let payload = try JSONEncoder().encode(update)
        let (bytes, _) = try await data(path: "/playlists/\(id)/playback-progress", method: "PUT", body: payload)
        guard let result = try? SongloftAPIProtocol.decoder().decode(SongloftProgress.self, from: bytes),
              result.version > update.version, result.song?.id == update.songID, !result.invalid else {
            throw SongloftServiceError.invalidResponse
        }
        return result
    }

    public func clearPlaylistProgress(id: Int64) async throws {
        guard id > 0 else { throw SongloftServiceError.invalidResponse }
        _ = try await data(path: "/playlists/\(id)/playback-progress", method: "DELETE")
    }
}

/// One writer per player. A write may only advance a version observed by this listening session.
@MainActor
public final class SongloftPlaybackSession {
    public struct Start: Sendable {
        public let songID: String?
        public let seconds: Double
        public let mode: String?
        public let completed: Bool
        public let restartFromBeginning: Bool
    }
    private final class Binding {
        let remote: any SongloftProgressAccess
        let source: String
        let playlist: Int64
        let key: String
        var version: Int64?
        var closed = false
        var last: SongloftProgressWrite?
        var pending: SongloftProgressWrite?
        var terminalTrack: Int64?
        init(remote: any SongloftProgressAccess, source: String, playlist: Int64, scope: String) {
            self.remote = remote
            self.source = source
            self.playlist = playlist
            key = "songloft.pending." + SongloftAPIProtocol.digest("\(source)|\(scope)|\(playlist)")
        }
    }

    /// Seconds of listening between two automatic saves. Behind another app or a locked screen nobody follows the
    /// position live: a request every few seconds only keeps the radio awake. Pausing, changing songs and leaving
    /// the foreground still save at once.
    public static let saveInterval: TimeInterval = 5
    public static let backgroundSaveInterval: TimeInterval = 30

    private let defaults: UserDefaults
    /// Where versions up to 1.15.2 kept an unsent write.
    private let legacyDefaults: UserDefaults
    private var binding: Binding?
    private var writers: [String: Task<Void, Never>] = [:]
    private var lastSave: TimeInterval?
    private var selected: (id: String, track: Int64)?
    private var request = UUID()
    // crash-pattern: allow playback-progress-in-shared-settings 只从旧版本的那份里取走没送到的进度，新的不写进去
    public init(defaults: UserDefaults = PlaybackProgressDefaults.store, legacyDefaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.legacyDefaults = legacyDefaults
    }
    public var active: Bool { binding != nil }
    public var activeSource: String? { binding?.source }

    @discardableResult public func reset() -> UUID {
        request = UUID()
        binding = nil
        lastSave = nil
        selected = nil
        SongloftPlaybackContext.reset()
        return request
    }
    public func current(_ ticket: UUID) -> Bool { ticket == request && !Task.isCancelled }

    public func open(_ ticket: UUID, access: any SongloftProgressAccess, source: String,
                     playlist: Int64, scope: String) async -> Start? {
        let b = Binding(remote: access, source: source, playlist: playlist, scope: scope)
        await writers[b.key]?.value
        guard current(ticket) else { return nil }
        defer { if current(ticket) { binding = b } }
        do {
            var state = try await access.playlistProgress(id: playlist)
            guard current(ticket) else { return nil }
            if let bytes = PlaybackProgressDefaults.migrating([b.key], from: legacyDefaults, to: defaults).data(forKey: b.key),
               let pending = try? JSONDecoder().decode(SongloftProgressWrite.self, from: bytes) {
                if pending.version == state.version {
                    state = try await access.setPlaylistProgress(id: playlist, update: pending)
                }
                defaults.removeObject(forKey: b.key)
            }
            guard current(ticket) else { return nil }
            b.version = state.version
            let id = state.resumableTrack.map { SongloftAPIProtocol.digest("\(source):songloft:\($0)") }
            return Start(songID: id, seconds: state.position, mode: state.playMode.isEmpty ? nil : state.playMode,
                         completed: state.completed,
                         restartFromBeginning: state.completed || state.invalid || (state.song == nil && state.version > 0))
        } catch {
            if Self.definitiveFailure(error) { defaults.removeObject(forKey: b.key) }
            return nil
        }
    }

    public func select(_ song: Song?) {
        guard let b = binding else { return }
        guard let song, song.sourceID == b.source, let track = SongloftAPIProtocol.trackID(from: song.filePath) else {
            reset()
            return
        }
        if selected?.id != song.id {
            selected = (song.id, track)
            lastSave = nil
            b.terminalTrack = nil
        }
        SongloftPlaybackContext.set(sourceID: song.sourceID, trackID: track, playlistID: b.playlist)
    }

    public func save(songID: String, seconds: Double, mode: String?, force: Bool, completed: Bool = false,
                     every interval: TimeInterval = SongloftPlaybackSession.saveInterval) {
        guard let b = binding, !b.closed, let version = b.version, let item = selected,
              item.id == songID, seconds.isFinite, seconds >= 0, b.terminalTrack != item.track else { return }
        // The first save of a song is not stretched: it is what tells the server which song is playing.
        if !force, !completed, abs(seconds - (lastSave ?? 0)) < (lastSave == nil ? Self.saveInterval : interval) { return }
        guard let snapshot = SongloftProgressWrite(version: version, songID: item.track, seconds: seconds,
                                                   playMode: mode, completed: completed) else { return }
        if let last = b.last, last.songID == snapshot.songID, last.positionMs == snapshot.positionMs,
           last.completed == completed, last.playMode == mode { return }
        b.last = snapshot
        lastSave = seconds
        if completed { b.terminalTrack = item.track }
        // Coalesce seeks while the server is busy. Persist the newest cursor before suspension.
        b.pending = snapshot
        defaults.set(try? JSONEncoder().encode(snapshot), forKey: b.key)
        guard writers[b.key] == nil else { return }
        writers[b.key] = Task { [weak self, defaults] in
            defer { self?.writers[b.key] = nil }
            while let next = b.pending, !b.closed, let base = b.version {
                b.pending = nil
                let update = SongloftProgressWrite(version: base, replacingVersionOf: next)
                defaults.set(try? JSONEncoder().encode(update), forKey: b.key)
                do {
                    let accepted = try await b.remote.setPlaylistProgress(id: b.playlist, update: update)
                    b.version = accepted.version
                    if b.pending == nil { defaults.removeObject(forKey: b.key) }
                } catch {
                    if Self.definitiveFailure(error) {
                        b.closed = true
                        defaults.removeObject(forKey: b.key)
                    } else if b.pending == nil {
                        b.last = nil
                    }
                }
            }
        }
    }

    public func drain() async {
        for writer in writers.values { await writer.value }
    }

    private static func definitiveFailure(_ error: Error) -> Bool {
        guard case SongloftServiceError.badServerResponse(let status) = error else { return false }
        return [400, 403, 404, 409].contains(status)
    }
}
