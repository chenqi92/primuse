import Foundation

/// Configuration associating a Subsonic / Navidrome media-server source with an SMB or WebDAV
/// storage source for direct embedded tag, cover, and lyrics writeback.
public struct SubsonicLinkedStorageConfig: Codable, Equatable, Sendable {
    public static let storageKey = "primuse.sources.subsonicLinkedStorage.v1"

    public var subsonicSourceID: String
    public var storageSourceID: String
    /// Path prefix reported by the server (e.g. `/music` when Navidrome Report Real Path is enabled).
    public var serverPrefix: String
    /// Corresponding prefix on the linked SMB share or WebDAV root (e.g. `/Library` or `\\192.168.1.200\Music\Library`).
    public var storagePrefix: String

    public init(
        subsonicSourceID: String,
        storageSourceID: String,
        serverPrefix: String = "",
        storagePrefix: String = ""
    ) {
        self.subsonicSourceID = subsonicSourceID
        self.storageSourceID = storageSourceID
        self.serverPrefix = serverPrefix
        self.storagePrefix = storagePrefix
    }
}

/// Maps server-reported audio paths (such as Navidrome's Report Real Path) onto a linked SMB or WebDAV storage path.
public enum LinkedStoragePathMapper {
    public static let supportedServerTypes: Set<MusicSourceType> = [.subsonic, .navidrome, .airsonic]
    public static let supportedStorageTypes: Set<MusicSourceType> = [.smb, .webdav]

    /// Playback identifiers and virtual artist/album paths must never select a file for writing.
    public static func writePath(
        for song: Song, fetchedPath: String?, link: SubsonicLinkedStorageConfig
    ) -> String? {
        guard song.sourceID == link.subsonicSourceID,
              let path = SongPathPresentationPolicy.resolvedServerFilePath(
                existing: song.serverFilePath, fetched: fetchedPath
              ),
              SongPathPresentationPolicy.isAbsoluteServerPath(path),
              path != song.filePath else { return nil }
        return map(serverPath: path, serverPrefix: link.serverPrefix, storagePrefix: link.storagePrefix)
    }

    /// Maps `serverPath` from `serverPrefix` onto `storagePrefix`.
    ///
    /// Handles POSIX (`/`) and Windows/UNC (`\`, `\\host\share\sub`, `M:\sub`) formats,
    /// rejects empty paths or `..` traversal segments, and returns a normalized POSIX path
    /// suitable for SMB/WebDAV connectors.
    public static func map(
        serverPath: String,
        serverPrefix: String,
        storagePrefix: String
    ) -> String? {
        guard let normalizedServerPath = normalizeSegments(serverPath), !normalizedServerPath.isEmpty else {
            return nil
        }
        guard let normalizedServerPrefix = normalizeSegments(serverPrefix) else {
            return nil
        }
        guard let normalizedStoragePrefix = normalizeStoragePrefixSegments(storagePrefix) else {
            return nil
        }

        let relative: [String]
        if normalizedServerPrefix.isEmpty {
            relative = normalizedServerPath
        } else {
            guard normalizedServerPath.count > normalizedServerPrefix.count else { return nil }
            let prefixSlice = Array(normalizedServerPath.prefix(normalizedServerPrefix.count))
            guard prefixSlice.elementsEqual(normalizedServerPrefix, by: { $0.caseInsensitiveCompare($1) == .orderedSame }) else {
                return nil
            }
            relative = Array(normalizedServerPath.dropFirst(normalizedServerPrefix.count))
        }

        guard !relative.isEmpty else { return nil }
        let combined = normalizedStoragePrefix + relative
        return "/" + combined.joined(separator: "/")
    }

    private static func normalizeSegments(_ raw: String) -> [String]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        let slash = trimmed.replacingOccurrences(of: "\\", with: "/")
        let withoutDrive: String
        if slash.count >= 2,
           let first = slash.first, first.isLetter,
           slash[slash.index(after: slash.startIndex)] == ":" {
            withoutDrive = String(slash.dropFirst(2))
        } else {
            withoutDrive = slash
        }
        let segments = withoutDrive.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        for segment in segments {
            if segment == "." || segment == ".." || segment.contains("\0") { return nil }
        }
        return segments
    }

    /// Strips `\\host\share` UNC authority prefix when users paste a full Windows SMB path
    /// like `\\192.168.1.200\Music\Library`, keeping the share-relative path `["Library"]`.
    private static func normalizeStoragePrefixSegments(_ raw: String) -> [String]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        if trimmed.hasPrefix("\\\\") || trimmed.hasPrefix("//") {
            let body = trimmed.dropFirst(2).replacingOccurrences(of: "\\", with: "/")
            let parts = body.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 2 else { return nil }
            for segment in parts {
                if segment == "." || segment == ".." || segment.contains("\0") { return nil }
            }
            return Array(parts.dropFirst(2))
        }
        return normalizeSegments(trimmed)
    }
}
