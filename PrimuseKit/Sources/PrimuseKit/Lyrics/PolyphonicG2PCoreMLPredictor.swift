import CoreML
import Foundation

/// On-device Core ML sequence-labeling runner for `PrimusePolyphonicG2P`
/// (`token_ids [1, 128] (Int32) -> tag_logits [1, 128, C]`), providing context-aware
/// Mandarin singing polyphonic disambiguation (`R-<pinyin>`) and inline backing-vocal
/// span detection (`B-BG` / `I-BG`) without requiring `.ttml` lyrics.
public final class PolyphonicG2PCoreMLPredictor: @unchecked Sendable {
    public struct Vocabulary: Codable, Equatable, Sendable {
        public let vocab: [String: Int]
        public let tags: [String]
        public let maxLength: Int

        public init(vocab: [String: Int], tags: [String], maxLength: Int = 128) {
            self.vocab = vocab
            self.tags = tags
            self.maxLength = maxLength
        }
    }

    public struct LocatedModel: Equatable, Sendable {
        public let modelURL: URL
        public let vocabularyURL: URL

        public init(modelURL: URL, vocabularyURL: URL) {
            self.modelURL = modelURL
            self.vocabularyURL = vocabularyURL
        }
    }

    public struct LinePrediction: Equatable, Sendable {
        /// Tone-marked Hanyu Pinyin override keyed by character index (`0..<characters.count`), e.g. `zhǎng` vs `cháng`.
        public let toneMarkedReadings: [Int: String]
        /// Tone-numbered Pinyin override keyed by character index, e.g. `zhang3` vs `chang2`.
        public let numberedReadings: [Int: String]
        /// Character-index range tagged `B-BG` / `I-BG` when the model detects a trailing backing vocal span.
        public let backingCharacterRange: Range<Int>?

        public init(
            toneMarkedReadings: [Int: String],
            numberedReadings: [Int: String],
            backingCharacterRange: Range<Int>?
        ) {
            self.toneMarkedReadings = toneMarkedReadings
            self.numberedReadings = numberedReadings
            self.backingCharacterRange = backingCharacterRange
        }
    }

    public static let shared = PolyphonicG2PCoreMLPredictor()

    private let lock = NSLock()
    private var loadedLocation: LocatedModel?
    private var loadedModel: MLModel?
    private var loadedVocabulary: Vocabulary?
    private var attemptedDefaultDiscovery = false

    public init() {}

    /// Initializes a predictor bound directly to a specific `.mlpackage` / `.mlmodelc` and `vocab.json`.
    public convenience init(location: LocatedModel) throws {
        self.init()
        try load(from: location)
    }

    public var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        ensureDefaultLoadedLocked()
        return loadedModel != nil && loadedVocabulary != nil
    }

    public func reload(from location: LocatedModel? = nil) throws {
        if let location {
            try load(from: location)
        } else {
            lock.lock()
            attemptedDefaultDiscovery = false
            loadedModel = nil
            loadedVocabulary = nil
            loadedLocation = nil
            ensureDefaultLoadedLocked()
            lock.unlock()
        }
    }

    /// Predicts contextual polyphonic Pinyin overrides and backing-vocal spans for a single lyric line.
    public func predict(_ text: String) -> LinePrediction? {
        guard !text.isEmpty else { return nil }
        let model: MLModel
        let vocabulary: Vocabulary

        lock.lock()
        ensureDefaultLoadedLocked()
        guard let m = loadedModel, let v = loadedVocabulary else {
            lock.unlock()
            return nil
        }
        model = m
        vocabulary = v
        lock.unlock()

        let chars = Array(text)
        let maxLen = max(1, vocabulary.maxLength)
        let evalCount = min(chars.count, maxLen)
        guard evalCount > 0 else { return nil }

        let padID = Int32(vocabulary.vocab["<pad>"] ?? 0)
        let unkID = Int32(vocabulary.vocab["<unk>"] ?? 1)

        guard let tokenArray = try? MLMultiArray(shape: [1, NSNumber(value: maxLen)], dataType: .int32) else {
            return nil
        }
        let tokenPtr = tokenArray.dataPointer.assumingMemoryBound(to: Int32.self)
        let tokenStride = tokenArray.strides.last?.intValue ?? 1
        for i in 0..<maxLen {
            let id: Int32
            if i < evalCount {
                id = Int32(vocabulary.vocab[String(chars[i])] ?? Int(unkID))
            } else {
                id = padID
            }
            tokenPtr[i * tokenStride] = id
        }

        let tagIDs: [Int]
        lock.lock()
        let output = try? model.prediction(
            from: MLDictionaryFeatureProvider(dictionary: ["token_ids": MLFeatureValue(multiArray: tokenArray)])
        )
        lock.unlock()

        guard let logits = output?.featureValue(for: "tag_logits")?.multiArrayValue else {
            return nil
        }
        tagIDs = Self.argmaxTagIDs(
            from: logits,
            length: evalCount,
            tagCount: vocabulary.tags.count,
            tags: vocabulary.tags
        )
        guard tagIDs.count == evalCount else { return nil }

        var toneMarked: [Int: String] = [:]
        var numbered: [Int: String] = [:]
        var bgStart: Int?
        var bgEnd: Int?

        for (idx, tagID) in tagIDs.enumerated() where tagID >= 0 && tagID < vocabulary.tags.count {
            let tag = vocabulary.tags[tagID]
            if tag.hasPrefix("R-") {
                let raw = String(tag.dropFirst(2))
                numbered[idx] = raw
                toneMarked[idx] = Self.numberedPinyinToToneMarked(raw)
            } else if tag == "B-BG" {
                if bgStart == nil { bgStart = idx }
                bgEnd = idx + 1
            } else if tag == "I-BG" {
                if bgStart == nil { bgStart = idx }
                bgEnd = idx + 1
            }
        }

        var bgRange: Range<Int>?
        if let s = bgStart, let e = bgEnd, s > 0, e > s {
            bgRange = s..<e
        }

        return LinePrediction(
            toneMarkedReadings: toneMarked,
            numberedReadings: numbered,
            backingCharacterRange: bgRange
        )
    }

    // MARK: - Model Discovery & Loading

    public static func locateDefault() -> LocatedModel? {
        let fm = FileManager.default
        var candidateDirs: [URL] = []

        if let envDir = ProcessInfo.processInfo.environment["PRIMUSE_POLYPHONIC_G2P_DIR"], !envDir.isEmpty {
            candidateDirs.append(URL(fileURLWithPath: envDir, isDirectory: true))
        }
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            candidateDirs.append(appSupport.appendingPathComponent("Primuse/Models/PrimusePolyphonicG2P", isDirectory: true))
            candidateDirs.append(appSupport.appendingPathComponent("Models/PrimusePolyphonicG2P", isDirectory: true))
        }
        if let resourceURL = Bundle.main.resourceURL {
            candidateDirs.append(resourceURL.appendingPathComponent("PrimusePolyphonicG2P", isDirectory: true))
            candidateDirs.append(resourceURL)
        }

        for dir in candidateDirs {
            let modelCandidates = [
                dir.appendingPathComponent("PrimusePolyphonicG2P.mlmodelc"),
                dir.appendingPathComponent("PrimusePolyphonicG2P.mlpackage"),
            ]
            let vocabCandidates = [
                dir.appendingPathComponent("PrimusePolyphonicG2P.vocab.json"),
                dir.appendingPathComponent("vocab.json"),
            ]
            if let modelURL = modelCandidates.first(where: { fm.fileExists(atPath: $0.path) }),
               let vocabURL = vocabCandidates.first(where: { fm.fileExists(atPath: $0.path) }) {
                return LocatedModel(modelURL: modelURL, vocabularyURL: vocabURL)
            }
        }
        return nil
    }

    private func ensureDefaultLoadedLocked() {
        guard loadedModel == nil, !attemptedDefaultDiscovery else { return }
        attemptedDefaultDiscovery = true
        guard let located = Self.locateDefault() else { return }
        try? loadLocked(from: located)
    }

    private func load(from location: LocatedModel) throws {
        lock.lock()
        defer { lock.unlock() }
        try loadLocked(from: location)
    }

    private func loadLocked(from location: LocatedModel) throws {
        let vocabData = try Data(contentsOf: location.vocabularyURL)
        let vocabulary = try JSONDecoder().decode(Vocabulary.self, from: vocabData)
        let compiledURL = location.modelURL.pathExtension == "mlmodelc"
            ? location.modelURL
            : try MLModel.compileModel(at: location.modelURL)

        let config = MLModelConfiguration()
        #if os(tvOS)
        config.computeUnits = .cpuOnly
        #else
        config.computeUnits = .cpuAndNeuralEngine
        #endif
        let model: MLModel
        if let preferred = try? MLModel(contentsOf: compiledURL, configuration: config) {
            model = preferred
        } else {
            let fallback = MLModelConfiguration()
            fallback.computeUnits = .cpuOnly
            model = try MLModel(contentsOf: compiledURL, configuration: fallback)
        }
        loadedLocation = location
        loadedVocabulary = vocabulary
        loadedModel = model
    }

    // MARK: - Logit Decoding & Standard Hanyu Pinyin Tone Conversion

    /// Minimum logit margin (`top1 - top2`, ~90% binary softmax confidence) required for an `R-*`
    /// polyphonic tag to override system word-level tokenization; uncertain OOD tokens fall back to `0` (`O`).
    private static let minReadingOverrideLogitMargin: Float = 2.2

    private static func argmaxTagIDs(
        from array: MLMultiArray,
        length: Int,
        tagCount: Int,
        tags: [String]
    ) -> [Int] {
        let dims = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        guard dims.count == 3, dims[1] >= length, dims[2] >= tagCount, tagCount > 0 else { return [] }
        let s1 = strides[1]
        let s2 = strides[2]
        var result = [Int](repeating: 0, count: length)

        if array.dataType == .float32 {
            let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
            for t in 0..<length {
                let rowBase = t * s1
                var bestC = 0
                var bestVal = ptr[rowBase]
                var secondVal = -Float.greatestFiniteMagnitude
                for c in 1..<tagCount {
                    let v = ptr[rowBase + c * s2]
                    if v > bestVal {
                        secondVal = bestVal
                        bestVal = v
                        bestC = c
                    } else if v > secondVal {
                        secondVal = v
                    }
                }
                if bestC < tags.count, tags[bestC].hasPrefix("R-"), (bestVal - secondVal) < minReadingOverrideLogitMargin {
                    result[t] = 0
                } else {
                    result[t] = bestC
                }
            }
        } else {
            for t in 0..<length {
                let rowBase = t * s1
                var bestC = 0
                var bestVal = array[rowBase].floatValue
                var secondVal = -Float.greatestFiniteMagnitude
                for c in 1..<tagCount {
                    let v = array[rowBase + c * s2].floatValue
                    if v > bestVal {
                        secondVal = bestVal
                        bestVal = v
                        bestC = c
                    } else if v > secondVal {
                        secondVal = v
                    }
                }
                if bestC < tags.count, tags[bestC].hasPrefix("R-"), (bestVal - secondVal) < minReadingOverrideLogitMargin {
                    result[t] = 0
                } else {
                    result[t] = bestC
                }
            }
        }
        return result
    }

    /// Converts tone-numbered Pinyin (`"zhang3"`, `"chang2"`, `"yue4"`, `"zhe5"`) into standard
    /// Unicode tone-marked Pinyin (`"zhǎng"`, `"cháng"`, `"yuè"`, `"zhe"`) compatible with `PinyinWordAssembler`.
    public static func numberedPinyinToToneMarked(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned.hasPrefix("r-") {
            cleaned.removeFirst(2)
        }
        cleaned = cleaned.replacingOccurrences(of: "v", with: "ü")
        guard let last = cleaned.last else { return cleaned }
        let tone: Int
        if let digit = last.wholeNumberValue, (1...5).contains(digit) {
            tone = digit
            cleaned.removeLast()
        } else {
            return cleaned
        }
        guard (1...4).contains(tone) else { return cleaned }

        let toneTable: [Character: [Character]] = [
            "a": ["ā", "á", "ǎ", "à"],
            "e": ["ē", "é", "ě", "è"],
            "i": ["ī", "í", "ǐ", "ì"],
            "o": ["ō", "ó", "ǒ", "ò"],
            "u": ["ū", "ú", "ǔ", "ù"],
            "ü": ["ǖ", "ǘ", "ǚ", "ǜ"],
        ]

        var chars = Array(cleaned)
        let targetIndex: Int?
        if let aIdx = chars.firstIndex(of: "a") {
            targetIndex = aIdx
        } else if let eIdx = chars.firstIndex(of: "e") {
            targetIndex = eIdx
        } else if let ouIdx = cleaned.range(of: "ou").map({ cleaned.distance(from: cleaned.startIndex, to: $0.lowerBound) }) {
            targetIndex = ouIdx
        } else {
            targetIndex = chars.lastIndex(where: { toneTable[$0] != nil })
        }

        if let idx = targetIndex, let forms = toneTable[chars[idx]] {
            chars[idx] = forms[tone - 1]
        }
        return String(chars)
    }
}
