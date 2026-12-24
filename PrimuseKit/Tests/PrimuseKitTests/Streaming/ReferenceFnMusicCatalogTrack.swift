import CryptoKit
import Foundation
@testable import PrimuseKit

// 改写之前那一版逐行解析,原样留作对照(只改了名字):`FnMusicCatalogTrackParsingTests` 拿同一行分别走两边,逐个字段比。
// 不参与任何 App 逻辑;解析的规则有意改动时,两边一起改。

func referenceProviderPath(_ rawPath: String?) -> String? {
    let credentialMarkers = [
        "access_token=", "authorization=", "credential=", "password=", "signature=",
        "token=", "api_key=", "api-key=", "apikey=", "x-amz-credential=", "x-amz-signature=",
    ]
    guard let rawPath else { return nil }
    var path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "\\", with: "/")
    let inspected = (path.removingPercentEncoding ?? path).lowercased()
    guard !path.isEmpty, !path.hasSuffix("/"),
          !inspected.contains("://"), !inspected.hasPrefix("data:"), !inspected.hasPrefix("file:"),
          !inspected.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
          !credentialMarkers.contains(where: inspected.contains) else { return nil }
    if path.hasPrefix("//") {
        guard let share = path.dropFirst(2).firstIndex(of: "/") else { return nil }
        path = String(path[share...])
    }
    guard path.contains("/") || !(path as NSString).pathExtension.isEmpty else { return nil }
    return path
}

struct ReferenceFnMusicCatalogTrack: Sendable {
    let guid: String
    let title: String
    /// Whether the catalog payload itself supplied a usable semantic title.
    /// A `filename` fallback remains useful for display but does not replace
    /// the bounded file-header title inspection.
    let hasUsableCatalogTitle: Bool
    let coverID: String?
    let year: Int?
    let discNumber: Int?
    let trackNumber: Int?
    let durationMilliseconds: Int?
    let rawAudioDurationMilliseconds: Int?
    let imageDurationMilliseconds: Int?
    let imagePath: String?
    let sourceFileName: String?
    private let serverFilePath: String?
    let isCue: Bool
    let createdAt: Int?
    let updatedAt: Int?
    let albumGUID: String?
    let albumName: String?
    let albumArtistName: String?
    let artistGUID: String?
    let artistNames: [String]
    let genreNames: [String]
    let fileExtension: String?
    let fileSize: Int64
    let bitRate: Int?
    let sampleRate: Int?
    let bitDepth: Int?
    /// 服务端报的音轨编码(`aac`、`alac`…),M4A 靠它分无损与有损。
    let codecName: String?
    var cueStartTime: TimeInterval?
    var cueEndTime: TimeInterval?
    let cueTrackIndex: Int?

    init?(json: [String: Any]) {
        guard let guid = referenceFirstNonemptyString(
            json,
            keys: ["guid", "id", "trackGUID", "trackGuid", "songId"]
        ) else { return nil }
        self.guid = guid
        let audio = referenceObject(json["audioSpec"])
        let album = referenceObject(json["album"])
        let albumID = referenceFirstNonemptyString(album, keys: ["guid", "id"])
            ?? referenceFirstNonemptyString(json, keys: ["albumGUID", "albumGuid", "albumId"])
        self.albumGUID = albumID
        let path = referenceNonemptyString(audio?["path"]) ?? referenceNonemptyString(json["path"])
        let rawFileName = referenceNonemptyString(json["filename"])
        let isOnline = referenceBool(json["is_online"]) == true
        self.serverFilePath = isOnline ? nil : (referenceProviderPath(path) ?? rawFileName)
        let cueSheetText = referenceNonemptyString(json["cueSheet"])
        self.isCue = referenceBool(json["isCue"]) == true || cueSheetText != nil
        let discNumber = referenceInt(json["discNo"])
        self.discNumber = discNumber
        self.imagePath = isCue ? (path ?? rawFileName).flatMap { candidate in
            if candidate.contains("/") || candidate.contains("\\") { return candidate }
            let discSuffix = discNumber.map { "#\($0)" } ?? ""
            return albumID.map { "\($0)\(discSuffix)\u{1F}\(candidate)" }
        } : nil
        self.sourceFileName = Self.fileName(from: path) ?? Self.fileName(from: rawFileName)
        let catalogTitle = referenceFirstNonemptyString(json, keys: ["title", "trackTitle", "name"])
        self.hasUsableCatalogTitle = ServerCatalogMetadataInspectionPolicy.hasUsableTitle(catalogTitle)
        self.title = (hasUsableCatalogTitle ? catalogTitle : nil) ?? sourceFileName ?? catalogTitle ?? "Unknown"
        let rawTrackNo = referenceInt(json["trackNo"])
        self.cueTrackIndex = referenceInt(json["trackIndex"]) ?? referenceInt(json["cueTrackIndex"])
        self.trackNumber = rawTrackNo.flatMap { $0 > 0 ? $0 : nil } ?? cueTrackIndex ?? rawTrackNo
        self.createdAt = referenceInt(json["createdAt"])
        self.updatedAt = referenceInt(json["updatedAt"])
        let segmentMilliseconds = referenceInt(json["duration"]).flatMap { $0 > 0 ? $0 : nil }
        let segmentSeconds = segmentMilliseconds.map { Double($0) / 1_000 }
        let rawImageMilliseconds = referenceInt(audio?["duration"]).flatMap { $0 > 0 ? $0 : nil }
        self.rawAudioDurationMilliseconds = rawImageMilliseconds
        // 飞牛 1.1.19 在 CUE 分轨的 `audioSpec.duration` 里填的是本轨自己的 `duration`，
        // 不是底层整轨文件的总时长；相等时不当成整轨上限，免得后续分轨推算结尾越界作废。
        let imageMilliseconds = (isCue && rawImageMilliseconds == segmentMilliseconds)
            ? nil
            : rawImageMilliseconds
        self.imageDurationMilliseconds = imageMilliseconds
        let imageSeconds = imageMilliseconds.map { Double($0) / 1_000 }
        let rawStart = referenceDouble(json["startTime"]) ?? referenceDouble(json["cueStartTime"])
        let rawEnd = referenceDouble(json["endTime"]) ?? referenceDouble(json["cueEndTime"])
        let parsedCueTrack = isCue && rawStart == nil
            ? cueSheetText.flatMap(CueSheetParser.parse(text:))?.track(
                audioFileName: sourceFileName ?? "",
                startTime: nil,
                number: cueTrackIndex ?? trackNumber
            )
            : nil
        let usesMillisecondOffsets = imageSeconds.map { total in
            guard let rawStart, rawStart > total + 1.0 else { return false }
            return rawStart / 1_000 <= total + 1.5
        } ?? false
        let normalizedStart = rawStart.map { usesMillisecondOffsets ? $0 / 1_000 : $0 } ?? parsedCueTrack?.startTime
        let normalizedEnd = rawEnd.map { usesMillisecondOffsets ? $0 / 1_000 : $0 } ?? parsedCueTrack?.endTime
        self.cueStartTime = normalizedStart.flatMap { $0 >= 0 ? $0 : nil }
        if isCue, let start = cueStartTime {
            let inferredEnd = segmentSeconds.map { start + $0 }
            self.cueEndTime = normalizedEnd.flatMap { $0 > start ? $0 : nil } ?? inferredEnd.flatMap { candidate in
                guard let imageSeconds else { return candidate }
                return candidate <= imageSeconds + 1.5 ? min(candidate, imageSeconds) : nil
            }
        } else {
            self.cueEndTime = nil
        }

        self.year = referenceInt(json["year"]) ?? referenceInt(album?["originalReleaseYear"])
        self.coverID = referenceCoverID(json) ?? referenceCoverID(album)
        self.albumName = referenceFirstNonemptyString(album, keys: ["name", "title"])
            ?? referenceNonemptyString(json["album"])

        let albumArtistObjects = (json["albumArtists"] as? [[String: Any]])
            ?? (album?["artists"] as? [[String: Any]])
            ?? []
        let albumArtistObjectNames = albumArtistObjects.compactMap {
            referenceFirstNonemptyString($0, keys: ["name", "title"])
        }
        let albumArtistStrings = (json["albumArtists"] as? [String])?
            .compactMap(referenceNonemptyString) ?? []
        let albumArtistObject = referenceObject(album?["artist"])
        self.albumArtistName = referenceFirstNonemptyString(
            json,
            keys: ["albumArtist", "albumArtistName"]
        )
            ?? referenceFirstNonemptyString(album, keys: ["albumArtist", "artistName"])
            ?? referenceFirstNonemptyString(albumArtistObject, keys: ["name", "title"])
            ?? referenceNonemptyString(album?["artist"])
            ?? (!albumArtistObjectNames.isEmpty ? albumArtistObjectNames.joined(separator: ", ") : nil)
            ?? (!albumArtistStrings.isEmpty ? albumArtistStrings.joined(separator: ", ") : nil)

        let artists = json["artists"] as? [[String: Any]] ?? []
        self.artistGUID = artists.compactMap { referenceFirstNonemptyString($0, keys: ["guid", "id"]) }.first
            ?? referenceFirstNonemptyString(json, keys: ["artistGUID", "artistGuid", "artistId"])
        let objectArtistNames = artists.compactMap { referenceFirstNonemptyString($0, keys: ["name", "title"]) }
        let stringArtistNames = (json["artists"] as? [String])?
            .compactMap(referenceNonemptyString) ?? []
        let directArtistName = referenceNonemptyString(json["artist"])
        self.artistNames = !objectArtistNames.isEmpty
            ? objectArtistNames
            : (!stringArtistNames.isEmpty ? stringArtistNames : directArtistName.map { [$0] } ?? [])

        let genreObjects = json["genres"] as? [[String: Any]] ?? []
        let objectGenreNames = genreObjects.compactMap {
            referenceFirstNonemptyString($0, keys: ["name", "title"])
        }
        let stringGenreNames = (json["genres"] as? [String])?
            .compactMap(referenceNonemptyString) ?? []
        let directGenreName = referenceNonemptyString(json["genre"])
        self.genreNames = !objectGenreNames.isEmpty
            ? objectGenreNames
            : (!stringGenreNames.isEmpty ? stringGenreNames : directGenreName.map { [$0] } ?? [])

        if isCue {
            if let start = cueStartTime, let end = cueEndTime {
                self.durationMilliseconds = Int(exactly: ((end - start) * 1_000).rounded()) ?? segmentMilliseconds
            } else {
                self.durationMilliseconds = segmentMilliseconds
            }
        } else {
            self.durationMilliseconds = imageDurationMilliseconds ?? segmentMilliseconds
        }
        let audioPathExtension = referenceNonemptyString(audio?["path"])
            .flatMap { referenceNonemptyString(($0 as NSString).pathExtension) }
        let rootPathExtension = referenceNonemptyString(json["path"])
            .flatMap { referenceNonemptyString(($0 as NSString).pathExtension) }
        self.fileExtension = [
            referenceNonemptyString(audio?["extension"]),
            referenceNonemptyString(audio?["format"]),
            referenceNonemptyString(audio?["container"]),
            referenceNonemptyString(audio?["codec"]),
            referenceNonemptyString(json["extension"]),
            referenceNonemptyString(json["format"]),
            audioPathExtension,
            rootPathExtension,
            sourceFileName.map { ($0 as NSString).pathExtension },
        ]
            .lazy
            .compactMap(referencePlayableAudioExtension)
            .first
        self.fileSize = referenceInt64(audio?["size"]) ?? referenceInt64(json["size"]) ?? 0
        self.bitRate = referenceInt(audio?["bitrate"]) ?? referenceInt(json["bitrate"])
        self.sampleRate = referenceInt(audio?["sampleRate"]) ?? referenceInt(json["sampleRate"])
        self.bitDepth = referenceInt(audio?["bitDepth"]) ?? referenceInt(json["bitDepth"])
        self.codecName = referenceNonemptyString(audio?["codec"]) ?? referenceNonemptyString(json["codec"])
    }

    /// Builds the same stable Primuse song record on every platform. The
    /// synthetic path contains only the Feiniu track GUID; it is never treated
    /// as a path in the fnOS filesystem.
    /// `albumArtistName` 覆盖曲目自带的值: 飞牛的曲目接口从不给专辑艺术家,
    /// 扫描方从专辑详情补上后经这里传入。
    static func songID(sourceID: String, guid: String) -> String {
        hash("\(sourceID):fnmusic:\(guid)")
    }

    func makeSong(sourceID: String, albumArtistName albumArtistOverride: String? = nil) -> Song? {
        let suffix = fileExtension ?? ""
        guard let format = AudioFormat.from(fileExtension: suffix) else { return nil }
        let path = FnMusicAPIProtocol.trackPath(guid: guid, fileExtension: suffix)
        let artistName = artistNames.isEmpty ? nil : artistNames.joined(separator: ", ")
        let genreName = GenreTagValues.joined(genreNames)
        let revisionTimestamp = updatedAt ?? createdAt
        let addedDate = Self.date(fromUnixTimestamp: createdAt).map(ServerSongCatalogMergePolicy.normalizedAddedDate)
        let coverReference = coverID.map { FnMusicAPIProtocol.coverReference(coverID: $0, revision: revisionTimestamp) }
        let explicitAlbumArtist = albumArtistOverride ?? albumArtistName
        return Song(
            id: Self.songID(sourceID: sourceID, guid: guid),
            title: title,
            albumID: albumGUID,
            artistID: artistGUID,
            albumTitle: albumName,
            artistName: artistName,
            albumArtistName: AlbumGroupingPolicy.resolvedAlbumArtistName(
                albumArtistName: explicitAlbumArtist, trackArtistName: artistName
            ),
            trackNumber: trackNumber,
            discNumber: discNumber,
            duration: TimeInterval(durationMilliseconds ?? 0) / 1_000,
            fileFormat: format,
            filePath: path,
            sourceID: sourceID,
            fileSize: fileSize,
            bitRate: bitRate.map { $0 >= 10_000 ? max(1, $0 / 1_000) : $0 },
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            genre: genreName,
            year: year,
            lastModified: Self.date(fromUnixTimestamp: revisionTimestamp),
            dateAdded: addedDate ?? Date(),
            coverArtFileName: coverReference,
            cueSheetPath: isCue ? "/fnmusic/cue/\(guid).cue" : nil,
            cueStartTime: isCue ? cueStartTime : nil,
            cueEndTime: isCue ? cueEndTime : nil,
            revision: "fnmusic:\(updatedAt ?? 0):\(fileSize)",
            audioCodec: ContainerAudioCodecPolicy.storedCodec(
                ContainerAudioCodecPolicy.codec(named: codecName), container: format
            ),
            serverDateAdded: addedDate,
            serverCatalogAlbum: (albumName == nil ? nil : albumGUID).map {
                ServerCatalogAlbumReference(id: $0, taggedArtist: explicitAlbumArtist)
            },
            serverFilePath: serverFilePath
        )
    }

    private static func fileName(from path: String?) -> String? {
        guard let path else { return nil }
        // A filesystem name may contain a literal "#" or "?". Only URL paths have a query or fragment.
        let filePath: String
        if path.contains("://") {
            guard let url = URLComponents(string: path) else { return nil }
            filePath = url.path
        } else {
            filePath = path
        }
        let name = (filePath.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
        guard !name.isEmpty, name != "/", name != ".", name != "..",
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return name
    }

    private static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func date(fromUnixTimestamp value: Int?) -> Date? {
        guard let value, value > 0 else { return nil }
        let seconds = value > 10_000_000_000
            ? TimeInterval(value) / 1_000
            : TimeInterval(value)
        return Date(timeIntervalSince1970: seconds)
    }
}

private func referenceNonemptyString(_ value: Any?) -> String? {
    guard let value = referenceString(value)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !value.isEmpty else { return nil }
    return value
}

/// 歌单明细、收藏读曲目 guid 也走这里：曲库收下的 id，那边必须原样认得出。
private func referenceFirstNonemptyString(
    _ dictionary: [String: Any]?,
    keys: [String]
) -> String? {
    guard let dictionary else { return nil }
    return keys.lazy.compactMap { referenceNonemptyString(dictionary[$0]) }.first
}

private func referenceCoverID(_ dictionary: [String: Any]?) -> String? {
    guard let dictionary else { return nil }
    if let direct = referenceFirstNonemptyString(
        dictionary,
        keys: ["coverId", "coverID", "coverGuid", "coverGUID"]
    ) {
        return direct
    }
    if let coverURL = referenceFirstNonemptyString(
        dictionary,
        keys: ["coverUrl", "coverURL"]
    ), let components = URLComponents(string: coverURL),
       let coverID = components.queryItems?.first(where: { $0.name == "coverId" })?.value,
       let normalized = referenceNonemptyString(coverID) {
        return normalized
    }
    return referenceFirstNonemptyString(
        referenceObject(dictionary["cover"]),
        keys: ["coverId", "guid", "id"]
    )
}

private func referenceObject(_ value: Any?) -> [String: Any]? {
    if let dictionary = value as? [String: Any] { return dictionary }
    if let values = value as? [[String: Any]] { return values.first }
    return nil
}

private func referenceString(_ value: Any?) -> String? {
    value as? String
}

private func referenceInt(_ value: Any?) -> Int? {
    if let value = value as? Int { return value }
    if let value = value as? NSNumber { return value.intValue }
    if let value = value as? String {
        return Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    return nil
}

private func referenceInt64(_ value: Any?) -> Int64? {
    if let value = value as? Int64 { return value }
    if let value = value as? NSNumber { return value.int64Value }
    if let value = value as? String {
        return Int64(value.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    return nil
}

private func referenceDouble(_ value: Any?) -> Double? {
    if let value = value as? Double, value.isFinite { return value }
    if let value = value as? Float, value.isFinite { return Double(value) }
    if let value = value as? NSNumber {
        let number = value.doubleValue
        return number.isFinite ? number : nil
    }
    if let value = value as? String,
       let number = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)),
       number.isFinite {
        return number
    }
    return nil
}

/// The 0.9.11 service reports a mixture of filename extensions, container
/// names, codec aliases and MIME-like values. Pick the first value Primuse can
/// actually decode instead of letting an earlier `cue`/`mpeg`/`pcm_*` alias
/// hide a valid container later in the response.
private func referencePlayableAudioExtension(_ rawValue: String?) -> String? {
    guard var value = referenceNonemptyString(rawValue)?.lowercased() else { return nil }
    value = value.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    let normalized: String?
    switch value {
    case "", "audio", "cue", "cue-track": normalized = nil
    case "mpeg", "audio/mpeg", "audio/mp3": normalized = "mp3"
    case "mp4a", "audio/mp4", "audio/m4a": normalized = "m4a"
    case "wave", "audio/wav", "audio/wave", "audio/x-wav", "lpcm", "pcm": normalized = "wav"
    case let codec where codec.hasPrefix("pcm_"): normalized = "wav"
    case "vorbis", "audio/ogg", "application/ogg": normalized = "ogg"
    case "audio/opus": normalized = "opus"
    case "audio/flac", "x-flac": normalized = "flac"
    case "aifc", "audio/aiff", "audio/x-aiff": normalized = "aiff"
    case "monkeys-audio", "audio/ape", "audio/x-ape": normalized = "ape"
    case "wavpack", "audio/wavpack": normalized = "wv"
    default: normalized = value
    }
    guard let normalized, AudioFormat.from(fileExtension: normalized) != nil else { return nil }
    return normalized
}

private func referenceBool(_ value: Any?) -> Bool? {
    if let value = value as? Bool { return value }
    if let value = value as? NSNumber { return value.boolValue }
    if let value = value as? String {
        switch value.lowercased() {
        case "true", "1": return true
        case "false", "0": return false
        default: return nil
        }
    }
    return nil
}
