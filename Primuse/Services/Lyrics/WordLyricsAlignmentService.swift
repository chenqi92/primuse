import CoreML
import Foundation
import Observation
import PrimuseKit

// MARK: - Core ML CTC Predictor

/// Owns the loaded Core ML CTC alignment model and runs chunked inference off the main actor.
private actor WordLyricsAlignmentPredictor {
    private struct LoadedEntry {
        let located: LyricsAlignmentModel.Located
        let model: MLModel
        let vocab: CTCLyricsVocabulary
        let unitsChoice: WordLyricsComputeUnitChoice
        var completedFirstPrediction: Bool
    }

    private var loaded: LoadedEntry?
    private var idleUnloadTask: Task<Void, Never>?

    func unload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        if let loaded, !loaded.completedFirstPrediction {
            WordLyricsCoreMLGuardPolicy.clearPending(
                keys: WordLyricsAlignmentModelLoadGuard.keys,
                processToken: WordLyricsAlignmentModelLoadGuard.processToken
            )
        }
        loaded = nil
    }

    func vocabulary(for located: LyricsAlignmentModel.Located) throws -> CTCLyricsVocabulary {
        if let loaded, loaded.located == located { return loaded.vocab }
        let vocabData = try Data(contentsOf: located.vocabularyURL)
        guard let vocab = CTCLyricsVocabulary.decode(vocabularyJSON: vocabData, manifest: located.manifest) else {
            throw WordLyricsAlignmentError.invalidVocabulary
        }
        return vocab
    }

    func emissions(
        for located: LyricsAlignmentModel.Located,
        chunkSamples: [Float],
        startTime: TimeInterval,
        neededTokenIDs: [Int]
    ) throws -> CTCEmissionSlice {
        var entry = try ensureLoaded(located)
        scheduleIdleUnload()

        let manifest = located.manifest
        let targetCount = manifest.chunkSamples
        let runPrediction = { (activeModel: MLModel) throws -> CTCEmissionSlice in
            try autoreleasepool {
                let inputArray = try MLMultiArray(shape: [1, NSNumber(value: targetCount)], dataType: .float32)
                let ptr = inputArray.dataPointer.assumingMemoryBound(to: Float.self)
                let copyCount = min(chunkSamples.count, targetCount)
                if copyCount > 0 {
                    chunkSamples.withUnsafeBufferPointer { src in
                        ptr.update(from: src.baseAddress!, count: copyCount)
                    }
                }
                if copyCount < targetCount {
                    ptr.advanced(by: copyCount).initialize(repeating: 0, count: targetCount - copyCount)
                }

                let provider = try MLDictionaryFeatureProvider(dictionary: [
                    "waveform": MLFeatureValue(multiArray: inputArray),
                ])
                let output = try WordLyricsAlignmentRuntimeGate.shared.performCoreMLPrediction {
                    try activeModel.prediction(from: provider)
                }
                guard let logProbs = output.featureValue(for: "log_probs")?.multiArrayValue
                    ?? output.featureNames.compactMap({ output.featureValue(for: $0)?.multiArrayValue }).first else {
                    throw WordLyricsAlignmentError.unexpectedOutput
                }

                let dims = logProbs.shape.map(\.intValue)
                let strides = logProbs.strides.map(\.intValue)
                let frameCount: Int
                let vocabSize: Int
                let frameStride: Int
                let vocabStride: Int
                if dims.count == 3 {
                    frameCount = dims[1]
                    vocabSize = dims[2]
                    frameStride = strides[1]
                    vocabStride = strides[2]
                } else if dims.count == 2 {
                    frameCount = dims[0]
                    vocabSize = dims[1]
                    frameStride = strides[0]
                    vocabStride = strides[1]
                } else {
                    throw WordLyricsAlignmentError.unexpectedOutput
                }

                let colCount = neededTokenIDs.count
                var compact = [Float](repeating: -30, count: frameCount * colCount)

                switch logProbs.dataType {
                case .float32:
                    let base = logProbs.dataPointer.assumingMemoryBound(to: Float.self)
                    for f in 0..<frameCount {
                        let rowBase = f * frameStride
                        let dstBase = f * colCount
                        for c in 0..<colCount {
                            let tokID = neededTokenIDs[c]
                            if tokID >= 0 && tokID < vocabSize {
                                compact[dstBase + c] = base[rowBase + tokID * vocabStride]
                            }
                        }
                    }
                case .float16:
                    let base = logProbs.dataPointer.assumingMemoryBound(to: UInt16.self)
                    for f in 0..<frameCount {
                        let rowBase = f * frameStride
                        let dstBase = f * colCount
                        for c in 0..<colCount {
                            let tokID = neededTokenIDs[c]
                            if tokID >= 0 && tokID < vocabSize {
                                compact[dstBase + c] = WordLyricsCoreMLGuardPolicy.decodeFloat16(base[rowBase + tokID * vocabStride])
                            }
                        }
                    }
                default:
                    for f in 0..<frameCount {
                        let dstBase = f * colCount
                        for c in 0..<colCount {
                            let tokID = neededTokenIDs[c]
                            if tokID >= 0 && tokID < vocabSize {
                                let idx = dims.count == 3 ? [0, f, tokID] : [f, tokID]
                                compact[dstBase + c] = logProbs[idx.map(NSNumber.init)].floatValue
                            }
                        }
                    }
                }

                return CTCEmissionSlice(
                    startTime: startTime,
                    frameDuration: manifest.frameDuration,
                    frameOffset: manifest.frameOffsetSeconds,
                    frameCount: frameCount,
                    blankID: manifest.blankID,
                    tokenIDs: neededTokenIDs,
                    logProbs: compact
                )
            }
        }

        do {
            let slice = try runPrediction(entry.model)
            if !entry.completedFirstPrediction {
                entry.completedFirstPrediction = true
                loaded = entry
                WordLyricsCoreMLGuardPolicy.completeFirstPrediction(
                    keys: WordLyricsAlignmentModelLoadGuard.keys,
                    processToken: WordLyricsAlignmentModelLoadGuard.processToken
                )
            }
            return slice
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if !entry.completedFirstPrediction, entry.unitsChoice != .cpuOnly,
               WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted {
                let sys = ProcessInfo.processInfo.operatingSystemVersionString
                WordLyricsCoreMLGuardPolicy.clearPending(
                    keys: WordLyricsAlignmentModelLoadGuard.keys,
                    processToken: WordLyricsAlignmentModelLoadGuard.processToken,
                    stickToCPUOnlyForSystem: sys
                )
                loaded = nil
                entry = try ensureLoaded(located, forceCPUOnly: true)
                let slice = try runPrediction(entry.model)
                entry.completedFirstPrediction = true
                loaded = entry
                WordLyricsCoreMLGuardPolicy.completeFirstPrediction(
                    keys: WordLyricsAlignmentModelLoadGuard.keys,
                    processToken: WordLyricsAlignmentModelLoadGuard.processToken
                )
                return slice
            }
            WordLyricsCoreMLGuardPolicy.clearPending(
                keys: WordLyricsAlignmentModelLoadGuard.keys,
                processToken: WordLyricsAlignmentModelLoadGuard.processToken
            )
            throw error
        }
    }

    private func ensureLoaded(
        _ located: LyricsAlignmentModel.Located,
        forceCPUOnly: Bool = false
    ) throws -> LoadedEntry {
        if let loaded, loaded.located == located, (!forceCPUOnly || loaded.unitsChoice == .cpuOnly) {
            return loaded
        }
        let vocabData = try Data(contentsOf: located.vocabularyURL)
        guard let vocab = CTCLyricsVocabulary.decode(vocabularyJSON: vocabData, manifest: located.manifest) else {
            throw WordLyricsAlignmentError.invalidVocabulary
        }
        let guardOutcome = WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
            keys: WordLyricsAlignmentModelLoadGuard.keys,
            preferred: forceCPUOnly ? "cpuOnly" : located.manifest.preferredComputeUnits,
            processToken: WordLyricsAlignmentModelLoadGuard.processToken
        )
        if guardOutcome.downgradedFromPreviousAbort {
            plog("⚠️ WordAlign: previous CTC model load/prediction aborted; falling back to cpuOnly")
        }
        let choice = guardOutcome.choice
        let computeUnits = WordLyricsAlignmentModelLoadGuard.mapUnits(choice)
        do {
            let config = MLModelConfiguration()
            config.computeUnits = computeUnits
            let compiledURL = located.modelURL.pathExtension == "mlmodelc"
                ? located.modelURL
                : try MLModel.compileModel(at: located.modelURL)
            let started = Date()
            let model = try MLModel(contentsOf: compiledURL, configuration: config)
            plog("🎵 WordAlign: loaded CTC model v=\(located.manifest.version) units=\(computeUnits.rawValue) in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
            let entry = LoadedEntry(
                located: located,
                model: model,
                vocab: vocab,
                unitsChoice: choice,
                completedFirstPrediction: false
            )
            loaded = entry
            return entry
        } catch {
            if choice != .cpuOnly, !forceCPUOnly {
                let sys = ProcessInfo.processInfo.operatingSystemVersionString
                WordLyricsCoreMLGuardPolicy.clearPending(
                    keys: WordLyricsAlignmentModelLoadGuard.keys,
                    processToken: WordLyricsAlignmentModelLoadGuard.processToken,
                    stickToCPUOnlyForSystem: sys
                )
                return try ensureLoaded(located, forceCPUOnly: true)
            }
            WordLyricsCoreMLGuardPolicy.clearPending(
                keys: WordLyricsAlignmentModelLoadGuard.keys,
                processToken: WordLyricsAlignmentModelLoadGuard.processToken
            )
            throw error
        }
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            guard !Task.isCancelled else { return }
            await self?.unload()
        }
    }
}

// MARK: - Unified Alignment Service

extension Notification.Name {
    static let wordLyricsAlignmentModelChanged = Notification.Name("primuse.lyrics.wordAlignmentModelChanged")
}

/// Single source of truth for simulated word-by-word lyrics across Now Playing,
/// Karaoke Stage and Fullscreen Immersive modes (iOS, macOS and tvOS).
///
/// Automatically picks the highest accuracy tier available:
/// 1. Core ML CTC forced alignment on HTDemucs vocal stem (`ctcVocal`)
/// 2. Core ML CTC forced alignment on center-enhanced mixed audio (`ctcMix`)
/// 3. Upgraded pure-DSP alignment on HTDemucs vocal stem (`audioDSPVocal`)
/// 4. Upgraded pure-DSP alignment on center-enhanced mixed audio (`audioDSP`)
/// 5. Instant text prosody fallback (`textProsody`) when audio is unavailable (e.g. Apple Music)
@MainActor
@Observable
final class WordLyricsAlignmentService {

    private(set) var modelState: ModelState
    private(set) var modelFailureReason: String?
    private(set) var modelRevision: UInt = 0 {
        didSet { NotificationCenter.default.post(name: .wordLyricsAlignmentModelChanged, object: nil) }
    }
    /// Increments whenever an alignment overlay becomes available or upgrades to a higher tier.
    private(set) var alignmentRevision: UInt = 0

    @ObservationIgnored private var locatedModel: LyricsAlignmentModel.Located?
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var hasRequestedAvailability = false
    @ObservationIgnored private var availabilityRefresh: Task<Void, Never>?
    @ObservationIgnored private var isRemovingModel = false
    @ObservationIgnored private var availabilityRevision: UInt = 0
    @ObservationIgnored private let predictor = WordLyricsAlignmentPredictor()

    @ObservationIgnored private var memoryCache: [OverlayKey: WordLyricsTimingOverlay] = [:]
    @ObservationIgnored private var memoryOrder: [OverlayKey] = []
    @ObservationIgnored private var activeJobs: [OverlayKey: (tier: WordTimingTier, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var deferredForegroundResume = false

    private init() {
        let supported = LyricsAlignmentModel.isSystemSupported
        modelState = supported ? .notDownloaded : .unsupportedSystem
    }
}

extension WordLyricsAlignmentService {
    static let shared = WordLyricsAlignmentService()

    enum ModelState: Equatable, Sendable {
        case unsupportedSystem
        case notDownloaded
        case downloading(Double)
        case ready
        case failed
    }

    var isModelReady: Bool { modelState == .ready }

    private struct OverlayKey: Hashable {
        let songKey: String
        let lyricsFingerprint: String
    }

    // MARK: - Model Pack Lifecycle

    func refreshAvailability() async {
        hasRequestedAvailability = true
        guard LyricsAlignmentModel.isSystemSupported, !isRemovingModel else { return }
        if let task = availabilityRefresh {
            await task.value
            return
        }
        guard modelState == .ready || modelState == .notDownloaded else { return }
        let revision = availabilityRevision
        let task = Task {
            defer { availabilityRefresh = nil }
            let found = await Task.detached(priority: .utility) { LyricsAlignmentModel.locate() }.value
            guard availabilityRevision == revision, !isRemovingModel else { return }
            guard modelState == .ready || modelState == .notDownloaded else { return }
            if let found, modelState == .notDownloaded {
                locatedModel = found
                modelState = .ready
                modelRevision &+= 1
            } else if found == nil, modelState == .ready {
                locatedModel = nil
                modelState = .notDownloaded
                modelRevision &+= 1
                await predictor.unload()
            }
        }
        availabilityRefresh = task
        await task.value
    }

    func downloadModel() {
        guard LyricsAlignmentModel.isSystemSupported, downloadTask == nil else { return }
        availabilityRevision &+= 1
        modelFailureReason = nil
        modelState = .downloading(0)
        downloadTask = Task { [weak self] in
            guard let self else { return }
            defer { self.downloadTask = nil }
            do {
                let located = try await LyricsAlignmentModel.download { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self, case .downloading = self.modelState else { return }
                        self.modelState = .downloading(fraction)
                    }
                }
                self.locatedModel = located
                self.modelState = .ready
                self.modelRevision &+= 1
                // Invalidate in-memory lower-tier alignments so currently playing songs upgrade immediately.
                self.memoryCache = self.memoryCache.filter { $0.value.tier.usesCTCModel }
                self.alignmentRevision &+= 1
            } catch is CancellationError {
                self.modelState = .notDownloaded
            } catch {
                let nsError = error as NSError
                plog("⚠️ WordAlign: model download failed channel=\(Bundle.main.distributionChannel.rawValue) domain=\(nsError.domain) code=\(nsError.code): \(String(describing: error))")
                self.modelFailureReason = AssetPackDownloadFailureText.reason(for: error)
                self.modelState = .failed
            }
        }
    }

    /// 不再等这次下载,回到没下载的状态(系统那边要是还在下,下完了再点一次就是现成的)。
    func cancelDownload() { downloadTask?.cancel() }

    func removeModel() async {
        downloadTask?.cancel()
        downloadTask = nil
        isRemovingModel = true
        availabilityRevision &+= 1
        defer { isRemovingModel = false }
        locatedModel = nil
        await predictor.unload()
        await LyricsAlignmentModel.remove()
        modelFailureReason = nil
        modelState = LyricsAlignmentModel.isSystemSupported ? .notDownloaded : .unsupportedSystem
        modelRevision &+= 1
    }

    // MARK: - Unified Alignment Lookup & Scheduling

    static func songCacheKey(for song: Song) -> String {
        let modified = song.lastModified.map { Int($0.timeIntervalSince1970) } ?? 0
        let cue = song.cueStartTime.flatMap { Int(exactly: ($0 * 1000).rounded(.towardZero)) }.map { "-c\($0)" } ?? ""
        return "\(song.id)-\(song.fileSize)-\(modified)\(cue)"
    }

    /// Synchronous read of the best alignment currently ready in memory.
    func overlay(for song: Song?, lines: [LyricLine]) -> WordLyricsTimingOverlay? {
        guard let song, !lines.isEmpty else { return nil }
        let fp = WordLyricsTimingOverlay.fingerprint(for: lines)
        return memoryCache[OverlayKey(songKey: Self.songCacheKey(for: song), lyricsFingerprint: fp)]
    }

    /// Ensures the highest available alignment tier is computed and cached for `(song, lines)`.
    /// Safe to call repeatedly on view updates; deduplicates and upgrades monotonically.
    func alignIfNeeded(
        song: Song,
        lines: [LyricLine],
        playbackTime: TimeInterval? = nil,
        audioFile: @escaping @MainActor () async -> KaraokeAudioFile?
    ) {
        guard !song.isStreamDescriptor,
              !lines.isEmpty,
              !lines.contains(where: \.containsWordLevelContent),
              lines.contains(where: { $0.isSynchronized && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return
        }
        WordLyricsAlignmentRuntimeGate.shared.ensureObservingLifecycle()
        guard WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted else {
            deferredForegroundResume = true
            return
        }
        StreamingLyricsProgressRelay.shared.ensureObserving()
        if !hasRequestedAvailability {
            hasRequestedAvailability = true
            Task {
                await refreshAvailability()
                if locatedModel != nil {
                    alignIfNeeded(song: song, lines: lines, playbackTime: playbackTime, audioFile: audioFile)
                }
            }
        }
        let songKey = Self.songCacheKey(for: song)
        cancelStaleJobs(exceptSongKey: songKey)
        let fingerprint = WordLyricsTimingOverlay.fingerprint(for: lines)
        let key = OverlayKey(songKey: songKey, lyricsFingerprint: fingerprint)

        let hasStem = FileManager.default.fileExists(atPath: KaraokeSeparationService.stemURL(for: song).path)
        let model = locatedModel
        let targetTier: WordTimingTier = switch (model != nil, hasStem) {
        case (true, true): .ctcVocal
        case (true, false): .ctcMix
        case (false, true): .audioDSPVocal
        case (false, false): .audioDSP
        }

        if let existing = memoryCache[key], existing.tier >= targetTier, !existing.isPartial {
            return
        }
        if let active = activeJobs[key], active.tier >= targetTier {
            return
        }

        activeJobs[key]?.task.cancel()
        let versionKey = Self.cacheVersionKey(tier: targetTier, modelVersion: model?.manifest.version)

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeJobs[key]?.tier == targetTier {
                    self.activeJobs[key] = nil
                }
            }

            // 1. Fast disk-cache hit check before touching audio or Core ML.
            let cached = await Task.detached(priority: .utility) {
                WordLyricsAlignmentDiskCache.load(
                    songKey: songKey,
                    lyricsFingerprint: fingerprint,
                    versionKey: versionKey
                )
            }.value
            guard !Task.isCancelled else { return }
            if let cached {
                self.storeOverlay(cached, for: key)
                return
            }

            guard !Task.isCancelled, WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted else {
                if !WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted {
                    self.deferredForegroundResume = true
                }
                return
            }

            // 2. Resolve audio file (only if no separated HTDemucs stem already exists on disk).
            let resolvedFile: KaraokeAudioFile?
            if hasStem {
                resolvedFile = nil
            } else {
                resolvedFile = await audioFile()
            }
            guard !Task.isCancelled, WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted else {
                if !WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted {
                    self.deferredForegroundResume = true
                }
                if let resolvedFile, resolvedFile.removeAfterDecoding {
                    try? FileManager.default.removeItem(at: resolvedFile.url)
                }
                return
            }

            // 3. Decode to 16 kHz mono vocal & extract neural/DSP acoustic profile off the main actor.
            let preparation = Task.detached(priority: .utility) {
                () -> (audio: WordLyricsAudioLoader.PreparedAudio, profile: VocalAcousticProfile,
                       predictions: NeuralLyricAlignerFrontend.TrackPredictions?, usedNeuralModel: Bool)? in
                guard let audio = try? WordLyricsAudioLoader.load(song: song, audioFile: resolvedFile),
                      !Task.isCancelled,
                      WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted else { return nil }
                let analysis = await BundledLyricAlignerService.shared.analyzeTrack(samples: audio.samples, sampleRate: audio.sampleRate)
                return (audio, analysis.profile, analysis.predictions, analysis.usedNeuralModel)
            }
            let prepared = await withTaskCancellationHandler {
                await preparation.value
            } onCancel: {
                preparation.cancel()
            }
            guard !Task.isCancelled, WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted, let prepared else {
                if !WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted {
                    self.deferredForegroundResume = true
                }
                return
            }

            let dspTier: WordTimingTier = prepared.audio.isSeparatedVocal ? .audioDSPVocal : .audioDSP
            let covered = Double(prepared.audio.samples.count) / prepared.audio.sampleRate
            let isPrefix = prepared.audio.isTruncatedPrefix
            let dspOverlay = await Task.detached(priority: .utility) {
                NeuralLyricAlignerFrontend.alignBufferedLines(lines: lines, profile: prepared.profile, predictions: prepared.predictions, tier: dspTier, coveredDuration: covered, isTruncatedPrefix: isPrefix)
            }.value
            guard !Task.isCancelled else { return }

            plog("🎵 WordAlign: aligned '\(song.title)' lines=\(dspOverlay.syllablesByLineID.count)/\(lines.count) covered=\(String(format: "%.1f", covered))s partial=\(isPrefix) neural=\(prepared.usedNeuralModel)")
            self.storeOverlay(dspOverlay, for: key)
            if isPrefix { return }

            guard let model else {
                let stageOneVersion = prepared.usedNeuralModel ? BundledLyricAlignerService.modelVersion : "dsp"
                let dspVersionKey = Self.cacheVersionKey(tier: dspTier, modelVersion: stageOneVersion)
                await Task.detached(priority: .utility) { WordLyricsAlignmentDiskCache.save(dspOverlay, songKey: songKey, versionKey: dspVersionKey) }.value
                return
            }

            // 4. Upgrade via window-constrained Core ML CTC forced alignment (playhead chunk first).
            await self.runCTCAlignment(
                key: key,
                songKey: songKey,
                lines: lines,
                fingerprint: fingerprint,
                model: model,
                audio: prepared.audio,
                profile: prepared.profile,
                playbackTime: playbackTime,
                baseOverlay: dspOverlay
            )
        }
        activeJobs[key] = (targetTier, task)
    }

    /// Called when an HTDemucs vocal stem finishes separating, allowing active songs
    /// to upgrade seamlessly from mixed-audio alignment to separated-vocal alignment.
    func notifyVocalStemReady(for song: Song) {
        let songKey = Self.songCacheKey(for: song)
        var shouldBump = false
        for key in memoryCache.keys where key.songKey == songKey {
            if let existing = memoryCache[key],
               existing.tier != .ctcVocal,
               (locatedModel != nil || existing.tier < .audioDSPVocal) {
                shouldBump = true
            }
        }
        // Also bump even if not yet in memory so active views re-trigger alignment against the new vocal stem.
        if shouldBump || !memoryCache.keys.contains(where: { $0.songKey == songKey }) {
            alignmentRevision &+= 1
        }
    }

    func handleBufferedAudioProgress() {
        guard WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted else { return }
        if activeJobs.isEmpty { alignmentRevision &+= 1 }
    }

    func handleAppDidLeaveActiveForeground() {
        if !activeJobs.isEmpty {
            deferredForegroundResume = true
            for (_, entry) in activeJobs { entry.task.cancel() }
            activeJobs.removeAll()
        }
    }

    func handleAppDidBecomeActiveForeground() {
        guard deferredForegroundResume else { return }
        deferredForegroundResume = false
        alignmentRevision &+= 1
    }

    #if !os(tvOS)
    /// Non-intrusive local/cached/streaming-prefix audio lookup: never starts extra network fetches.
    static func localAudioFile(for song: Song, sourceManager: SourceManager?) async -> KaraokeAudioFile? {
        guard let sourceManager else { return nil }
        if let local = await sourceManager.cachedURLForBackgroundRead(for: song) ?? sourceManager.cachedPlaybackURL(for: song) { return KaraokeAudioFile(url: local) }
        if let local = await sourceManager.directLocalFileURL(for: song) { return KaraokeAudioFile(url: local) }
        return await StreamingLyricsAudioSnapshot.makeAudioFile(for: song)
    }
    #endif

    // MARK: - Private CTC Chunked Runner

    private func runCTCAlignment(
        key: OverlayKey,
        songKey: String,
        lines: [LyricLine],
        fingerprint: String,
        model: LyricsAlignmentModel.Located,
        audio: WordLyricsAudioLoader.PreparedAudio,
        profile: VocalAcousticProfile,
        playbackTime: TimeInterval?,
        baseOverlay: WordLyricsTimingOverlay
    ) async {
        let ctcTier: WordTimingTier = audio.isSeparatedVocal ? .ctcVocal : .ctcMix
        let windows = KaraokeLineWindowPolicy.windows(in: lines)
        guard !windows.isEmpty else { return }
        let plan = CTCChunkPlan.make(
            windows: windows,
            chunkDuration: model.manifest.chunkDuration,
            prioritizing: playbackTime
        )
        guard !plan.chunks.isEmpty else { return }

        do {
            try await holdWhileThermallyOrBackgroundPaused()
            let vocab = try await predictor.vocabulary(for: model)
            let sampleRate = model.manifest.sampleRate
            let chunkLen = model.manifest.chunkSamples
            var accumulated = baseOverlay.syllablesByLineID

            for (chunkIndex, chunk) in plan.chunks.enumerated() {
                try Task.checkCancellation()
                try await holdWhileThermallyOrBackgroundPaused()

                let chunkLines = chunk.windowIndices.map { lines[windows[$0].lineIndex] }
                let neededTokens = vocab.requiredTokenIDs(for: chunkLines)
                let startSample = max(0, Int((chunk.startTime * sampleRate).rounded()))
                let endSample = min(audio.samples.count, startSample + chunkLen)
                guard endSample > startSample else { continue }
                let slice = Array(audio.samples[startSample..<endSample])

                let emissions = try await predictor.emissions(
                    for: model,
                    chunkSamples: slice,
                    startTime: Double(startSample) / sampleRate,
                    neededTokenIDs: neededTokens
                )
                try Task.checkCancellation()

                let alignedChunk: [String: [LyricSyllable]] = await Task.detached(priority: .utility) {
                    var result: [String: [LyricSyllable]] = [:]
                    for wIdx in chunk.windowIndices {
                        let window = windows[wIdx]
                        let line = lines[window.lineIndex]
                        if let outcome = CTCForcedAligner.alignLine(
                            line,
                            window: window,
                            vocabulary: vocab,
                            emissions: emissions,
                            profile: profile
                        ) {
                            result[line.id] = outcome.syllables
                        }
                    }
                    return result
                }.value

                for (id, syllables) in alignedChunk {
                    accumulated[id] = syllables
                }

                let isLast = chunkIndex == plan.chunks.count - 1
                var overlay = baseOverlay
                overlay.tier = ctcTier
                overlay.lyricsFingerprint = fingerprint
                overlay.syllablesByLineID = accumulated
                overlay.isPartial = !isLast
                self.storeOverlay(overlay, for: key)

                if isLast {
                    let versionKey = Self.cacheVersionKey(tier: ctcTier, modelVersion: model.manifest.version)
                    await Task.detached(priority: .utility) {
                        WordLyricsAlignmentDiskCache.save(overlay, songKey: songKey, versionKey: versionKey)
                    }.value
                }
            }
        } catch is CancellationError {
            return
        } catch {
            plog("⚠️ WordAlign: CTC chunk alignment fell back to DSP: \(error.localizedDescription)")
        }
    }

    private func cancelStaleJobs(exceptSongKey activeSongKey: String) {
        for existingKey in Array(activeJobs.keys) where existingKey.songKey != activeSongKey {
            activeJobs[existingKey]?.task.cancel()
            activeJobs[existingKey] = nil
        }
    }

    private func holdWhileThermallyOrBackgroundPaused() async throws {
        while WordLyricsAlignmentRuntimeGate.shared.shouldPauseHeavyInference {
            guard WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted else {
                deferredForegroundResume = true
                throw CancellationError()
            }
            try await Task.sleep(for: .seconds(2))
        }
    }

    private func storeOverlay(_ overlay: WordLyricsTimingOverlay, for key: OverlayKey) {
        if let existing = memoryCache[key] {
            if existing.tier > overlay.tier { return }
            if existing.tier == overlay.tier, !existing.isPartial, overlay.isPartial { return }
            if existing.tier == overlay.tier, existing.isPartial, overlay.isPartial,
               overlay.syllablesByLineID.count <= existing.syllablesByLineID.count { return }
        }
        memoryCache[key] = overlay
        memoryOrder.removeAll { $0 == key }
        memoryOrder.append(key)
        if memoryOrder.count > 16 {
            let evicted = memoryOrder.removeFirst()
            memoryCache[evicted] = nil
        }
        alignmentRevision &+= 1
    }

    private static func cacheVersionKey(tier: WordTimingTier, modelVersion: String?) -> String {
        "\(WordLyricsTimingOverlay.currentEngineVersion)-t\(tier.rawValue)-\(modelVersion ?? BundledLyricAlignerService.stageOneCacheVersionTag)"
    }
}
