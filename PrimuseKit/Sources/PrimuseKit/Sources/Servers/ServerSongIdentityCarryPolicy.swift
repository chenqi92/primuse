import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Navidrome 0.64 (#5824) re-encodes every historical id as the 22-character
/// base62 form of a 128-bit value. Nearly every song id changes value — all
/// legacy 32-hex MD5 ids and most random nanoids — but the transform is
/// deterministic, so a client can tell that a "new" song is a library row it
/// already has. This mirrors the server's `canonicalID` byte for byte.
public enum NavidromeCanonicalIDPolicy {
    /// Go's `big.Int` alphabet for base 62: digits, lowercase, uppercase.
    private static let digits = Array(
        "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8
    )
    private static let canonicalLength = 22
    private static let dash = UInt8(ascii: "-")
    private static let maximum128BitDigits = Array("7N42dgm5tFLK9N8MT7fHC7".utf8).map { base62Digit($0)! }

    /// Unrecognized shapes pass through unchanged, as on the server. `md5` is
    /// only consulted for a 22-character id whose value overflows 128 bits.
    public static func canonicalID(_ id: String, md5: (Data) -> Data) -> String {
        let bytes = Array(id.utf8)
        switch bytes.count {
        case canonicalLength:
            guard exceeds128Bits(bytes) else { return id }
            let digest = md5(Data(bytes))
            guard digest.count == 16 else { return id }
            return encode(Array(digest))
        case 32:
            guard let value = hexBytes(bytes) else { return id }
            return encode(value)
        case 36:
            let dashes = [8, 13, 18, 23]
            guard dashes.allSatisfy({ bytes[$0] == dash }) else { return id }
            let hex = bytes.enumerated().compactMap { offset, byte in
                dashes.contains(offset) ? nil : byte
            }
            guard let value = hexBytes(hex) else { return id }
            return encode(value)
        default:
            return id
        }
    }

    /// `fmt.Sprintf("%022s", new(big.Int).SetBytes(b).Text(62))`.
    static func encode(_ value: [UInt8]) -> String {
        var high: UInt64 = 0
        var low: UInt64 = 0
        for byte in value.suffix(16) {
            high = (high << 8) | (low >> 56)
            low = (low << 8) | UInt64(byte)
        }
        var output: [UInt8] = []
        output.reserveCapacity(canonicalLength)
        while high != 0 || low != 0 {
            let division = UInt64(62).dividingFullWidth((high: high % 62, low: low))
            high /= 62
            low = division.quotient
            output.append(digits[Int(division.remainder)])
        }
        while output.count < canonicalLength { output.append(digits[0]) }
        return String(decoding: output.reversed(), as: UTF8.self)
    }

    /// 等长的有效 base62 数字可直接比较位值，无须逐条构造大整数。
    /// 即使前几位已超过上限，也要检查尾部，保持非法字符原样返回。
    private static func exceeds128Bits(_ bytes: [UInt8]) -> Bool {
        var comparison = 0
        for (offset, byte) in bytes.enumerated() {
            guard let digit = base62Digit(byte) else { return false }
            let maximum = maximum128BitDigits[offset]
            if comparison == 0, digit != maximum {
                comparison = digit > maximum ? 1 : -1
            }
        }
        return comparison > 0
    }

    private static func base62Digit(_ byte: UInt8) -> UInt32? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            return UInt32(byte - UInt8(ascii: "0"))
        case UInt8(ascii: "a")...UInt8(ascii: "z"):
            return UInt32(byte - UInt8(ascii: "a")) + 10
        case UInt8(ascii: "A")...UInt8(ascii: "Z"):
            return UInt32(byte - UInt8(ascii: "A")) + 36
        default:
            return nil
        }
    }

    private static func hexBytes(_ hex: [UInt8]) -> [UInt8]? {
        guard hex.count == 32 else { return nil }
        var result: [UInt8] = []
        result.reserveCapacity(16)
        var index = 0
        while index < hex.count {
            guard let high = hexDigit(hex[index]),
                  let low = hexDigit(hex[index + 1]) else { return nil }
            result.append(high << 4 | low)
            index += 2
        }
        return result
    }

    private static func hexDigit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}

#if canImport(CryptoKit)
public extension NavidromeCanonicalIDPolicy {
    static func canonicalID(_ id: String) -> String {
        canonicalID(id) { Data(Insecure.MD5.hash(data: $0)) }
    }
}
#endif

/// Keeps a library row's song ID when its server renames the song's id.
///
/// A Subsonic row's song ID is derived from `/songs/<server id>.<suffix>`, so
/// a server that re-encodes its ids would otherwise surface every track as a
/// new song and strand play counts, playlists, cached lyrics/artwork and
/// offline copies on rows that then look deleted. Once carried, the row keeps
/// its original song ID while its path follows the server, so every later
/// scan must carry it again by the server id recorded in that path.
public enum SubsonicSongIdentityCarryPolicy {
    private static let pathPrefix = "/songs/"

    public static func serverSongID(fromPath path: String) -> String? {
        guard path.hasPrefix(pathPrefix) else { return nil }
        let name = String(path.dropFirst(pathPrefix.count))
        guard !name.isEmpty, !name.contains("/") else { return nil }
        let id = (name as NSString).deletingPathExtension
        return id.isEmpty ? nil : id
    }

    /// Existing rows keyed by the server song id in their path and by that
    /// id's Navidrome canonical form. A key claimed by two rows (the library
    /// already holds a duplicate) is dropped rather than guessed.
    public static func songIDsByServerSongID(
        _ songs: [Song],
        canonicalID: (String) -> String
    ) -> [String: String] {
        songIDsByServerSongID(
            ids: songs.map(\.id),
            paths: songs.map(\.filePath),
            canonicalID: canonicalID
        )
    }

    public static func songIDsByServerSongID(
        ids: [String],
        paths: [String],
        canonicalID: (String) -> String
    ) -> [String: String] {
        songIDsByServerSongID(entries: zip(ids, paths), matching: nil, canonicalID: canonicalID)
    }

    /// 增量只为本轮涉及的服务端 ID 保留映射，同时仍检测同一 ID 被多个本机条目占用的情况。
    public static func songIDsByServerSongID(
        entries: some Sequence<(String, String)>, matching: Set<String>?,
        canonicalID: (String) -> String
    ) -> [String: String] {
        if matching?.isEmpty == true { return [:] }
        var result: [String: String] = [:]
        result.reserveCapacity(matching?.count ?? entries.underestimatedCount)
        var ambiguous = Set<String>()
        func claim(_ key: String, for songID: String) {
            guard matching?.contains(key) != false, !ambiguous.contains(key) else { return }
            if let current = result[key], current != songID {
                result[key] = nil
                ambiguous.insert(key)
            } else {
                result[key] = songID
            }
        }
        for (songID, filePath) in entries {
            guard let serverID = serverSongID(fromPath: filePath) else { continue }
            claim(serverID, for: songID)
            let canonical = canonicalID(serverID)
            if canonical != serverID { claim(canonical, for: songID) }
        }
        return result
    }

    /// The song ID an incoming row must keep, or nil when the connector's own
    /// ID already names a library row (or no row matches).
    public static func carriedSongID(
        for incoming: Song,
        isExistingSongID: (String) -> Bool,
        songIDsByServerSongID: [String: String]
    ) -> String? {
        guard !isExistingSongID(incoming.id),
              let serverID = serverSongID(fromPath: incoming.filePath),
              let carried = songIDsByServerSongID[serverID],
              carried != incoming.id,
              isExistingSongID(carried) else { return nil }
        return carried
    }

    /// True when only the server id in the path changed, exactly as the
    /// Navidrome migration re-encodes it — the same object, the same bytes.
    public static func isCanonicalRekey(
        previousPath: String,
        currentPath: String,
        canonicalID: (String) -> String
    ) -> Bool {
        guard let previousID = serverSongID(fromPath: previousPath),
              let currentID = serverSongID(fromPath: currentPath),
              previousID != currentID,
              (previousPath as NSString).pathExtension.lowercased()
                == (currentPath as NSString).pathExtension.lowercased() else {
            return false
        }
        return canonicalID(previousID) == currentID
    }

    /// Navidrome cover art ids read `<kind>-<id>_<updated>`. The migration
    /// re-encodes only `<id>`, so the artwork behind the reference is the one
    /// already cached.
    public static func isCanonicalCoverArtRekey(
        previousReference: String,
        currentReference: String,
        canonicalID: (String) -> String
    ) -> Bool {
        guard let previous = coverArtParts(previousReference),
              let current = coverArtParts(currentReference),
              previous.head == current.head,
              previous.tail == current.tail,
              previous.id != current.id else { return false }
        return canonicalID(String(previous.id)) == current.id
    }

    private static func coverArtParts(
        _ reference: String
    ) -> (head: Substring, id: Substring, tail: Substring)? {
        let nameStart = reference.lastIndex(of: "/").map { reference.index(after: $0) }
            ?? reference.startIndex
        guard let dash = reference[nameStart...].firstIndex(of: "-") else { return nil }
        let idStart = reference.index(after: dash)
        let idEnd = reference[idStart...].lastIndex(of: "_") ?? reference.endIndex
        guard idStart < idEnd else { return nil }
        return (reference[..<idStart], reference[idStart..<idEnd], reference[idEnd...])
    }
}
