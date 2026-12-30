import Foundation

/// 批量导入的文字稿(#461)。
public enum SpokenTranscriptImportPolicy {
    /// 导入的这份记下来自哪个文件,并算作用户提供的:服务器稿、生成稿都不会自动换掉它。
    public static func importedDocument(_ lines: [LyricLine], fileName: String) -> [LyricLine] {
        var stamped = LyricsDocumentSource.file(fileName).stamped(lines)
        guard !stamped.isEmpty else { return stamped }
        stamped[0].documentIsLocalOverride = true
        return stamped
    }

    /// 手动导入文字稿文件的文本解码:优先 `TextEncodingRepair.decodeTextFile`,并对短篇 GB18030
    /// 字幕与无 BOM 的纯中文 UTF-16 做显式回退(UTF-8 / UTF-16 / GB18030)。
    public static func decodeTranscriptText(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) || data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            if let decoded = TextEncodingRepair.decodeTextFile(data) {
                return TextEncodingRepair.repairedLyricsDocument(decoded.text) ?? decoded.text
            }
        }
        guard !MediaFileSignature.matches(data) else { return nil }
        if let decoded = TextEncodingRepair.decodeTextFile(data) {
            if decoded.encoding != .isoLatin1, decoded.encoding != .windowsCP1252 {
                return TextEncodingRepair.repairedLyricsDocument(decoded.text) ?? decoded.text
            }
            if let repaired = TextEncodingRepair.repairedLyricsDocument(decoded.text) {
                return repaired
            }
            if data.contains(where: { $0 >= 0x80 }),
               let fallback = TextEncodingRepair.bestDecoding(
                   of: data,
                   encodings: [.utf8, TextEncodingRepair.gb18030, .utf16, .utf16LittleEndian, .utf16BigEndian]
               ) {
                return TextEncodingRepair.repairedLyricsDocument(fallback) ?? fallback
            }
            return decoded.text
        }
        for encoding in [String.Encoding.utf8, .utf16, .utf16LittleEndian, .utf16BigEndian, TextEncodingRepair.gb18030] {
            if let text = String(data: data, encoding: encoding)?
                .replacingOccurrences(of: "\0", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return TextEncodingRepair.repairedLyricsDocument(text) ?? text
            }
        }
        return nil
    }
}

/// 一批文字稿文件按文件名对到一本书的各章。规则一条条试,前一条对上的章节后面的不再要:
/// 1. 文件名(不算扩展名)和章节的音频文件名一样;
/// 2. `<名>.<语言>.vtt` 这类带语言后缀的,去掉语言后一样;
/// 3. 文件名和章节标题一样;
/// 4. 文件名里最后一个数字和章节音频文件名里的(没有就用曲目号)一样。
/// 比较时不分大小写、全角半角,下划线当空格。一份文件对上不止一章的不算对上;几份对上
/// 同一章时留时间轴最细的那份。
public enum SpokenTranscriptImportMatcher {
    public struct Track: Equatable, Sendable {
        public let id: String
        /// 音频文件名(带不带扩展名都行);不知道时为 nil。
        public let fileName: String?
        public let title: String
        public let trackNumber: Int?

        public init(id: String, fileName: String?, title: String, trackNumber: Int? = nil) {
            self.id = id
            self.fileName = fileName
            self.title = title
            self.trackNumber = trackNumber
        }
    }

    public struct File: Equatable, Sendable {
        public let name: String
        /// 读出来的文字稿时间轴精度;读不出能用的内容时为 nil。
        public let level: LyricsTimingLevel?

        public init(name: String, level: LyricsTimingLevel?) {
            self.name = name
            self.level = level
        }
    }

    public enum Rule: Equatable, Sendable {
        case fileName
        case languageTagged
        case title
        case number
        case episodeNumber
        case singleTrack
    }

    public struct Match: Equatable, Sendable {
        public let fileIndex: Int
        public let trackID: String
        public let rule: Rule
    }

    public enum SkipReason: Equatable, Sendable {
        /// 读不出文字稿。
        case unreadable
        /// 没有哪一章对得上。
        case noTrack
        /// 对上的那一章已经有更合适的一份。
        case duplicate
    }

    public struct Skip: Equatable, Sendable {
        public let fileIndex: Int
        public let reason: SkipReason
    }

    public struct Result: Equatable, Sendable {
        /// 按章节顺序。
        public let matches: [Match]
        /// 按文件顺序。
        public let skipped: [Skip]
    }

    public static func match(files: [File], tracks: [Track]) -> Result {
        var assigned: [Int: (track: Int, rule: Rule)] = [:]
        var skipped: [Int: SkipReason] = [:]
        for (index, file) in files.enumerated() where file.level == nil {
            skipped[index] = .unreadable
        }
        var claimed: Set<Int> = []

        enum Lookup {
            case unseen, unique(Int), ambiguous
        }
        for rule in [Rule.fileName, .languageTagged, .title, .number, .episodeNumber] {
            if assigned.count + skipped.count == files.count { break }
            var pending: [(Int, String)] = []
            var lookup: [String: Lookup] = [:]
            for index in files.indices where assigned[index] == nil && skipped[index] == nil {
                guard let key = fileKey(files[index].name, rule: rule) else { continue }
                pending.append((index, key))
                lookup[key] = .unseen
            }
            guard !pending.isEmpty else { continue }
            // 已配对的章节也参与判重，避免把歧义文件误配给剩下的一章。
            for index in tracks.indices {
                for key in trackKeys(tracks[index], rule: rule) {
                    switch lookup[key] {
                    case .unseen: lookup[key] = .unique(index)
                    case .unique(let other) where other != index: lookup[key] = .ambiguous
                    default: break
                    }
                }
            }
            var claims: [Int: [Int]] = [:]
            for (fileIndex, key) in pending {
                guard case .unique(let trackIndex) = lookup[key] else { continue }
                if claimed.contains(trackIndex) {
                    skipped[fileIndex] = .duplicate
                } else {
                    claims[trackIndex, default: []].append(fileIndex)
                }
            }
            for (trackIndex, fileIndices) in claims {
                guard let best = bestFile(among: fileIndices, files: files) else { continue }
                assigned[best] = (trackIndex, rule)
                claimed.insert(trackIndex)
                for other in fileIndices where other != best { skipped[other] = .duplicate }
            }
        }
        // 单集播客或单章有声书配 1 份可读文字稿时,即使文件名不同也直接对上这一轨。
        if tracks.count == 1, files.count == 1, assigned[0] == nil, skipped[0] == nil {
            assigned[0] = (0, .singleTrack)
        }
        for index in files.indices where assigned[index] == nil && skipped[index] == nil {
            skipped[index] = .noTrack
        }
        let matches = assigned
            .sorted { $0.value.track < $1.value.track }
            .map { Match(fileIndex: $0.key, trackID: tracks[$0.value.track].id, rule: $0.value.rule) }
        let skips = skipped.keys.sorted().map { Skip(fileIndex: $0, reason: skipped[$0] ?? .noTrack) }
        return Result(matches: matches, skipped: skips)
    }

    // MARK: - Keys

    static func normalizedKey(_ value: String) -> String {
        let folded = value.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "_", with: " ")
        return folded.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func stem(_ name: String) -> String {
        let last = name.split(separator: "/").last.map(String.init) ?? name
        let ext = (last as NSString).pathExtension.lowercased()
        guard !ext.isEmpty,
              PrimuseConstants.readableLyricsExtensions.contains(ext)
                || PrimuseConstants.supportedAudioExtensions.contains(ext)
                || ext == "txt" else { return last }
        return (last as NSString).deletingPathExtension
    }

    /// 最后一段数字的值:`第03章` → 3,`Lesson 12 Part 2` → 2。
    static func lastNumber(in value: String) -> String? {
        var digits: [Character] = []
        var current: [Character] = []
        for character in value {
            if character.isASCII, character.isNumber {
                current.append(character)
            } else if !current.isEmpty {
                digits = current
                current = []
            }
        }
        if !current.isEmpty { digits = current }
        guard !digits.isEmpty, let number = Int(String(digits.suffix(9))) else { return nil }
        return String(number)
    }

    private static func fileKey(_ name: String, rule: Rule) -> String? {
        switch rule {
        case .fileName, .title:
            let key = normalizedKey(stem(name))
            return key.isEmpty ? nil : key
        case .languageTagged:
            guard let base = LyricsSidecarSelectionPolicy.languageTaggedComponents(ofSidecarNamed: name)?.baseName else {
                return nil
            }
            let key = normalizedKey(base)
            return key.isEmpty ? nil : key
        case .number:
            return lastNumber(in: normalizedKey(stem(name)))
        case .episodeNumber:
            return episodeOrLeadingNumber(in: normalizedKey(stem(name)))
        case .singleTrack:
            return nil
        }
    }

    private static func trackKeys(_ track: Track, rule: Rule) -> [String] {
        switch rule {
        case .fileName, .languageTagged:
            guard let fileName = track.fileName else { return [] }
            let key = normalizedKey(stem(fileName))
            return key.isEmpty ? [] : [key]
        case .title:
            let key = normalizedKey(track.title)
            return key.isEmpty ? [] : [key]
        case .number:
            if let fileName = track.fileName, let number = lastNumber(in: normalizedKey(stem(fileName))) {
                return [number]
            }
            return track.trackNumber.map { [String($0)] } ?? []
        case .episodeNumber:
            var keys: [String] = []
            if let fileName = track.fileName,
               let ep = episodeOrLeadingNumber(in: normalizedKey(stem(fileName))) {
                keys.append(ep)
            }
            if let trackNumber = track.trackNumber {
                let text = String(trackNumber)
                if !keys.contains(text) { keys.append(text) }
            }
            return keys
        case .singleTrack:
            return []
        }
    }

    /// 显式集数/章节号(`ep05`、`e05`、`#05`、`第05期/集/章/回/话/讲`)或开头序号(`05 - 标题`)。
    /// 当文件名末尾跟着日期(`EP05 2026-11-30`)导致 `lastNumber` 落到日号时由这一条接住。
    static func episodeOrLeadingNumber(in normalized: String) -> String? {
        let patterns = [
            #"(?:^|[^a-z0-9])(?:ep|episode|ch|chapter|vol|part)\s*0*([0-9]{1,6})(?:$|[^0-9])"#,
            #"(?:^|\s)[e#]0*([0-9]{1,6})(?:$|[^0-9])"#,
            "\u{7B2C}\\s*0*([0-9]{1,6})\\s*[\u{96C6}\u{671F}\u{7AE0}\u{56DE}\u{8BDD}\u{8A71}\u{8BB2}\u{8B1B}\u{8282}\u{7BC0}]",
            #"^0*([0-9]{1,6})(?:$|[\s.\-:])"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []),
               let match = regex.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)),
               let range = Range(match.range(at: 1), in: normalized),
               let value = Int(normalized[range]) {
                return String(value)
            }
        }
        return nil
    }

    /// 路径本身的各级目录名或同目录 `.m4b` 文件是否已经表明这是有声书 / 播客目录。
    public static func directoryNamesSpokenWord(path: String, fileNames: [String]) -> Bool {
        if fileNames.contains(where: SpokenWordContentPolicy.pathHasAudiobookExtension) {
            return true
        }
        let directory = (path as NSString).deletingLastPathComponent
        for component in directory.split(separator: "/") {
            if SpokenWordContentPolicy.genreNamesSpokenWord(String(component)) {
                return true
            }
        }
        return false
    }

    /// 有声书 / 播客目录里各音频文件匹配到的同目录字幕文件名(音频文件名 → 字幕文件名)。
    public static func directorySidecarMatches(fileNames: [String]) -> [String: String] {
        var audioNames: [String] = []
        var lyricNames: [String] = []
        let lyricExtensions = Set(PrimuseConstants.readableLyricsExtensions)
        for name in fileNames.sorted() {
            let ext = (name as NSString).pathExtension.lowercased()
            guard !ext.isEmpty else { continue }
            if PrimuseConstants.supportedAudioExtensions.contains(ext)
                || PrimuseConstants.supportedStreamDescriptorExtensions.contains(ext) {
                audioNames.append(name)
            } else if lyricExtensions.contains(ext), !name.lowercased().hasSuffix(".zh.lrc") {
                lyricNames.append(name)
            }
        }
        guard !audioNames.isEmpty, !lyricNames.isEmpty else { return [:] }
        let tracks = audioNames.map { audioName -> Track in
            let rawStem = (audioName as NSString).deletingPathExtension
            let title = MediaMetadataTextRepair.fileNameTitle(from: rawStem) ?? rawStem
            let number = episodeOrLeadingNumber(in: normalizedKey(rawStem)).flatMap(Int.init)
            return Track(id: audioName, fileName: audioName, title: title, trackNumber: number)
        }
        let files = lyricNames.map { File(name: $0, level: .line) }
        let matched = match(files: files, tracks: tracks)
        var result: [String: String] = [:]
        for entry in matched.matches {
            result[entry.trackID] = lyricNames[entry.fileIndex]
        }
        return result
    }

    /// 几份对上同一章时留哪份:时间轴细的、格式排得靠前的(`readableLyricsExtensions` 的顺序)、文件名靠前的。
    private static func bestFile(among indices: [Int], files: [File]) -> Int? {
        let order = PrimuseConstants.readableLyricsExtensions
        func rank(_ index: Int) -> Int {
            let ext = (files[index].name as NSString).pathExtension.lowercased()
            return order.firstIndex(of: ext) ?? order.count
        }
        return indices.min { left, right in
            let leftLevel = files[left].level ?? .plain
            let rightLevel = files[right].level ?? .plain
            if leftLevel != rightLevel { return leftLevel > rightLevel }
            if rank(left) != rank(right) { return rank(left) < rank(right) }
            return files[left].name < files[right].name
        }
    }
}
