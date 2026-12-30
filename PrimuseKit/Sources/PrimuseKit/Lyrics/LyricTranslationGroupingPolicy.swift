import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

public struct LyricTranslationCandidate: Equatable, Sendable {
    public let id: String
    public let text: String
    public let sourceLanguageCode: String?

    public init(id: String, text: String, sourceLanguageCode: String?) {
        self.id = id
        self.text = text
        self.sourceLanguageCode = sourceLanguageCode
    }
}

public struct LyricTranslationGroup: Equatable, Sendable {
    public let id: String
    public let sourceLanguageCode: String?
    public let candidates: [LyricTranslationCandidate]

    public init(
        id: String,
        sourceLanguageCode: String?,
        candidates: [LyricTranslationCandidate]
    ) {
        self.id = id
        self.sourceLanguageCode = sourceLanguageCode
        self.candidates = candidates
    }
}

/// Choruses repeat the same source row many times. Translating each copy
/// separately lets a model word them differently within one song, costs
/// requests and tokens, and the text-keyed cache later collapses them to
/// whichever copy was written last. Only the first occurrence of a row within
/// a language group is translated; the others take its result.
public struct LyricTranslationDeduplication: Equatable, Sendable {
    public let groups: [LyricTranslationGroup]
    /// First occurrence's line ID → the IDs of later rows with the same text.
    public let duplicateLineIDs: [String: [String]]
    /// 有声内容文稿里并进一句的后面几行(`LyricTranslationSentenceMergePolicy`):它们不另写译文,
    /// 只在掂量一组占了文稿多少时算回去。
    public let mergedLineIDs: [String: [String]]

    public init(groups: [LyricTranslationGroup], mergedLineIDs: [String: [String]] = [:]) {
        self.mergedLineIDs = mergedLineIDs
        var duplicates: [String: [String]] = [:]
        self.groups = groups.map { group in
            var representativeByText: [String: String] = [:]
            var unique: [LyricTranslationCandidate] = []
            for candidate in group.candidates {
                if let representative = representativeByText[candidate.text] {
                    duplicates[representative, default: []].append(candidate.id)
                } else {
                    representativeByText[candidate.text] = candidate.id
                    unique.append(candidate)
                }
            }
            return LyricTranslationGroup(
                id: group.id,
                sourceLanguageCode: group.sourceLanguageCode,
                candidates: unique
            )
        }
        duplicateLineIDs = duplicates
    }

    /// Copies each translated row onto the rows that repeat it.
    public func expanding(_ translations: [String: String]) -> [String: String] {
        guard !duplicateLineIDs.isEmpty else { return translations }
        var expanded = translations
        for (id, text) in translations {
            for duplicate in duplicateLineIDs[id] ?? [] { expanded[duplicate] = text }
        }
        return expanded
    }

    /// The row itself followed by every row repeating it.
    public func lineIDs(for id: String) -> [String] {
        [id] + (duplicateLineIDs[id] ?? [])
    }

    /// Restores the repeated rows, for decisions that weigh how much of the
    /// lyric body a group covers. Rows merged into a sentence count too.
    public func restoringDuplicates(in groups: [LyricTranslationGroup]) -> [LyricTranslationGroup] {
        guard !duplicateLineIDs.isEmpty || !mergedLineIDs.isEmpty else { return groups }
        return groups.map { group in
            LyricTranslationGroup(
                id: group.id,
                sourceLanguageCode: group.sourceLanguageCode,
                candidates: group.candidates.flatMap { candidate in
                    let heads = [candidate.id] + (duplicateLineIDs[candidate.id] ?? [])
                    let restoredIDs = heads.flatMap { [$0] + (mergedLineIDs[$0] ?? []) }
                    return [candidate] + restoredIDs.dropFirst().map {
                        LyricTranslationCandidate(
                            id: $0,
                            text: candidate.text,
                            sourceLanguageCode: candidate.sourceLanguageCode
                        )
                    }
                }
            )
        }
    }
}

/// 有声内容的文稿(尤其本机转写出来的)常把一句话按停顿切成几行,逐行送去翻译时每行都是半句,
/// 译文前后对不上(#336)。翻译前把还没到句末的相邻几行并成一句再送去翻译,译文挂在这一句的
/// 第一行下面,后面几行不另写译文。原文的显示和时间轴不动,歌曲的歌词不走这里。
///
/// 只在文稿本身带句末标点时才并:节目自带的字幕(SRT、VTT)常常一个标点都没有,看不出句子在哪里断,
/// 一并就会串成一大段。和翻译目标同一种语言的行(繁简互转)也不并,那是逐行就地转换。
public enum LyricTranslationSentenceMergePolicy {
    public struct Merged: Equatable, Sendable {
        public let candidates: [LyricTranslationCandidate]
        /// 一句的第一行 → 并进这一句的后面几行。
        public let mergedLineIDs: [String: [String]]

        public init(candidates: [LyricTranslationCandidate], mergedLineIDs: [String: [String]] = [:]) {
            self.candidates = candidates
            self.mergedLineIDs = mergedLineIDs
        }
    }

    /// 一句最多并几行、多少个字:说话人一直没停顿时也不把一大段当成一句送出去。
    public static let maximumLines = 4
    public static let maximumLength = 220
    /// 带句末标点的行至少占这么多,才认为这份文稿是按句子打了标点的。
    static let minimumTerminatedShare = 0.2

    public static func merged(
        _ candidates: [LyricTranslationCandidate],
        targetLanguageCode: String
    ) -> Merged {
        guard candidates.count >= 2 else { return Merged(candidates: candidates) }
        let terminated = candidates.lazy.filter { endsSentence($0.text) }.count
        guard Double(terminated) / Double(candidates.count) >= minimumTerminatedShare else {
            return Merged(candidates: candidates)
        }
        let targetLanguage = baseLanguage(targetLanguageCode)

        var output: [LyricTranslationCandidate] = []
        var mergedLineIDs: [String: [String]] = [:]
        var sentence: [LyricTranslationCandidate] = []

        func flush() {
            guard let first = sentence.first else { return }
            if sentence.count == 1 {
                output.append(first)
            } else {
                output.append(LyricTranslationCandidate(
                    id: first.id,
                    text: joined(sentence.map(\.text)),
                    sourceLanguageCode: first.sourceLanguageCode
                ))
                mergedLineIDs[first.id] = sentence.dropFirst().map(\.id)
            }
            sentence.removeAll(keepingCapacity: true)
        }

        for candidate in candidates {
            let mergeable = candidate.sourceLanguageCode.map { baseLanguage($0) != targetLanguage } ?? true
            if !mergeable || candidate.text.allSatisfy(\.isWhitespace) {
                flush()
                output.append(candidate)
                continue
            }
            if let first = sentence.first {
                let length = joined((sentence + [candidate]).map(\.text)).count
                if candidate.sourceLanguageCode != first.sourceLanguageCode
                    || sentence.count >= maximumLines
                    || length > maximumLength {
                    flush()
                }
            }
            sentence.append(candidate)
            if endsSentence(candidate.text) { flush() }
        }
        flush()
        return Merged(candidates: output, mergedLineIDs: mergedLineIDs)
    }

    static func endsSentence(_ text: String) -> Bool {
        guard let last = text.last(where: { !$0.isWhitespace && !"\"'”’」』）)]】》»".contains($0) }) else { return false }
        return ".!?。！？…;；".contains(last)
    }

    /// 西文单词之间留空格，开括号后、闭合标点前和中日韩文字旁不加空格。
    static func joined(_ texts: [String]) -> String {
        var output = ""
        for raw in texts {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if let previous = output.last, let next = text.first,
               !isCJK(previous), !isCJK(next), !"([{（【《「『“‘«".contains(previous),
               !",.;:!?%…，。；：！？、)]}）】》」』”’»".contains(next) { output.append(" ") }
            output.append(text)
        }
        return output
    }

    private static func baseLanguage(_ code: String) -> String? {
        Locale.Language(identifier: LyricTranslationGroupingPolicy.languageIdentity(code)).languageCode?.identifier
    }

    private static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { scalar in
            (0x2E80...0x9FFF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
                || (0xFF00...0xFFEF).contains(scalar.value)
                || (0x20000...0x2FA1F).contains(scalar.value)
        }
    }
}

/// Translations stream back in the order rows are sent. When the lyrics open
/// mid-song, rows from the one being sung onward go first and the earlier
/// rows follow, so the line on screen is not the last to be translated.
public enum LyricTranslationPlaybackOrderPolicy {
    public static func ordered(
        _ candidates: [LyricTranslationCandidate],
        lineStartByID: [String: TimeInterval],
        playbackTime: TimeInterval
    ) -> [LyricTranslationCandidate] {
        guard playbackTime.isFinite, playbackTime > 0 else { return candidates }
        var pivot: Int?
        for (index, candidate) in candidates.enumerated() {
            guard let start = lineStartByID[candidate.id], start > 0 else { continue }
            if start <= playbackTime { pivot = index } else { break }
        }
        guard let pivot, pivot > 0 else { return candidates }
        return Array(candidates[pivot...] + candidates[..<pivot])
    }

    public static func ordered(
        _ groups: [LyricTranslationGroup],
        lyrics: [LyricLine],
        playbackTime: TimeInterval
    ) -> [LyricTranslationGroup] {
        guard playbackTime.isFinite, playbackTime > 0 else { return groups }
        var lineStartByID: [String: TimeInterval] = [:]
        for line in LyricVoiceTimelinePolicy.flattenedLines(lyrics) where line.isSynchronized {
            lineStartByID[line.id] = line.timestamp
        }
        guard !lineStartByID.isEmpty else { return groups }
        return groups.map { group in
            LyricTranslationGroup(
                id: group.id,
                sourceLanguageCode: group.sourceLanguageCode,
                candidates: ordered(
                    group.candidates,
                    lineStartByID: lineStartByID,
                    playbackTime: playbackTime
                )
            )
        }
    }
}

/// 流式回来的译文先攒着，隔一小会儿整批交给播放页。逐句写回时每一句都让整页歌词连同所有行重算一遍，
/// 播客生成的文字稿动辄上千行，翻译期间主线程一直是满的。第一批不等，正在唱的那句先出来；
/// 行越多每批隔得越久，一首歌的歌词仍然几乎是逐句冒出来。
public struct LyricTranslationStreamBatch: Sendable {
    public let flushInterval: TimeInterval
    public private(set) var pendingLines: [String: String] = [:]
    private var lastFlushTime: TimeInterval?

    public init(lineCount: Int) {
        flushInterval = Self.flushInterval(lineCount: lineCount)
    }

    public static func flushInterval(lineCount: Int) -> TimeInterval {
        switch lineCount {
        case ..<120: 0.1
        case ..<400: 0.4
        default: 1.0
        }
    }

    public mutating func add(_ text: String, forLines lineIDs: [String]) {
        for lineID in lineIDs { pendingLines[lineID] = text }
    }

    /// 距上一批够久了就交出攒下的这一批；`now` 是单调递增的秒数。
    public mutating func takeIfDue(now: TimeInterval) -> [String: String]? {
        guard !pendingLines.isEmpty else { return nil }
        if let lastFlushTime, now - lastFlushTime < flushInterval { return nil }
        lastFlushTime = now
        return takeAll()
    }

    public mutating func takeAll() -> [String: String] {
        let lines = pendingLines
        pendingLines = [:]
        return lines
    }
}

public enum LyricTranslationTerminalState: Equatable, Sendable {
    case notNeeded
    case ready
    case preparationRequired
    case unavailable
}

/// Reduces Translation availability evidence to a UI-independent terminal
/// state. Unknown SDK cases and lookup errors remain recoverable preparation
/// states; `unavailable` is reserved for an explicitly unsupported pair.
public enum LyricTranslationTerminalPolicy {
    public static func resolve(
        pendingCandidateCount: Int,
        availableGroupCount: Int,
        preparationRequiredGroupCount: Int,
        unsupportedCandidateCount: Int,
        encounteredUnknownStatus: Bool = false,
        encounteredError: Bool = false
    ) -> LyricTranslationTerminalState {
        guard pendingCandidateCount > 0 else { return .notNeeded }
        if availableGroupCount > 0 { return .ready }
        if preparationRequiredGroupCount > 0
            || encounteredUnknownStatus
            || encounteredError {
            return .preparationRequired
        }
        if unsupportedCandidateCount >= pendingCandidateCount { return .unavailable }
        return .preparationRequired
    }

    /// Availability after every currently runnable group finishes. Presentation
    /// separately considers how much of the lyric body remains unsupported.
    public static func remainingStateAfterAvailableWork(
        preparationRequiredCandidateCount: Int,
        unsupportedCandidateCount: Int,
        encounteredUnknownStatus: Bool = false,
        encounteredError: Bool = false
    ) -> LyricTranslationTerminalState {
        if preparationRequiredCandidateCount > 0
            || encounteredUnknownStatus
            || encounteredError {
            return .preparationRequired
        }
        if unsupportedCandidateCount > 0 { return .unavailable }
        return .notNeeded
    }
}

public enum LyricTranslationNoticePolicy {
    /// A few untranslated rows must not present the entire song as unavailable.
    /// Keep translation attempts independent of this whole-document notice.
    public static func shouldShowUnavailable(
        lyrics: [LyricLine],
        unsupportedGroups: [LyricTranslationGroup],
        targetLanguageCode: String,
        song: LyricTranslationSongContext = .init()
    ) -> Bool {
        let targetLanguage = Locale.Language(
            identifier: LyricTranslationGroupingPolicy.languageIdentity(targetLanguageCode)
        ).languageCode
        let unsupportedLineIDs = Set(unsupportedGroups.filter { group in
            guard let source = group.sourceLanguageCode else { return true }
            let sourceLanguage = Locale.Language(
                identifier: LyricTranslationGroupingPolicy.languageIdentity(source)
            ).languageCode
            // Unsupported script conversion within the same language is not a
            // failure to translate foreign lyrics (for example zh-Hant → zh-Hans).
            return sourceLanguage == nil || targetLanguage == nil || sourceLanguage != targetLanguage
        }.flatMap(\.candidates).map(\.id))
        return coversSubstantialShare(unsupportedLineIDs, of: lyrics, song: song)
    }

    /// 缺离线翻译包的行只占一小部分时(一两行被认成别的语言),不让整首都提示下载翻译模型,
    /// 门槛和「翻译不可用」相同;那几行照旧不译,包下好后会补上。
    public static func shouldRequestModel(
        lyrics: [LyricLine],
        groupsNeedingModel: [LyricTranslationGroup],
        song: LyricTranslationSongContext = .init()
    ) -> Bool {
        coversSubstantialShare(
            Set(groupsNeedingModel.flatMap(\.candidates).map(\.id)),
            of: lyrics,
            song: song
        )
    }

    private static func coversSubstantialShare(
        _ lineIDs: Set<String>,
        of lyrics: [LyricLine],
        song: LyricTranslationSongContext
    ) -> Bool {
        guard !lineIDs.isEmpty else { return false }
        let contentLines = LyricTranslationContentPolicy.contentLines(
            in: LyricVoiceTimelinePolicy.flattenedLines(lyrics), song: song
        )
        guard !contentLines.isEmpty else { return false }
        let coveredCount = contentLines.filter { lineIDs.contains($0.id) }.count
        return Double(coveredCount) / Double(contentLines.count) > 0.2
    }
}

/// Canonicalizes trusted and container-provided language tags before they are
/// compared or passed to Translation. Foundation handles modern ISO 639 codes;
/// the alias table covers legacy bibliographic codes still common in ID3 tags.
public enum LyricLanguageCodePolicy {
    private static let bibliographicAliases: [String: String] = [
        "alb": "sq", "arm": "hy", "baq": "eu", "bur": "my",
        "chi": "zh", "cze": "cs", "dut": "nl", "fre": "fr",
        "geo": "ka", "ger": "de", "gre": "el", "ice": "is",
        "mac": "mk", "mao": "mi", "may": "ms", "per": "fa",
        "rum": "ro", "slo": "sk", "tib": "bo", "wel": "cy",
    ]
    private static let availableLanguageCodes: Set<String> = Set(
        Locale.availableIdentifiers.compactMap {
            Locale.Language(identifier: $0).languageCode?.identifier.lowercased()
        }
    )

    public static func canonicalIdentifier(_ raw: String) -> String? {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
        guard !normalized.isEmpty else { return nil }

        var subtags = normalized.split(separator: "-", omittingEmptySubsequences: false)
            .map(String.init)
        guard let primary = subtags.first?.lowercased(),
              (2...3).contains(primary.count),
              primary.unicodeScalars.allSatisfy(CharacterSet.letters.contains),
              subtags.dropFirst().allSatisfy({ subtag in
                  (1...8).contains(subtag.count)
                      && subtag.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains)
              }) else {
            return nil
        }
        subtags[0] = bibliographicAliases[primary] ?? primary

        let language = Locale.Language(identifier: subtags.joined(separator: "-"))
        guard let languageCode = language.languageCode?.identifier.lowercased(),
              languageCode != "und",
              availableLanguageCodes.contains(languageCode)
                || Locale(identifier: "en").localizedString(
                    forLanguageCode: languageCode
                ) != nil else {
            return nil
        }
        subtags[0] = languageCode
        for index in subtags.indices.dropFirst() {
            let subtag = subtags[index]
            if subtag.count == 4,
               subtag.unicodeScalars.allSatisfy(CharacterSet.letters.contains) {
                subtags[index] = subtag.prefix(1).uppercased()
                    + subtag.dropFirst().lowercased()
            } else if subtag.count == 2,
                      subtag.unicodeScalars.allSatisfy(CharacterSet.letters.contains) {
                subtags[index] = subtag.uppercased()
            } else {
                subtags[index] = subtag.lowercased()
            }
        }
        return subtags.joined(separator: "-")
    }
}

/// One-shot authorization for starting system UI that may prepare or download a
/// Translation language pair. The authorization is intentionally process-local:
/// persisted translation settings must never recreate a system prompt after an
/// app launch or view remount.
public struct LyricTranslationPreparationRequestGate: Sendable {
    public private(set) var revision: UInt = 0
    private var issuedAt: Date?
    private var consumedRevision: UInt = 0

    public init() {}

    @discardableResult
    public mutating func issue(at date: Date = Date()) -> UInt {
        revision &+= 1
        if revision == 0 {
            revision = 1
            consumedRevision = 0
        }
        issuedAt = date
        return revision
    }

    public mutating func consume(
        revision requestedRevision: UInt,
        at date: Date = Date(),
        maximumAge: TimeInterval = 30
    ) -> Bool {
        guard requestedRevision != 0,
              requestedRevision == revision,
              requestedRevision != consumedRevision,
              let issuedAt else {
            return false
        }
        consumedRevision = requestedRevision
        guard date.timeIntervalSince(issuedAt) >= 0,
              date.timeIntervalSince(issuedAt) <= maximumAge else {
            return false
        }
        return true
    }

    public mutating func invalidate() {
        consumedRevision = revision
        issuedAt = nil
    }
}

/// Attaches authored translations without involving a machine-translation
/// provider. Synchronized documents are matched only when a timestamp maps
/// uniquely in both directions; plain documents require an exact line-count
/// match before index-based pairing is allowed.
public enum LyricManualTranslationPolicy {
    /// Pair a separate tag with its own voice and retain its word timings, including on backing rows.
    public static func mergingEmbeddedField(_ field: EmbeddedLyricField, into lines: [LyricLine],
                                            makePreferred: Bool = true) -> [LyricLine] {
        guard field.role != .original, !lines.isEmpty else { return lines }
        let annotations = LyricVoiceTimelinePolicy.flattenedLines(LyricsContentParser.parseText(field.text, options: .literal))
            .filter { !$0.text.isEmpty }
        guard !annotations.isEmpty else { return lines }
        var targets: [(main: Int, child: Int?, line: LyricLine)] = []
        for (index, line) in lines.enumerated() {
            if !line.text.isEmpty { targets.append((index, nil, line)) }
            for (child, backing) in (line.background ?? []).enumerated() where !backing.text.isEmpty {
                targets.append((index, child, backing))
            }
        }
        var matches: [Int: Int] = [:]
        if annotations.allSatisfy({ !$0.isSynchronized }), annotations.count == targets.count {
            for index in annotations.indices { matches[index] = index }
        } else {
            var starts: [Double: [Int]] = [:]
            for (index, target) in targets.enumerated() where target.line.isSynchronized {
                starts[(target.line.timestamp * 1000).rounded(), default: []].append(index)
            }
            let hasVoices = annotations.contains { $0.voice != .primary || $0.isBackingVocal }
            var ambiguous = Set<Int>()
            for (index, line) in annotations.enumerated() where line.isSynchronized {
                let start = (line.timestamp * 1000).rounded()
                var candidates = (-2...2).flatMap { starts[start + Double($0)] ?? [] }
                    .filter { abs(targets[$0].line.timestamp - line.timestamp) <= 0.002001 }
                if hasVoices {
                    candidates = candidates.filter { targets[$0].line.voice == line.voice && (targets[$0].child != nil) == line.isBackingVocal }
                }
                guard candidates.count == 1, let target = candidates.first else { continue }
                if matches.updateValue(index, forKey: target) != nil { ambiguous.insert(target) }
            }
            for target in ambiguous { matches.removeValue(forKey: target) }
        }
        var result = lines
        for (target, index) in matches {
            let (main, child, original) = targets[target]
            var line = original
            let annotation = annotations[index]
            guard !LyricWordTimedReadingPolicy.isEmptyTranslationMarker(annotation.text) else { continue }
            if field.role == .romanization {
                LyricAnnotationKind.romanization.attach(annotation, language: field.languageCode, to: &line)
            } else {
                LyricAnnotationKind.translation(.subtitle).attach(annotation, language: field.languageCode, to: &line)
                if !makePreferred, original.manualTranslation == nil, let first = line.manualTranslation {
                    line.alternateManualTranslations.insert(first, at: 0)
                    line.manualTranslation = nil
                }
            }
            if let child { result[main].background?[child] = line }
            else {
                line.background = result[main].background
                result[main] = line
            }
        }
        return result
    }

    public static func declaredLanguageCode(in metadataLines: [String]) -> String? {
        LyricTranslationGroupingPolicy.declaredLanguageCode(in: metadataLines)
    }

    public static func merging(
        originalLines: [LyricLine],
        translatedLines: [LyricLine],
        translationLanguageCode: String? = nil,
        source: LyricManualTranslationSource = .embeddedField,
        makePreferred: Bool = true,
        timestampTolerance: TimeInterval = 0.002
    ) -> [LyricLine] {
        guard !originalLines.isEmpty, !translatedLines.isEmpty else {
            return originalLines
        }

        let originalsAreSynchronized = originalLines.allSatisfy(\.isSynchronized)
        let translationsAreSynchronized = translatedLines.allSatisfy(\.isSynchronized)
        if originalsAreSynchronized, translationsAreSynchronized {
            return mergingSynchronized(
                originalLines: originalLines,
                translatedLines: translatedLines,
                translationLanguageCode: translationLanguageCode,
                source: source,
                makePreferred: makePreferred,
                timestampTolerance: max(0, timestampTolerance)
            )
        }

        let originalsArePlain = originalLines.allSatisfy { !$0.isSynchronized }
        let translationsArePlain = translatedLines.allSatisfy { !$0.isSynchronized }
        guard originalsArePlain,
              translationsArePlain,
              originalLines.count == translatedLines.count else {
            return originalLines
        }

        return zip(originalLines, translatedLines).map { original, translated in
            attaching(
                translated,
                to: original,
                translationLanguageCode: translationLanguageCode,
                source: source,
                makePreferred: makePreferred
            )
        }
    }

    /// True only when every non-empty source row has a selected authored
    /// translation. Alternate languages are retained but do not implicitly
    /// change which translation is selected for presentation.
    public static func hasCompleteCoverage(in lines: [LyricLine]) -> Bool {
        let contentLines = lines.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !contentLines.isEmpty else { return false }
        return contentLines.allSatisfy {
            !($0.manualTranslation?.text ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
        }
    }

    /// Selects an authored translation only when it is compatible with the
    /// requested presentation language. An explicitly tagged match wins over
    /// an untagged bilingual-LRC row; a translation tagged as another language
    /// must never suppress work for the requested target.
    ///
    /// 未标语言的行只看文字系统：双语 LRC 里同一时间戳下的假名读音、罗马音或
    /// 英译都不可能是中文译文，把它们当成「已有译文」会让这首歌永远等不到翻译；
    /// 汉字行则既可能是中文也可能是日文，照旧算数。`readingIDs` 是整篇里已判定
    /// 为读音（罗马音、拼音、韩文罗马字）的行，它们对任何目标语言都不是译文 ——
    /// 文字系统分不开英文和罗马音，这一步靠 ``LyricRomanizedReadingPolicy``。
    public static func preferredTranslation(
        for line: LyricLine,
        targetLanguageCode: String,
        readingIDs: Set<String> = []
    ) -> LyricManualTranslation? {
        let candidates = line.subtitleTranslations.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !candidates.isEmpty else { return nil }

        let exactMatches = candidates.filter {
            guard let languageCode = $0.languageCode else { return false }
            return LyricTranslationGroupingPolicy.representsSameTranslationLanguage(
                languageCode,
                targetLanguageCode
            )
        }
        if let exactMatch = preferredBySourcePriority(in: exactMatches) {
            return exactMatch
        }

        let untagged = candidates.filter {
            languageIdentity($0.languageCode) == nil
                && !readingIDs.contains($0.id)
                && LyricBilingualPairingPolicy.textCouldBeWritten(
                    in: targetLanguageCode,
                    text: $0.text
                )
        }
        return preferredBySourcePriority(in: untagged)
    }

    /// `readingIDs` 传 nil 时按整篇现算；调用方已经算过一次就传进来，别每行重算。
    public static func hasCompleteCoverage(
        in lines: [LyricLine],
        targetLanguageCode: String,
        readingIDs: Set<String>? = nil
    ) -> Bool {
        let contentLines = lines.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !contentLines.isEmpty else { return false }
        let readingIDs = readingIDs ?? LyricRomanizedReadingPolicy.readingIDs(in: lines)
        return contentLines.allSatisfy {
            preferredTranslation(
                for: $0,
                targetLanguageCode: targetLanguageCode,
                readingIDs: readingIDs
            ) != nil
        }
    }

    /// 权威源文本（sidecar/TTML）与缓存的原文结构一致时，只把
    /// 缓存中的人工译文字段合并回权威行。原文数量、顺序、文本或
    /// 基本时间有任何歧义就拒绝合并；行尾、音节和声部可以只由
    /// 权威 TTML 携带，它们不是缓存译文能否补回的前置条件。
    public static func restoringStoredTranslations(
        from storedLines: [LyricLine],
        into authoritativeLines: [LyricLine],
        timestampTolerance: TimeInterval = 0.002
    ) -> [LyricLine]? {
        guard !storedLines.isEmpty,
              storedLines.count == authoritativeLines.count else {
            return nil
        }
        let tolerance = max(0, timestampTolerance)
        guard zip(storedLines, authoritativeLines).allSatisfy({ stored, authoritative in
            originalsAreEquivalent(stored, authoritative, tolerance: tolerance)
                && protectedBackgroundsAreCompatible(stored, authoritative)
        }) else {
            return nil
        }

        return zip(authoritativeLines, storedLines).map {
            mergingTranslationFields(
                from: $1,
                into: $0,
                timestampTolerance: tolerance
            )
        }
    }

    /// 服务端刷新了少数原文行时，保留仍能唯一证明归属的本地/
    /// 容器人工译文。先按完整结构匹配，再对剩余行按唯一原文文本
    /// 匹配（允许服务端只调整时间）。重复副歌和被改写的原文不猜。
    public static func preservingStoredTranslations(
        from storedLines: [LyricLine],
        in authoritativeLines: [LyricLine],
        timestampTolerance: TimeInterval = 0.002
    ) -> [LyricLine]? {
        guard !storedLines.isEmpty, !authoritativeLines.isEmpty else {
            return authoritativeLines
        }
        guard declaredLanguagesAreCompatible(storedLines, authoritativeLines) else {
            return nil
        }
        let tolerance = max(0, timestampTolerance)
        let refreshedSourceLines = rebuildingKnownBilingualLRCStructure(
            from: storedLines,
            in: authoritativeLines,
            timestampTolerance: tolerance
        ) ?? authoritativeLines
        var result = refreshedSourceLines
        var unmatchedStored = Set(storedLines.indices)
        var unmatchedAuthoritative = Set(refreshedSourceLines.indices)

        func uniquePairs(
            matching predicate: (LyricLine, LyricLine) -> Bool
        ) -> [(authoritative: Int, stored: Int)] {
            var pairs: [(authoritative: Int, stored: Int)] = []
            for authoritativeIndex in unmatchedAuthoritative.sorted() {
                let candidates = unmatchedStored.filter {
                    predicate(storedLines[$0], refreshedSourceLines[authoritativeIndex])
                }
                guard candidates.count == 1, let storedIndex = candidates.first else { continue }
                let reverseCandidates = unmatchedAuthoritative.filter {
                    predicate(storedLines[storedIndex], refreshedSourceLines[$0])
                }
                guard reverseCandidates.count == 1 else { continue }
                pairs.append((authoritativeIndex, storedIndex))
            }
            return pairs
        }

        func apply(_ pairs: [(authoritative: Int, stored: Int)]) {
            for pair in pairs
                where unmatchedStored.contains(pair.stored)
                    && unmatchedAuthoritative.contains(pair.authoritative) {
                result[pair.authoritative] = mergingTranslationFields(
                    from: storedLines[pair.stored],
                    into: result[pair.authoritative],
                    allowedStoredSources: [.embeddedField, .localEditor],
                    timestampTolerance: tolerance
                )
                unmatchedStored.remove(pair.stored)
                unmatchedAuthoritative.remove(pair.authoritative)
            }
        }

        apply(uniquePairs {
            originalsAreEquivalent($0, $1, tolerance: tolerance)
                && protectedBackgroundsAreCompatible($0, $1)
        })
        apply(uniquePairs {
            $0.isSynchronized == $1.isSynchronized
                && $0.text == $1.text
                && $0.voice == $1.voice
                && originalLanguagesAreCompatible($0.languageCode, $1.languageCode)
                && protectedBackgroundsAreCompatible($0, $1)
        })

        // A locally authored or container-field translation has no safe new
        // owner when its source row was rewritten, deleted, or became
        // ambiguous. Refuse the document replacement instead of guessing or
        // permanently deleting user-authored content. Source-owned bilingual
        // LRC rows may still be authoritatively replaced by the source.
        let hasUnmatchedProtectedTranslation = unmatchedStored.contains { index in
            containsProtectedStoredTranslation(in: storedLines[index])
        }
        guard !hasUnmatchedProtectedTranslation else { return nil }
        return result
    }

    /// 当前外部写回适配器没有独立译文字段，只有普通行级 LRC
    /// 可以用“原文行 + 同时间戳译文行”保存。字级、纯文本、重叠声部
    /// 或多个译文语言都不能通过这条路径无歧义往返。
    public static func canPersistAsBilingualLRC(_ lines: [LyricLine]) -> Bool {
        for line in lines {
            let preferredText = line.manualTranslation?.text
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let alternates = line.alternateManualTranslations.filter {
                !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let backgroundCarriesTranslations = (line.background ?? []).contains {
                !$0.allManualTranslations.filter {
                    !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }.isEmpty
            }
            guard !backgroundCarriesTranslations else { return false }
            guard !preferredText.isEmpty || !alternates.isEmpty else { continue }
            // 一个时间戳可以承载多行：外语歌的「原文 + 注音 + 译文」按原顺序
            // 写回去，仍能被重新读成同一结构。其它来源的多语言字段没有这种
            // 顺序约定，写成双语 LRC 就分不清哪一行是哪种语言，只能走结构化存储。
            guard alternates.allSatisfy({ $0.source == .bilingualLRC }),
                  !preferredText.isEmpty,
                  line.isSynchronized,
                  !line.isWordLevel,
                  line.voice == .primary,
                  line.background?.isEmpty != false else {
                return false
            }
            let persistedTexts = [preferredText] + alternates.map {
                $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard persistedTexts.allSatisfy({
                !$0.contains(where: \.isNewline) && translationTextRoundTripsAsLiteralLRC($0)
            }) else {
                return false
            }
        }
        return true
    }

    private static func translationTextRoundTripsAsLiteralLRC(_ text: String) -> Bool {
        let probe = LyricLine(
            timestamp: 1,
            text: text,
            isSynchronized: true
        )
        let parsed = LyricsContentParser.parseText(
            LyricsContentParser.serialize([probe]),
            options: .literal
        )
        guard parsed.count == 1, let roundTrip = parsed.first else { return false }
        return roundTrip.text == text
            && roundTrip.isSynchronized
            && abs(roundTrip.timestamp - probe.timestamp) <= 0.002
            && !roundTrip.isWordLevel
    }

    private static func originalsAreEquivalent(
        _ lhs: LyricLine,
        _ rhs: LyricLine,
        tolerance: TimeInterval
    ) -> Bool {
        guard lhs.text == rhs.text,
              lhs.isSynchronized == rhs.isSynchronized,
              lhs.voice == rhs.voice,
              originalLanguagesAreCompatible(lhs.languageCode, rhs.languageCode),
              abs(lhs.timestamp - rhs.timestamp) <= tolerance,
              optionalTimesAreCompatible(lhs.endTimestamp, rhs.endTimestamp, tolerance: tolerance),
              syllablesAreEquivalent(lhs.syllables, rhs.syllables, tolerance: tolerance) else {
            return false
        }
        let leftBackground = lhs.background ?? []
        let rightBackground = rhs.background ?? []
        if leftBackground.isEmpty || rightBackground.isEmpty {
            return true
        }
        guard leftBackground.count == rightBackground.count else { return false }
        return zip(leftBackground, rightBackground).allSatisfy {
            originalsAreEquivalent($0, $1, tolerance: tolerance)
        }
    }

    private static func optionalTimesAreCompatible(
        _ lhs: TimeInterval?,
        _ rhs: TimeInterval?,
        tolerance: TimeInterval
    ) -> Bool {
        switch (lhs, rhs) {
        case (nil, _), (_, nil):
            return true
        case (.some(let lhs), .some(let rhs)):
            return abs(lhs - rhs) <= tolerance
        }
    }

    private static func syllablesAreEquivalent(
        _ lhs: [LyricSyllable]?,
        _ rhs: [LyricSyllable]?,
        tolerance: TimeInterval
    ) -> Bool {
        switch (lhs, rhs) {
        case (nil, _), (_, nil):
            return true
        case (.some(let lhs), .some(let rhs)):
            guard lhs.count == rhs.count else { return false }
            return zip(lhs, rhs).allSatisfy {
                $0.text == $1.text
                    && abs($0.start - $1.start) <= tolerance
                    && abs($0.end - $1.end) <= tolerance
                    && originalLanguagesAreCompatible($0.languageCode, $1.languageCode)
            }
        }
    }

    private static func preferredBySourcePriority(
        in candidates: [LyricManualTranslation]
    ) -> LyricManualTranslation? {
        guard let bestPriority = candidates.map({ sourcePriority($0.source) }).max() else {
            return nil
        }
        return candidates.first { sourcePriority($0.source) == bestPriority }
    }

    private static func declaredLanguagesAreCompatible(
        _ lhs: [LyricLine],
        _ rhs: [LyricLine]
    ) -> Bool {
        let left = lhs.lazy
            .compactMap(\.metadataLines)
            .compactMap(LyricManualTranslationPolicy.declaredLanguageCode(in:))
            .first
        let right = rhs.lazy
            .compactMap(\.metadataLines)
            .compactMap(LyricManualTranslationPolicy.declaredLanguageCode(in:))
            .first
        return originalLanguagesAreCompatible(left, right)
    }

    private static func originalLanguagesAreCompatible(
        _ lhs: String?,
        _ rhs: String?
    ) -> Bool {
        guard let lhs, let rhs else { return true }
        return LyricTranslationGroupingPolicy.representsSameTranslationLanguage(lhs, rhs)
    }

    private static func sourcePriority(_ source: LyricManualTranslationSource) -> Int {
        switch source {
        case .embeddedField:
            return 4
        case .localEditor:
            return 3
        case .bilingualLRC:
            return 2
        }
    }

    private static func mergingTranslationFields(
        from stored: LyricLine,
        into authoritative: LyricLine,
        allowedStoredSources: Set<LyricManualTranslationSource>? = nil,
        timestampTolerance: TimeInterval
    ) -> LyricLine {
        var result = authoritative
        func isAllowed(_ translation: LyricManualTranslation) -> Bool {
            allowedStoredSources?.contains(translation.source) ?? true
        }

        var storedPreferred = stored.manualTranslation.flatMap {
            isAllowed($0) ? $0 : nil
        }
        var storedAlternates = stored.alternateManualTranslations.filter(isAllowed)
        if storedPreferred == nil,
           let promotedIndex = storedAlternates.indices.max(by: {
               sourcePriority(storedAlternates[$0].source)
                   < sourcePriority(storedAlternates[$1].source)
           }) {
            storedPreferred = storedAlternates.remove(at: promotedIndex)
        }

        if let storedPreferred {
            if let authoritativePreferred = result.manualTranslation {
                if occupiesSameSlot(authoritativePreferred, storedPreferred) {
                    if sourcePriority(storedPreferred.source)
                        > sourcePriority(authoritativePreferred.source) {
                        result.manualTranslation = storedPreferred
                    }
                } else if sourcePriority(storedPreferred.source)
                    > sourcePriority(authoritativePreferred.source) {
                    upsertAlternate(
                        authoritativePreferred,
                        in: &result.alternateManualTranslations
                    )
                    result.alternateManualTranslations.removeAll {
                        occupiesSameSlot($0, storedPreferred)
                    }
                    result.manualTranslation = storedPreferred
                } else {
                    upsertAlternate(
                        storedPreferred,
                        in: &result.alternateManualTranslations
                    )
                }
            } else {
                result.alternateManualTranslations.removeAll {
                    occupiesSameSlot($0, storedPreferred)
                }
                result.manualTranslation = storedPreferred
            }
        }
        for alternate in storedAlternates {
            guard result.manualTranslation.map({
                occupiesSameSlot($0, alternate)
            }) != true else { continue }
            upsertAlternate(alternate, in: &result.alternateManualTranslations)
        }

        if let storedBackground = stored.background,
           let authoritativeBackground = result.background,
           storedBackground.count == authoritativeBackground.count {
            let canMergeBackground: Bool
            if allowedStoredSources == nil {
                canMergeBackground = zip(storedBackground, authoritativeBackground)
                    .allSatisfy {
                        originalsAreEquivalent(
                            $0,
                            $1,
                            tolerance: timestampTolerance
                        )
                    }
            } else {
                canMergeBackground = protectedBackgroundsAreCompatible(
                    stored,
                    authoritative,
                    tolerance: timestampTolerance
                )
            }
            if canMergeBackground {
            result.background = zip(storedBackground, authoritativeBackground).map {
                mergingTranslationFields(
                    from: $0,
                    into: $1,
                    allowedStoredSources: allowedStoredSources,
                    timestampTolerance: timestampTolerance
                )
            }
            }
        }
        return result
    }

    /// A conservative parser leaves same-script bilingual LRC as two literal
    /// rows. Once a previous source read has established that exact topology,
    /// it is safe to rebuild the pair and accept a source-side translation
    /// edit without guessing new duet/chorus relationships.
    private static func rebuildingKnownBilingualLRCStructure(
        from storedLines: [LyricLine],
        in authoritativeLines: [LyricLine],
        timestampTolerance: TimeInterval
    ) -> [LyricLine]? {
        guard storedLines.contains(where: { line in
            line.allManualTranslations.contains { $0.source == .bilingualLRC }
        }) else {
            return nil
        }

        var pairsByOriginalIndex: [Int: (translationIndex: Int, languageCode: String?)] = [:]
        var claimedTranslationIndexes: Set<Int> = []
        for stored in storedLines {
            guard let knownTranslation = stored.allManualTranslations.first(where: {
                $0.source == .bilingualLRC
            }) else { continue }
            let exactOriginalCandidates = authoritativeLines.indices.filter {
                authoritativeLines[$0].allManualTranslations.isEmpty
                    && originalsAreEquivalent(
                        stored,
                        authoritativeLines[$0],
                        tolerance: timestampTolerance
                    )
            }
            let textOriginalCandidates = authoritativeLines.indices.filter {
                authoritativeLines[$0].allManualTranslations.isEmpty
                    && stored.text == authoritativeLines[$0].text
                    && stored.isSynchronized == authoritativeLines[$0].isSynchronized
                    && stored.voice == authoritativeLines[$0].voice
            }
            let originalCandidates = exactOriginalCandidates.count == 1
                ? exactOriginalCandidates
                : textOriginalCandidates
            guard originalCandidates.count == 1,
                  let originalIndex = originalCandidates.first,
                  authoritativeLines.indices.contains(originalIndex + 1) else {
                continue
            }
            let reverseStoredMatches = storedLines.filter {
                $0.text == authoritativeLines[originalIndex].text
                    && $0.isSynchronized == authoritativeLines[originalIndex].isSynchronized
                    && $0.voice == authoritativeLines[originalIndex].voice
            }
            guard reverseStoredMatches.count == 1 else { continue }

            let translationIndex = originalIndex + 1
            let original = authoritativeLines[originalIndex]
            let translation = authoritativeLines[translationIndex]
            let consumesAnotherKnownOriginal = storedLines.contains {
                $0.text == translation.text
                    && $0.isSynchronized == translation.isSynchronized
                    && $0.voice == translation.voice
            }
            guard translation.allManualTranslations.isEmpty,
                  (translation.text == knownTranslation.text
                    || confidentlyMatchesKnownTranslationLanguage(
                        translation.text,
                        originalText: original.text,
                        knownTranslation: knownTranslation
                    )),
                  !consumesAnotherKnownOriginal,
                  !claimedTranslationIndexes.contains(translationIndex),
                  pairsByOriginalIndex[translationIndex] == nil,
                  original.isSynchronized,
                  translation.isSynchronized,
                  abs(original.timestamp - translation.timestamp) <= timestampTolerance,
                  !original.isWordLevel,
                  !translation.isWordLevel,
                  original.voice == .primary,
                  translation.voice == .primary,
                  original.background?.isEmpty != false,
                  translation.background?.isEmpty != false,
                  !translation.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            pairsByOriginalIndex[originalIndex] = (
                translationIndex,
                knownTranslation.languageCode
            )
            claimedTranslationIndexes.insert(translationIndex)
        }
        guard !pairsByOriginalIndex.isEmpty else { return nil }

        return authoritativeLines.indices.compactMap { index in
            guard !claimedTranslationIndexes.contains(index) else { return nil }
            var line = authoritativeLines[index]
            if let pair = pairsByOriginalIndex[index] {
                let translation = authoritativeLines[pair.translationIndex]
                line.manualTranslation = LyricManualTranslation(
                    id: translation.id,
                    text: translation.text,
                    languageCode: pair.languageCode,
                    source: .bilingualLRC
                )
            }
            return line
        }
    }

    private static func confidentlyMatchesKnownTranslationLanguage(
        _ candidateText: String,
        originalText: String,
        knownTranslation: LyricManualTranslation
    ) -> Bool {
        guard let knownLanguage = languageIdentity(knownTranslation.languageCode),
              let candidateLanguage = confidentlyDetectedLanguage(in: candidateText),
              let originalLanguage = confidentlyDetectedLanguage(in: originalText) else {
            return false
        }
        return candidateLanguage == knownLanguage
            && originalLanguage != knownLanguage
    }

    private static func confidentlyDetectedLanguage(in text: String) -> String? {
        #if canImport(NaturalLanguage)
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let hypothesis = recognizer
            .languageHypotheses(withMaximum: 2)
            .max(by: { $0.value < $1.value }),
              hypothesis.value >= 0.65 else { return nil }
        return languageIdentity(hypothesis.key.rawValue)
        #else
        return nil
        #endif
    }

    private static func containsProtectedStoredTranslation(in line: LyricLine) -> Bool {
        line.allManualTranslations.contains { translation in
            !translation.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && translation.source != .bilingualLRC
        } || (line.background?.contains(where: containsProtectedStoredTranslation) ?? false)
    }

    private static func protectedBackgroundsAreCompatible(
        _ stored: LyricLine,
        _ authoritative: LyricLine,
        tolerance: TimeInterval = 0.002
    ) -> Bool {
        let storedBackground = stored.background ?? []
        guard storedBackground.contains(where: containsProtectedStoredTranslation) else {
            return true
        }
        let authoritativeBackground = authoritative.background ?? []
        guard storedBackground.count == authoritativeBackground.count else { return false }
        let storedIdentityCounts = Dictionary(
            grouping: storedBackground,
            by: protectedBackgroundIdentity
        ).mapValues(\.count)
        let authoritativeIdentityCounts = Dictionary(
            grouping: authoritativeBackground,
            by: protectedBackgroundIdentity
        ).mapValues(\.count)

        return zip(storedBackground, authoritativeBackground).allSatisfy { pair in
            let identity = protectedBackgroundIdentity(pair.0)
            guard identity == protectedBackgroundIdentity(pair.1) else { return false }
            let isAmbiguous = (storedIdentityCounts[identity] ?? 0) > 1
                || (authoritativeIdentityCounts[identity] ?? 0) > 1
            return (!isAmbiguous || protectedBackgroundTimingMatches(
                pair.0,
                pair.1,
                tolerance: tolerance
            )) && protectedBackgroundsAreCompatible(
                pair.0,
                pair.1,
                tolerance: tolerance
            )
        }
    }

    private struct ProtectedBackgroundIdentity: Hashable {
        let text: String
        let isSynchronized: Bool
        let voice: LyricVoice
        let languageCode: String?
    }

    private static func protectedBackgroundIdentity(
        _ line: LyricLine
    ) -> ProtectedBackgroundIdentity {
        ProtectedBackgroundIdentity(
            text: line.text,
            isSynchronized: line.isSynchronized,
            voice: line.voice,
            languageCode: line.languageCode
        )
    }

    private static func protectedBackgroundTimingMatches(
        _ stored: LyricLine,
        _ authoritative: LyricLine,
        tolerance: TimeInterval
    ) -> Bool {
        guard abs(stored.timestamp - authoritative.timestamp) <= tolerance,
              strictOptionalTimesMatch(
                stored.endTimestamp,
                authoritative.endTimestamp,
                tolerance: tolerance
              ) else { return false }
        switch (stored.syllables, authoritative.syllables) {
        case (nil, nil):
            return true
        case (.some(let storedWords), .some(let authoritativeWords)):
            guard storedWords.count == authoritativeWords.count else { return false }
            return zip(storedWords, authoritativeWords).allSatisfy {
                $0.text == $1.text
                    && abs($0.start - $1.start) <= tolerance
                    && abs($0.end - $1.end) <= tolerance
                    && $0.endTiming == $1.endTiming
            }
        case (.none, .some), (.some, .none):
            return false
        }
    }

    private static func strictOptionalTimesMatch(
        _ lhs: TimeInterval?,
        _ rhs: TimeInterval?,
        tolerance: TimeInterval
    ) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (.some(let lhs), .some(let rhs)):
            return abs(lhs - rhs) <= tolerance
        case (.none, .some), (.some, .none):
            return false
        }
    }

    private static func upsertAlternate(
        _ translation: LyricManualTranslation,
        in alternates: inout [LyricManualTranslation]
    ) {
        if let index = alternates.firstIndex(where: {
            occupiesSameSlot($0, translation)
        }) {
            if sourcePriority(translation.source) > sourcePriority(alternates[index].source) {
                alternates[index] = translation
            }
            return
        }
        appendIfNeeded(translation, to: &alternates)
    }

    private static func mergingSynchronized(
        originalLines: [LyricLine],
        translatedLines: [LyricLine],
        translationLanguageCode: String?,
        source: LyricManualTranslationSource,
        makePreferred: Bool,
        timestampTolerance: TimeInterval
    ) -> [LyricLine] {
        let nonEmptyTranslationIndexes = translatedLines.indices.filter {
            !translatedLines[$0].text
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
        }
        let candidatesByOriginal = originalLines.indices.map { originalIndex in
            nonEmptyTranslationIndexes.filter { translationIndex in
                abs(
                    originalLines[originalIndex].timestamp
                        - translatedLines[translationIndex].timestamp
                ) <= timestampTolerance
            }
        }
        var originalCountByTranslationIndex: [Int: Int] = [:]
        for candidates in candidatesByOriginal {
            for translationIndex in candidates {
                originalCountByTranslationIndex[translationIndex, default: 0] += 1
            }
        }

        return originalLines.enumerated().map { originalIndex, original in
            let candidates = candidatesByOriginal[originalIndex]
            guard candidates.count == 1,
                  let translationIndex = candidates.first,
                  originalCountByTranslationIndex[translationIndex] == 1 else {
                return original
            }
            return attaching(
                translatedLines[translationIndex],
                to: original,
                translationLanguageCode: translationLanguageCode,
                source: source,
                makePreferred: makePreferred
            )
        }
    }

    private static func attaching(
        _ translatedLine: LyricLine,
        to originalLine: LyricLine,
        translationLanguageCode: String?,
        source: LyricManualTranslationSource,
        makePreferred: Bool
    ) -> LyricLine {
        let text = translatedLine.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !LyricWordTimedReadingPolicy.isEmptyTranslationMarker(text) else { return originalLine }

        let trimmedLanguageCode = translationLanguageCode?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let translation = LyricManualTranslation(
            id: translatedLine.id,
            text: text,
            languageCode: trimmedLanguageCode?.isEmpty == false ? trimmedLanguageCode : nil,
            source: source,
            syllables: translatedLine.syllables
        )
        var result = originalLine

        if makePreferred {
            if let previous = result.manualTranslation,
               !occupiesSameSlot(previous, translation) {
                appendIfNeeded(previous, to: &result.alternateManualTranslations)
            }
            result.alternateManualTranslations.removeAll {
                occupiesSameSlot($0, translation)
            }
            result.manualTranslation = translation
            return result
        }

        if let preferred = result.manualTranslation,
           occupiesSameSlot(preferred, translation) {
            return result
        }
        if let existingIndex = result.alternateManualTranslations.firstIndex(where: {
            occupiesSameSlot($0, translation)
        }) {
            result.alternateManualTranslations[existingIndex] = translation
        } else {
            appendIfNeeded(translation, to: &result.alternateManualTranslations)
        }
        return result
    }

    private static func appendIfNeeded(
        _ translation: LyricManualTranslation,
        to translations: inout [LyricManualTranslation]
    ) {
        guard !translations.contains(where: {
            $0.text == translation.text
                && $0.languageCode == translation.languageCode
                && $0.source == translation.source
        }) else { return }
        translations.append(translation)
    }

    private static func occupiesSameSlot(
        _ lhs: LyricManualTranslation,
        _ rhs: LyricManualTranslation
    ) -> Bool {
        if lhs.id == rhs.id { return true }
        guard lhs.source == rhs.source else { return false }
        let leftLanguage = normalizedLanguageCode(lhs.languageCode)
        let rightLanguage = normalizedLanguageCode(rhs.languageCode)
        switch (leftLanguage, rightLanguage) {
        case (nil, nil):
            return true
        case (.some(let left), .some(let right)):
            return LyricTranslationGroupingPolicy.representsSameTranslationLanguage(left, right)
        default:
            return false
        }
    }

    private static func normalizedLanguageCode(_ code: String?) -> String? {
        guard let code else { return nil }
        let normalized = code
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
        guard !normalized.isEmpty else { return nil }
        if LyricLanguageCodePolicy.canonicalIdentifier(normalized) != nil {
            return LyricTranslationGroupingPolicy.languageIdentity(normalized)
        }
        return normalized
    }

    private static func languageIdentity(_ code: String?) -> String? {
        guard let code,
              LyricLanguageCodePolicy.canonicalIdentifier(code) != nil else {
            return nil
        }
        return LyricTranslationGroupingPolicy.languageIdentity(code)
    }
}

/// 一句歌词下面的一条附属文本，保留其类型及可能自带的逐字时间轴。
public struct LyricCompanionItem: Equatable, Hashable, Sendable {
    public enum Kind: String, Equatable, Hashable, Sendable {
        case romanization
        case translation
    }

    public let kind: Kind
    public let text: String
    public let syllables: [LyricSyllable]?
    public let languageCode: String?

    public init(
        kind: Kind,
        text: String,
        syllables: [LyricSyllable]? = nil,
        languageCode: String? = nil
    ) {
        self.kind = kind
        self.text = text
        self.syllables = syllables?.isEmpty == false ? syllables : nil
        self.languageCode = languageCode
    }

    public var isWordLevel: Bool { syllables?.isEmpty == false }

    /// 供逐字渲染组件复用的轻量行模型，不改写原始歌词行。
    public func lyricLine(for parent: LyricLine, slot: Int) -> LyricLine {
        LyricLine(
            id: "\(parent.id)#companion:\(slot)",
            timestamp: syllables?.first?.start ?? parent.timestamp,
            text: text,
            isSynchronized: parent.isSynchronized || isWordLevel,
            syllables: syllables,
            endTimestamp: syllables?.last?.end ?? parent.endTime,
            voice: parent.voice,
            languageCode: languageCode
        )
    }
}

/// 一句歌词下面要显示的附属文本，顺序与歌词文件里写的一致。
public enum LyricCompanionTextPolicy {
    /// 结构化附属条目：罗马音在前，然后是文件里同一时间戳写下的各行（注音、译文），
    /// 最后是翻译任务或首选自带译文。保留与正文匹配的逐字时间轴，供界面与原文同步逐字播放。
    public static func items(for line: LyricLine, translatedText: String?) -> [LyricCompanionItem] {
        var companions: [LyricCompanionItem] = []
        if let romanization = normalized(line.romanization),
           romanization != normalized(line.text) {
            companions.append(LyricCompanionItem(
                kind: .romanization,
                text: romanization,
                syllables: validatedSyllables(line.romanizationSyllables, matching: romanization),
                languageCode: nil
            ))
        }
        for translation in line.subtitleTranslations where translation.source == .bilingualLRC {
            if let text = normalized(translation.text) {
                companions.append(LyricCompanionItem(
                    kind: .translation,
                    text: text,
                    syllables: validatedSyllables(translation.syllables, matching: text),
                    languageCode: translation.languageCode
                ))
            }
        }
        guard let translated = normalized(translatedText) ?? normalized(line.subtitleTranslations.first?.text),
              translated != normalized(line.text),
              !companions.contains(where: { $0.text == translated }) else {
            return companions
        }
        let matchingAuthored = line.subtitleTranslations.first { normalized($0.text) == translated }
        companions.append(LyricCompanionItem(
            kind: .translation,
            text: translated,
            syllables: validatedSyllables(matchingAuthored?.syllables, matching: translated),
            languageCode: matchingAuthored?.languageCode
        ))
        return companions
    }

    /// 罗马音在前，然后是文件里同一时间戳写下的各行（注音、译文），最后才是
    /// 翻译任务给出的那一条。文件自带的行不管是不是目标语言都要列出来，不能把
    /// 注音或别的语言的译文藏掉；机翻只在确实是新内容时追加 —— 和某一行自带文本
    /// 相同（首选译文本来就是其中一行）、或和原文相同就不重复。
    public static func texts(for line: LyricLine, translatedText: String?) -> [String] {
        items(for: line, translatedText: translatedText).map(\.text)
    }

    private static func validatedSyllables(
        _ syllables: [LyricSyllable]?,
        matching expectedText: String
    ) -> [LyricSyllable]? {
        guard let syllables, !syllables.isEmpty else { return nil }
        guard syllables.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.end >= $0.start }) else {
            return nil
        }
        guard !zip(syllables, syllables.dropFirst()).contains(where: { $0.start > $1.start }) else {
            return nil
        }
        let joined = syllables.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard joined == expectedText else { return nil }
        return syllables
    }

    /// 这一句只要一条译文时用哪条：翻译结果里有就用它（文件自带的优先、其次机翻，同歌词页那份），
    /// 没有就用文件里写的第一条不是读音的译文。罗马音、读音行（`readingIDs`）和与原文相同的都不算。
    /// 全屏文稿的「双语」「只看译文」用（#320）。
    public static func translation(
        for line: LyricLine,
        translatedText: String?,
        readingIDs: Set<String> = []
    ) -> String? {
        let original = normalized(line.text)
        if let translated = normalized(translatedText), translated != original {
            return translated
        }
        for translation in line.subtitleTranslations where !readingIDs.contains(translation.id) {
            if let text = normalized(translation.text), text != original { return text }
        }
        return nil
    }

    /// 附属文本上屏前包一层 Unicode 首强方向隔离（FSI … PDI）。英文歌词的波斯语
    /// 译文排在从左到右的段落里时，句末的标点会被段落方向拉到错误的一侧；隔离后
    /// 这一行按自己的首个强方向字符排版，对齐仍跟随整列歌词。
    /// 空白文本原样返回：隔离符不算空白，包上之后会让下游的空行过滤失效。
    public static func displayText(_ text: String) -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        return "\u{2068}\(text)\u{2069}"
    }

    private static func normalized(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

/// 「显示歌词自带的译文」关掉时界面用的那份歌词：文件里本来就有的译文（同时间戳的双语行、
/// 容器里的翻译字段、在本机编辑时写的译文）从每一行拿掉，罗马音、拼音这类读音行和 TTML 的
/// 读音照旧保留。只给显示和机翻用 —— 存盘、编辑、缓存比对仍然拿原文档。机翻拿到这份歌词时
/// 每一行都没有自带译文，开着歌词翻译就整首交给机翻。
public enum LyricBundledTranslationPolicy {
    public struct Tracks: OptionSet, Sendable, Hashable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let translation = Self(rawValue: 1), romanization = Self(rawValue: 2), replacement = Self(rawValue: 4)
    }

    public struct Presentation: Sendable {
        public var lines: [LyricLine]
        public var tracks: Tracks
        public var readingTranslationIDs: Set<String>
        public var hasBundledTranslations: Bool { tracks.contains(.translation) }
    }

    public static func presentation(
        of lines: [LyricLine],
        showsBundledTranslations: Bool
    ) -> Presentation {
        let flattened = LyricVoiceTimelinePolicy.flattenedLines(lines)
        // 和机翻准备用同一份展平后的整篇投票，读音行的判定两边一致。
        let hasManual = flattened.contains { $0.manualTranslation != nil || !$0.alternateManualTranslations.isEmpty }
        let readingIDs = hasManual ? LyricRomanizedReadingPolicy.readingIDs(in: flattened) : []
        var tracks: Tracks = []
        if !readingIDs.isEmpty || flattened.contains(where: { $0.romanization?.contains(where: { !$0.isWhitespace }) == true }) {
            tracks.insert(.romanization)
        }
        if hasManual && flattened.contains(where: { line in
            line.subtitleTranslations.contains { !readingIDs.contains($0.id) && $0.text.contains(where: { !$0.isWhitespace }) }
        }) { tracks.insert(.translation) }
        if hasManual && flattened.contains(where: { line in
            line.replacementTracks.contains { $0.text.contains(where: { !$0.isWhitespace }) }
        }) { tracks.insert(.replacement) }
        return Presentation(
            lines: !showsBundledTranslations && tracks.contains(.translation)
                ? lines.map { keepingReadings(of: $0, readingIDs: readingIDs) } : lines,
            tracks: tracks, readingTranslationIDs: readingIDs
        )
    }

    private static func keepingReadings(of line: LyricLine, readingIDs: Set<String>) -> LyricLine {
        var line = line
        let readings = line.allManualTranslations.filter { readingIDs.contains($0.id) }
        line.manualTranslation = readings.first
        line.alternateManualTranslations = Array(readings.dropFirst())
        line.background = line.background?.map { keepingReadings(of: $0, readingIDs: readingIDs) }
        return line
    }
}

/// 双语 LRC 里跟在原文后面的拉丁字母行，是这句的读音（罗马音、拼音、韩文罗马字）
/// 还是译文（英文等），光看文字系统分不出来，两者都是拉丁字母。读音行有很强的
/// 音节结构：每个词都能拆成该语言的音节，而英文里 and / with / world 这类词拆不开。
/// 单独一行太短，"take me home" 这样的短句也能整句拆成音节，所以按整篇投票：
/// 大多数拉丁字母行都像读音，这一列就是读音列；一半左右像（「原文 + 罗马音 +
/// 中译 + 英译」四行文件）就只认像的那些行；更少就一行都不认。
public enum LyricRomanizedReadingPolicy {
    /// 整篇里被判定为读音的附属行，以 `LyricManualTranslation.id` 标识。
    /// 逐字起点和原文对得上的读音行不看拼写，直接算。
    public static func readingIDs(in lines: [LyricLine]) -> Set<String> {
        votedReadingIDs(in: lines).union(LyricWordTimedReadingPolicy.readingIDs(in: lines))
    }

    private static func votedReadingIDs(in lines: [LyricLine]) -> Set<String> {
        let documentHasKana = lines.contains { containsKana($0.text) }
        var rows: [(id: String, tokenCount: Int, isLike: Bool)] = []
        for line in lines {
            guard let script = sourceScript(of: line.text, documentHasKana: documentHasKana) else {
                continue
            }
            for translation in line.allManualTranslations
            where translation.source == .bilingualLRC && translation.languageCode == nil {
                guard let evidence = syllableEvidence(of: translation.text, script: script) else {
                    continue
                }
                rows.append((
                    translation.id,
                    evidence.tokenCount,
                    evidence.ratio >= rowThreshold
                ))
            }
        }

        let voting = rows.filter { $0.tokenCount >= 2 }
        guard voting.count >= minimumVotingRows else { return [] }
        let share = Double(voting.filter(\.isLike).count) / Double(voting.count)
        if share >= documentThreshold {
            return Set(rows.map(\.id))
        }
        if share >= mixedDocumentThreshold {
            return Set(rows.filter(\.isLike).map(\.id))
        }
        return []
    }

    enum SourceScript {
        case japanese
        case chinese
        case korean
    }

    struct SyllableEvidence: Equatable {
        var tokenCount: Int
        var ratio: Double
    }

    /// 一行里能整词拆成音节的词占比；没有拉丁字母的词、或者夹着别的文字时为 nil。
    static func syllableEvidence(of text: String, script: SourceScript) -> SyllableEvidence? {
        guard let tokens = latinTokens(in: text), !tokens.isEmpty else { return nil }
        let pattern = tokenPattern(for: script)
        let matched = tokens.filter { $0.wholeMatch(of: pattern) != nil }.count
        return SyllableEvidence(
            tokenCount: tokens.count,
            ratio: Double(matched) / Double(tokens.count)
        )
    }

    private static let rowThreshold = 0.8
    private static let documentThreshold = 0.75
    private static let mixedDocumentThreshold = 0.4
    private static let minimumVotingRows = 6

    /// 每行取一次；`Regex` 不是 Sendable，不能放在静态常量里。
    private static func tokenPattern(for script: SourceScript) -> Regex<Substring> {
        switch script {
        case .japanese:
            // 罗马音：可选促音前缀 + 可选辅音（含拗音、sh/ch/ts）+ 元音，或独立的拨音 n。
            return #/^(?:[kstpgdbzj]?(?:ch|sh|ts|ky|gy|ny|hy|my|ry|by|py|dz|dj|[kgsztdnhbpmyrwjf])?[aiueo]|n(?![aiueoy]))+$/#
        case .chinese:
            // 拼音：可选声母 + 韵母，一词可以连写多个音节；ü 折成 u 或写作 v。
            return #/^(?:(?:zh|ch|sh|[bpmfdtnlgkhjqxrzcsyw])?(?:iang|iong|uang|ueng|ang|eng|ing|ong|ian|iao|uai|uan|van|ai|ao|an|ei|en|er|ia|ie|in|iu|ou|ua|uo|ue|ui|un|ve|vn|a|o|e|i|u|v))+$/#
        case .korean:
            // 韩文罗马字（文化观光部 2000 年式）：可选初声 + 中声 + 可选终声，一词多音节连写。
            return #/^(?:(?:ch|kk|tt|pp|ss|jj|[gndrmbsjkthp])?(?:yae|yeo|wae|ae|ya|eo|ye|wa|oe|yo|wo|we|wi|yu|eu|ui|[aeoiu])(?:ng|[kntlmp])?)+$/#
        }
    }

    /// 小写、去掉变音符号后按非字母切词。任何一个字母不是拉丁字母就返回 nil ——
    /// 这一行夹着原文文字，不是读音行。
    private static func latinTokens(in text: String) -> [String]? {
        let folded = text.lowercased().decomposedStringWithCanonicalMapping
        var tokens: [String] = []
        var current = ""
        var letterCount = 0
        for scalar in folded.unicodeScalars {
            if scalar.properties.generalCategory == .nonspacingMark { continue }
            if ("a"..."z").contains(scalar) {
                current.unicodeScalars.append(scalar)
                letterCount += 1
                continue
            }
            if scalar.properties.isAlphabetic { return nil }
            if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty { tokens.append(current) }
        guard letterCount >= 2 else { return nil }
        return tokens
    }

    static func sourceScript(of text: String, documentHasKana: Bool) -> SourceScript? {
        var han = 0
        var kana = 0
        var hangul = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9D:
                kana += 1
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3134F:
                han += 1
            case 0x1100...0x11FF, 0x3130...0x318F, 0xA960...0xA97F,
                 0xAC00...0xD7AF, 0xD7B0...0xD7FF, 0xFFA0...0xFFDC:
                hangul += 1
            default:
                break
            }
        }
        if kana > 0 { return .japanese }
        if hangul > 0 { return .korean }
        if han > 0 { return documentHasKana ? .japanese : .chinese }
        return nil
    }

    private static func containsKana(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            switch $0.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9D: return true
            default: return false
            }
        }
    }
}

/// Conservatively recognizes the common bilingual-LRC convention where an
/// authored translation immediately follows its source at the same timestamp.
/// A single pair is never enough: the document must first establish a stable
/// structure — the same number of rows per timestamp, with the companion rows
/// written in the same scripts — across multiple distinct clusters. Clusters
/// that cannot be classified on their own then follow that proven structure,
/// which is how mainstream players read these files. Repeated chorus rows,
/// explicit voice timelines, and common speaker-prefixed duet rows remain
/// unmodified; callers can use literal parsing for inherently ambiguous
/// unlabelled duets.
public enum LyricBilingualPairingPolicy {
    public static func pair(
        _ lines: [LyricLine],
        enabled: Bool = true,
        timestampTolerance: TimeInterval = 0.002
    ) -> [LyricLine] {
        pair(lines, enabled: enabled, timestampTolerance: timestampTolerance, storedEvidence: [])
    }

    /// 这段文字有没有可能是写给 `targetLanguageCode` 的译文。
    ///
    /// 只看文字系统，不猜具体语言：假名行、罗马音行不可能是中文译文；汉字行
    /// 既可能是中文也可能是日文，就都算可能。拉丁字母的目标语言之间（英文与
    /// 罗马音、西班牙文）分不开，一律算可能。判不出主体文字（只有符号、数字）
    /// 时不拦。
    public static func textCouldBeWritten(
        in targetLanguageCode: String,
        text: String
    ) -> Bool {
        guard let evidence = leadingScript(in: text) else { return true }
        return expectedScriptFamilies(for: targetLanguageCode).contains(evidence.family)
    }

    /// 一种语言通常用哪些文字书写。带明确文字子标签（`sr-Latn`、`fa-Arab`）的
    /// 按子标签；有两套通行文字的语言两种都认。没列出的语言默认拉丁字母。
    private static func expectedScriptFamilies(for languageCode: String) -> Set<ScriptFamily> {
        let identity = LyricTranslationGroupingPolicy.languageIdentity(languageCode)
        let parts = identity.split(separator: "-").map(String.init)
        if parts.count >= 2 {
            switch parts[1].lowercased() {
            case "latn": return [.latin]
            case "hans", "hant", "hani": return [.han]
            case "jpan": return [.japanese, .han]
            case "kore", "hang": return [.hangul]
            case "cyrl": return [.cyrillic]
            case "arab": return [.arabic]
            case "hebr": return [.hebrew]
            case "deva": return [.devanagari]
            case "mong": return [.mongolian]
            default: break
            }
        }
        switch parts.first?.lowercased() ?? "" {
        case "zh", "yue", "wuu", "nan", "hak": return [.han]
        case "ja": return [.japanese, .han]
        case "ko": return [.hangul]
        case "ru", "uk", "be", "bg", "mk", "ky", "tg": return [.cyrillic]
        case "sr", "kk", "uz": return [.cyrillic, .latin]
        case "mn": return [.cyrillic, .mongolian]
        case "ar", "fa", "ur", "ps", "sd", "ug", "ckb": return [.arabic]
        case "pa": return [.gurmukhi, .arabic]
        case "he", "yi": return [.hebrew]
        case "el": return [.greek]
        case "hy": return [.armenian]
        case "ka": return [.georgian]
        case "hi", "mr", "ne", "sa", "kok", "mai": return [.devanagari]
        case "bn", "as": return [.bengali]
        case "gu": return [.gujarati]
        case "or": return [.oriya]
        case "ta": return [.tamil]
        case "te": return [.telugu]
        case "kn": return [.kannada]
        case "ml": return [.malayalam]
        case "si": return [.sinhala]
        case "dv": return [.thaana]
        case "th": return [.thai]
        case "lo": return [.lao]
        case "bo", "dz": return [.tibetan]
        case "my": return [.myanmar]
        case "km": return [.khmer]
        case "am", "ti": return [.ethiopic]
        case "chr": return [.cherokee]
        default: return [.latin]
        }
    }

    /// Older caches may have paired only part of a document or stored unpaired LRC/OpenSubsonic rows.
    public static func normalizingCachedLines(_ cached: [LyricLine]) -> [LyricLine] {
        var lines = LyricWordTimedReadingPolicy.removingPlaceholderRows(from: cached)
        // LRC inference must not reinterpret authored TTML/subtitle boundaries, language fields, readings, or voices.
        guard lines.allSatisfy({ line in
            !line.documentIsLocalOverride
                && (line.endTimestamp == nil || line.syllables?.isEmpty == false)
                && line.languageCode == nil && line.romanization == nil
                && line.voice == .primary && line.background?.isEmpty != false
                && line.syllables?.contains(where: { $0.languageCode != nil }) != true
                && line.allManualTranslations.allSatisfy { $0.source == .bilingualLRC }
        }) else { return lines }
        let docSource = LyricsDocumentSource.of(lines)
        let isExternalLRCCache: Bool = switch docSource?.kind {
        case .server, .embedded, .online: true
        case .file: ["lrc", "elrc", nil].contains(docSource?.identifier?.lowercased())
        default: false
        }
        let evidence = lines.compactMap { line -> PairCandidate? in
            let translations = line.allManualTranslations
            guard !translations.isEmpty, translations.allSatisfy({ $0.source == .bilingualLRC }) else { return nil }
            var source = line; source.manualTranslation = nil; source.alternateManualTranslations = []
            let rows = [source] + translations.map { LyricLine(timestamp: line.timestamp, text: $0.text, isSynchronized: line.isSynchronized) }
            guard var candidate = makeCandidate(cluster: Array(rows.indices), in: rows) else { return nil }
            candidate.sourceIndex = -1
            return candidate
        }
        // Literal editor buffers carry no external documentSource and keep independent rows so save fingerprints hold.
        guard !evidence.isEmpty || isExternalLRCCache || containsLineTimedCompanion(lines)
            || LyricWordTimedReadingPolicy.containsUnpairedReading(in: lines) else { return lines }
        if isExternalLRCCache, lines.allSatisfy(\.isSynchronized) {
            let headMeta = lines.first?.metadataLines
            lines = lines.enumerated().sorted {
                $0.element.timestamp == $1.element.timestamp ? $0.offset < $1.offset : $0.element.timestamp < $1.element.timestamp
            }.map(\.element)
            if let docSource { lines = docSource.stamped(lines) }
            if let headMeta, lines.first?.metadataLines == nil { lines[0].metadataLines = headMeta }
        }
        var paired = pair(lines, enabled: true, timestampTolerance: 0.002, storedEvidence: evidence)
        if let docSource, LyricsDocumentSource.of(paired) == nil { paired = docSource.stamped(paired) }
        return paired
    }

    private static func pair(
        _ lines: [LyricLine],
        enabled: Bool,
        timestampTolerance: TimeInterval,
        storedEvidence: [PairCandidate]
    ) -> [LyricLine] {
        guard enabled, lines.count >= 4 else { return lines }

        let tolerance = max(0, timestampTolerance)
        let clusters = adjacentTimestampClusters(in: lines, tolerance: tolerance)
        // 只有同一个时间戳上重复出现的行才存在「是不是双语」的歧义。单独成行的
        // 歌词不参与分母 —— 否则一首中文歌里只夹了几句外语和它们的译文时，比例
        // 永远达不到门槛，那几句的原文就一直高亮不了。
        var repeatedClusterCounts: [Int: Int] = [:]
        for cluster in clusters where cluster.count >= 2
            && cluster.contains(where: { isPairableSourceLine(lines[$0]) }) {
            repeatedClusterCounts[cluster.count, default: 0] += 1
        }
        for candidate in storedEvidence {
            repeatedClusterCounts[candidate.rowCount, default: 0] += 1
        }

        let candidates = clusters.compactMap { makeCandidate(cluster: $0, in: lines) }
            + storedEvidence
        let candidatesByRowCount = Dictionary(grouping: candidates, by: \.rowCount)
        var accepted: [PairCandidate] = []
        var provenSignatures: [[ScriptFamily]] = []
        for (rowCount, group) in candidatesByRowCount {
            guard let structure = dominantStructure(
                in: group,
                repeatedClusterCount: repeatedClusterCounts[rowCount] ?? group.count
            ) else { continue }
            accepted.append(contentsOf: structure.candidates)
            provenSignatures.append(structure.signature)
        }
        // 某个行数只出现过一次时投不出票，但它同样会把高亮落到译文上。
        if candidatesByRowCount.values.contains(where: { $0.count == 1 }) {
            accepted.append(contentsOf: loneTranslatedCandidates(
                in: candidatesByRowCount,
                provenSignatures: provenSignatures,
                documentScript: documentScript(in: lines, clusters: clusters)
            ))
        }
        accepted.removeAll { $0.sourceIndex < 0 }
        guard !accepted.isEmpty else { return lines }

        let candidateBySourceIndex = Dictionary(
            uniqueKeysWithValues: accepted.map { ($0.sourceIndex, $0) }
        )
        let absorbedIndexes = Set(accepted.flatMap(\.companionIndexes))
        return lines.enumerated().compactMap { index, line in
            guard !absorbedIndexes.contains(index) else { return nil }
            guard let candidate = candidateBySourceIndex[index] else { return line }

            // 文件里的先后顺序就是作者想要的阅读顺序：注音写在译文前面就先显示
            // 注音。这里不去猜哪一条是注音、哪一条是翻译，只把第一条当首选译文。
            // 唯一的例外是逐字起点对得上的读音行：它提到最前、紧贴原文一起逐字高亮。
            let companions = LyricWordTimedReadingPolicy.companions(
                candidate.companionIndexes.map { lines[$0] },
                of: line
            )
            var sourceLine = line
            sourceLine.manualTranslation = companions.first
            sourceLine.alternateManualTranslations = Array(companions.dropFirst())
            return sourceLine
        }
    }

    /// 一句原文最多吸收三条附属行。外语歌常见「原文 + 注音 + 译文」，也有
    /// 「原文 + 注音 + 中译 + 英译」四行共用一个时间戳；再多就更可能是多声部
    /// 叠唱，吞掉任何一行都会真的丢内容。
    private static let maximumRowCount = 4

    private static func makeCandidate(
        cluster: [Int],
        in lines: [LyricLine]
    ) -> PairCandidate? {
        guard cluster.count >= 2, cluster.count <= maximumRowCount else { return nil }

        let sourceIndex = cluster[0]
        let source = lines[sourceIndex]
        // 原文允许自带逐字时间轴：不少工具(如 Lyrico)会把逐字原文和整行
        // 译文写成同一个时间戳的相邻两行。此前原文因为带音节而被排除在配对
        // 之外，译文于是留成独立一行 —— 它和原文时间戳相同又排在后面，
        // 高亮便落到译文上，原文的逐字扫光和点按都随之失效。
        guard isPairableSourceLine(source),
              !isFullyBracketed(source.text),
              source.manualTranslation == nil,
              source.alternateManualTranslations.isEmpty else {
            return nil
        }

        let sourceEvidence = leadingScript(in: source.text)
        let sourceText = normalizedText(source.text)
        var companionFamilies: [ScriptFamily?] = []
        var companionTexts: [String] = []
        for companionIndex in cluster.dropFirst() {
            let companion = lines[companionIndex]
            // 写了说话人的行只有和原文是同一个人时才可能是译文，否则是对唱的另一声部。
            // 带逐字时间的行只收逐字起点和原文对得上的读音（`LyricWordTimedReadingPolicy`）。
            guard isOrdinarySynchronizedLine(companion) || LyricWordTimedReadingPolicy.isReading(companion, of: source),
                  LyricSpeakerLabelPolicy.allowsPairing(sourceText: source.text, companionText: companion.text),
                  companion.manualTranslation == nil,
                  companion.alternateManualTranslations.isEmpty else {
                return nil
            }
            let companionEvidence = leadingScript(in: companion.text)
            var family = companionEvidence?.family
            if let companionEvidence,
               let sourceEvidence,
               companionEvidence.family == sourceEvidence.family {
                // 两行几乎整行都是同一种文字：双声部或者同一句写了两遍，
                // 吞掉一行会真的丢内容。
                guard !(sourceEvidence.isDominant && companionEvidence.isDominant) else {
                    return nil
                }
                // 原文里夹着几个同种文字的字（英文句里的地名之类）说明不了
                // 这一行是不是译文，交给整篇的结构去判断。
                family = nil
            }
            let text = normalizedText(companion.text)
            guard text != sourceText, !companionTexts.contains(text) else { return nil }
            companionFamilies.append(family)
            companionTexts.append(text)
        }

        return PairCandidate(
            sourceIndex: sourceIndex,
            companionIndexes: Array(cluster.dropFirst()),
            sourceFamily: sourceEvidence?.family,
            sourceFamilyIsExclusive: sourceEvidence?.isDominant == true,
            companionFamilies: companionFamilies,
            sourceText: sourceText,
            companionTexts: companionTexts
        )
    }

    /// 同一时间戳上行数相同的候选各自投票。一份文档里既可能整篇都是「原文 +
    /// 译文」，也可能整篇都是「原文 + 注音 + 译文」，两种结构分开计票才不会
    /// 互相拉低比例。
    ///
    /// 票面只看附属行的文字构成（注音是拉丁、译文是汉字……），不看原文自己是
    /// 哪种文字 —— 混合语的原文、以及整篇里夹的那几句外语，文字构成本来就和
    /// 主体不同，把它算进票面只会让这些句子因为「少数派」被判掉。
    private static func dominantStructure(
        in candidates: [PairCandidate],
        repeatedClusterCount: Int
    ) -> (signature: [ScriptFamily], candidates: [PairCandidate])? {
        let confident = candidates.filter { $0.signature != nil }
        guard confident.count >= 2 else { return nil }

        var countBySignature: [[ScriptFamily]: Int] = [:]
        for candidate in confident {
            guard let signature = candidate.signature else { continue }
            countBySignature[signature, default: 0] += 1
        }
        guard let highestCount = countBySignature.values.max(),
              highestCount >= 2 else {
            return nil
        }
        let dominantSignatures = countBySignature.compactMap { signature, count in
            count == highestCount ? signature : nil
        }
        guard dominantSignatures.count == 1,
              let dominantSignature = dominantSignatures.first else {
            return nil
        }

        let dominant = confident.filter { $0.signature == dominantSignature }
        // 结构一旦成立，同一形状里证据不足的那几簇也跟着走：短感叹词、只有
        // 符号或数字的行、以及没有收录的文字都分不出文字构成，但它们和整篇
        // 是同一个作者写的同一种结构。市面上的播放器读双语 LRC 就是只看结构。
        let adopted = candidates.filter {
            $0.signature == nil && $0.fits(dominantSignature)
        }
        let paired = dominant + adopted

        // 整段重复的副歌无法区分「译文」和「同一句唱了两遍」，因此原文和每一条
        // 附属行都要至少出现两种不同文本。
        let companionTextsAreVaried = dominantSignature.indices.allSatisfy { slot in
            Set(dominant.map { $0.companionTexts[slot] }).count >= 2
        }
        guard Set(dominant.map(\.sourceText)).count >= 2,
              companionTextsAreVaried,
              dominant.count * 5 >= confident.count * 4,
              paired.count * 5 >= repeatedClusterCount * 3 else {
            return nil
        }
        return (dominantSignature, paired)
    }

    /// 某个行数整篇只出现一次的那一簇：凑不出第二票，但它同样会把高亮落到
    /// 译文上。两种证据足以认定它是译文而不是另一个声部 ——
    ///
    /// - 整篇已经证明了自己的结构，这一簇只是少了一条附属行（夹在韩语歌里的
    ///   英文句不需要注音），剩下的位置仍然对得上；
    /// - 或者整篇是单语歌词、只夹了这一句外语：附属行用的正是整篇歌词的文字，
    ///   原文不是。
    private static func loneTranslatedCandidates(
        in candidatesByRowCount: [Int: [PairCandidate]],
        provenSignatures: [[ScriptFamily]],
        documentScript: ScriptFamily?
    ) -> [PairCandidate] {
        candidatesByRowCount.values.compactMap { group in
            guard group.count == 1,
                  let candidate = group.first,
                  let signature = candidate.signature,
                  let sourceFamily = candidate.sourceFamily,
                  !signature.contains(sourceFamily) else {
                return nil
            }
            let matchesProvenStructure = provenSignatures.contains {
                $0.count > signature.count
                    && ($0.starts(with: signature)
                        || Array($0.suffix(signature.count)) == signature)
            }
            let translatesIntoTheDocumentScript = documentScript.map {
                signature.contains($0) && sourceFamily != $0
            } ?? false
            guard matchesProvenStructure || translatesIntoTheDocumentScript else {
                return nil
            }
            return candidate
        }
    }

    /// 整篇歌词自己用的文字。只数单独成行的歌词 —— 它们不涉及配对歧义，
    /// 因此最能代表这份文件是用哪种文字写的。
    private static func documentScript(
        in lines: [LyricLine],
        clusters: [[Int]]
    ) -> ScriptFamily? {
        var counts: [ScriptFamily: Int] = [:]
        for cluster in clusters where cluster.count == 1 {
            guard let evidence = leadingScript(in: lines[cluster[0]].text) else { continue }
            counts[evidence.family, default: 0] += 1
        }
        guard let highestCount = counts.values.max(), highestCount >= 2 else { return nil }
        let leading = counts.compactMap { family, count in
            count == highestCount ? family : nil
        }
        return leading.count == 1 ? leading.first : nil
    }

    private struct PairCandidate {
        var sourceIndex: Int
        var companionIndexes: [Int]
        var sourceFamily: ScriptFamily?
        /// 原文几乎整行都是 `sourceFamily`。混合语的原文不是，所以它不能拿来
        /// 否决一条同种文字的附属行。
        var sourceFamilyIsExclusive: Bool
        var companionFamilies: [ScriptFamily?]
        var sourceText: String
        var companionTexts: [String]

        var rowCount: Int { companionIndexes.count + 1 }

        /// 每一条附属行的文字都认得出来时，这一簇才能自己投票。
        var signature: [ScriptFamily]? {
            let known = companionFamilies.compactMap { $0 }
            return known.count == companionFamilies.count ? known : nil
        }

        /// 证据不足的一簇能否按整篇的结构解析：认出来的每一条都要落在对应的
        /// 位置上，而原文不能和任何一条附属行同种文字。
        func fits(_ signature: [ScriptFamily]) -> Bool {
            guard companionFamilies.count == signature.count else { return false }
            if sourceFamilyIsExclusive,
               let sourceFamily,
               signature.contains(sourceFamily) {
                return false
            }
            return zip(companionFamilies, signature).allSatisfy { family, expected in
                family == nil || family == expected
            }
        }
    }

    private enum ScriptFamily: Hashable {
        case latin
        case han
        case japanese
        case hangul
        case arabic
        case hebrew
        case cyrillic
        case greek
        case armenian
        case georgian
        case devanagari
        case bengali
        case gurmukhi
        case gujarati
        case oriya
        case tamil
        case telugu
        case kannada
        case malayalam
        case sinhala
        case thaana
        case thai
        case lao
        case tibetan
        case myanmar
        case khmer
        case ethiopic
        case cherokee
        case mongolian
    }

    private static func containsLineTimedCompanion(_ lines: [LyricLine]) -> Bool {
        adjacentTimestampClusters(in: lines, tolerance: 0.002).contains { cluster in
            cluster.count >= 2 && cluster.dropFirst().contains { carriesOnlyLineTiming(lines[$0]) }
        }
    }

    private static func adjacentTimestampClusters(
        in lines: [LyricLine],
        tolerance: TimeInterval
    ) -> [[Int]] {
        var result: [[Int]] = []
        var index = lines.startIndex
        while index < lines.endIndex {
            var cluster = [index]
            var nextIndex = lines.index(after: index)
            while nextIndex < lines.endIndex,
                  lines[index].isSynchronized,
                  lines[nextIndex].isSynchronized,
                  abs(lines[nextIndex].timestamp - lines[index].timestamp) <= tolerance {
                cluster.append(nextIndex)
                nextIndex = lines.index(after: nextIndex)
            }
            result.append(cluster)
            index = nextIndex
        }
        return result
    }

    /// 可以充当译文的行：必须是纯行级歌词（整句一个时间块也算行级）。
    ///
    /// 译文侧不放宽到逐字 —— 两行都带音节时更可能是双声部或对唱，
    /// 把其中一行吞成翻译会真的丢内容。
    private static func isOrdinarySynchronizedLine(_ line: LyricLine) -> Bool {
        line.isSynchronized
            && line.voice == .primary
            && (line.syllables?.isEmpty != false || carriesOnlyLineTiming(line))
            && line.background?.isEmpty != false
            && !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 逐字歌词工具导出译文时常把整句写成一个时间块（`[t]<t>译文<t2>`），
    /// 解析出来是「一个音节盖住整行」。它只有起止时间、没有逐字信息，
    /// 和普通整行译文是一回事；按逐字行处理会让译文和原文配不上，
    /// 在播放页上单独占一行。
    private static func carriesOnlyLineTiming(_ line: LyricLine) -> Bool {
        guard let syllables = line.syllables, syllables.count == 1 else { return false }
        return normalizedText(syllables[0].text) == normalizedText(line.text)
    }

    /// 可以充当原文的行：与译文侧的唯一区别是允许携带逐字时间轴，
    /// 配对后这条时间轴会原样保留，逐字扫光照常工作。
    private static func isPairableSourceLine(_ line: LyricLine) -> Bool {
        line.isSynchronized
            && line.voice == .primary
            && line.background?.isEmpty != false
            && !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func normalizedText(_ text: String) -> String {
        text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static let bracketPairs: [Character: Character] = [
        "(": ")", "（": "）", "[": "]", "【": "】", "<": ">", "〈": "〉",
    ]

    /// 整行都被同一对括号包住的行是注记（「(合唱)」「(Guitar solo)」），
    /// 不能当原文。行首括号后面还接着正文的不算 —— 「(Hey) 두고 봐 Babe」
    /// 在韩语歌里就是正常的一句，把它判成注记会让整句配不上译文。
    private static func isFullyBracketed(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let opening = trimmed.first,
              let closing = bracketPairs[opening],
              trimmed.last == closing else {
            return false
        }
        var depth = 0
        for (offset, character) in trimmed.enumerated() {
            if character == opening {
                depth += 1
            } else if character == closing {
                depth -= 1
                if depth == 0 { return offset == trimmed.count - 1 }
            }
        }
        return false
    }

    /// 一行歌词的主体文字。
    ///
    /// 非拉丁语系的歌词里夹英文单词是常态（「두고 봐 Babe」「夢の中の
    /// Wonderland」「你是我的 baby」），所以拉丁字母永远不会盖过真正出现的
    /// 其它文字 —— 只有整行没有别的文字时它才是主体。这样混合语的原文才认得
    /// 出来，它的注音（纯拉丁）和译文（汉字等）也才分得开。
    ///
    /// 真的混了两种非拉丁文字、或者只有孤零零一个非拉丁字符夹在英文里时不猜：
    /// 这一簇交给整篇的结构去覆盖，比猜错一次好。
    private static func leadingScript(in text: String) -> ScriptEvidence? {
        var counts: [ScriptFamily: Int] = [:]
        var hanCount = 0
        var kanaCount = 0
        var latinCount = 0
        var alphabeticCount = 0

        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            alphabeticCount += 1
            guard let family = scriptFamily(for: scalar.value) else { continue }
            switch family {
            case .han:
                hanCount += 1
            case .japanese:
                kanaCount += 1
            case .latin:
                latinCount += 1
            default:
                counts[family, default: 0] += 1
            }
        }

        if kanaCount > 0 {
            counts[.japanese] = hanCount + kanaCount
        } else if hanCount > 0 {
            counts[.han] = hanCount
        }

        if let highestCount = counts.values.max() {
            let leading = counts.compactMap { family, count in
                count == highestCount ? family : nil
            }
            guard leading.count == 1, let family = leading.first else { return nil }
            guard highestCount >= 2 || latinCount == 0 else { return nil }
            return ScriptEvidence(
                family: family,
                isDominant: isDominant(highestCount, of: alphabeticCount)
            )
        }
        guard latinCount >= 2 || (latinCount == 1 && alphabeticCount == 1) else {
            return nil
        }
        return ScriptEvidence(
            family: .latin,
            isDominant: isDominant(latinCount, of: alphabeticCount)
        )
    }

    /// 七成以上的字母都是同一种文字时，这一行就只算这种文字写的。
    private static func isDominant(_ count: Int, of alphabeticCount: Int) -> Bool {
        alphabeticCount > 0 && Double(count) / Double(alphabeticCount) >= 0.7
    }

    private struct ScriptEvidence {
        var family: ScriptFamily
        var isDominant: Bool
    }

    private static func scriptFamily(for value: UInt32) -> ScriptFamily? {
        switch value {
        case 0x0041...0x005A, 0x0061...0x007A,
             0x00C0...0x024F, 0x0250...0x02AF,
             0x1E00...0x1EFF, 0x2C60...0x2C7F,
             0xA720...0xA7FF, 0xAB30...0xAB6F,
             0xFF21...0xFF3A, 0xFF41...0xFF5A:
            return .latin
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,
             0x20000...0x3134F:
            return .han
        case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9D:
            return .japanese
        case 0x1100...0x11FF, 0x3130...0x318F, 0xA960...0xA97F,
             0xAC00...0xD7AF, 0xD7B0...0xD7FF, 0xFFA0...0xFFDC:
            return .hangul
        case 0x0600...0x06FF, 0x0750...0x077F, 0x0870...0x089F,
             0x08A0...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF:
            return .arabic
        case 0x0590...0x05FF, 0xFB1D...0xFB4F:
            return .hebrew
        case 0x0400...0x052F, 0x1C80...0x1C8F, 0x2DE0...0x2DFF, 0xA640...0xA69F:
            return .cyrillic
        case 0x0370...0x03FF, 0x1F00...0x1FFF:
            return .greek
        case 0x0530...0x058F, 0xFB13...0xFB17:
            return .armenian
        case 0x10A0...0x10FF, 0x1C90...0x1CBF, 0x2D00...0x2D2F:
            return .georgian
        case 0x0900...0x097F, 0xA8E0...0xA8FF:
            return .devanagari
        case 0x0980...0x09FF:
            return .bengali
        case 0x0A00...0x0A7F:
            return .gurmukhi
        case 0x0A80...0x0AFF:
            return .gujarati
        case 0x0B00...0x0B7F:
            return .oriya
        case 0x0B80...0x0BFF:
            return .tamil
        case 0x0C00...0x0C7F:
            return .telugu
        case 0x0C80...0x0CFF:
            return .kannada
        case 0x0D00...0x0D7F:
            return .malayalam
        case 0x0D80...0x0DFF:
            return .sinhala
        case 0x0780...0x07BF:
            return .thaana
        case 0x0E00...0x0E7F:
            return .thai
        case 0x0E80...0x0EFF:
            return .lao
        case 0x0F00...0x0FFF:
            return .tibetan
        case 0x1000...0x109F:
            return .myanmar
        case 0x1780...0x17FF:
            return .khmer
        case 0x1200...0x139F:
            return .ethiopic
        case 0x13A0...0x13FF:
            return .cherokee
        case 0x1800...0x18AF:
            return .mongolian
        default:
            return nil
        }
    }
}

/// Produces one Translation batch per source language. Apple Translation
/// requires every request in a batch to use the same source language, while a
/// line whose language cannot be identified safely follows the language of the
/// surrounding lyrics when one is available. Remaining unknown lines share one
/// auto-detected session so they cannot trigger a separate system prompt per
/// short line.
public enum LyricTranslationGroupingPolicy {
    /// Words that provide useful Persian evidence even when a file was written
    /// with Arabic Yeh/Kaf instead of their Persian code points. Requiring more
    /// than one marker for an untagged document avoids treating an isolated
    /// shared Arabic-script word as Persian.
    private static let persianLexicalMarkers: Set<String> = [
        "اگر", "است", "این", "برای", "بود", "باشد", "ترانه", "دارم",
        "دارد", "داری", "دوست", "شده", "فارسی", "من", "نیست", "نوشته",
        "همیشه", "هست", "یک",
    ]

    /// Reconciles a per-line NaturalLanguage result with the language detected
    /// from the complete lyric body. Short metadata lines frequently combine a
    /// local-script label with a Latin name (for example a composer credit),
    /// which can otherwise be classified as an unrelated language.
    ///
    /// 结果还要和这行实际的文字对得上(见 `textCanBeWritten(in:text:)`):识别结果或整首的
    /// 语言把日文标成波斯语时,一个阿拉伯字母都没有的行不能就此进波斯语那一组。对不上时先用
    /// 整首的语言,整首也对不上就只按文字推断(假名是日文、谚文是韩文),都不行就不标。
    public static func reconciledLineLanguageCode(
        text: String,
        detectedLanguageCode: String?,
        confidence: Double,
        alternativeConfidence: Double = 0,
        fallbackSourceLanguageCode: String?
    ) -> String? {
        let reconciled = unverifiedLineLanguageCode(
            text: text,
            detectedLanguageCode: detectedLanguageCode,
            confidence: confidence,
            fallbackSourceLanguageCode: fallbackSourceLanguageCode
        )
        guard let reconciled, !textCanBeWritten(in: reconciled, text: text) else {
            return reconciled
        }
        return languageCodeMatchingScript(
            of: text,
            preferring: fallbackSourceLanguageCode.map(languageIdentity)
        )
    }

    /// 标出的语言和这行的文字对不对得上:这种语言平常用非拉丁文字写,这行却只有别的
    /// 非拉丁文字、一个它自己的字母都没有时为 false(日文认假名和汉字,韩文认谚文和汉字,
    /// 中文认汉字,波斯语、阿拉伯语认阿拉伯字母)。拉丁字母不算数:夹在歌里的短词、人名、
    /// 罗马音本来就跟着整首的语言走。认不出这种语言用什么文字、或这行只有符号数字时放行。
    public static func textCanBeWritten(in languageCode: String, text: String) -> Bool {
        guard let expected = lineScript(for: languageCode), expected != .latin else { return true }
        var hasOtherScript = false
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            guard let script = lineScript(for: scalar.value), script != .latin else { continue }
            if script == expected { return true }
            if script == .han, expected == .japanese || expected == .hangul { return true }
            hasOtherScript = true
        }
        return !hasOtherScript
    }

    /// 标出的语言和文字对不上时的去处:`preferred`(整首的语言)对得上就用它,否则只按文字
    /// 能确定的语言;别的文字都有好几种语言在用,返回 nil 交给自动检测。
    static func languageCodeMatchingScript(of text: String, preferring preferred: String?) -> String? {
        if let preferred, textCanBeWritten(in: preferred, text: text) { return preferred }
        var hasHangul = false
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            switch lineScript(for: scalar.value) {
            case .japanese: return "ja"
            case .hangul: hasHangul = true
            default: break
            }
        }
        return hasHangul ? "ko" : nil
    }

    private static func unverifiedLineLanguageCode(
        text: String,
        detectedLanguageCode: String?,
        confidence: Double,
        fallbackSourceLanguageCode: String?
    ) -> String? {
        let detectedIdentity = detectedLanguageCode.map(languageIdentity)
        let fallbackIdentity = fallbackSourceLanguageCode.map(languageIdentity)
        if let corrected = correctedPersianLanguageCode(
            text: text,
            detectedLanguageCode: detectedIdentity,
            fallbackSourceLanguageCode: fallbackIdentity
        ) {
            return corrected
        }
        guard let detectedIdentity else { return fallbackIdentity }
        guard let fallbackIdentity, detectedIdentity != fallbackIdentity else {
            return detectedIdentity
        }

        if hasDistinctScriptEvidence(
            text: text,
            languageCode: detectedIdentity,
            comparedWith: fallbackIdentity
        ) {
            return detectedIdentity
        }

        if lineWritingDirectionMatchesDetectedLanguage(
            text: text,
            detectedLanguageCode: detectedIdentity,
            fallbackLanguageCode: fallbackIdentity
        ) {
            return detectedIdentity
        }

        if hasDistinctScriptEvidence(
            text: text,
            languageCode: fallbackIdentity,
            comparedWith: detectedIdentity
        ) {
            return fallbackIdentity
        }

        // Without distinct script evidence, a weak guess from a mixed title
        // or credit must not override the document language just due to length.
        guard confidence >= 0.55 else { return fallbackIdentity }

        let letterCount = text.unicodeScalars.reduce(into: 0) { count, scalar in
            if CharacterSet.letters.contains(scalar) { count += 1 }
        }
        if letterCount < 12 {
            return fallbackIdentity
        }
        return detectedIdentity
    }

    /// Corrects NaturalLanguage's common Persian-as-Arabic result only when the
    /// text carries additional Persian orthographic or lexical evidence. Plain
    /// Arabic remains Arabic, including Arabic text typed with Persian Yeh/Kaf.
    /// A detected Persian document fallback lowers the evidence threshold. An
    /// explicit `[la:fa]` declaration also resolves shared Arabic-script words,
    /// while opposite-script lines keep their own detected language.
    public static func correctedPersianLanguageCode(
        text: String,
        detectedLanguageCode: String?,
        fallbackSourceLanguageCode: String? = nil,
        declaredSourceLanguageCode: String? = nil
    ) -> String? {
        let detectedIdentity = detectedLanguageCode.map(languageIdentity)
        let fallbackIdentity = fallbackSourceLanguageCode.map(languageIdentity)
        let declaredIdentity = declaredSourceLanguageCode.map(languageIdentity)
        let detectedPrimary = detectedIdentity.map(primaryLanguageCode)
        let fallbackIsPersianArabic = isPersianArabicScript(fallbackIdentity)
        let declaredIsPersianArabic = isPersianArabicScript(declaredIdentity)
        guard detectedPrimary == "ar"
                || fallbackIsPersianArabic
                || declaredIsPersianArabic else {
            return nil
        }

        let evidence = persianOrthographyEvidence(in: text)
        guard evidence.arabicScriptLetterCount > 0 else { return nil }

        if declaredIsPersianArabic,
           detectedPrimary == "ar" || detectedPrimary == "ur" || detectedPrimary == "fa" {
            return declaredIdentity
        }

        if fallbackIsPersianArabic, evidence.supportsPersianFallback {
            return fallbackIdentity
        }
        guard detectedPrimary == "ar", evidence.isStrong else { return nil }
        return "fa"
    }

    /// Returns a normalized language identity from an LRC/ELRC `[la:...]`
    /// metadata line. Unknown and malformed tags are ignored so untrusted lyric
    /// metadata cannot force Translation to construct an invalid language pair.
    public static func declaredLanguageCode(in metadataLines: [String]) -> String? {
        for metadataLine in metadataLines {
            let trimmed = metadataLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { continue }

            let body = trimmed.dropFirst().dropLast()
            guard let separator = body.firstIndex(of: ":") else { continue }
            let key = body[..<separator].trimmingCharacters(in: .whitespacesAndNewlines)
            guard key.caseInsensitiveCompare("la") == .orderedSame else { continue }

            let value = body[body.index(after: separator)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard LyricLanguageCodePolicy.canonicalIdentifier(value) != nil else { continue }
            return languageIdentity(value)
        }
        return nil
    }

    /// Unknown whole-lyric languages should still be attempted, but a confident
    /// match with the target language is a no-op and must not start Translation.
    public static func needsTranslation(
        detectedSourceLanguageCode: String?,
        targetLanguageCode: String
    ) -> Bool {
        guard let detectedSourceLanguageCode else { return true }
        return !representsSameTranslationLanguage(
            detectedSourceLanguageCode,
            targetLanguageCode
        )
    }

    /// Primuse does not advertise or construct an Apple Translation session
    /// for Persian. Persian lyrics may use only the separately authorized
    /// intelligent/custom-provider route; unknown source languages continue to
    /// rely on the SDK's local availability check.
    public static func permitsAppleSystemTranslation(
        sourceLanguageCode: String?,
        targetLanguageCode: String
    ) -> Bool {
        guard primaryLanguageCode(languageIdentity(targetLanguageCode)) != "fa" else {
            return false
        }
        guard let sourceLanguageCode else { return true }
        return primaryLanguageCode(languageIdentity(sourceLanguageCode)) != "fa"
    }

    /// `skippedSourceLanguageCodes` 是用户设的「不翻译的语言」:这些语言的行保持原文,
    /// 和已经是目标语言的行一样不进任何一组。没认出语言的行跟着整首的语言走,但整首的语言
    /// 要和这行的文字对得上(整首标成波斯语时,日文行不会跟着进波斯语那一组)。
    public static func groups(
        candidates: [LyricTranslationCandidate],
        targetLanguageCode: String,
        fallbackSourceLanguageCode: String? = nil,
        skippedSourceLanguageCodes: [String] = []
    ) -> [LyricTranslationGroup] {
        let targetIdentity = languageIdentity(targetLanguageCode)
        let fallbackSourceIdentity = fallbackSourceLanguageCode.map(languageIdentity)
        var orderedKeys: [String] = []
        var groupsByKey: [String: [LyricTranslationCandidate]] = [:]
        var sourceByKey: [String: String?] = [:]

        for candidate in candidates {
            let text = candidate.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            let normalizedSource = candidate.sourceLanguageCode.map(languageIdentity)
                ?? fallbackSourceIdentity.flatMap {
                    languageCodeMatchingScript(of: text, preferring: $0)
                }
            if let normalizedSource,
               representsSameTranslationLanguage(normalizedSource, targetIdentity)
                || isSkippedSourceLanguage(
                    normalizedSource,
                    skippedLanguageCodes: skippedSourceLanguageCodes
                ) {
                continue
            }

            let key = normalizedSource ?? "auto"
            if groupsByKey[key] == nil {
                orderedKeys.append(key)
                sourceByKey[key] = normalizedSource
            }
            groupsByKey[key, default: []].append(
                LyricTranslationCandidate(
                    id: candidate.id,
                    text: text,
                    sourceLanguageCode: normalizedSource
                )
            )
        }

        return orderedKeys.compactMap { key in
            guard let groupedCandidates = groupsByKey[key], !groupedCandidates.isEmpty else {
                return nil
            }
            return LyricTranslationGroup(
                id: key,
                sourceLanguageCode: sourceByKey[key] ?? nil,
                candidates: groupedCandidates
            )
        }
    }

    /// 诊断日志用的分组摘要:每组的源语言和行数,例如「ja 42, en 3, auto 1」,不含歌词原文。
    public static func diagnosticSummary(of groups: [LyricTranslationGroup]) -> String {
        guard !groups.isEmpty else { return "none" }
        return groups
            .map { "\($0.sourceLanguageCode ?? "auto") \($0.candidates.count)" }
            .joined(separator: ", ")
    }

    /// `sourceLanguageCode` 在不在「不翻译的语言」里。简繁中文分开设;只认出是中文、
    /// 认不出字形的行,设了任一种中文就算。
    public static func isSkippedSourceLanguage(
        _ sourceLanguageCode: String,
        skippedLanguageCodes: [String]
    ) -> Bool {
        let source = languageIdentity(sourceLanguageCode)
        return skippedLanguageCodes.contains { code in
            let skipped = languageIdentity(code)
            if representsSameTranslationLanguage(source, skipped) { return true }
            return (source == "zh" || skipped == "zh")
                && primaryLanguageCode(source) == "zh"
                && primaryLanguageCode(skipped) == "zh"
        }
    }

    /// Automatic playback may only use a known, already-installed language pair.
    /// A supported-but-not-installed pair and an unknown source language both
    /// require a separate, explicit user request before a Translation session is
    /// created, because either case may present system UI.
    public static func automaticSessionGroups(
        installed: [LyricTranslationGroup]
    ) -> [LyricTranslationGroup] {
        installed.filter { $0.sourceLanguageCode != nil }
    }

    /// An explicit user action may prepare one language pair at a time. Choosing
    /// only the largest group prevents one tap from cascading through multiple
    /// system download or source-language sheets.
    public static func explicitlyRequestedSessionGroup(
        preparationRequired: [LyricTranslationGroup]
    ) -> LyricTranslationGroup? {
        preparationRequired.max { lhs, rhs in
            lhs.candidates.count < rhs.candidates.count
        }
    }

    public static func languageIdentity(_ raw: String) -> String {
        let rawNormalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
        let normalized = LyricLanguageCodePolicy.canonicalIdentifier(raw) ?? rawNormalized
        let parts = normalized.split(separator: "-").map(String.init)
        guard let primary = parts.first?.lowercased(), !primary.isEmpty else {
            return normalized.lowercased()
        }

        let explicitScript = parts.dropFirst().first {
            $0.count == 4 && $0.unicodeScalars.allSatisfy(CharacterSet.letters.contains)
        }
        if primary == "zh" {
            if let explicitScript {
                let scriptLower = explicitScript.lowercased()
                if scriptLower != "hans", scriptLower != "hant", scriptLower != "hani" {
                    return "zh-\(explicitScript.prefix(1).uppercased())\(scriptLower.dropFirst())"
                }
            }
            let lower = rawNormalized.lowercased()
            if lower.contains("hant") || lower.contains("-tw")
                || lower.contains("-hk") || lower.contains("-mo") {
                return "zh-Hant"
            }
            if lower.contains("hans") || lower.contains("-cn")
                || lower.contains("-sg") {
                return "zh-Hans"
            }
            return "zh"
        }

        if let explicitScript {
            let script = explicitScript.prefix(1).uppercased() + explicitScript.dropFirst().lowercased()
            return "\(primary)-\(script)"
        }
        return primary
    }

    /// Translation equivalence is slightly broader than storage identity.
    /// Persian's ordinary Arabic script may be written explicitly as
    /// `fa-Arab`; it is the same translation language as `fa`. A Latin-script
    /// Persian transliteration remains distinct so it can still request a
    /// script conversion. Chinese script variants likewise remain distinct.
    public static func representsSameTranslationLanguage(
        _ lhs: String,
        _ rhs: String
    ) -> Bool {
        let left = languageIdentity(lhs)
        let right = languageIdentity(rhs)
        if left == right { return true }
        guard primaryLanguageCode(left) == "fa",
              primaryLanguageCode(right) == "fa" else {
            return false
        }
        func isOrdinaryPersianScript(_ identity: String) -> Bool {
            let parts = identity.lowercased().split(separator: "-")
            guard parts.count > 1 else { return true }
            return parts[1] == "arab"
        }
        return isOrdinaryPersianScript(left) && isOrdinaryPersianScript(right)
    }

    private struct PersianOrthographyEvidence {
        var arabicScriptLetterCount = 0
        var distinctiveLetterCount = 0
        var persianVariantLetterCount = 0
        var lexicalMarkerCount = 0
        var hasZeroWidthNonJoiner = false

        var isStrong: Bool {
            lexicalMarkerCount >= 2
                || distinctiveLetterCount >= 2
                || (distinctiveLetterCount >= 1 && lexicalMarkerCount >= 1)
                || (persianVariantLetterCount >= 2 && lexicalMarkerCount >= 1)
                || (hasZeroWidthNonJoiner && lexicalMarkerCount >= 1)
        }

        var supportsPersianFallback: Bool {
            lexicalMarkerCount >= 1
                || distinctiveLetterCount >= 1
                || persianVariantLetterCount >= 3
                || hasZeroWidthNonJoiner
        }

    }

    private static func persianOrthographyEvidence(
        in text: String
    ) -> PersianOrthographyEvidence {
        var evidence = PersianOrthographyEvidence()
        var normalized = ""

        for scalar in text.unicodeScalars {
            if CharacterSet.nonBaseCharacters.contains(scalar) { continue }

            switch scalar.value {
            case 0x067E, 0x0686, 0x0698, 0x06AF: // Peh, Tcheh, Jeh, Gaf
                evidence.distinctiveLetterCount += 1
            case 0x06A9, 0x06CC: // Keheh and Farsi Yeh
                evidence.persianVariantLetterCount += 1
            case 0x200C:
                evidence.hasZeroWidthNonJoiner = true
            default:
                break
            }

            if scalar.properties.isAlphabetic,
               isArabicScriptScalar(scalar.value) {
                evidence.arabicScriptLetterCount += 1
            }

            switch scalar.value {
            case 0x0643: // Arabic Kaf -> Keheh
                normalized.unicodeScalars.append(UnicodeScalar(0x06A9)!)
            case 0x0649, 0x064A: // Alef Maksura / Arabic Yeh -> Farsi Yeh
                normalized.unicodeScalars.append(UnicodeScalar(0x06CC)!)
            case 0x200C:
                normalized.append(" ")
            default:
                normalized.unicodeScalars.append(scalar)
            }
        }

        let tokens = normalized.components(separatedBy: CharacterSet.letters.inverted)
        evidence.lexicalMarkerCount = tokens.reduce(into: 0) { count, token in
            if persianLexicalMarkers.contains(token) { count += 1 }
        }
        return evidence
    }

    private static func isArabicScriptScalar(_ value: UInt32) -> Bool {
        switch value {
        case 0x0600...0x06FF,
             0x0750...0x077F,
             0x0870...0x089F,
             0x08A0...0x08FF,
             0xFB50...0xFDFF,
             0xFE70...0xFEFF:
            return true
        default:
            return false
        }
    }

    private static func primaryLanguageCode(_ identity: String) -> String {
        identity.split(separator: "-", maxSplits: 1).first.map(String.init) ?? identity
    }

    private static func isPersianArabicScript(_ identity: String?) -> Bool {
        guard let identity, primaryLanguageCode(identity) == "fa" else { return false }
        return !identity.lowercased().contains("-latn")
    }

    private enum LineScript: Hashable {
        case latin
        case han
        case japanese
        case hangul
        case arabic
        case hebrew
        case cyrillic
        case devanagari
        case thai
    }

    private static func hasDistinctScriptEvidence(
        text: String,
        languageCode: String,
        comparedWith otherLanguageCode: String
    ) -> Bool {
        guard let expectedScript = lineScript(for: languageCode),
              let otherScript = lineScript(for: otherLanguageCode),
              expectedScript != otherScript,
              // 日文本来就写汉字:日文歌里没有假名的行(「桜吹雪」)不算中文的证据,
              // 照整首按日文翻。反过来中文歌里带假名的行仍由假名认成日文。
              !(expectedScript == .han && otherScript == .japanese) else {
            return false
        }
        return textHasScriptEvidence(expectedScript, text: text)
    }

    private static func lineScript(for languageCode: String) -> LineScript? {
        let identity = languageIdentity(languageCode)
        let lowercasedIdentity = identity.lowercased()
        let subtags = lowercasedIdentity.split(separator: "-").map(String.init)
        if let explicitScript = subtags.dropFirst().first(where: { $0.count == 4 }) {
            switch explicitScript {
            case "latn": return .latin
            case "hans", "hant", "hani": return .han
            case "jpan", "kana", "hira": return .japanese
            case "kore", "hang": return .hangul
            case "arab": return .arabic
            case "hebr": return .hebrew
            case "cyrl": return .cyrillic
            case "deva": return .devanagari
            case "thai": return .thai
            default: break
            }
        }

        guard let primary = subtags.first else { return nil }
        switch primary {
        case "zh":
            return .han
        case "ja":
            return .japanese
        case "ko":
            return .hangul
        case "ar", "fa", "ps", "sd", "ug", "ur":
            return .arabic
        case "he", "yi":
            return .hebrew
        case "be", "bg", "kk", "ky", "mk", "mn", "ru", "sr", "uk":
            return .cyrillic
        case "hi", "mr", "ne", "sa":
            return .devanagari
        case "th":
            return .thai
        case "af", "az", "ca", "cs", "cy", "da", "de", "en", "es", "et",
             "eu", "fi", "fr", "ga", "gl", "hr", "hu", "id", "is", "it",
             "la", "lt", "lv", "ms", "nb", "nl", "nn", "no", "pl", "pt",
             "ro", "sk", "sl", "sq", "sv", "sw", "tl", "tr", "uz", "vi":
            return .latin
        default:
            return nil
        }
    }

    private static func textHasScriptEvidence(_ expected: LineScript, text: String) -> Bool {
        var totalAlphabeticCount = 0
        var counts: [LineScript: Int] = [:]
        var hanCount = 0
        var kanaCount = 0

        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            totalAlphabeticCount += 1
            guard let script = lineScript(for: scalar.value) else { continue }
            switch script {
            case .han:
                hanCount += 1
            case .japanese:
                kanaCount += 1
            default:
                counts[script, default: 0] += 1
            }
        }
        counts[.han] = hanCount
        counts[.japanese] = hanCount + kanaCount

        let expectedCount: Int
        if expected == .japanese {
            guard kanaCount > 0 else { return false }
            expectedCount = counts[.japanese, default: 0]
        } else {
            expectedCount = counts[expected, default: 0]
        }
        return expectedCount >= 2
            && totalAlphabeticCount > 0
            && Double(expectedCount) / Double(totalAlphabeticCount) >= 0.7
    }

    private static func lineScript(for value: UInt32) -> LineScript? {
        switch value {
        case 0x0041...0x005A, 0x0061...0x007A,
             0x00C0...0x024F, 0x1E00...0x1EFF,
             0xAB30...0xAB6F, 0xFF21...0xFF3A, 0xFF41...0xFF5A:
            return .latin
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,
             0x20000...0x3134F:
            return .han
        case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9D:
            return .japanese
        case 0x1100...0x11FF, 0x3130...0x318F, 0xA960...0xA97F,
             0xAC00...0xD7AF, 0xD7B0...0xD7FF:
            return .hangul
        case 0x0600...0x06FF, 0x0750...0x077F, 0x0870...0x089F,
             0x08A0...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF:
            return .arabic
        case 0x0590...0x05FF, 0xFB1D...0xFB4F:
            return .hebrew
        case 0x0400...0x052F, 0x2DE0...0x2DFF, 0xA640...0xA69F:
            return .cyrillic
        case 0x0900...0x097F, 0xA8E0...0xA8FF:
            return .devanagari
        case 0x0E00...0x0E7F:
            return .thai
        default:
            return nil
        }
    }

    private static func lineWritingDirectionMatchesDetectedLanguage(
        text: String,
        detectedLanguageCode: String,
        fallbackLanguageCode: String
    ) -> Bool {
        let detectedDirection = LyricWritingDirectionPolicy.resolve(
            languageTag: detectedLanguageCode
        )
        let fallbackDirection = LyricWritingDirectionPolicy.resolve(
            languageTag: fallbackLanguageCode
        )
        guard detectedDirection != .natural,
              fallbackDirection != .natural,
              detectedDirection != fallbackDirection else {
            return false
        }
        return LyricWritingDirectionPolicy.resolvePresentationDirection(for: text)
            == detectedDirection
    }
}

/// 繁体 ↔ 简体只是换字形，不是翻译：系统翻译不提供这种语言对，交给 AI 又
/// 白花一次请求。这里用 ICU 的字形转换在本机直接生成「译文」，转完与原文
/// 相同的行（两种字形写法一致）不需要译文。
public enum LyricChineseScriptConversionPolicy {
    public struct Result: Equatable, Sendable {
        public var conversions: [String: String]
        public var remainingGroups: [LyricTranslationGroup]
    }

    /// 目标是简体或繁体中文、源是另一种中文字形（或没标字形的中文）时返回
    /// 对应的 ICU 转换 ID；其余情况返回 nil。
    public static func transformID(
        sourceLanguageCode: String?,
        targetLanguageCode: String
    ) -> String? {
        guard let sourceLanguageCode else { return nil }
        let source = LyricTranslationGroupingPolicy.languageIdentity(sourceLanguageCode)
        let target = LyricTranslationGroupingPolicy.languageIdentity(targetLanguageCode)
        guard source != target, isChinese(source) else { return nil }
        switch target {
        case "zh-Hans": return "Hant-Hans"
        case "zh-Hant": return "Hans-Hant"
        default: return nil
        }
    }

    public static func convert(_ text: String, transformID: String) -> String? {
        text.applyingTransform(StringTransform(rawValue: transformID), reverse: false)
    }

    public static func apply(
        to groups: [LyricTranslationGroup],
        targetLanguageCode: String
    ) -> Result {
        var conversions: [String: String] = [:]
        var remaining: [LyricTranslationGroup] = []
        for group in groups {
            guard let transformID = transformID(
                sourceLanguageCode: group.sourceLanguageCode,
                targetLanguageCode: targetLanguageCode
            ) else {
                remaining.append(group)
                continue
            }
            for candidate in group.candidates {
                guard let converted = convert(candidate.text, transformID: transformID),
                      converted != candidate.text else { continue }
                conversions[candidate.id] = converted
            }
        }
        return Result(conversions: conversions, remainingGroups: remaining)
    }

    private static func isChinese(_ identity: String) -> Bool {
        let primary = identity.split(separator: "-").first.map { $0.lowercased() }
        return primary == "zh" || primary == "yue"
    }
}
