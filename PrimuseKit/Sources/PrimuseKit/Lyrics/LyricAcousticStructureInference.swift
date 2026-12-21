import Foundation

/// Infers TTML-equivalent structural and phonetic lyric attributes from `PrimuseLyricAligner` v2
/// multi-task outputs (`frame_probs`, `phoneme_probs`, `voice_features`) and lyric text so plain
/// line-level LRC or untimed lyrics gain:
/// 1. Cross-lingual articulatory-phoneme boundary refinement and explicit phrase-tail release times,
/// 2. Exact `line.endTimestamp` unlocking 4-second interlude breathing dots,
/// 3. Duet (`v1`/`v2` -> `.primary`/`.secondary`) and chorus (`v1000` -> `.group`) voice roles,
/// 4. Inline parenthetical backing-vocal splitting (`x-bg` -> `LyricLine.background`),
/// 5. Syllable-timed romanization projection (`x-roman` -> `romanizationSyllables`).
public enum LyricAcousticStructureInference {
    /// 8 universal cross-lingual articulatory-phoneme classes matching `primuse-lyric-aligner` v2.
    public enum ArticulatoryClass: Int, CaseIterable, Sendable {
        case blank = 0
        case plosiveAffricate = 1
        case fricativeAspirate = 2
        case nasalLiquid = 3
        case vowelHighFront = 4
        case vowelOpenLow = 5
        case vowelBackRound = 6
        case vowelMidCentral = 7
    }

    public static let phonemeClassCount: Int = 8
    public static let voiceFeatureDim: Int = 18
    public static let speakerEmbeddingDim: Int = 16
    public static let voiceFrameDuration: TimeInterval = 0.04

    /// Expected initial consonant class (optional) and nucleus vowel class for one lyric unit.
    public struct PhoneticSignature: Equatable, Sendable {
        public let onsetClass: ArticulatoryClass?
        public let nucleusClass: ArticulatoryClass

        public init(onsetClass: ArticulatoryClass?, nucleusClass: ArticulatoryClass) {
            self.onsetClass = onsetClass
            self.nucleusClass = nucleusClass
        }
    }

    // MARK: - Full-Overlay Structural & Phonetic Enrichment

    /// 单人署名时，同一歌手换音区不足以判成对唱。歌词自带的声部和角色前缀仍然有效。
    public static func allowsVoiceInference(for song: Song) -> Bool {
        song.effectiveArtistNames().count != 1
    }

    public static func enrich(
        overlay: WordLyricsTimingOverlay,
        lines: [LyricLine],
        windows: [KaraokeLineWindow],
        profile: VocalAcousticProfile,
        predictions: NeuralLyricAlignerFrontend.TrackPredictions?,
        infersVoices: Bool = true
    ) -> WordLyricsTimingOverlay {
        var result = overlay
        let windowByID = Dictionary(uniqueKeysWithValues: windows.map { ($0.lineID, $0) })
        var explicitVoices: [String: LyricVoice] = [:]

        for line in lines where line.isSynchronized {
            guard let window = windowByID[line.id] else { continue }
            var workingText = line.text

            // 0. Extract & strip explicit plain-LRC duet/chorus prefixes ("男：", "女：", "合唱：", "(男)", etc.)
            // so TranslationSession translates clean lyrics and NowPlaying renders native duet bubbles.
            if line.voice == .primary, let parsedVoice = parseExplicitVoicePrefix(in: workingText) {
                explicitVoices[line.id] = parsedVoice.voice
                workingText = parsedVoice.strippedText
                let strippedProbe = LyricLine(id: line.id, timestamp: window.start, text: workingText, isSynchronized: true)
                if let realigned = AudioWordTimingAligner.alignLine(strippedProbe, window: window, profile: profile)?.syllables,
                   !realigned.isEmpty {
                    result.leadTextByLineID[line.id] = workingText
                    result.syllablesByLineID[line.id] = realigned
                } else {
                    workingText = line.text
                }
            }

            // 1. Split inline trailing parenthetical backing vocals ("主唱 (和声)") via neural G2P `B-BG/I-BG` or punctuation.
            let g2pPrediction = PolyphonicG2PCoreMLPredictor.shared.predict(workingText)
            if (line.background?.isEmpty ?? true),
               let split = resolveBackingSplit(in: workingText, g2pPrediction: g2pPrediction),
               let splitResult = alignParentheticalBacking(
                   line: line,
                   leadText: split.lead,
                   backingText: split.backing,
                   window: window,
                   profile: profile,
                   predictions: predictions,
                   voiceOverride: explicitVoices[line.id]
               ) {
                result.leadTextByLineID[line.id] = split.lead
                result.syllablesByLineID[line.id] = splitResult.leadSyllables
                var backingLine = splitResult.backingLine
                if let manual = line.manualTranslation,
                   let transSplit = splitTrailingParenthetical(in: manual.text) {
                    result.leadTranslationByLineID[line.id] = transSplit.lead
                    backingLine.manualTranslation = LyricManualTranslation(
                        text: transSplit.backing,
                        languageCode: manual.languageCode,
                        source: manual.source
                    )
                }
                result.backgroundByLineID[line.id] = [backingLine]
                if let lastEnd = splitResult.leadSyllables.last?.end {
                    result.endTimeByLineID[line.id] = max(lastEnd, backingLine.endTime ?? lastEnd)
                }
                continue
            }

            guard var syllables = result.syllablesByLineID[line.id], !syllables.isEmpty else { continue }

            // 2. Refine internal legato syllable transitions & tail release using v2 phoneme + release heads
            // (passing neural polyphonic G2P romanization tokens when line lacks authored romanization).
            let effectiveRomanization = line.romanization ?? synthesizedNumberedPinyinHint(for: workingText, g2pPrediction: g2pPrediction)
            if let predictions {
                syllables = refineSyllables(
                    syllables,
                    romanization: effectiveRomanization,
                    window: window,
                    predictions: predictions
                )
                result.syllablesByLineID[line.id] = syllables
            }

            if line.endTime == nil, let lastEnd = syllables.last?.end, lastEnd > window.start + 0.12 {
                result.endTimeByLineID[line.id] = min(window.end, lastEnd)
            }
        }

        // 3. Infer duet (.primary / .secondary) and chorus (.group) voices when source lacks duet tags,
        // fusing explicit text speaker tags with neural 16-D singer embeddings.
        let hasSourceVoiceRoles = lines.contains { $0.voice != .primary }
        if !hasSourceVoiceRoles {
            var mergedVoices = explicitVoices
            if infersVoices, let predictions,
               let inferredVoices = inferVoices(
                   lines: lines,
                   syllablesByLineID: result.syllablesByLineID,
                   windowByID: windowByID,
                   predictions: predictions
               ) {
                for (id, v) in inferredVoices where mergedVoices[id] == nil {
                    mergedVoices[id] = v
                }
            }
            if !mergedVoices.isEmpty {
                result.voiceByLineID = mergedVoices
            }
        }

        return result
    }

    // MARK: - Phonetic Signature & Boundary Refinement

    public static func expectedSignature(for unitText: String, romanizationToken: String? = nil) -> PhoneticSignature {
        let probe = (romanizationToken?.isEmpty == false ? romanizationToken! : unitText)
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !probe.isEmpty else {
            return PhoneticSignature(onsetClass: nil, nucleusClass: .vowelMidCentral)
        }

        // Map Hiragana / Katakana directly to Japanese mora consonant + vowel classes.
        if let scalar = probe.unicodeScalars.first, (0x3040...0x30FF).contains(scalar.value) {
            return japaneseMoraSignature(scalar.value)
        }

        let letters = Array(probe.filter(\.isLetter))
        guard !letters.isEmpty else {
            return PhoneticSignature(onsetClass: nil, nucleusClass: .vowelMidCentral)
        }

        let onset: ArticulatoryClass?
        if letters.count >= 2 {
            let prefix2 = String(letters.prefix(2))
            switch prefix2 {
            case "zh", "ch", "tr", "dr", "ts", "dz":
                onset = .plosiveAffricate
            case "sh", "th", "ph", "kh", "gh":
                onset = .fricativeAspirate
            case "ng", "ny", "wh":
                onset = .nasalLiquid
            default:
                onset = singleConsonantClass(letters[0])
            }
        } else {
            onset = singleConsonantClass(letters[0])
        }

        let nucleus = vowelClass(in: String(letters))
        return PhoneticSignature(onsetClass: onset, nucleusClass: nucleus)
    }

    private static func singleConsonantClass(_ ch: Character) -> ArticulatoryClass? {
        switch ch {
        case "b", "p", "d", "t", "g", "k", "c", "q", "j", "z":
            return .plosiveAffricate
        case "f", "s", "x", "h", "v":
            return .fricativeAspirate
        case "m", "n", "l", "r", "w", "y":
            return .nasalLiquid
        default:
            return nil
        }
    }

    private static func vowelClass(in word: String) -> ArticulatoryClass {
        if word.contains("a") || word.contains("á") || word.contains("à") || word.contains("ä") {
            return .vowelOpenLow
        }
        if word.contains("i") || word.contains("y") || word.contains("ü") || word.contains("v") {
            return .vowelHighFront
        }
        if word.contains("u") || word.contains("o") || word.contains("ú") || word.contains("ó") {
            return .vowelBackRound
        }
        return .vowelMidCentral
    }

    private static func japaneseMoraSignature(_ code: UInt32) -> PhoneticSignature {
        let local = code >= 0x30A0 ? code - 0x30A0 : code - 0x3040
        let onset: ArticulatoryClass? = switch local {
        case 0x0B...0x14, 0x1F...0x29, 0x2F...0x3D: .plosiveAffricate
        case 0x15...0x1E, 0x2F...0x31: .fricativeAspirate
        case 0x2A...0x2E, 0x3E...0x4D: .nasalLiquid
        default: nil
        }
        let vowelIdx = Int(local) % 5
        let vowel: ArticulatoryClass = switch vowelIdx {
        case 1: .vowelOpenLow     // a
        case 2, 4: .vowelHighFront // i / e
        case 3, 0: .vowelBackRound // u / o
        default: .vowelMidCentral
        }
        return PhoneticSignature(onsetClass: onset, nucleusClass: vowel)
    }

    static func refineSyllables(
        _ syllables: [LyricSyllable],
        romanization: String?,
        window: KaraokeLineWindow,
        predictions: NeuralLyricAlignerFrontend.TrackPredictions
    ) -> [LyricSyllable] {
        guard !syllables.isEmpty, predictions.frameCount >= 3,
              predictions.vocalActivityProbabilities.count >= predictions.frameCount else { return syllables }
        var out = syllables
        let romTokens = romanizationTokens(romanization, matchingCount: syllables.count)
        let fd = max(0.005, predictions.frameDuration)
        let totalF = predictions.frameCount

        // 1. Refine internal syllable starts within +/-80 ms using 8-class phoneme transition flux + onset prob.
        if let ph = predictions.phonemeProbabilities, ph.count >= totalF * phonemeClassCount, out.count >= 2 {
            for i in 1..<out.count {
                let prevEndMin = out[i - 1].start + 0.055
                let nextStartMax = min(out[i].end - 0.02, (i + 1 < out.count ? out[i + 1].start : window.end) - 0.055)
                let baseStart = out[i].start
                let searchLo = max(prevEndMin, baseStart - 0.08)
                let searchHi = min(nextStartMax, baseStart + 0.08)
                guard searchHi > searchLo + 0.02 else { continue }

                let sig = expectedSignature(for: out[i].text, romanizationToken: romTokens?[i])
                let fLo = max(1, Int((searchLo / fd).rounded(.up)))
                let fHi = min(totalF - 2, Int((searchHi / fd).rounded(.down)))
                guard fLo <= fHi else { continue }
                var bestF = Int((baseStart / fd).rounded())
                var bestScore: Float = -1e9

                for f in fLo...fHi {
                    let pOnset = predictions.onsetProbabilities[f]
                    let base = f * phonemeClassCount
                    let prevBase = (f - 1) * phonemeClassCount
                    let targetOnsetProb = sig.onsetClass.map { ph[base + $0.rawValue] } ?? ph[base + sig.nucleusClass.rawValue]
                    let nucNextBase = min(totalF - 1, f + 3) * phonemeClassCount
                    let nucProb = ph[nucNextBase + sig.nucleusClass.rawValue]
                    var flux: Float = 0
                    for c in 1..<phonemeClassCount {
                        flux += max(0, ph[base + c] - ph[prevBase + c])
                    }
                    let distPenalty = Float(abs(Double(f) * fd - baseStart)) * 2.2
                    let score = 1.25 * pOnset + 0.65 * targetOnsetProb + 0.50 * nucProb + 0.45 * flux - distPenalty
                    if score > bestScore {
                        bestScore = score
                        bestF = f
                    }
                }
                let refinedStart = Double(bestF) * fd
                out[i].start = refinedStart
                if out[i - 1].end > refinedStart {
                    out[i - 1].end = max(out[i - 1].start + 0.02, refinedStart)
                }
            }
        }

        // 2. Refine each syllable's explicit release end using v2 `releaseProbabilities` peak when present.
        if let rel = predictions.releaseProbabilities, rel.count >= totalF {
            let handoverCap = window.sweepEnd
            for i in out.indices {
                let start = out[i].start
                let limit = min(out[i].end + 0.08, i + 1 < out.count ? out[i + 1].start : handoverCap)
                guard limit > start + 0.09 else { continue }
                let fLo = max(0, min(totalF - 1, Int(((start + 0.05) / fd).rounded())))
                let fHi = max(fLo, min(totalF - 1, Int((limit / fd).rounded())))
                var peakF = -1
                var peakP: Float = 0.32
                for f in fLo...fHi {
                    let p = rel[f]
                    guard p > peakP, f + 7 < totalF else { continue }
                    // 颤音或和声换气也会触发 release，只有随后主唱持续衰减才截短拖音。
                    let activity = predictions.vocalActivityProbabilities
                    let after = activity[(f + 2)...(f + 7)].reduce(0, +) / 6
                    let before = activity[max(0, f - 8)...f].max() ?? 0
                    guard after < 0.48, before - after > 0.16 else { continue }
                    peakP = p
                    peakF = f
                }
                if peakF >= 0 {
                    out[i].end = min(limit, max(start + 0.07, Double(peakF) * fd + 0.02))
                } else if i == out.count - 1 {
                    out[i].end = min(out[i].end, handoverCap)
                }
            }
        }

        // 搜索时保留标签前的起音，避免漏掉首字后把整句错排一位。显示时限制提前量，
        // 同时为紧接下一字的短音保留扫字时间。
        if !window.hasExplicitEnd, let first = out.first {
            out[0].start = max(first.start, min(window.sweepStart, first.end - 0.04))
        }
        return out
    }

    // MARK: - Duet (v1/v2) & Chorus (v1000) Speaker Clustering

    static func inferVoices(
        lines: [LyricLine],
        syllablesByLineID: [String: [LyricSyllable]],
        windowByID: [String: KaraokeLineWindow],
        predictions: NeuralLyricAlignerFrontend.TrackPredictions
    ) -> [String: LyricVoice]? {
        guard let vf = predictions.voiceFeatures, predictions.frameCount > 0,
              predictions.vocalActivityProbabilities.count >= predictions.frameCount else { return nil }
        let vfFrames = vf.count / voiceFeatureDim
        guard vfFrames >= 8 else { return nil }

        struct LineVoiceSample {
            let lineID: String
            let embedding: [Float]
            let coherence: Float
            let duetOverlap: Float
        }

        var samples: [LineVoiceSample] = []
        for line in lines where line.isSynchronized {
            guard let window = windowByID[line.id] else { continue }
            let start = syllablesByLineID[line.id]?.first?.start ?? window.start
            let end = syllablesByLineID[line.id]?.last?.end ?? window.end
            let f0 = max(0, min(vfFrames - 1, Int((start / voiceFrameDuration).rounded(.down))))
            let f1 = max(f0, min(vfFrames - 1, Int((end / voiceFrameDuration).rounded(.up))))
            guard f1 >= f0 else { continue }

            var embAcc = [Float](repeating: 0, count: speakerEmbeddingDim)
            var duetAcc: Float = 0
            var weightSum: Float = 0
            for vfIdx in f0...f1 {
                let audioF = min(predictions.frameCount - 1, vfIdx * 4 + 2)
                let w = predictions.vocalActivityProbabilities[audioF]
                guard w >= 0.30, !predictions.isBackingVocal(at: audioF) else { continue }
                let base = vfIdx * voiceFeatureDim
                for d in 0..<speakerEmbeddingDim {
                    embAcc[d] += vf[base + d] * w
                }
                duetAcc += vf[base + speakerEmbeddingDim] * w
                weightSum += w
            }
            guard weightSum >= 0.60 else { continue }
            let norm = sqrt(embAcc.reduce(Float(0)) { $0 + $1 * $1 })
            guard norm > 1e-4 else { continue }
            let unitEmb = embAcc.map { $0 / norm }
            samples.append(LineVoiceSample(
                lineID: line.id,
                embedding: unitEmb,
                coherence: norm / weightSum,
                duetOverlap: duetAcc / weightSum
            ))
        }

        guard samples.count >= 4 else { return nil }
        var assignments: [String: LyricVoice] = [:]

        // Tag high duet-overlap lines as chorus (.group / TTML v1000).
        let soloSamples = samples.filter { sample in
            if sample.duetOverlap >= 0.54 {
                assignments[sample.lineID] = .group
                return false
            }
            return true
        }

        guard soloSamples.count >= 4 else {
            return assignments.isEmpty ? nil : assignments
        }

        // Deterministic farthest-pair initialization + 12 iterations of spherical 2-Means.
        var c0 = soloSamples[0].embedding
        var farthestIdx = 1
        var minCos: Float = 2.0
        for (idx, s) in soloSamples.enumerated().dropFirst() {
            let cos = dot(c0, s.embedding)
            if cos < minCos {
                minCos = cos
                farthestIdx = idx
            }
        }
        var c1 = soloSamples[farthestIdx].embedding
        var labels = [Int](repeating: 0, count: soloSamples.count)

        for _ in 0..<12 {
            for (i, s) in soloSamples.enumerated() {
                labels[i] = dot(s.embedding, c0) >= dot(s.embedding, c1) ? 0 : 1
            }
            if let next0 = meanNormalized(soloSamples.enumerated().compactMap { labels[$0.offset] == 0 ? $0.element.embedding : nil }),
               let next1 = meanNormalized(soloSamples.enumerated().compactMap { labels[$0.offset] == 1 ? $0.element.embedding : nil }) {
                c0 = next0
                c1 = next1
            }
        }

        let count1 = labels.filter { $0 == 1 }.count
        let count0 = soloSamples.count - count1
        let minority = min(count0, count1)
        let interCos = dot(c0, c1)
        // Strict separation gate prevents solo songs (verse vs loud chorus) from false duet splitting.
        guard minority >= 2,
              Double(minority) / Double(soloSamples.count) >= 0.18,
              interCos <= 0.72 else {
            return assignments.isEmpty ? nil : assignments
        }

        // 逐行归一化会掩盖同一句里音色的起伏。把行向量的原长度乘回去，得到
        // 各帧与所属声部中心的平均相似度，避免把独唱的主歌和副歌排到两边。
        var similarity = [Float](repeating: 0, count: 2)
        for (sample, label) in zip(soloSamples, labels) {
            similarity[label] += sample.coherence * dot(sample.embedding, label == 0 ? c0 : c1)
        }
        let minimumSimilarity: Float = 0.85
        guard similarity[0] >= minimumSimilarity * Float(count0),
              similarity[1] >= minimumSimilarity * Float(count1) else {
            return assignments.isEmpty ? nil : assignments
        }

        // Earliest-appearing singer is `.primary` (v1), partner is `.secondary` (v2).
        let firstCluster = labels[0]
        for (i, s) in soloSamples.enumerated() {
            assignments[s.lineID] = (labels[i] == firstCluster) ? .primary : .secondary
        }
        return assignments
    }

    // MARK: - Explicit Duet Tag Parsing, Inline Parenthetical Backing Vocal (`x-bg`) Splitting & Romanization Projection

    /// Parses and strips common plain-LRC duet/chorus role prefixes (Simplified & Traditional Chinese + English,
    /// e.g. male/female/chorus prefixes) via Latin phonetic normalization without hard-coded UI strings.
    public static func parseExplicitVoicePrefix(in text: String) -> (voice: LyricVoice, strippedText: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        func normalizeSpeakerTag(_ rawTag: Substring) -> LyricVoice? {
            let clean = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean.count <= 10 else { return nil }
            let lower = clean.lowercased()
            let latin = (clean.applyingTransform(.mandarinToLatin, reverse: false) ?? lower)
                .applyingTransform(.stripCombiningMarks, reverse: false)?
                .lowercased()
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ") ?? lower

            switch latin {
            case "he", "he chang", "nan nu", "qi chang", "chorus", "all", "together", "duet":
                return .group
            case "nan", "nan sheng", "male", "m", "singer1", "v1":
                return .primary
            case "nu", "nv", "nu sheng", "nv sheng", "female", "f", "singer2", "v2":
                return .secondary
            default:
                return nil
            }
        }

        // 1. Bracketed prefix: "(M) ...", "[Chorus] ..."
        let bracketPairs: [(Character, Character)] = [("(", ")"), ("（", "）"), ("[", "]"), ("【", "】")]
        for (open, close) in bracketPairs where trimmed.first == open {
            let afterOpen = trimmed.index(after: trimmed.startIndex)
            if let closeIdx = trimmed[afterOpen...].firstIndex(of: close),
               trimmed.distance(from: afterOpen, to: closeIdx) <= 10,
               let voice = normalizeSpeakerTag(trimmed[afterOpen..<closeIdx]) {
                var rest = String(trimmed[trimmed.index(after: closeIdx)...]).trimmingCharacters(in: .whitespaces)
                if rest.first == ":" || rest.first == "：" {
                    rest.removeFirst()
                    rest = rest.trimmingCharacters(in: .whitespaces)
                }
                if !rest.isEmpty, rest.contains(where: { $0.isLetter || $0.isNumber }) {
                    return (voice, rest)
                }
            }
        }

        // 2. Colon-delimited prefix
        for sep: Character in ["：", ":"] {
            if let colonIdx = trimmed.firstIndex(of: sep),
               trimmed.distance(from: trimmed.startIndex, to: colonIdx) <= 8,
               let voice = normalizeSpeakerTag(trimmed[..<colonIdx]) {
                let rest = String(trimmed[trimmed.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty, rest.contains(where: { $0.isLetter || $0.isNumber }) {
                    return (voice, rest)
                }
            }
        }
        return nil
    }

    private static func resolveBackingSplit(
        in text: String,
        g2pPrediction: PolyphonicG2PCoreMLPredictor.LinePrediction?
    ) -> (lead: String, backing: String)? {
        if let parenSplit = splitTrailingParenthetical(in: text) {
            return parenSplit
        }
        if let range = g2pPrediction?.backingCharacterRange {
            return modelBackingSplit(in: text, range: range)
        }
        return nil
    }

    /// 多音字模型只学过普通话歌词：它标出的和声区间只在以汉字为主、没有假名和谚文的句子上采用，
    /// 切点不能落在拉丁字母单词中间，区间后面也不能再有唱词，否则整句原样保留，不切也不丢字
    /// （#617：西班牙语歌词被切成「Porque l」和「(a hipocresía no es pa)」，句尾的字没了）。
    static func modelBackingSplit(in text: String, range: Range<Int>) -> (lead: String, backing: String)? {
        let chars = Array(text)
        guard range.lowerBound > 0, range.upperBound <= chars.count, !range.isEmpty,
              isHanDominant(chars),
              !chars[range.upperBound...].contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        let before = chars[range.lowerBound - 1]
        let first = chars[range.lowerBound]
        if isNonHanWordCharacter(before), isNonHanWordCharacter(first) { return nil }

        let lead = String(chars[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
        let bgRaw = String(chars[range.lowerBound...]).trimmingCharacters(in: .whitespaces)
        guard lead.contains(where: { $0.isLetter || $0.isNumber }),
              bgRaw.contains(where: { $0.isLetter || $0.isNumber }),
              bgRaw.count <= 32 else { return nil }
        let wrapped = (bgRaw.first == "(" || bgRaw.first == "（") ? bgRaw : "(\(bgRaw))"
        return (lead, wrapped)
    }

    /// 汉字个数不少于其他文字的词数，并且没有假名和谚文。
    private static func isHanDominant(_ chars: [Character]) -> Bool {
        var hanCount = 0
        var otherWordCount = 0
        var inOtherWord = false
        for ch in chars {
            if isHanIdeograph(ch) {
                hanCount += 1
                inOtherWord = false
            } else if WordTimingUnitSplitter.isIdeographicUnit(ch) {
                return false
            } else if ch.isLetter || ch.isNumber {
                if !inOtherWord { otherWordCount += 1 }
                inOtherWord = true
            } else {
                inOtherWord = false
            }
        }
        return hanCount > 0 && hanCount >= otherWordCount
    }

    private static func isNonHanWordCharacter(_ ch: Character) -> Bool {
        (ch.isLetter || ch.isNumber) && !WordTimingUnitSplitter.isIdeographicUnit(ch)
    }

    private static func isHanIdeograph(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }

    private static func synthesizedNumberedPinyinHint(
        for text: String,
        g2pPrediction: PolyphonicG2PCoreMLPredictor.LinePrediction?
    ) -> String? {
        guard let g2pPrediction, !g2pPrediction.numberedReadings.isEmpty else { return nil }
        let chars = Array(text)
        var tokens: [String] = []
        for (i, ch) in chars.enumerated() {
            if let override = g2pPrediction.numberedReadings[i] {
                tokens.append(override)
            } else if let s = String(ch).applyingTransform(.mandarinToLatin, reverse: false)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !s.isEmpty, s != String(ch) {
                tokens.append(s)
            }
        }
        return tokens.isEmpty ? nil : tokens.joined(separator: " ")
    }

    public static func splitTrailingParenthetical(in text: String) -> (lead: String, backing: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pairs: [(Character, Character)] = [("(", ")"), ("（", "）")]
        for (open, close) in pairs where trimmed.last == close {
            guard let openIdx = trimmed.lastIndex(of: open), openIdx > trimmed.startIndex else { continue }
            let lead = String(trimmed[..<openIdx]).trimmingCharacters(in: .whitespaces)
            let inner = String(trimmed[trimmed.index(after: openIdx)..<trimmed.index(before: trimmed.endIndex)])
                .trimmingCharacters(in: .whitespaces)
            guard !lead.isEmpty, !inner.isEmpty,
                  lead.contains(where: { $0.isLetter || $0.isNumber }),
                  inner.contains(where: { $0.isLetter || $0.isNumber }),
                  inner.count <= 32 else { continue }
            return (lead, "\(open)\(inner)\(close)")
        }
        return nil
    }

    private static func alignParentheticalBacking(
        line: LyricLine,
        leadText: String,
        backingText: String,
        window: KaraokeLineWindow,
        profile: VocalAcousticProfile,
        predictions: NeuralLyricAlignerFrontend.TrackPredictions?,
        voiceOverride: LyricVoice? = nil
    ) -> (leadSyllables: [LyricSyllable], backingLine: LyricLine)? {
        let span = window.end - window.start
        guard span >= 1.10 else { return nil }

        let leadWeight = max(1.0, WordTimingUnitSplitter.units(of: leadText).reduce(0.0) { $0 + $1.syllableWeight })
        let bgWeight = max(1.0, WordTimingUnitSplitter.units(of: backingText).reduce(0.0) { $0 + $1.syllableWeight })
        var splitRatio = max(0.38, min(0.78, leadWeight / (leadWeight + bgWeight)))

        // Shift split point toward actual acoustic backing-vocal onset when v2 `voiceFeatures` reports `bgProb`.
        if let predictions, let vf = predictions.voiceFeatures {
            let vfFrames = vf.count / voiceFeatureDim
            let f0 = max(0, min(vfFrames - 1, Int(((window.start + span * 0.30) / voiceFrameDuration).rounded())))
            let f1 = max(f0, min(vfFrames - 1, Int((window.end / voiceFrameDuration).rounded())))
            if f1 > f0 {
                // 跟随第一段持续伴唱的起点，避免把最响的尾字当成首字。
                for f in f0..<f1 where predictions.isBackingVocal(at: f * 4) {
                    let audioFrame = f * 4
                    guard audioFrame < predictions.vocalActivityProbabilities.count,
                          predictions.vocalActivityProbabilities[audioFrame] >= 0.30 else { continue }
                    let start = Double(f) * voiceFrameDuration
                    splitRatio = max(0.32, min(0.82, (start - window.start) / span))
                    break
                }
            }
        }

        let splitTime = window.start + span * splitRatio
        let leadWindow = KaraokeLineWindow(
            lineIndex: window.lineIndex,
            lineID: line.id,
            voice: line.voice,
            start: window.start,
            end: max(window.start + 0.35, splitTime + 0.08),
            hasExplicitEnd: true
        )
        let bgStart = max(window.start + 0.25, splitTime - 0.04)
        let bgWindow = KaraokeLineWindow(
            lineIndex: window.lineIndex,
            lineID: "\(line.id)-bg",
            voice: line.voice,
            start: bgStart,
            end: window.end,
            hasExplicitEnd: window.hasExplicitEnd
        )

        let leadProbe = LyricLine(id: line.id, timestamp: window.start, text: leadText, isSynchronized: true)
        let bgProbe = LyricLine(id: "\(line.id)-bg", timestamp: bgStart, text: backingText, isSynchronized: true)
        guard var leadSyls = AudioWordTimingAligner.alignLine(leadProbe, window: leadWindow, profile: profile)?.syllables,
              var bgSyls = AudioWordTimingAligner.alignLine(bgProbe, window: bgWindow, profile: profile)?.syllables,
              !leadSyls.isEmpty, !bgSyls.isEmpty else {
            return nil
        }

        if let predictions {
            leadSyls = refineSyllables(leadSyls, romanization: nil, window: leadWindow, predictions: predictions)
            bgSyls = refineSyllables(bgSyls, romanization: nil, window: bgWindow, predictions: predictions)
        }
        let bgEnd = bgSyls.last?.end ?? window.end
        let effectiveVoice = voiceOverride ?? line.voice
        var bgLine = LyricLine(
            id: "\(line.id)-bg",
            timestamp: bgSyls.first?.start ?? bgStart,
            text: backingText,
            isSynchronized: true,
            syllables: bgSyls,
            endTimestamp: bgEnd,
            voice: effectiveVoice
        )
        bgLine.isBackingVocal = true
        return (leadSyls, bgLine)
    }

    /// Projects whitespace-separated OR `PinyinWordAssembler` tone-joined romanization syllables
    /// onto aligned primary `syllables` when counts match, producing TTML `x-roman` word-by-word sweep.
    public static func projectRomanizationSyllables(
        romanization: String?,
        onto syllables: [LyricSyllable]
    ) -> [LyricSyllable]? {
        guard !syllables.isEmpty,
              let tokens = romanizationTokens(romanization, matchingCount: syllables.count) else {
            return nil
        }
        return tokens.enumerated().map { index, tok in
            let suffix = index + 1 < tokens.count ? " " : ""
            let s = syllables[index]
            return LyricSyllable(text: tok + suffix, start: s.start, end: s.end, endTiming: s.endTiming)
        }
    }

    private static func romanizationTokens(_ romanization: String?, matchingCount count: Int) -> [String]? {
        guard let romanization else { return nil }
        let wsTokens = romanization
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { !$0.isEmpty }
        if wsTokens.count == count {
            return wsTokens
        }
        // Fallback: segment joined tone-marked Mandarin Pinyin words (e.g. "lèiliú chéngháng" -> 4 syllables).
        var segmented: [String] = []
        for word in wsTokens {
            segmented.append(contentsOf: splitJoinedToneMarkedPinyin(word))
        }
        return segmented.count == count ? segmented : nil
    }

    /// Splits a `PinyinWordAssembler`-joined tone-marked word (`"lèiliú"`, `"tiān'ānmén"`, `"shàonián"`, `"kānguǎn"`)
    /// back into individual Mandarin syllables using exact Hanyu Pinyin onset + rime phonotactics.
    public static func splitJoinedToneMarkedPinyin(_ word: String) -> [String] {
        let apostropheParts = word.split(separator: "'", omittingEmptySubsequences: true).map(String.init)
        if apostropheParts.count > 1 {
            return apostropheParts.flatMap { splitJoinedToneMarkedPinyin($0) }
        }
        let toneBaseMap: [Character: Character] = [
            "ā": "a", "á": "a", "ǎ": "a", "à": "a",
            "ē": "e", "é": "e", "ě": "e", "è": "e",
            "ī": "i", "í": "i", "ǐ": "i", "ì": "i",
            "ō": "o", "ó": "o", "ǒ": "o", "ò": "o",
            "ū": "u", "ú": "u", "ǔ": "u", "ù": "u",
            "ǖ": "ü", "ǘ": "ü", "ǚ": "ü", "ǜ": "ü",
        ]
        let validOnsets: [String] = [
            "zh", "ch", "sh",
            "b", "p", "m", "f", "d", "t", "n", "l",
            "g", "k", "h", "j", "q", "x", "r", "z", "c", "s", "y", "w", "",
        ]
        let validRimes: Set<String> = [
            "a", "o", "e", "i", "u", "ü", "v",
            "ai", "ei", "ui", "ao", "ou", "iu", "ie", "ue", "üe", "ve", "er",
            "an", "en", "in", "un", "ün", "vn",
            "ang", "eng", "ing", "ong",
            "ia", "iao", "ian", "iang", "iong",
            "ua", "uo", "uai", "uan", "uang", "üan", "van",
            "ar", "or", "ir", "ur", "air", "eir", "aor", "our", "anr", "enr", "angr", "engr",
        ]
        // Vowel-initial standalone syllables in standard Pinyin only begin with a/o/e (i/u/ü take y/w).
        let validZeroOnsetRimes: Set<String> = [
            "a", "o", "e", "ai", "ei", "ao", "ou", "er", "an", "en", "ang", "eng",
        ]

        func isValidPinyinSyllable(_ plain: String) -> Bool {
            guard !plain.isEmpty else { return false }
            for onset in validOnsets {
                if onset.isEmpty {
                    if validZeroOnsetRimes.contains(plain) { return true }
                } else if plain.hasPrefix(onset) {
                    let rime = String(plain.dropFirst(onset.count))
                    if validRimes.contains(rime) { return true }
                }
            }
            return false
        }

        let chars = Array(word)
        let plainChars: [Character] = chars.map { ch in
            let lower = ch.lowercased().first ?? ch
            return toneBaseMap[lower] ?? lower
        }
        let tonedIndices = chars.indices.filter { toneBaseMap[chars[$0].lowercased().first ?? chars[$0]] != nil }
        guard !tonedIndices.isEmpty else { return [word] }

        func splitTrailingNeutralSyllables(_ segChars: ArraySlice<Character>, _ segPlain: ArraySlice<Character>) -> [String] {
            let cArr = Array(segChars)
            let pArr = Array(segPlain)
            let fullPlain = String(pArr)
            if isValidPinyinSyllable(fullPlain) {
                return [String(cArr)]
            }
            let firstTone = cArr.firstIndex(where: { toneBaseMap[$0.lowercased().first ?? $0] != nil }) ?? 0
            if firstTone + 1 < cArr.count {
                for cut in stride(from: cArr.count - 1, through: firstTone + 1, by: -1) {
                    let rightHasTone = cArr[cut..<cArr.count].contains {
                        toneBaseMap[$0.lowercased().first ?? $0] != nil
                    }
                    if rightHasTone { continue }
                    let leftPlain = String(pArr[0..<cut])
                    let rightPlain = String(pArr[cut..<cArr.count])
                    if isValidPinyinSyllable(leftPlain) && isValidPinyinSyllable(rightPlain) {
                        return [String(cArr[0..<cut]), String(cArr[cut..<cArr.count])]
                    }
                }
            }
            return [String(cArr)]
        }

        var pieces: [String] = []
        var start = 0
        if tonedIndices.count > 1 {
            for k in 0..<(tonedIndices.count - 1) {
                let currTone = tonedIndices[k]
                let nextTone = tonedIndices[k + 1]
                let afterNextBound = (k + 2 < tonedIndices.count) ? tonedIndices[k + 2] : chars.count

                var chosenCut = currTone + 1
                var bestScore = -1
                if currTone + 1 <= nextTone {
                    for cut in (currTone + 1)...nextTone {
                        let leftPlain = String(plainChars[start..<cut])
                        let leftPlusNeutral = splitTrailingNeutralSyllables(chars[start..<cut], plainChars[start..<cut])
                        guard isValidPinyinSyllable(leftPlain) || leftPlusNeutral.count == 2 else { continue }
                        var rightHasValidContinuation = false
                        for nextEnd in (nextTone + 1)...afterNextBound {
                            let rightPlain = String(plainChars[cut..<nextEnd])
                            if isValidPinyinSyllable(rightPlain) {
                                rightHasValidContinuation = true
                                break
                            }
                        }
                        let validDirectBonus = isValidPinyinSyllable(leftPlain) ? 20 : 0
                        let score = (rightHasValidContinuation ? 100 : 10) + validDirectBonus + (cut - currTone)
                        if score > bestScore {
                            bestScore = score
                            chosenCut = cut
                        }
                    }
                }
                if chosenCut > start && chosenCut <= nextTone {
                    pieces.append(contentsOf: splitTrailingNeutralSyllables(chars[start..<chosenCut], plainChars[start..<chosenCut]))
                    start = chosenCut
                }
            }
        }
        if start < chars.count {
            pieces.append(contentsOf: splitTrailingNeutralSyllables(chars[start..<chars.count], plainChars[start..<chars.count]))
        }
        return pieces
    }

    /// Toneless ASCII Pinyin skeletons of genuine Mandarin heteronymic homograph compounds
    /// (multi-character words whose identical surface spelling carries two distinct dictionary readings
    /// depending on sentence semantics, e.g. `tonghang`/`tongxing`, `chengxing`/`chenghang`).
    private static let heteronymicCompoundSkeletons: Set<String> = [
        "tonghang", "tongxing",
        "chengxing", "chenghang",
        "yihang", "yixing",
        "danhang", "danxing",
        "chaoyang", "zhaoyang",
        "zhongchuang", "chongchuang",
        "shuizhe", "shuizhao", "zhaohuo", "suode",
        "dayi", "daifu",
        "didao", "pianyi", "bianyi",
        "jingshen", "jieguo",
        "chufen", "heji", "daying", "maimai",
        "aihao", "haoke", "haoxue",
        "kanshou", "zhuanji", "chuanji",
        "dangong", "tangong",
        "xiangfu", "jiangfu",
        "piaobai", "xiangsheng", "shuluo",
        "kongbai", "jizai",
    ]

    /// Returns `true` when sentence-level neural G2P should be allowed to override the system
    /// word tokenizer's reading: always for uncompounded single-character tokens (`characterCount <= 1`),
    /// and for multi-character words only when they are genuine heteronymic homographs.
    public static func shouldAllowContextualPinyinOverride(
        characterCount: Int,
        baseSyllables: [String]
    ) -> Bool {
        if characterCount <= 1 { return true }
        let skeleton = baseSyllables
            .joined()
            .replacingOccurrences(of: "ü", with: "v")
            .replacingOccurrences(of: "ǖ", with: "v")
            .replacingOccurrences(of: "ǘ", with: "v")
            .replacingOccurrences(of: "ǚ", with: "v")
            .replacingOccurrences(of: "ǜ", with: "v")
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .filter { $0.isASCII && $0.isLetter }
        return heteronymicCompoundSkeletons.contains(skeleton)
    }

    @inline(__always)
    private static func dot(_ a: [Float], _ b: [Float]) -> Float {
        var s: Float = 0
        for i in 0..<min(a.count, b.count) { s += a[i] * b[i] }
        return s
    }

    private static func meanNormalized(_ vectors: [[Float]]) -> [Float]? {
        guard let first = vectors.first else { return nil }
        var acc = [Float](repeating: 0, count: first.count)
        for v in vectors {
            for i in 0..<acc.count { acc[i] += v[i] }
        }
        let norm = sqrt(acc.reduce(Float(0)) { $0 + $1 * $1 })
        guard norm > 1e-5 else { return nil }
        return acc.map { $0 / norm }
    }
}
