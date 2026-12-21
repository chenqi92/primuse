import CoreFoundation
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

    /// SACD tracks have independent extracted timelines; an external CUE's whole-image
    /// offsets cannot split them. Their authoritative track list comes from the ISO itself.
    func filesForScanning(sheetFileName: String) -> [CueFile] {
        if (sheetFileName as NSString).pathExtension.lowercased() == "iso" { return files }
        return files.filter {
            ($0.name.replacingOccurrences(of: "\\", with: "/") as NSString).pathExtension.lowercased() != "iso"
        }
    }

    /// 把 `filesForScanning(sheetFileName:)` 里的一条 `FILE` 指令对到同目录的音频文件名。
    /// 优先按 `FILE` 精确匹配（不区分大小写）；外置 `.cue` 在改名或转码后 `FILE` 行常未同步更新，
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

        if let exact = siblingFileNames.first(where: {
            isEligibleAudio($0) && $0.caseInsensitiveCompare(referencedName) == .orderedSame
        }) {
            return CueAudioFileMatch(fileName: exact, usedFallback: false)
        }
        guard !isISO else { return nil }

        let audioSiblings = siblingFileNames.filter(isEligibleAudio)
        guard !audioSiblings.isEmpty else { return nil }

        let isSingleFileSheet = filesForScanning(sheetFileName: sheetFileName).count == 1
        let sheetWithoutCue = (sheetFileName as NSString).deletingPathExtension

        if isSingleFileSheet,
           let direct = audioSiblings.first(where: {
               $0.caseInsensitiveCompare(sheetWithoutCue) == .orderedSame
           }) {
            return CueAudioFileMatch(fileName: direct, usedFallback: true)
        }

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
/// accepted because Chinese NAS libraries commonly contain all three.
public enum CueSheetParser {
    /// 行首尾除了空白和换行，还去掉控制字符：有的工具在文件末尾补 NUL 或 Ctrl-Z、在行里留 BOM，
    /// 粘在最后一行 INDEX 后面会让最后一轨读不出起点。
    private static let lineTrimCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)

    public static func parse(data: Data) -> CueSheet? {
        guard let text = decode(data: data) else { return nil }
        return parse(text: text)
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
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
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
                guard let fileIndex = currentFileIndex else { continue }
                let fields = remainder.split(whereSeparator: { $0.isWhitespace })
                guard fields.count >= 2, let number = Int(fields[0]) else { continue }
                sheet.files[fileIndex].tracks.append(
                    CueTrack(number: number, type: String(fields[1]).uppercased())
                )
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
                      let time = indexTime(String(fields[1])) else { continue }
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
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        if var utf8 = String(data: data, encoding: .utf8) {
            if utf8.first == "\u{FEFF}" { utf8.removeFirst() }
            return utf8
        }
        let gb18030 = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        return String(data: data, encoding: String.Encoding(rawValue: gb18030))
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
