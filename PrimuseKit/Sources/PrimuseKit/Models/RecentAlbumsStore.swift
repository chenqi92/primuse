import Darwin
import Foundation

/// Stores recent album info in App Group UserDefaults for Widget access.
public struct RecentAlbumEntry: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let artistName: String
    public let coverImageName: String?
    /// What a widget tap plays: the library album and the song last heard in
    /// it. Nil in entries written before taps existed.
    public let albumID: String?
    public let songID: String?
    /// Books and podcast shows are recorded too; the listening desk's music
    /// tile skips them. Nil when not known (older entries).
    public let listeningSpace: ListeningSpace?

    public init(id: String, title: String, artistName: String, coverImageName: String?,
                albumID: String? = nil, songID: String? = nil, listeningSpace: ListeningSpace? = nil) {
        self.id = id
        self.title = title
        self.artistName = artistName
        self.coverImageName = coverImageName
        self.albumID = albumID
        self.songID = songID
        self.listeningSpace = listeningSpace
    }

    /// The same entry with its cover withheld (privacy scope below covers).
    public func withoutCover() -> RecentAlbumEntry {
        RecentAlbumEntry(id: id, title: title, artistName: artistName, coverImageName: nil,
                         albumID: albumID, songID: songID, listeningSpace: listeningSpace)
    }
}

public enum RecentAlbumsStore {
    private static let key = "recentAlbums"
    private static let maxCount = 8
    // Only the app writes this snapshot; widgets read the complete Data value.
    // Serialize app writers without holding a file lock across iOS suspension.
    private static let lock = NSLock()

    public static func load() -> [RecentAlbumEntry] {
        load(from: UserDefaults(suiteName: PrimuseConstants.appGroupIdentifier))
    }

    static func load(from defaults: UserDefaults?) -> [RecentAlbumEntry] {
        lock.withLock { loadUnlocked(from: defaults) }
    }

    private static func loadUnlocked(from defaults: UserDefaults?) -> [RecentAlbumEntry] {
        guard let data = defaults?.data(forKey: key) else {
            return []
        }
        return (try? JSONDecoder().decode(Snapshot.self, from: data))?.albums ?? []
    }

    private struct Snapshot: Decodable {
        var albums: [RecentAlbumEntry] = []

        init(from decoder: any Decoder) throws {
            var entries = try decoder.unkeyedContainer()
            var seen: Set<String> = []
            while !entries.isAtEnd, albums.count < RecentAlbumsStore.maxCount {
                // 单条来自新版本的未知类型不应让整个小组件变空。
                let element = try entries.superDecoder()
                guard let album = try? RecentAlbumEntry(from: element),
                      !album.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      seen.insert(album.id).inserted else { continue }
                albums.append(album)
            }
        }
    }

    @discardableResult
    public static func record(_ entry: RecentAlbumEntry) -> Bool {
        record(entry, in: UserDefaults(suiteName: PrimuseConstants.appGroupIdentifier))
    }

    @discardableResult
    static func record(_ entry: RecentAlbumEntry, in defaults: UserDefaults?) -> Bool {
        lock.withLock {
            let previous = loadUnlocked(from: defaults)
            var albums = previous
            // Remove existing entry with same id to avoid duplicates
            albums.removeAll { $0.id == entry.id }
            // Insert at front (most recent first)
            albums.insert(entry, at: 0)
            // Keep only maxCount entries
            if albums.count > maxCount {
                albums = Array(albums.prefix(maxCount))
            }
            if albums == previous, defaults?.data(forKey: key) != nil {
                return false
            }
            return save(albums, in: defaults)
        }
    }

    private static func save(_ albums: [RecentAlbumEntry], in defaults: UserDefaults?) -> Bool {
        guard let defaults,
              let data = try? JSONEncoder().encode(albums) else {
            return false
        }
        defaults.set(data, forKey: key)
        return true
    }

    @discardableResult
    public static func clear() -> Bool {
        clear(in: UserDefaults(suiteName: PrimuseConstants.appGroupIdentifier))
    }

    @discardableResult
    static func clear(in defaults: UserDefaults?) -> Bool {
        lock.withLock {
            guard let defaults, defaults.object(forKey: key) != nil else { return false }
            defaults.removeObject(forKey: key)
            return true
        }
    }

    /// Writes `data` to a sibling temp file in the destination directory and atomically
    /// replaces `destinationURL` via POSIX `rename(2)` so cross-process WidgetKit readers
    /// never observe partially written or torn cover files.
    public static func writeAtomically(_ data: Data, to destinationURL: URL) throws {
        let directory = destinationURL.deletingLastPathComponent()
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let tempURL = directory.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).tmp.\(UUID().uuidString)"
        )
        do {
            try data.write(to: tempURL, options: [])
            let result = tempURL.withUnsafeFileSystemRepresentation { tempPath -> Int32 in
                guard let tempPath else { return -1 }
                return destinationURL.withUnsafeFileSystemRepresentation { destPath -> Int32 in
                    guard let destPath else { return -1 }
                    return Darwin.rename(tempPath, destPath)
                }
            }
            guard result == 0 else {
                let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                try? fileManager.removeItem(at: tempURL)
                throw POSIXError(code)
            }
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw error
        }
    }

    /// Removes orphaned `widget_album_*` cover files in the App Group container that are
    /// no longer referenced by the retained recent-albums list.
    @discardableResult
    public static func pruneStaleCoverFiles(
        keeping keptCoverNames: Set<String>,
        in directoryURL: URL? = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
        )
    ) -> Int {
        guard let directoryURL else { return 0 }
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil
        ) else { return 0 }
        var removed = 0
        for url in entries where url.lastPathComponent.hasPrefix("widget_album_")
            && !keptCoverNames.contains(url.lastPathComponent) {
            if (try? fileManager.removeItem(at: url)) != nil {
                removed += 1
            }
        }
        return removed
    }
}
