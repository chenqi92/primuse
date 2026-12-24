import CryptoKit
import Foundation

/// 一行 JSON 对象,按键直接取解析器给出的原值。
///
/// `as? [String: Any]` 会把整行(连同用不到的字段)逐个桥接成新字典,一首歌要桥接曲目、专辑、音频规格、艺人、
/// 流派好几个对象;整库几十万行时光这一步就占一大块。
struct FnMusicJSONObject {
    private let storage: NSDictionary

    init(_ dictionary: NSDictionary) { storage = dictionary }

    init?(value: Any?) {
        guard let dictionary = value as? NSDictionary else { return nil }
        storage = dictionary
    }

    subscript(_ key: String) -> Any? { storage.object(forKey: key) }

    /// 对象数组;有一个元素不是对象就整个不认,和 `as? [[String: Any]]` 一样。
    static func list(_ value: Any?) -> [FnMusicJSONObject]? {
        guard let array = value as? NSArray else { return nil }
        var objects: [FnMusicJSONObject] = []
        objects.reserveCapacity(array.count)
        for element in array {
            guard let object = FnMusicJSONObject(value: element) else { return nil }
            objects.append(object)
        }
        return objects
    }
}

/// A track returned by `/music/api/v1/track/list`.
public struct FnMusicCatalogTrack: Sendable {
    public let guid: String
    public let title: String
    /// Whether the catalog payload itself supplied a usable semantic title.
    /// A `filename` fallback remains useful for display but does not replace
    /// the bounded file-header title inspection.
    public let hasUsableCatalogTitle: Bool
    public let coverID: String?
    public let year: Int?
    public let discNumber: Int?
    public let trackNumber: Int?
    public let durationMilliseconds: Int?
    let rawAudioDurationMilliseconds: Int?
    let imageDurationMilliseconds: Int?
    let imagePath: String?
    public let sourceFileName: String?
    private let serverFilePath: String?
    public let isCue: Bool
    public let createdAt: Int?
    public let updatedAt: Int?
    public let albumGUID: String?
    public let albumName: String?
    public let albumArtistName: String?
    public let artistGUID: String?
    public let artistNames: [String]
    public let genreNames: [String]
    public let fileExtension: String?
    public let fileSize: Int64
    public let bitRate: Int?
    public let sampleRate: Int?
    public let bitDepth: Int?
    /// 服务端报的音轨编码(`aac`、`alac`…),M4A 靠它分无损与有损。
    public let codecName: String?
    public internal(set) var cueStartTime: TimeInterval?
    public internal(set) var cueEndTime: TimeInterval?
    public let cueTrackIndex: Int?

    /// `list` 里每行一首;整个清单不是对象数组时返回 nil,认不出 id 的行是 nil。
    public static func rows(inList list: Any?) -> [FnMusicCatalogTrack?]? {
        FnMusicJSONObject.list(list)?.map(FnMusicCatalogTrack.init(row:))
    }

    public init?(json: [String: Any]) {
        self.init(row: FnMusicJSONObject(json as NSDictionary))
    }

    init?(row json: FnMusicJSONObject) {
        guard let guid = fnMusicFirstNonemptyString(
            json,
            keys: ["guid", "id", "trackGUID", "trackGuid", "songId"]
        ) else { return nil }
        self.guid = guid
        let audio = fnMusicObject(json["audioSpec"])
        let album = fnMusicObject(json["album"])
        let albumID = fnMusicFirstNonemptyString(album, keys: ["guid", "id"])
            ?? fnMusicFirstNonemptyString(json, keys: ["albumGUID", "albumGuid", "albumId"])
        self.albumGUID = albumID
        let audioPath = fnMusicNonemptyString(audio?["path"])
        let path = audioPath ?? fnMusicNonemptyString(json["path"])
        let rawFileName = fnMusicNonemptyString(json["filename"])
        let isOnline = fnMusicBool(json["is_online"]) == true
        self.serverFilePath = isOnline ? nil : (SongPathPresentationPolicy.providerPath(path) ?? rawFileName)
        let cueSheetText = fnMusicNonemptyString(json["cueSheet"])
        self.isCue = fnMusicBool(json["isCue"]) == true || cueSheetText != nil
        let discNumber = fnMusicInt(json["discNo"])
        self.discNumber = discNumber
        self.imagePath = isCue ? (path ?? rawFileName).flatMap { candidate in
            if candidate.contains("/") || candidate.contains("\\") { return candidate }
            let discSuffix = discNumber.map { "#\($0)" } ?? ""
            return albumID.map { "\($0)\(discSuffix)\u{1F}\(candidate)" }
        } : nil
        self.sourceFileName = Self.fileName(from: path) ?? Self.fileName(from: rawFileName)
        let catalogTitle = fnMusicFirstNonemptyString(json, keys: ["title", "trackTitle", "name"])
        self.hasUsableCatalogTitle = ServerCatalogMetadataInspectionPolicy.hasUsableTitle(catalogTitle)
        self.title = (hasUsableCatalogTitle ? catalogTitle : nil) ?? sourceFileName ?? catalogTitle ?? "Unknown"
        let rawTrackNo = fnMusicInt(json["trackNo"])
        self.cueTrackIndex = fnMusicInt(json["trackIndex"]) ?? fnMusicInt(json["cueTrackIndex"])
        self.trackNumber = rawTrackNo.flatMap { $0 > 0 ? $0 : nil } ?? cueTrackIndex ?? rawTrackNo
        self.createdAt = fnMusicInt(json["createdAt"])
        self.updatedAt = fnMusicInt(json["updatedAt"])
        let segmentMilliseconds = fnMusicInt(json["duration"]).flatMap { $0 > 0 ? $0 : nil }
        let segmentSeconds = segmentMilliseconds.map { Double($0) / 1_000 }
        let rawImageMilliseconds = fnMusicInt(audio?["duration"]).flatMap { $0 > 0 ? $0 : nil }
        self.rawAudioDurationMilliseconds = rawImageMilliseconds
        // 飞牛 1.1.19 在 CUE 分轨的 `audioSpec.duration` 里填的是本轨自己的 `duration`，
        // 不是底层整轨文件的总时长；相等时不当成整轨上限，免得后续分轨推算结尾越界作废。
        let imageMilliseconds = (isCue && rawImageMilliseconds == segmentMilliseconds)
            ? nil
            : rawImageMilliseconds
        self.imageDurationMilliseconds = imageMilliseconds
        let imageSeconds = imageMilliseconds.map { Double($0) / 1_000 }
        let rawStart = fnMusicDouble(json["startTime"]) ?? fnMusicDouble(json["cueStartTime"])
        let rawEnd = fnMusicDouble(json["endTime"]) ?? fnMusicDouble(json["cueEndTime"])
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

        self.year = fnMusicInt(json["year"]) ?? fnMusicInt(album?["originalReleaseYear"])
        self.coverID = fnMusicCoverID(json) ?? fnMusicCoverID(album)
        self.albumName = fnMusicFirstNonemptyString(album, keys: ["name", "title"])
            ?? fnMusicNonemptyString(json["album"])

        self.albumArtistName = fnMusicFirstNonemptyString(
            json,
            keys: ["albumArtist", "albumArtistName"]
        )
            ?? fnMusicFirstNonemptyString(album, keys: ["albumArtist", "artistName"])
            ?? fnMusicFirstNonemptyString(fnMusicObject(album?["artist"]), keys: ["name", "title"])
            ?? fnMusicNonemptyString(album?["artist"])
            ?? fnMusicJoined(fnMusicObjectNames(FnMusicJSONObject.list(json["albumArtists"]) ?? FnMusicJSONObject.list(album?["artists"])))
            ?? fnMusicJoined(fnMusicStringNames(json["albumArtists"]))

        let artists = FnMusicJSONObject.list(json["artists"])
        self.artistGUID = artists?.lazy.compactMap { fnMusicFirstNonemptyString($0, keys: ["guid", "id"]) }.first
            ?? fnMusicFirstNonemptyString(json, keys: ["artistGUID", "artistGuid", "artistId"])
        self.artistNames = fnMusicObjectNames(artists) ?? fnMusicStringNames(json["artists"])
            ?? fnMusicNonemptyString(json["artist"]).map { [$0] } ?? []
        self.genreNames = fnMusicObjectNames(FnMusicJSONObject.list(json["genres"])) ?? fnMusicStringNames(json["genres"])
            ?? fnMusicNonemptyString(json["genre"]).map { [$0] } ?? []

        if isCue {
            if let start = cueStartTime, let end = cueEndTime {
                self.durationMilliseconds = Int(exactly: ((end - start) * 1_000).rounded()) ?? segmentMilliseconds
            } else {
                self.durationMilliseconds = segmentMilliseconds
            }
        } else {
            self.durationMilliseconds = imageDurationMilliseconds ?? segmentMilliseconds
        }
        self.fileExtension = Self.playableExtension(audio: audio, json: json, audioPath: audioPath, fileName: sourceFileName)
        self.fileSize = fnMusicInt64(audio?["size"]) ?? fnMusicInt64(json["size"]) ?? 0
        self.bitRate = fnMusicInt(audio?["bitrate"]) ?? fnMusicInt(json["bitrate"])
        self.sampleRate = fnMusicInt(audio?["sampleRate"]) ?? fnMusicInt(json["sampleRate"])
        self.bitDepth = fnMusicInt(audio?["bitDepth"]) ?? fnMusicInt(json["bitDepth"])
        self.codecName = fnMusicNonemptyString(audio?["codec"]) ?? fnMusicNonemptyString(json["codec"])
    }

    /// Builds the same stable Primuse song record on every platform. The
    /// synthetic path contains only the Feiniu track GUID; it is never treated
    /// as a path in the fnOS filesystem.
    /// `albumArtistName` 覆盖曲目自带的值: 飞牛的曲目接口从不给专辑艺术家,
    /// 扫描方从专辑详情补上后经这里传入。
    public static func songID(sourceID: String, guid: String) -> String {
        hash("\(sourceID):fnmusic:\(guid)")
    }

    public func makeSong(sourceID: String, albumArtistName albumArtistOverride: String? = nil) -> Song? {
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

    /// 按顺序取第一个能播的:前面的字段说得清,后面的路径就不必拆。
    private static func playableExtension(
        audio: FnMusicJSONObject?, json: FnMusicJSONObject, audioPath: String?, fileName: String?
    ) -> String? {
        for key in ["extension", "format", "container", "codec"] {
            if let found = fnMusicPlayableAudioExtension(audio?[key] as? String) { return found }
        }
        for key in ["extension", "format"] {
            if let found = fnMusicPlayableAudioExtension(json[key] as? String) { return found }
        }
        for name in [audioPath, fnMusicNonemptyString(json["path"]), fileName] {
            guard let name else { continue }
            if let found = fnMusicPlayableAudioExtension((name as NSString).pathExtension) { return found }
        }
        return nil
    }

    private static func fileName(from path: String?) -> String? {
        guard let path else { return nil }
        if let name = PlainTextFastPath.lastPathComponent(path) { return name }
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
        let digest = SHA256.hash(data: Data(value.utf8))
        return String(unsafeUninitializedCapacity: SHA256.byteCount * 2) { buffer in
            var index = 0
            for byte in digest {
                for nibble in [byte >> 4, byte & 0x0F] {
                    buffer[index] = nibble < 10 ? UInt8(ascii: "0") + nibble : UInt8(ascii: "a") + nibble - 10
                    index += 1
                }
            }
            return index
        }
    }

    private static func date(fromUnixTimestamp value: Int?) -> Date? {
        guard let value, value > 0 else { return nil }
        let seconds = value > 10_000_000_000
            ? TimeInterval(value) / 1_000
            : TimeInterval(value)
        return Date(timeIntervalSince1970: seconds)
    }
}

func fnMusicNonemptyString(_ value: Any?) -> String? {
    guard let raw = value as? String else { return nil }
    let text = PlainTextFastPath.trimmed(raw)
    return text.isEmpty ? nil : text
}

/// 歌单明细、收藏读曲目 guid 也走这里：曲库收下的 id，那边必须原样认得出。
func fnMusicFirstNonemptyString(
    _ dictionary: FnMusicJSONObject?,
    keys: [String]
) -> String? {
    guard let dictionary else { return nil }
    for key in keys {
        if let text = fnMusicNonemptyString(dictionary[key]) { return text }
    }
    return nil
}

/// 对象清单里的名字;一个都没有返回 nil,调用方接着看下一种写法。
private func fnMusicObjectNames(_ objects: [FnMusicJSONObject]?) -> [String]? {
    let names = objects?.compactMap { fnMusicFirstNonemptyString($0, keys: ["name", "title"]) }
    return names?.isEmpty == false ? names : nil
}

private func fnMusicStringNames(_ value: Any?) -> [String]? {
    let names = (value as? [String])?.compactMap(fnMusicNonemptyString)
    return names?.isEmpty == false ? names : nil
}

private func fnMusicJoined(_ names: [String]?) -> String? {
    names?.joined(separator: ", ")
}

private func fnMusicCoverID(_ dictionary: FnMusicJSONObject?) -> String? {
    guard let dictionary else { return nil }
    if let direct = fnMusicFirstNonemptyString(
        dictionary,
        keys: ["coverId", "coverID", "coverGuid", "coverGUID"]
    ) {
        return direct
    }
    if let coverURL = fnMusicFirstNonemptyString(
        dictionary,
        keys: ["coverUrl", "coverURL"]
    ), let components = URLComponents(string: coverURL),
       let coverID = components.queryItems?.first(where: { $0.name == "coverId" })?.value,
       let normalized = fnMusicNonemptyString(coverID) {
        return normalized
    }
    return fnMusicFirstNonemptyString(
        fnMusicObject(dictionary["cover"]),
        keys: ["coverId", "guid", "id"]
    )
}

private func fnMusicObject(_ value: Any?) -> FnMusicJSONObject? {
    FnMusicJSONObject(value: value) ?? FnMusicJSONObject.list(value)?.first
}

func fnMusicString(_ value: Any?) -> String? {
    value as? String
}

func fnMusicInt(_ value: Any?) -> Int? {
    guard let value else { return nil }
    if let value = value as? NSNumber { return value.intValue }
    if let value = value as? String {
        return Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    return nil
}

private func fnMusicInt64(_ value: Any?) -> Int64? {
    guard let value else { return nil }
    if let value = value as? NSNumber { return value.int64Value }
    if let value = value as? String {
        return Int64(value.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    return nil
}

private func fnMusicDouble(_ value: Any?) -> Double? {
    guard let value else { return nil }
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
private func fnMusicPlayableAudioExtension(_ rawValue: String?) -> String? {
    guard var value = fnMusicNonemptyString(rawValue)?.lowercased() else { return nil }
    if value.utf8.first == UInt8(ascii: ".") || value.utf8.last == UInt8(ascii: ".") {
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }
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

private func fnMusicBool(_ value: Any?) -> Bool? {
    guard let value else { return nil }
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
