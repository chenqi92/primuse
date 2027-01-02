import Foundation

public struct CueSheet: Equatable, Sendable {
    public var title: String?
    public var performer: String?
    public var songwriter: String?
    public var genre: String?
    public var year: Int?
    public var files: [CueFile]

    public init(
        title: String? = nil,
        performer: String? = nil,
        songwriter: String? = nil,
        genre: String? = nil,
        year: Int? = nil,
        files: [CueFile] = []
    ) {
        self.title = title
        self.performer = performer
        self.songwriter = songwriter
        self.genre = genre
        self.year = year
        self.files = files
    }
}

public struct CueFile: Equatable, Sendable {
    public var name: String
    public var type: String
    public var tracks: [CueTrack]

    public init(name: String, type: String, tracks: [CueTrack] = []) {
        self.name = name
        self.type = type
        self.tracks = tracks
    }
}

public struct CueTrack: Equatable, Sendable {
    public var number: Int
    public var type: String
    public var title: String?
    public var performer: String?
    public var songwriter: String?
    public var startTime: TimeInterval?
    public var endTime: TimeInterval?
    public var isoAudioTrack: ISOAudioTrack?
    public var sacdMetadata: EmbeddedTagMetadata?
    /// CUE 里用 REM 记的回放增益(foobar2000 等扫完增益后写进去的)。整轨文件的标签只有一份,
    /// 说不了每一轨各是多少,分轨的增益只有这里有。专辑那两项是整张的值,每一轨都带一份。
    public var replayGainTrackGain: Double?
    public var replayGainTrackPeak: Double?
    public var replayGainAlbumGain: Double?
    public var replayGainAlbumPeak: Double?
    /// 表里的轨号写坏或写重了，这个号是推出来的：够把每一轨分开，不够拿去和镜像自己的轨对号。
    public var hasInferredNumber = false
    public var identityKey: String { isoAudioTrack?.key ?? String(number) }

    public init(
        number: Int,
        type: String,
        title: String? = nil,
        performer: String? = nil,
        songwriter: String? = nil,
        startTime: TimeInterval? = nil,
        endTime: TimeInterval? = nil,
        isoAudioTrack: ISOAudioTrack? = nil
    ) {
        self.number = number
        self.type = type
        self.title = title
        self.performer = performer
        self.songwriter = songwriter
        self.startTime = startTime
        self.endTime = endTime
        self.isoAudioTrack = isoAudioTrack
    }
}

public struct CueAudioFileMatch: Equatable, Sendable {
    public let fileName: String
    public let usedFallback: Bool

    public init(fileName: String, usedFallback: Bool) {
        self.fileName = fileName
        self.usedFallback = usedFallback
    }
}

public protocol ScannedCueTrack {
    var cuePath: String { get }
    var cueName: String { get }
    var usedFallback: Bool { get }
    var track: CueTrack { get }
}

private struct CueSegment: Hashable {
    let key: String
    let start: TimeInterval?
    let end: TimeInterval?
}

public extension CueSheet {
    /// 只比较指向同一个音频的整份分轨表。转码前后留下的两份表切点完全相同时，
    /// 优先用 FILE 明确指向现有音频的那份。不同切法和不同碟的同名曲目各自保留。
    static func distinctTracks<T: ScannedCueTrack>(forImage tracks: [T]) -> [T] {
        guard let first = tracks.first, tracks.contains(where: { $0.cuePath != first.cuePath }) else { return tracks }
        let sheets = Dictionary(grouping: tracks, by: \.cuePath)
        var winners: [[CueSegment]: T] = [:]
        func rank(_ item: T) -> (Int, Int, String, String) {
            (item.usedFallback ? 1 : 0, item.cueName.count, item.cueName, item.cuePath)
        }
        for group in sheets.values {
            guard let candidate = group.first else { continue }
            let segments = group.map {
                CueSegment(key: $0.track.identityKey, start: $0.track.startTime, end: $0.track.endTime)
            }
            if let winner = winners[segments], rank(winner) <= rank(candidate) { continue }
            winners[segments] = candidate
        }
        guard winners.count < sheets.count else { return tracks }
        let kept = Set(winners.values.map(\.cuePath))
        return tracks.filter { kept.contains($0.cuePath) }
    }

    /// 切点相同的两份表里有一份这一轮没读出来、它切的分轨还留着（`kept`）时，读出来的那份只补还没有的几轨，不再照样建一套：
    /// 平时只算一份的，不能因为少读了一份就每一轨都出现两次。切法不同的表各留各的。
    static func tracks<T: ScannedCueTrack>(_ tracks: [T], notCutBy kept: [Song]) -> [T] {
        guard !kept.isEmpty else { return tracks }
        let sheets = Dictionary(grouping: tracks, by: \.cuePath)
        var repeated: Set<CueSegment> = []
        for rows in Dictionary(grouping: kept, by: \.cueSheetPath).values {
            for (path, sheet) in sheets {
                // 表里最后一轨没有终点，入库的那一行可能已经填上整轨的总长。
                let isSameTimeline = rows.allSatisfy { row in
                    sheet.contains { item in
                        item.track.startTime == row.cueStartTime
                            && (item.track.endTime == nil || item.track.endTime == row.cueEndTime)
                    }
                }
                guard isSameTimeline else { continue }
                for row in rows { repeated.insert(CueSegment(key: path, start: row.cueStartTime, end: nil)) }
            }
        }
        return tracks.filter { !repeated.contains(CueSegment(key: $0.cuePath, start: $0.track.startTime, end: nil)) }
    }

    /// SACD tracks have independent extracted timelines; an external CUE's whole-image
    /// offsets cannot split them. Their authoritative track list comes from the ISO itself.
    func filesForScanning(sheetFileName: String) -> [CueFile] {
        if (sheetFileName as NSString).pathExtension.lowercased() == "iso" { return files }
        return files.filter {
            ($0.name.replacingOccurrences(of: "\\", with: "/") as NSString).pathExtension.lowercased() != "iso"
        }
    }

    /// 把 `filesForScanning(sheetFileName:)` 里的一条 `FILE` 指令对到同目录的音频文件名。
    /// 优先按文件名字节匹配，忽略大小写和 Unicode 写法后只接受唯一匹配；外置 `.cue` 在改名或转码后 `FILE` 行常未同步更新，
    /// 按从严到宽的无歧义规则回退：单 `FILE` 的 `<音频名>.cue`、唯一同主名、`FILE`/表同主名，
    /// 以及单 `.cue` + 单音频且扩展名兼容（只限多轨的整盘表）。`.iso` 或存在歧义时不猜。
    func resolveAudioFileName(
        for cueFile: CueFile,
        sheetFileName: String,
        siblingFileNames: [String],
        cueSheetCountInDirectory: Int? = nil
    ) -> CueAudioFileMatch? {
        let cueCount = cueSheetCountInDirectory ?? siblingFileNames.reduce(into: 0) { count, name in
            if (name as NSString).pathExtension.lowercased() == "cue" { count += 1 }
        }
        let referencedName = (cueFile.name.replacingOccurrences(of: "\\", with: "/") as NSString)
            .lastPathComponent
        let sheetExtension = (sheetFileName as NSString).pathExtension.lowercased()
        let isISO = sheetExtension == "iso"

        func isEligibleAudio(_ name: String) -> Bool {
            let ext = (name as NSString).pathExtension.lowercased()
            if !isISO, ext == "iso" { return false }
            return PrimuseConstants.supportedAudioExtensions.contains(ext) || ext == "dtswav"
        }

        func named(_ name: String, fallback: Bool) -> CueAudioFileMatch? {
            var candidate: String?
            var ambiguous = false
            for file in siblingFileNames where file.caseInsensitiveCompare(name) == .orderedSame && isEligibleAudio(file) {
                if file.utf8.elementsEqual(name.utf8) { return CueAudioFileMatch(fileName: file, usedFallback: fallback) }
                if let first = candidate, !first.utf8.elementsEqual(file.utf8) {
                    ambiguous = true
                }
                candidate = file
            }
            guard !ambiguous else { return nil }
            return candidate.map { CueAudioFileMatch(fileName: $0, usedFallback: fallback) }
        }

        if let exact = named(referencedName, fallback: false) { return exact }
        guard !isISO else { return nil }

        let audioSiblings = siblingFileNames.filter(isEligibleAudio)
        guard !audioSiblings.isEmpty else { return nil }

        let isSingleFileSheet = filesForScanning(sheetFileName: sheetFileName).count == 1
        let sheetWithoutCue = (sheetFileName as NSString).deletingPathExtension

        if isSingleFileSheet, let direct = named(sheetWithoutCue, fallback: true) { return direct }

        func uniqueAudio(matchingStem stem: String) -> String? {
            guard !stem.isEmpty else { return nil }
            let matches = audioSiblings.filter {
                ($0 as NSString).deletingPathExtension.caseInsensitiveCompare(stem) == .orderedSame
            }
            return matches.count == 1 ? matches[0] : nil
        }

        let referencedStem = (referencedName as NSString).deletingPathExtension
        if let byReferencedStem = uniqueAudio(matchingStem: referencedStem) {
            return CueAudioFileMatch(fileName: byReferencedStem, usedFallback: true)
        }

        if isSingleFileSheet {
            if let bySheetStem = uniqueAudio(matchingStem: sheetWithoutCue) {
                return CueAudioFileMatch(fileName: bySheetStem, usedFallback: true)
            }
            let doubleExt = (sheetWithoutCue as NSString).pathExtension.lowercased()
            if doubleExt != "iso", AudioFormat.from(fileExtension: doubleExt) != nil {
                let innerStem = (sheetWithoutCue as NSString).deletingPathExtension
                if let byInnerStem = uniqueAudio(matchingStem: innerStem) {
                    return CueAudioFileMatch(fileName: byInnerStem, usedFallback: true)
                }
            }
            // 这一条两边文件名毫无关联，纯靠「目录里只剩这一个表和这一个音频」来猜。整盘镜像的表有多轨，
            // 猜对了能拆出整张；只有一轨的表对的是一首歌，猜对了不过换个标题，猜错了却把目录里剩下的那首
            // 无关的歌改成分轨、换掉它的身份（歌单、播放记录、收藏都跟不过去），所以单轨表不猜。
            let audioTrackCount = cueFile.tracks.reduce(into: 0) { count, track in
                if track.type == "AUDIO", track.startTime != nil { count += 1 }
            }
            if cueCount == 1, audioSiblings.count == 1, audioTrackCount >= 2 {
                let sole = audioSiblings[0]
                let audioExt = (sole as NSString).pathExtension.lowercased()
                let refExt = (referencedName as NSString).pathExtension.lowercased()
                let placeholderExts: Set<String> = ["", "wav", "wave", "bin"]
                if audioExt == refExt || placeholderExts.contains(refExt) {
                    return CueAudioFileMatch(fileName: sole, usedFallback: true)
                }
            }
        }
        return nil
    }

    /// 按音频文件名(不分大小写;CUE 里带目录的写法只看最后一段)和起点找回一轨,
    /// 起点对不上时退回轨号。曲库里的轨号可能被刮削改过,起点不会。按 ID 寻址的网盘
    /// 上曲库里只有文件 ID、对不上名字,表里只有一个 FILE 时就是它。
    func track(audioFileName: String, startTime: TimeInterval?, number: Int?, imageTrackKey: String? = nil) -> CueTrack? {
        var matchedFiles = files.filter { file in
            let referenced = (file.name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
            return referenced.caseInsensitiveCompare(audioFileName) == .orderedSame
        }
        if matchedFiles.isEmpty {
            let audioStem = (audioFileName as NSString).deletingPathExtension
            let byStem = files.filter { file in
                let referenced = (file.name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
                return (referenced as NSString).deletingPathExtension.caseInsensitiveCompare(audioStem) == .orderedSame
            }
            if byStem.count == 1 { matchedFiles = byStem }
        }
        if matchedFiles.isEmpty, files.count == 1 { matchedFiles = files }
        let tracks = matchedFiles
            .flatMap(\.tracks)
            .filter { $0.type == "AUDIO" && $0.startTime != nil }
        if let imageTrackKey { return tracks.first { $0.isoAudioTrack?.key == imageTrackKey } }
        if let startTime,
           let match = tracks.first(where: { abs(($0.startTime ?? -1) - startTime) < 0.01 }) {
            return match
        }
        guard let number else { return nil }
        return tracks.first { $0.number == number }
    }
}

/// 一轨在曲库里的身份,与扫描时建 CUE 分轨的写法一致:艺术家取这一轨的 PERFORMER,
/// 没有就用整张的;专辑艺术家取整张的 PERFORMER,没有就跟这一轨的艺术家。
/// CUE 里没写的就是空的(标题除外,由调用方给占位名)。
public struct CueTrackIdentity: Equatable, Sendable {
    public var title: String?
    public var artist: String?
    public var albumTitle: String?
    public var albumArtist: String?
    public var trackNumber: Int
    public var genre: String?
    public var year: Int?
    public var discNumber: Int?

    public init(sheet: CueSheet, track: CueTrack) {
        title = Self.trimmedNonEmpty(track.title)
        artist = Self.trimmedNonEmpty(track.performer) ?? Self.trimmedNonEmpty(sheet.performer)
        albumTitle = Self.trimmedNonEmpty(track.sacdMetadata?.albumTitle)
            ?? Self.trimmedNonEmpty(track.isoAudioTrack?.albumTitle) ?? Self.trimmedNonEmpty(sheet.title)
        albumArtist = Self.trimmedNonEmpty(track.sacdMetadata?.albumArtist)
            ?? Self.trimmedNonEmpty(track.isoAudioTrack?.albumArtist) ?? Self.trimmedNonEmpty(sheet.performer) ?? artist
        trackNumber = track.number
        genre = Self.trimmedNonEmpty(track.sacdMetadata?.genre) ?? Self.trimmedNonEmpty(sheet.genre)
        year = track.sacdMetadata?.year ?? sheet.year
        discNumber = track.sacdMetadata?.discNumber
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Tolerant parser for the CDRWIN CUE subset used by music archives.
///
/// It deliberately ignores unknown directives while preserving the pieces a
/// library/player needs: FILE, TRACK AUDIO, TITLE/PERFORMER/SONGWRITER and
/// INDEX 01. UTF-8 (with or without BOM), UTF-16 and legacy GB18030 sheets are
/// accepted because Chinese NAS libraries commonly contain all three. Western
/// sheets and sheets with a few damaged characters are read line by line.
public enum CueSheetParser {
    /// 行首尾除了空白和换行，还去掉控制字符：有的工具在文件末尾补 NUL 或 Ctrl-Z、在行里留 BOM，
    /// 粘在最后一行 INDEX 后面会让最后一轨读不出起点。
    private static let lineTrimCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)

    public static func parse(data: Data) -> CueSheet? {
        parse(text: decode(data: data) ?? decodeLineByLine(data))
    }

    /// Includes FILE declarations in incomplete sheets, before their track indexes have been written.
    public static func referencedFileNames(data: Data) -> [String]? {
        guard let text = decode(data: data) else { return nil }
        return parse(text: text, requiresPlayableTrack: false)?.files.map(\.name)
    }

    public static func parse(text: String) -> CueSheet? {
        parse(text: text, requiresPlayableTrack: true)
    }

    /// 读一份本机上的 .cue。和扫描一样只认 1MB 以内的;读不到、太大或解析不出是 nil。
    public static func parse(contentsOf url: URL) -> CueSheet? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= CueSheetScanCache.maximumSheetBytes,
              let data = try? Data(contentsOf: url) else { return nil }
        return parse(data: data)
    }

    private static func parse(text: String, requiresPlayableTrack: Bool) -> CueSheet? {
        var sheet = CueSheet()
        var currentFileIndex: Int?
        var currentTrackIndex: Int?
        var albumGain: Double?
        var albumPeak: Double?

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: lineTrimCharacters)
            guard !line.isEmpty else { continue }

            let split = line.firstIndex(where: { $0.isWhitespace })
            let command = String(split.map { line[..<$0] } ?? Substring(line)).uppercased()
            let remainder = split.map {
                String(line[$0...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } ?? ""

            switch command {
            case "FILE":
                guard let parsed = parseFile(remainder) else {
                    currentFileIndex = nil
                    currentTrackIndex = nil
                    continue
                }
                var carriedTrack: CueTrack?
                if let prevFile = currentFileIndex,
                   let prevTrack = currentTrackIndex,
                   prevTrack == sheet.files[prevFile].tracks.count - 1,
                   sheet.files[prevFile].tracks[prevTrack].startTime == nil {
                    carriedTrack = sheet.files[prevFile].tracks.removeLast()
                }
                var cueFile = CueFile(name: parsed.name, type: parsed.type)
                if let carriedTrack {
                    cueFile.tracks.append(carriedTrack)
                }
                sheet.files.append(cueFile)
                currentFileIndex = sheet.files.count - 1
                currentTrackIndex = carriedTrack == nil ? nil : 0

            case "TRACK":
                guard let fileIndex = currentFileIndex,
                      let entry = trackEntry(remainder, after: sheet.files[fileIndex].tracks.last?.number) else { continue }
                var track = CueTrack(number: entry.number, type: entry.type)
                track.hasInferredNumber = entry.isInferred
                sheet.files[fileIndex].tracks.append(track)
                currentTrackIndex = sheet.files[fileIndex].tracks.count - 1

            case "TITLE", "PERFORMER", "SONGWRITER":
                let value = unquote(remainder)
                guard !value.isEmpty else { continue }
                if let fileIndex = currentFileIndex, let trackIndex = currentTrackIndex {
                    switch command {
                    case "TITLE": sheet.files[fileIndex].tracks[trackIndex].title = value
                    case "PERFORMER": sheet.files[fileIndex].tracks[trackIndex].performer = value
                    default: sheet.files[fileIndex].tracks[trackIndex].songwriter = value
                    }
                } else {
                    switch command {
                    case "TITLE": sheet.title = value
                    case "PERFORMER": sheet.performer = value
                    default: sheet.songwriter = value
                    }
                }

            case "INDEX":
                guard let fileIndex = currentFileIndex, let trackIndex = currentTrackIndex else { continue }
                let fields = remainder.split(whereSeparator: { $0.isWhitespace })
                guard fields.count >= 2, Int(fields[0]) == 1,
                      let time = indexTime(untilControlCharacter(fields[1])) else { continue }
                sheet.files[fileIndex].tracks[trackIndex].startTime = time

            case "REM":
                let fields = remainder.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
                guard fields.count == 2 else { continue }
                let key = fields[0].uppercased()
                let value = unquote(String(fields[1]))
                if key == "GENRE", !value.isEmpty {
                    sheet.genre = value
                } else if key == "DATE" || key == "YEAR" {
                    sheet.year = Int(value.prefix(4))
                } else if key.hasPrefix("REPLAYGAIN_"), let number = replayGainNumber(value) {
                    // TRACK 之后的是这一轨的,之前的是整张的。
                    let track = currentFileIndex.flatMap { file in currentTrackIndex.map { (file, $0) } }
                    switch key {
                    case "REPLAYGAIN_ALBUM_GAIN": albumGain = number
                    case "REPLAYGAIN_ALBUM_PEAK": albumPeak = number
                    case "REPLAYGAIN_TRACK_GAIN":
                        if let (file, index) = track { sheet.files[file].tracks[index].replayGainTrackGain = number }
                    case "REPLAYGAIN_TRACK_PEAK":
                        if let (file, index) = track { sheet.files[file].tracks[index].replayGainTrackPeak = number }
                    default: break
                    }
                }

            default:
                continue
            }
        }

        separateRepeatedNumbers(in: &sheet)

        // A track ends at the next INDEX 01 only when both entries refer to
        // the same physical FILE. The last track's end is filled from the
        // decoded image duration by the scanner.
        for fileIndex in sheet.files.indices {
            let trackIndices = sheet.files[fileIndex].tracks.indices
            for trackIndex in trackIndices {
                guard sheet.files[fileIndex].tracks[trackIndex].startTime != nil else { continue }
                sheet.files[fileIndex].tracks[trackIndex].endTime = trackIndices
                    .dropFirst(trackIndex + 1)
                    .lazy
                    .compactMap { sheet.files[fileIndex].tracks[$0].startTime }
                    .first
            }
        }

        if albumGain != nil || albumPeak != nil {
            for fileIndex in sheet.files.indices {
                for trackIndex in sheet.files[fileIndex].tracks.indices {
                    sheet.files[fileIndex].tracks[trackIndex].replayGainAlbumGain = albumGain
                    sheet.files[fileIndex].tracks[trackIndex].replayGainAlbumPeak = albumPeak
                }
            }
        }

        let hasPlayableTrack = sheet.files.contains { file in
            file.tracks.contains { $0.type == "AUDIO" && $0.startTime != nil }
        }
        return !requiresPlayableTrack || hasPlayableTrack ? sheet : nil
    }

    /// `TRACK 08 AUDIO` 的轨号和类型。漏写类型、轨号后面粘着别的字符，或者轨号写坏了但看得出是音轨的，
    /// 也当成新的一轨：跳过这一行的话，它下面的 TITLE 和 INDEX 会盖到前一轨上，前一轨错位、这一轨没了。
    private static func trackEntry(
        _ remainder: String, after previous: Int?
    ) -> (number: Int, type: String, isInferred: Bool)? {
        let fields = remainder.split(whereSeparator: { $0.isWhitespace })
        guard let first = fields.first else { return nil }
        if fields.count >= 2, let number = Int(first) { return (number, fields[1].uppercased(), false) }
        let digits = first.prefix { $0.isASCII && $0.isNumber }
        if let number = Int(digits) {
            let attached = String(first.dropFirst(digits.count).filter(\.isLetter))
            let type = fields.count >= 2 ? fields[1].uppercased() : attached.isEmpty ? "AUDIO" : attached.uppercased()
            return (number, type, false)
        }
        guard fields.count == 2, fields[1].uppercased() == "AUDIO" else { return nil }
        return ((previous ?? 0) &+ 1, "AUDIO", true)
    }

    /// 同一个文件里写重了的轨号（…07、07）往后挪到没人用的号上。分轨的身份按轨号算，两轨同号进了曲库只剩一轨，
    /// 丢的多半是最后一轨。没写重的表一个号都不动，已经入库的分轨身份不变。
    private static func separateRepeatedNumbers(in sheet: inout CueSheet) {
        let limit = 100_000
        var fileIndices: [String: [Int]] = [:]
        for index in sheet.files.indices {
            let name = (sheet.files[index].name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
            fileIndices[name.lowercased(), default: []].append(index)
        }
        for indices in fileIndices.values {
            var used = Set(indices.flatMap { sheet.files[$0].tracks.map(\.number) })
            var highest = used.filter { $0 < limit }.max() ?? 0
            var placed: Set<Int> = []
            for file in indices {
                for track in sheet.files[file].tracks.indices {
                    let entry = sheet.files[file].tracks[track]
                    guard entry.type == "AUDIO", entry.startTime != nil,
                          !placed.insert(entry.number).inserted, (0..<limit).contains(entry.number) else { continue }
                    let following = entry.number + 1
                    let number = used.contains(following) ? highest + 1 : following
                    sheet.files[file].tracks[track].number = number
                    sheet.files[file].tracks[track].hasInferredNumber = true
                    used.insert(number)
                    placed.insert(number)
                    highest = max(highest, number)
                }
            }
        }
    }

    /// 时间后面粘着 NUL 和残留字节的（按 C 字符串写文件、没截断旧内容），只看控制字符之前的部分。
    private static func untilControlCharacter(_ field: Substring) -> String {
        String(String.UnicodeScalarView(field.unicodeScalars.prefix { !lineTrimCharacters.contains($0) }))
    }

    /// `-7.21 dB`、`+1.5`、`0.988812` 这类写法;增益限在常见范围内,写坏了的不要。
    static func replayGainNumber(_ value: String) -> Double? {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasSuffix("db") { text = String(text.dropLast(2)) }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard let number = Double(text), number.isFinite, (-60...60).contains(number) else { return nil }
        return number
    }

    public static func parseTime(_ value: String) -> TimeInterval? {
        let fields = value.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 3,
              let minutes = Int(fields[0]),
              let seconds = Int(fields[1]),
              let frames = Int(fields[2]),
              minutes >= 0, (0..<60).contains(seconds), (0..<75).contains(frames) else {
            return nil
        }
        return Double(minutes * 60 + seconds) + Double(frames) / 75.0
    }

    /// INDEX 的时间。先按标准的 mm:ss:ff 读；有的工具写出秒满 60、帧满 75 或只有 mm:ss，
    /// 别的播放器照样认，这里按每秒 75 帧进位折算，不再把这一轨整个丢掉。
    static func indexTime(_ value: String) -> TimeInterval? {
        if let time = parseTime(value) { return time }
        let fields = value.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(fields.count) else { return nil }
        var numbers: [Int] = []
        for field in fields {
            guard (1...7).contains(field.count),
                  field.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }),
                  let number = Int(field) else { return nil }
            numbers.append(number)
        }
        let frames = numbers.count == 3 ? numbers[2] : 0
        return Double((numbers[0] * 60 + numbers[1]) * 75 + frames) / 75.0
    }

    private static func parseFile(_ value: String) -> (name: String, type: String)? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.first == "\"" {
            var escaped = false
            var closingQuote: String.Index?
            var index = trimmed.index(after: trimmed.startIndex)
            while index < trimmed.endIndex {
                let character = trimmed[index]
                if character == "\"", !escaped {
                    closingQuote = index
                    break
                }
                escaped = character == "\\" && !escaped
                if character != "\\" { escaped = false }
                index = trimmed.index(after: index)
            }
            guard let closingQuote else { return nil }
            let name = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closingQuote])
                .replacingOccurrences(of: "\\\"", with: "\"")
            let type = trimmed[trimmed.index(after: closingQuote)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : (name, type.uppercased())
        }

        let fields = trimmed.split(whereSeparator: { $0.isWhitespace })
        if fields.count == 1 {
            let sole = String(fields[0])
            let ext = (sole.replacingOccurrences(of: "\\", with: "/") as NSString).pathExtension.lowercased()
            guard ext == "bin" || ext == "dtswav" || PrimuseConstants.supportedAudioExtensions.contains(ext) else { return nil }
            return (sole, "WAVE")
        }
        guard fields.count >= 2 else { return nil }
        return (fields.dropLast().joined(separator: " "), fields.last!.uppercased())
    }

    private static func unquote(_ value: String) -> String {
        var result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.count >= 2, result.first == "\"", result.last == "\"" {
            result.removeFirst()
            result.removeLast()
        }
        return result.replacingOccurrences(of: "\\\"", with: "\"")
    }

    private static func decode(data: Data) -> String? {
        let wide = data.count.isMultiple(of: 2) ? data : data.dropLast()
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: wide, encoding: .utf16)
        }
        // 没有 BOM 的 UTF-16 按 UTF-8 也「读得出来」，只是字符之间夹着 NUL，一条指令都认不出。
        if let encoding = MediaImportText.utf16EncodingWithoutByteOrderMark(data) {
            return String(data: wide, encoding: encoding)
        }
        if var utf8 = String(data: data, encoding: .utf8) {
            if utf8.first == "\u{FEFF}" { utf8.removeFirst() }
            return utf8
        }
        return String(data: data, encoding: TextEncodingRepair.gb18030)
    }

    /// 整份按 UTF-8、GB18030 都读不出来的表：用的是西文编码，或者只有一两个字坏了（标题在半个字处被截断、
    /// 后来补的一行换了编码）。逐行认，坏的只是那一行里的字，不让整张表的分轨都没了。
    private static func decodeLineByLine(_ data: Data) -> String {
        let gb18030 = TextEncodingRepair.gb18030
        let rows: [Data] = data.split(whereSeparator: { $0 == 0x0A || $0 == 0x0D })
        let legacyRows = rows.filter { String(data: $0, encoding: .utf8) == nil }
        let chineseRows = legacyRows.filter { String(data: $0, encoding: gb18030) != nil }
        // 西文里带重音的字母后面多半是空格、引号或行尾，按 GB18030 大多读不出来；中文表读不出来的只有坏掉的那一两行。
        let isChinese = chineseRows.count * 2 > legacyRows.count
        let encodings: [String.Encoding] = isChinese ? [.utf8, gb18030, .windowsCP1252] : [.utf8, .windowsCP1252]
        var lines: [String] = []
        lines.reserveCapacity(rows.count)
        for row in rows {
            var line: String?
            for encoding in encodings where line == nil {
                line = String(data: row, encoding: encoding)
            }
            lines.append(line ?? String(decoding: row, as: UTF8.self))
        }
        return lines.joined(separator: "\n")
    }
}

public extension Song {
    mutating func applySACDMetadata(from track: CueTrack) {
        guard let metadata = track.sacdMetadata else { return }
        discNumber = metadata.discNumber
        sourceArtistNames = metadata.artists
    }

    /// 把 CUE 里记的回放增益放到这一轨上。CUE 没写的项不动。
    mutating func applyReplayGain(from track: CueTrack) {
        if let value = track.replayGainTrackGain { replayGainTrackGain = value }
        if let value = track.replayGainTrackPeak, value > 0 { replayGainTrackPeak = value }
        if let value = track.replayGainAlbumGain { replayGainAlbumGain = value }
        if let value = track.replayGainAlbumPeak, value > 0 { replayGainAlbumPeak = value }
    }

    /// 重扫时整轨没变、沿用曲库里旧行的 CUE 分轨,把这次照 CUE 重建的那一轨带的回放增益
    /// 放过去:旧行可能是能读 CUE 增益之前扫进来的,也可能是 .cue 后来才写进增益。扫描重建
    /// 分轨时增益只从 CUE 拿,有值就是 CUE 写的;没值的项不动(可能是读整轨标签补的)。
    mutating func adoptCueSheetReplayGain(from rebuilt: Song) {
        guard rebuilt.isCueTrack else { return }
        if let value = rebuilt.replayGainTrackGain { replayGainTrackGain = value }
        if let value = rebuilt.replayGainTrackPeak, value > 0 { replayGainTrackPeak = value }
        if let value = rebuilt.replayGainAlbumGain { replayGainAlbumGain = value }
        if let value = rebuilt.replayGainAlbumPeak, value > 0 { replayGainAlbumPeak = value }
    }

    /// 这一轨在它的 CUE 表里记的回放增益放上去以后的样子。表里找不到这一轨、没写增益,
    /// 或放上去也没有变化时是 nil。
    func applyingCueSheetReplayGain(from sheet: CueSheet) -> Song? {
        guard let track = sheet.track(for: self) else { return nil }
        var updated = self
        updated.applyReplayGain(from: track)
        let unchanged = updated.replayGainTrackGain == replayGainTrackGain
            && updated.replayGainTrackPeak == replayGainTrackPeak
            && updated.replayGainAlbumGain == replayGainAlbumGain
            && updated.replayGainAlbumPeak == replayGainAlbumPeak
        return unchanged ? nil : updated
    }
}

public extension CueSheet {
    /// 曲库里一首 CUE 分轨在这张表里的那一轨。光盘镜像的分轨不是照外部 .cue 切的,不在这里找。
    func track(for song: Song) -> CueTrack? {
        guard song.isCueTrack, !song.isDiscImageTrack else { return nil }
        return track(
            audioFileName: (song.filePath as NSString).lastPathComponent,
            startTime: song.cueStartTime,
            number: song.trackNumber
        )
    }
}

/// 重扫又遇到一张整轨镜像时，照 CUE 重建出来的每一轨是曲库里的哪一行，那一行要不要换掉。
public enum CueTrackRescanPolicy {
    private struct Identity: Hashable {
        var sheet: String?
        var start: TimeInterval?
        var number: String?
        var id: String?
    }

    /// 给重建的每一轨找回曲库里的那一行，一行只给一轨，找不到的是 nil。先看切点，最后才看轨号：用户改标签、
    /// 刮削都会改掉曲库里的轨号，只按轨号认时，整张挪过一号的专辑里会有两轨抢同一行，最后一轨从曲库里消失，
    /// 再扫多少次都一样。
    public static func storedRows(for incoming: [Song], among stored: [Song]) -> [Song?] {
        var rows = [Song?](repeating: nil, count: incoming.count)
        var used: Set<String> = []
        // 旧版本会把同一行在扫描索引里记两次，只算一行。
        var listed: Set<String> = []
        let stored = stored.filter { listed.insert($0.id).inserted }

        func claim(by identity: (Song) -> Identity?) {
            var wanted: [Identity: [Int]] = [:]
            for index in incoming.indices where rows[index] == nil {
                if let key = identity(incoming[index]) { wanted[key, default: []].append(index) }
            }
            var offered: [Identity: [Song]] = [:]
            for row in stored where !used.contains(row.id) {
                if let key = identity(row) { offered[key, default: []].append(row) }
            }
            for (key, indices) in wanted {
                guard indices.count == 1, let index = indices.first,
                      let candidates = offered[key], candidates.count == 1, let row = candidates.first else { continue }
                rows[index] = row
                used.insert(row.id)
            }
        }

        for (index, row) in displacedRows(among: stored, in: incoming) {
            rows[index] = row
            used.insert(row.id)
        }
        claim { Identity(sheet: $0.cueSheetPath, start: $0.cueStartTime, number: number(of: $0)) }
        // 曲库里或表里的轨号改过。光盘镜像的每一轨各有自己的时间轴，不能只看切点。
        claim { $0.isDiscImageTrack ? nil : Identity(sheet: $0.cueSheetPath, start: $0.cueStartTime) }
        // 表里挪了切点，还是原来那一轨。
        claim { Identity(id: $0.id) }
        // 表改了名或换了一份，切点还在原处。
        claim { $0.isDiscImageTrack ? nil : Identity(start: $0.cueStartTime) }
        claim { song in number(of: song).map { Identity(number: $0) } }
        return rows
    }

    /// 旧版本只按轨号认行：轨号整张改过的专辑一重扫，每一行就挪到隔壁那一轨的切点上，标题却还是原来那一轨的，最后一轨的
    /// 名字再也见不到。ID 和标题都说是这一轨、切点却落在另一轨上的，先照 ID 认回来；先看切点的话，错开的样子会一直留着。
    /// 标题也改过的，分不清是错开了还是用户后来自己改对的，不动。
    private static func displacedRows(among stored: [Song], in incoming: [Song]) -> [(index: Int, row: Song)] {
        var tracksByID: [String: Int] = [:]
        var tracksByCut: [Identity: Int] = [:]
        for index in incoming.indices where !incoming[index].isDiscImageTrack {
            tracksByID[incoming[index].id] = index
            tracksByCut[Identity(sheet: incoming[index].cueSheetPath, start: incoming[index].cueStartTime)] = index
        }
        func withoutDigits(_ title: String) -> String { title.filter { !$0.isNumber } }
        return stored.compactMap { row -> (index: Int, row: Song)? in
            guard let index = tracksByID[row.id], incoming[index].title == row.title,
                  let present = tracksByCut[Identity(sheet: row.cueSheetPath, start: row.cueStartTime)], present != index
            else { return nil }
            // 两轨的标题一样、或者只差编号（表里没写 TITLE）时，标题说明不了什么；只差编号的，改过标签的行才算错开了。
            let title = incoming[present].title
            guard title != row.title, row.userMetadataEditedAt != nil || withoutDigits(title) != withoutDigits(row.title)
            else { return nil }
            return (index, row)
        }
    }

    /// CUE 没写的专辑名、专辑艺术家是读整轨的标签补上的，一张表切出来的每一轨都该一样，读过的补给还没有的。旧版本重扫会把
    /// 前几轨退回没读过的样子，之后只重读时长为 0 的最后一轨，同一张盘就分到了两处；新找到的一轨也不用等读过才归队。
    /// 整轨文件换过的不补，等重读新的标签。`stored` 是 `storedRows` 给每一轨找回的那一行。
    public static func shareImageTags(in incoming: inout [Song], stored: [Song?]) {
        var tracksBySheet: [String?: [Int]] = [:]
        for index in incoming.indices where !incoming[index].isDiscImageTrack {
            tracksBySheet[incoming[index].cueSheetPath, default: []].append(index)
        }
        let fields: [WritableKeyPath<Song, String?>] = [\.albumTitle, \.albumArtistName]
        for tracks in tracksBySheet.values {
            for field in fields {
                let unstated = tracks.filter { incoming[$0][keyPath: field] == nil }
                var values: Set<String> = []
                for index in unstated {
                    guard let row = stored[index], row.userMetadataEditedAt == nil, sameImage(row, incoming[index]),
                          let value = row[keyPath: field], !value.isEmpty else { continue }
                    values.insert(value)
                }
                guard values.count == 1, let value = values.first else { continue }
                for index in unstated { incoming[index][keyPath: field] = value }
            }
        }
    }

    /// 两行指的整轨文件没有换过；表和切点不管。
    private static func sameImage(_ stored: Song, _ rebuilt: Song) -> Bool {
        var aligned = rebuilt
        aligned.cueSheetPath = stored.cueSheetPath
        aligned.cueStartTime = stored.cueStartTime
        aligned.cueEndTime = stored.cueEndTime
        return !ServerSongCatalogMergePolicy.contentChanged(existing: stored, incoming: aligned)
    }

    /// 这一轨没有变：整轨文件没换、切点没动，CUE 里写明的文字也没改。CUE 没写、读标签时补上的专辑和专辑艺术家，
    /// 还有用户改过的标题都不算变化；算了的话每次重扫都会丢掉读到的内容，最后一轨的时长也退回 0。
    public static func keepsStoredRow(existing: Song, rebuilt: Song) -> Bool {
        !ServerSongCatalogMergePolicy.contentChanged(existing: existing, incoming: rebuilt)
            && !TVScanPipelinePolicy.cueSheetTextChanged(existing: existing, candidate: rebuilt)
    }

    /// 换成重建的那一行时留下来的：入库时间、用户改过的标签。整轨文件和切点都没动、只是表改了名或改了字的，
    /// 最后一轨的时长也先留着，不用等整轨重读。
    public static func replacement(existing: Song, rebuilt: Song) -> Song {
        var row = rebuilt
        row.dateAdded = existing.dateAdded
        var sameSheet = rebuilt
        sameSheet.cueSheetPath = existing.cueSheetPath
        if row.duration <= 0, !ServerSongCatalogMergePolicy.contentChanged(existing: existing, incoming: sameSheet) {
            row.duration = existing.duration
        }
        return SongUserMetadataPolicy.preservingUserEdits(from: existing, in: row)
    }

    private static func number(of song: Song) -> String? {
        song.isoAudioTrack?.key ?? (song.sacdTrackNumber ?? song.trackNumber).map(String.init)
    }
}

/// 一个文件夹里这一轮没读出来的 .cue。它们切的分轨沿用曲库里的，不当成没了。
public struct UnreadCueSheets: Sendable, Equatable {
    /// 没读到内容的：下载流量用完、没有权限、只读回来一截。下一轮还会再读。
    public var unread: Set<String> = []
    /// 读到了、内容解析不了的。等文件自己变了再读。
    public var broken: Set<String> = []
    /// 文件夹里现在有的全部 .cue。
    public var listed: Set<String> = []

    public init(unread: Set<String> = [], broken: Set<String> = [], listed: Set<String> = []) {
        self.unread = unread
        self.broken = broken
        self.listed = listed
    }

    public var isEmpty: Bool { unread.isEmpty && broken.isEmpty }

    /// 切出这条分轨的表这一轮没读出来时，答那份表现在的路径。整个文件夹挪过位置时表的路径跟着变了，按文件名认。
    public func unreadSheet(cutting track: Song, imagePath: String) -> String? {
        guard let sheet = track.cueSheetPath else { return nil }
        if unread.contains(sheet) || broken.contains(sheet) { return sheet }
        guard track.filePath != imagePath else { return nil }
        let name = (sheet as NSString).lastPathComponent
        return unread.union(broken).first { ($0 as NSString).lastPathComponent == name }
    }

    /// 读出来的表都没说到这张镜像时，这条分轨归哪份表，答 nil 就是不留了。切出它的表没读出来就留；那份表已经不在文件夹
    /// 里、又有别的表没读到内容时也留——可能只是改了名，读到了才知道。别的表只是内容坏了，不耽误表删掉以后并回一首。
    public func sheetToKeep(for track: Song, imagePath: String) -> String? {
        if let current = unreadSheet(cutting: track, imagePath: imagePath) { return current }
        guard !unread.isEmpty, let sheet = track.cueSheetPath, !listed.contains(sheet) else { return nil }
        return sheet
    }
}

public extension CueSheet {
    /// 写了 TRACK、却没有可用起点的音轨，按表里的轨号列出。这些轨进不了曲库。
    var audioTracksWithoutStart: [Int] {
        files.flatMap(\.tracks).filter { $0.type == "AUDIO" && $0.startTime == nil }.map(\.number)
    }

    /// 有轨进不了曲库、或者读到的比列表里少时扫描日志里的一行，都正常是 nil。只有短编号、轨号和字节数，不写文件名和曲名。
    func scanWarning(path: String, byteCount: Int, listedSize: Int64) -> String? {
        let missing = audioTracksWithoutStart
        guard !missing.isEmpty || Int64(byteCount) < listedSize else { return nil }
        let declared = files.flatMap(\.tracks).filter { $0.type == "AUDIO" }.count
        return "CUE sheet id=\(RemoteLocationFingerprint.key(path)) audioTracks=\(declared)"
            + " withoutStart=\(missing.prefix(20).map(String.init).joined(separator: ",")) bytes=\(byteCount)/\(listedSize)"
    }
}

public extension AudioDurationPolicy {
    /// 一条 CUE 分轨的时长。最后一轨没有下一轨的切点，要用整轨的总长去减。WAV 文件头里的长度写成 0 或写得过大、
    /// 远端只读到开头一段时，总长改按文件大小和码率算；还是比这一轨的起点短就留着已经知道的时长，不写成 0。
    static func cueTrackDuration(
        of track: Song, start: TimeInterval, fileDuration: TimeInterval, bitRateKbps: Int?
    ) -> TimeInterval {
        if let end = track.cueEndTime { return max(0, end - start) }
        var total = fileDuration
        if track.fileFormat == .wav, track.fileSize > 0, let bitRate = bitRateKbps ?? track.bitRate, bitRate > 0 {
            let bySize = Double(track.fileSize) * 8 / (Double(bitRate) * 1000)
            if total <= start || total > bySize * 1.02 + 1 { total = bySize }
        }
        return total > start ? total - start : max(0, track.duration)
    }
}
