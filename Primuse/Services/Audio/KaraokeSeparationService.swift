import AVFoundation
import CoreML
import Foundation
import Observation
import PrimuseKit
#if canImport(BackgroundAssets)
import BackgroundAssets
import System
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Where the AI vocal model comes from. It is an Apple-hosted, on-demand
/// Background Assets pack (iOS / macOS / tvOS 26.4 and later), so the app binary
/// does not carry it. Debug builds can point at a local copy instead.
enum KaraokeVocalModel {
    static let harmonyAssetPackID = "KaraokeHarmonyModel"
    static let harmonyModelDirectory = "PrimuseKaraokeHarmony.mlmodelc"
    static let harmonyCacheVersion = "harmony-conformer-fp16-v1"

    static let assetPackID = "KaraokeVocalModel"
    /// Compiled model directory inside the pack.
    static let modelDirectory = "HTDemucsVocals.mlmodelc"
    /// What Core ML reads first from a compiled ML program.
    static let requiredModelFiles = ["coremldata.bin", "model.mil"]
    /// Separated stems are cached per model build and installed cloud asset-pack version;
    /// cloud updates automatically advance the stem cache key without requiring an app update.
    static var cacheVersion: String {
        if isHarmonyAvailableLocally() {
            return "\(harmonyCacheVersion)-p\(max(1, installedPackVersion(for: harmonyAssetPackID)))"
        }
        let ver = installedPackVersion(for: assetPackID)
        return ver > 1 ? "htdemucs4-fp16-v\(ver)" : "htdemucs4-fp16-v1"
    }
    /// Shown before the download: the compressed harmony pack is ~25 MB.
    static let approximateDownloadBytes: Int64 = 26_000_000

    private static func versionDefaultsKey(for packID: String) -> String {
        "karaokeAssetPackVersion.\(packID)"
    }

    static func installedPackVersion(for packID: String) -> Int {
        UserDefaults.standard.integer(forKey: versionDefaultsKey(for: packID))
    }

    static func recordInstalledPackVersion(_ version: Int, for packID: String) {
        guard version > 0 else { return }
        UserDefaults.standard.set(version, forKey: versionDefaultsKey(for: packID))
    }

    #if DEBUG
    /// `PRIMUSE_KARAOKE_HARMONY_MODEL` or `PRIMUSE_KARAOKE_MODEL` lets development
    /// and build-host runs use a local `.mlmodelc` / `.mlpackage` without App Store hosting.
    static var debugOverrideURL: URL? {
        if let harmony = ProcessInfo.processInfo.environment["PRIMUSE_KARAOKE_HARMONY_MODEL"], !harmony.isEmpty {
            return URL(fileURLWithPath: harmony)
        }
        return ProcessInfo.processInfo.environment["PRIMUSE_KARAOKE_MODEL"].map { URL(fileURLWithPath: $0) }
    }
    #endif

    static var isSystemSupported: Bool {
        #if DEBUG
        if debugOverrideURL != nil { return true }
        #endif
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *) {
            return BackgroundAssetsPrerequisites.isSatisfied
        }
        return false
    }

    static func isHarmonyAvailableLocally() -> Bool {
        #if DEBUG
        if let url = debugOverrideURL,
           url.deletingPathExtension().lastPathComponent == "PrimuseKaraokeHarmony" {
            return true
        }
        #endif
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *), let manager = BackgroundAssetsPrerequisites.manager {
            return manager.assetPackIsAvailableLocally(withID: harmonyAssetPackID)
        }
        #endif
        return false
    }

    /// Whether either the harmony-preserving pack or the fallback Demucs pack is on this device.
    static func isAvailableLocally() -> Bool {
        #if DEBUG
        if debugOverrideURL != nil { return true }
        #endif
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *), let manager = BackgroundAssetsPrerequisites.manager {
            return manager.assetPackIsAvailableLocally(withID: harmonyAssetPackID)
                || manager.assetPackIsAvailableLocally(withID: assetPackID)
        }
        #endif
        return false
    }

    /// The compiled model on this device. Prefers `KaraokeHarmonyModel` (`PrimuseKaraokeHarmony.mlmodelc`,
    /// preserving backing harmonies) and falls back to `KaraokeVocalModel` (`HTDemucsVocals.mlmodelc`).
    static func resolveModelURL() throws -> URL {
        #if DEBUG
        if let url = debugOverrideURL { return url }
        #endif
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *),
           let manager = BackgroundAssetsPrerequisites.manager {
            let candidates: [(id: String, dir: String)] = [
                (harmonyAssetPackID, harmonyModelDirectory),
                (assetPackID, modelDirectory),
            ]
            let fileManager = FileManager.default
            for candidate in candidates where manager.assetPackIsAvailableLocally(withID: candidate.id) {
                let url = try manager.url(for: FilePath(candidate.dir))
                let missing = requiredModelFiles.filter {
                    !fileManager.fileExists(atPath: url.appendingPathComponent($0).path)
                }
                if missing.isEmpty {
                    return url
                }
                let contents = (try? fileManager.contentsOfDirectory(atPath: url.path)) ?? []
                plog("⚠️ Karaoke: vocal model \(candidate.id) incomplete missing=\(missing) contents=\(contents.sorted())")
                if candidate.id == assetPackID {
                    throw KaraokeSeparationError.modelIncomplete
                }
            }
        }
        #endif
        throw KaraokeSeparationError.modelUnavailable
    }

    /// Downloads or updates the harmony-preserving pack if available on the active distribution channel,
    /// falling back transparently to `KaraokeVocalModel` while external review is pending.
    static func download(forceUpdate: Bool = false, progress: @escaping @Sendable (Double) -> Void) async throws {
        if !forceUpdate && isAvailableLocally() { return }
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *), let manager = BackgroundAssetsPrerequisites.manager {
            do {
                let ver = try await AppleHostedAssetPackResolver.ensureLocalAvailability(
                    ofAssetPackWithID: harmonyAssetPackID,
                    manager: manager,
                    requireLatestVersion: true,
                    progress: progress
                )
                recordInstalledPackVersion(ver, for: harmonyAssetPackID)
                if isAvailableLocally() { return }
            } catch {
                plog("🎤 Karaoke: harmony pack unavailable (\(String(describing: error))), falling back to \(assetPackID)")
            }
            let fbVer = try await AppleHostedAssetPackResolver.ensureLocalAvailability(
                ofAssetPackWithID: assetPackID,
                manager: manager,
                requireLatestVersion: true,
                progress: progress
            )
            recordInstalledPackVersion(fbVer, for: assetPackID)
            if isAvailableLocally() { return }
        }
        #endif
        throw KaraokeSeparationError.modelUnavailable
    }

    static func remove() async throws {
        guard let packs = LocalPacks.current else { throw KaraokeSeparationError.modelUnavailable }
        try await packs.removeAll { id in
            UserDefaults.standard.removeObject(forKey: versionDefaultsKey(for: id))
        }
    }
}

/// Workaround for a load that takes the whole app down. The first time a
/// system version loads the model, Core ML compiles it for this device into
/// its own cache; on an Apple TV (tvOS 27.0) writing the GPU part of that
/// compile hit a Metal assertion (`MPSGraphPackage` during
/// `MLModel(contentsOf:)`), which aborts the process and cannot be caught.
/// A load still marked as running when an earlier process ended is taken
/// to be that abort: from then on, until the system is updated, the model
/// runs on the CPU only, which never builds the GPU part.
///
/// tvOS 27.0 and 27.2 abort while MPSGraph serializes its GPU cache and
/// creates a lock link, before inference starts. Moving the model to a
/// writable directory does not help. Keep Core ML's GPU disabled on TV
/// until that path is validated; a failed load cannot fall back in-process.
enum KaraokeModelLoadGuard {
    private static let pendingKey = "karaokeModelLoadPending"
    private static let cpuOnlySystemKey = "karaokeModelCPUOnlySystem"
    /// Tells a mark this process left from one an earlier process left.
    private static let processToken = UUID().uuidString

    /// Whether the model runs on the CPU only on this system, for the
    /// stage to say why separating is slow. Settles a mark an earlier
    /// process left first, so the answer is right from launch, before the
    /// next load.
    static func runsOnCPUOnly() -> Bool {
        #if os(tvOS)
        return true
        #else
        let defaults = UserDefaults.standard
        let system = ProcessInfo.processInfo.operatingSystemVersionString
        if let pending = defaults.dictionary(forKey: pendingKey) as? [String: String],
           pending["system"] == system,
           pending["process"] != processToken,
           defaults.string(forKey: cpuOnlySystemKey) != system {
            defaults.set(system, forKey: cpuOnlySystemKey)
            plog("⚠️ Karaoke: the vocal model load on \(system) never returned last time; loading it on the CPU only until the system is updated")
        }
        return defaults.string(forKey: cpuOnlySystemKey) == system
        #endif
    }

    /// Marks a load as running and returns the compute units it may use.
    static func beginLoad() -> MLComputeUnits {
        #if os(tvOS)
        return .cpuOnly
        #else
        let cpuOnly = runsOnCPUOnly()
        UserDefaults.standard.set(
            ["system": ProcessInfo.processInfo.operatingSystemVersionString, "process": processToken],
            forKey: pendingKey
        )
        return cpuOnly ? .cpuOnly : .cpuAndGPU
        #endif
    }

    /// The load returned, with the model or with an error.
    static func endLoad() {
        let defaults = UserDefaults.standard
        guard (defaults.dictionary(forKey: pendingKey) as? [String: String])?["process"] == processToken else { return }
        defaults.removeObject(forKey: pendingKey)
    }
}

enum KaraokeSeparationError: LocalizedError {
    case modelUnavailable
    /// The pack is on the device but the compiled model in it is not whole.
    case modelIncomplete
    case unreadableAudio
    case tooLong

    var errorDescription: String? {
        switch self {
        case .modelIncomplete: String(localized: "karaoke_ai_model_incomplete")
        case .modelUnavailable, .unreadableAudio, .tooLong: nil
        }
    }
}

/// A borrowed source file or a download owned solely by this separation job.
struct KaraokeAudioFile: Sendable {
    let url: URL
    var removeAfterDecoding = false
}

struct KaraokeModelAudioFile: Sendable {
    let url: URL
    let frames: Int
}

@MainActor
final class KaraokePreparationGate {
    private var active: UUID?
    private var waiting: [(UUID, CheckedContinuation<Void, Error>)] = []

    func acquire(_ id: UUID) async throws {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                if active == nil {
                    active = id
                    continuation.resume()
                } else {
                    waiting.append((id, continuation))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiting(id) }
        }
        do { try Task.checkCancellation() }
        catch { release(id); throw error }
    }

    func release(_ id: UUID) {
        guard active == id else { return }
        active = nil
        if !waiting.isEmpty {
            let next = waiting.removeFirst()
            active = next.0
            next.1.resume()
        }
    }

    private func cancelWaiting(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.0 == id }) else { return }
        waiting.remove(at: index).1.resume(throwing: CancellationError())
    }
}

/// Separates songs' vocals with the AI model and keeps the results.
/// Shared by every karaoke session so a separation started for one visit to
/// the stage is still there on the next.
@MainActor
@Observable
final class KaraokeSeparationService {

    @ObservationIgnored private lazy var initialModelState: ModelState = {
        guard KaraokeVocalModel.isSystemSupported else { return .unsupportedSystem }
        return KaraokeVocalModel.isAvailableLocally() ? .ready : .notDownloaded
    }()
    private var updatedModelState: ModelState?
    var isRemovingModel = false
    /// Why the last model download failed, shown under the retry button.
    var modelFailureReason: String?
    /// Songs whose separation is paused, and why.
    private(set) var holdReasons: [String: HoldReason] = [:]
    var songStates: [String: SongState] = [:]
    private(set) var cacheRevision = 0
    /// Why a song's last separation failed, shown next to its retry button.
    private(set) var songFailureReasons: [String: String] = [:]
    /// The model runs on the CPU only on this system (see
    /// `KaraokeModelLoadGuard`): separating takes much longer, and the
    /// stage says why.
    private(set) var runsModelOnCPU = KaraokeModelLoadGuard.runsOnCPUOnly()
    /// True when Apple's Background Assets catalog reports a newer separation model
    /// (either `KaraokeVocalModel` -> `KaraokeHarmonyModel` or a newer pack version).
    var hasModelUpdate = false
    var isCheckingModelUpdate = false
    @ObservationIgnored var separator: KaraokeVocalSeparator?
    /// The model load under way. Another song (or another visit to the
    /// stage) waits for it instead of starting a second one: cancelling a
    /// separation does not stop the detached load, and two loads would
    /// compile the same model into Core ML's cache at the same time.
    @ObservationIgnored var separatorLoad: Task<KaraokeVocalSeparator, Error>?
    /// The pack on this device is missing part of the model: the next
    /// download removes it first instead of finding it "already there".
    @ObservationIgnored var replacesModelOnDownload = false
    @ObservationIgnored var jobs: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var jobIDs: [String: UUID] = [:]
    @ObservationIgnored let preparationGate = KaraokePreparationGate()
    // Only the job holding the preparation gate can write a partial file.
    @ObservationIgnored var liveStem: (songID: String, file: KaraokeStemFile.InProgress)?
    @ObservationIgnored var downloadTask: Task<Void, Never>?
    @ObservationIgnored var updateCheckTask: Task<Bool, Never>?
    @ObservationIgnored var lastAutomaticUpdateCheckAt: Date?
    @ObservationIgnored var onsetCache: [String: [KaraokeOnset]] = [:]
    @ObservationIgnored private var separatorIdleUnloadTask: Task<Void, Never>?

    private init() {
        NotificationCenter.default.addObserver(
            forName: .primuseMemoryPressure,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.releaseIdleResources()
            }
        }
    }

}

extension KaraokeSeparationService {
    static let shared = KaraokeSeparationService()

    enum ModelState: Equatable {
        case unsupportedSystem
        case notDownloaded
        case downloading(Double)
        case ready
        case failed
    }

    enum SongState: Equatable {
        case idle
        case preparing
        case separating(Double)
        case ready
        /// The file cannot be decoded here or is too long; the classic
        /// remover still works.
        case unsupported
        case failed
    }

    /// Why a song's separation is standing still for the moment.
    enum HoldReason: Equatable {
        /// The device is hot; the GPU at full load would heat it further.
        case cooling
        /// The app is in the background, where Metal refuses GPU work and
        /// the prediction fails outright instead of running on the CPU.
        case background
    }
    var modelState: ModelState {
        get { updatedModelState ?? initialModelState }
        set { updatedModelState = newValue }
    }

    // 存储页在后台读取本机资源包，不触发主线程的首次模型查询或逐帧统计下载进度。
    var modelStorageState: ModelState? {
        if case .downloading = updatedModelState { return .downloading(0) }
        return updatedModelState
    }
    /// Songs whose separation waits for the device to cool down.
    var coolingSongIDs: Set<String> {
        Set(holdReasons.filter { $0.value == .cooling }.keys)
    }

    /// 连着唱时一首分完到下一首开分，中间隔的就是一首歌的长度；比这个短的话每首都要重新
    /// 装一遍模型（一两秒）。闲到十分钟才放，内存告警时照旧立刻放。
    private static let separatorIdleUnloadDelay: Duration = .seconds(600)

    /// A separation or the model download is still running (or parked
    /// until the app returns to the foreground).
    var hasWorkInFlight: Bool { !jobs.isEmpty || downloadTask != nil }

    /// Bounds the work and temporary disk space for one separation.
    nonisolated static let maximumDuration: TimeInterval = 15 * 60
    nonisolated static let modelSampleRate = KaraokeDemucsLayout.standard.sampleRate

    func releaseIdleResources() {
        onsetCache.removeAll()
        unloadIdleSeparatorNow()
    }

    private func scheduleIdleSeparatorUnloadIfNeeded() {
        separatorIdleUnloadTask?.cancel()
        separatorIdleUnloadTask = nil
        guard !hasWorkInFlight, separatorLoad == nil, separator != nil else { return }
        separatorIdleUnloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.separatorIdleUnloadDelay)
            guard !Task.isCancelled else { return }
            self?.unloadIdleSeparatorNow()
        }
    }

    private func unloadIdleSeparatorNow() {
        separatorIdleUnloadTask?.cancel()
        separatorIdleUnloadTask = nil
        guard !hasWorkInFlight, separatorLoad == nil, let displaced = separator else { return }
        separator = nil
        plog("🎤 Karaoke: unloaded idle vocal separator")
        Task.detached(priority: .utility) { withExtendedLifetime(displaced) {} }
    }

    // MARK: Model

    func downloadModel() {
        guard !isRemovingModel, modelState == .notDownloaded || modelState == .failed, downloadTask == nil else { return }
        modelState = .downloading(0)
        modelFailureReason = nil
        // The service lives for the whole process, so strong captures are fine.
        downloadTask = Task { @MainActor in
            do {
                if self.replacesModelOnDownload {
                    self.separator = nil
                    self.separatorLoad = nil
                    try await KaraokeVocalModel.remove()
                    self.replacesModelOnDownload = false
                }
                try await KaraokeVocalModel.download { fraction in
                    Task { @MainActor in
                        guard case .downloading = self.modelState else { return }
                        self.modelState = .downloading(fraction)
                    }
                }
                self.hasModelUpdate = false
                self.modelState = .ready
            } catch {
                let nsError = error as NSError
                let channel = Bundle.main.distributionChannel
                plog("⚠️ Karaoke: vocal model download failed channel=\(channel.rawValue) domain=\(nsError.domain) code=\(nsError.code): \(String(describing: error))")
                self.modelFailureReason = AssetPackDownloadFailureText.reason(for: error)
                self.modelState = .failed
            }
            self.downloadTask = nil
        }
    }

    // MARK: Songs

    func state(for song: Song) -> SongState {
        if let state = songStates[song.id] { return state }
        return FileManager.default.fileExists(atPath: Self.stemURL(for: song).path) ? .ready : .idle
    }

    /// Starts separating `song` unless it is cached or already running.
    #if !os(tvOS)
    func prepare(_ song: Song, sourceManager: SourceManager) {
        prepare(song) {
            try await Self.sourceAudioFile(for: song, sourceManager: sourceManager)
        }
    }

    /// The song's own file, the one its stem was separated from. Exporting
    /// the instrumental decodes it the same way again.
    static func sourceAudioFile(for song: Song, sourceManager: SourceManager) async throws -> KaraokeAudioFile {
        if let cached = await sourceManager.cachedURLForBackgroundRead(for: song) {
            try Task.checkCancellation()
            return KaraokeAudioFile(url: cached)
        }
        let connector = try await sourceManager.auxiliaryConnector(for: song)
        if let processor = connector as? any TemporaryAudioProcessingConnector {
            return KaraokeAudioFile(
                url: try await processor.temporaryAudioProcessingURL(for: song.filePath),
                removeAfterDecoding: true
            )
        }
        let startedAt = Date()
        let url = try await connector.localURL(for: song.filePath)
        // 本机文件夹放在 iCloud 云盘、这首被系统腾到云端了:先下回来(和起播一样),
        // 不然系统解码器打不开它,这首会被记成「解不了码」,这次打开 App 里都不再试。
        if url.isFileURL, await UbiquitousPlaybackFile.needsDownload(url) {
            plog("🎤 Karaoke: \(song.id.prefix(8)) is in iCloud Drive only; downloading before separation")
            try await UbiquitousPlaybackFile.download(
                url,
                isOffline: { @MainActor in NetworkMonitor.shared.hasDeterminedPath && !NetworkMonitor.shared.isReachable },
                isCurrent: { !Task.isCancelled }
            )
        }
        // 分离完只用伴奏文件。专为这次分离整首下载的原文件解码完就删,
        // 不留在连接器缓存里; 播放等别处先下好的那份照旧留着。
        return KaraokeAudioFile(
            url: url,
            removeAfterDecoding: SourceManager.isOneOffSourceDownload(
                url,
                sourceID: song.sourceID,
                downloadedSince: startedAt
            )
        )
    }
    #endif

    func prepare(_ song: Song, audioFile: @escaping @MainActor () async throws -> KaraokeAudioFile) {
        guard !isRemovingModel, modelState == .ready, jobs[song.id] == nil else { return }
        switch state(for: song) {
        case .ready, .preparing, .separating, .unsupported: return
        case .idle, .failed: break
        }
        if song.duration > Self.maximumDuration {
            songStates[song.id] = .unsupported
            return
        }
        let jobID = UUID()
        jobIDs[song.id] = jobID
        songStates[song.id] = .preparing
        songFailureReasons[song.id] = nil
        let destination = Self.stemURL(for: song)
        let startedAt = Date()
        let logID = String(song.id.prefix(8))
        plog("🎤 Karaoke: separating \(logID)…")
        jobs[song.id] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.jobIDs[song.id] == jobID {
                    self.jobs[song.id] = nil
                    self.jobIDs[song.id] = nil
                    self.holdReasons[song.id] = nil
                    self.scheduleIdleSeparatorUnloadIfNeeded()
                }
            }
            var stage = "queue"
            do {
                try await self.preparationGate.acquire(jobID)
                defer { self.preparationGate.release(jobID) }
                try Task.checkCancellation()
                plog("🎤 Karaoke: \(logID) stage=queue ready elapsed=\(String(format: "%.2f", Date().timeIntervalSince(startedAt)))s")
                stage = "model"
                let modelStartedAt = Date()
                plog("🎤 Karaoke: \(logID) stage=model begin")
                try await self.holdWhileUnavailable(song.id)
                let separator = try await self.loadSeparator()
                plog("🎤 Karaoke: \(logID) stage=model ready elapsed=\(String(format: "%.2f", Date().timeIntervalSince(modelStartedAt)))s")
                try Task.checkCancellation()
                stage = "audio"
                let audioStartedAt = Date()
                plog("🎤 Karaoke: \(logID) stage=audio begin")
                let file = try await audioFile()
                plog("🎤 Karaoke: \(logID) stage=audio ready elapsed=\(String(format: "%.2f", Date().timeIntervalSince(audioStartedAt)))s ownership=\(file.removeAfterDecoding ? "temporary" : "borrowed")")
                stage = "decode"
                let decodeStartedAt = Date()
                plog("🎤 Karaoke: \(logID) stage=decode begin")
                let audio = try await Self.decodeModelAudioFile(
                    file: file, start: song.cueStartTime, end: song.cueEndTime
                )
                defer { try? FileManager.default.removeItem(at: audio.url) }
                plog("🎤 Karaoke: \(logID) stage=decode ready elapsed=\(String(format: "%.2f", Date().timeIntervalSince(decodeStartedAt)))s audio=\(String(format: "%.2f", Double(audio.frames) / Self.modelSampleRate))s")
                try Task.checkCancellation()
                guard self.jobIDs[song.id] == jobID else { throw CancellationError() }
                self.songStates[song.id] = .separating(0)
                let songID = song.id
                stage = "inference"
                let inferenceStartedAt = Date()
                plog("🎤 Karaoke: \(logID) stage=inference begin")
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let temporaryStem = destination.deletingLastPathComponent()
                    .appendingPathComponent("\(jobID.uuidString).partial")
                self.liveStem = (songID, .init(url: temporaryStem))
                defer {
                    if self.liveStem?.file.url == temporaryStem { self.liveStem = nil }
                    try? FileManager.default.removeItem(at: temporaryStem)
                    self.cacheRevision &+= 1
                }
                try await separator.separateVocals(
                    file: audio, outputURL: temporaryStem, songID: songID,
                    progress: { fraction in
                        Task { @MainActor [weak self] in
                            guard let self, self.jobIDs[songID] == jobID,
                                  case .separating = self.songStates[songID] else { return }
                            self.songStates[songID] = .separating(fraction)
                        }
                    },
                    hold: { [weak self] in
                        try await self?.holdWhileUnavailable(songID)
                    },
                    playback: { [weak self] range in
                        #if !os(tvOS)
                        guard let self, self.jobIDs[songID] == jobID else { return nil }
                        if let range { self.liveStem?.file.publish(range) }
                        return KaraokeSingAlong.shared.playbackFrame(for: songID)
                        #else
                        return nil
                        #endif
                    }
                )
                plog("🎤 Karaoke: \(logID) stage=inference ready elapsed=\(String(format: "%.2f", Date().timeIntervalSince(inferenceStartedAt)))s")
                try Task.checkCancellation()
                guard self.jobIDs[song.id] == jobID else { throw CancellationError() }
                stage = "write"
                let writeStartedAt = Date()
                if FileManager.default.fileExists(atPath: destination.path) {
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporaryStem)
                } else {
                    try FileManager.default.moveItem(at: temporaryStem, to: destination)
                }
                plog("🎤 Karaoke: \(logID) stage=write ready elapsed=\(String(format: "%.2f", Date().timeIntervalSince(writeStartedAt)))s")
                self.songStates[song.id] = .ready
                WordLyricsAlignmentService.shared.notifyVocalStemReady(for: song)
                plog("🎤 Karaoke: separated \(logID)… in \(String(format: "%.1f", Date().timeIntervalSince(startedAt)))s")
            } catch {
                guard self.jobIDs[song.id] == jobID else { return }
                switch error {
                case is CancellationError:
                    self.songStates[song.id] = nil
                case KaraokeSeparationError.unreadableAudio, KaraokeSeparationError.tooLong:
                    plog("⚠️ Karaoke: \(logID) unsupported stage=\(stage) reason=\(error) format=\(song.fileFormat.rawValue) duration=\(Int(song.duration))s")
                    self.songStates[song.id] = .unsupported
                case KaraokeSeparationError.modelIncomplete:
                    self.songStates[song.id] = nil
                    self.replacesModelOnDownload = true
                    self.modelFailureReason = KaraokeSeparationError.modelIncomplete.localizedDescription
                    self.modelState = .failed
                default:
                    let nsError = error as NSError
                    plog("⚠️ Karaoke: separation failed for \(logID) stage=\(stage) domain=\(nsError.domain) code=\(nsError.code): \(String(describing: error))")
                    self.songFailureReasons[song.id] = error.localizedDescription
                    self.songStates[song.id] = .failed
                }
            }
        }
    }

    /// Returns once the model may run: not while the device is hot, and on
    /// iOS not while the app is in the background. Checked before the model
    /// is loaded and before every segment.
    private func holdWhileUnavailable(_ songID: String) async throws {
        while let reason = Self.holdReason() {
            if holdReasons[songID] != reason {
                holdReasons[songID] = reason
                plog("🎤 Karaoke: separation paused (\(reason)) \(songID.prefix(8))")
            }
            try await Task.sleep(for: .seconds(reason == .cooling ? 3 : 1))
        }
        if holdReasons.removeValue(forKey: songID) != nil {
            plog("🎤 Karaoke: separation resumed \(songID.prefix(8))")
        }
    }

    private static func holdReason() -> HoldReason? {
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical { return .cooling }
        #if canImport(UIKit)
        if UIApplication.shared.applicationState == .background { return .background }
        #endif
        return nil
    }

    func cancel(_ songID: String) {
        jobs[songID]?.cancel()
    }

    func discardStem(for song: Song) {
        guard jobs[song.id] == nil else { return }
        try? FileManager.default.removeItem(at: Self.stemURL(for: song))
        cacheRevision &+= 1
        songStates[song.id] = nil
        songFailureReasons[song.id] = nil
        onsetCache[song.id] = nil
    }

    #if !os(tvOS)
    func preview(for songID: String, at frame: Int) -> KaraokeStemFile.Preview? {
        guard liveStem?.songID == songID else { return nil }
        return liveStem?.file.window(at: frame)
    }

    /// Read a complete track or a published interval at the playback graph's rate.
    func loadStem(
        for song: Song, graphSampleRate: Double, preview: KaraokeStemFile.Preview? = nil
    ) async -> KaraokeStemTrack? {
        let url = Self.stemURL(for: song)
        let task = Task.detached(priority: .userInitiated) { () -> KaraokeStemTrack? in
            do {
                // 记下最近用过:缓存超上限时从最久没用的删起(`trimCache`)。
                if preview == nil {
                    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                }
                try Task.checkCancellation()
                let reader = try KaraokeStemPCMReader(url: url, preview: preview)
                guard graphSampleRate.isFinite, graphSampleRate > 0 else { return nil }
                let capacity = Int(ceil(Double(reader.frames) * graphSampleRate / reader.sampleRate)) + 4096
                return try KaraokeStemTrack(sampleRate: graphSampleRate, frameCapacity: capacity, preview: preview) { storage in
                    var offset = 0
                    return try Self.readStemPCM(reader, sampleRate: graphSampleRate) { left, right, count in
                        guard offset + count <= capacity else { throw KaraokeSeparationError.unreadableAudio }
                        for index in 0..<count {
                            storage[(offset + index) * 2] = Int16(max(-32_768, min(32_767, (left[index] * 32_767).rounded())))
                            storage[(offset + index) * 2 + 1] = Int16(max(-32_768, min(32_767, (right[index] * 32_767).rounded())))
                        }
                        offset += count
                    }
                }
            } catch { return nil }
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    #endif

    func loadStemSamples(for song: Song, graphSampleRate: Double) async -> (left: [Float], right: [Float])? {
        let url = Self.stemURL(for: song)
        let task = Task.detached(priority: .userInitiated) { () -> (left: [Float], right: [Float])? in
            do {
                let reader = try KaraokeStemPCMReader(url: url)
                guard graphSampleRate.isFinite, graphSampleRate > 0 else { return nil }
                let capacity = Int(ceil(Double(reader.frames) * graphSampleRate / reader.sampleRate)) + 4096
                var left: [Float] = [], right: [Float] = []
                left.reserveCapacity(capacity)
                right.reserveCapacity(capacity)
                _ = try Self.readStemPCM(reader, sampleRate: graphSampleRate) { l, r, count in
                    left.append(contentsOf: UnsafeBufferPointer(start: l, count: count))
                    right.append(contentsOf: UnsafeBufferPointer(start: r, count: count))
                }
                return (left, right)
            } catch { return nil }
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private nonisolated static func readStemPCM(
        _ reader: KaraokeStemPCMReader,
        sampleRate: Double,
        consume: (UnsafePointer<Float>, UnsafePointer<Float>, Int) throws -> Void
    ) throws -> Int {
        var written = 0
        func emit(_ buffer: AVAudioPCMBuffer) throws {
            try Task.checkCancellation()
            guard let channels = buffer.floatChannelData else { throw KaraokeSeparationError.unreadableAudio }
            try consume(channels[0], channels[1], Int(buffer.frameLength))
            written += Int(buffer.frameLength)
        }
        if abs(reader.sampleRate - sampleRate) < 0.5 {
            while let buffer = try reader.read(frames: 8192) { try emit(buffer) }
        } else {
            guard let target = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2),
                  let converter = AVAudioConverter(from: reader.format, to: target),
                  let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 8192) else {
                throw KaraokeSeparationError.unreadableAudio
            }
            var emptyPasses = 0
            while true {
                try Task.checkCancellation()
                output.frameLength = 0
                var conversionError: NSError?
                let status = converter.convert(to: output, error: &conversionError) { count, inputStatus in
                    do {
                        guard let buffer = try reader.read(frames: count) else {
                            inputStatus.pointee = .endOfStream
                            return nil
                        }
                        inputStatus.pointee = .haveData
                        return buffer
                    } catch {
                        reader.failure = error
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                }
                if let failure = reader.failure { throw failure }
                if let conversionError { throw conversionError }
                guard status != .error else { throw KaraokeSeparationError.unreadableAudio }
                if output.frameLength > 0 {
                    try emit(output)
                    emptyPasses = 0
                } else { emptyPasses += 1 }
                if status == .endOfStream { break }
                guard emptyPasses < 3 else { throw KaraokeSeparationError.unreadableAudio }
            }
        }
        return written
    }

    /// Syllable onsets of a separated song's vocal, for timing line-level
    /// lyrics word by word. Computed once per song and kept in memory.
    func onsets(for song: Song) async -> [KaraokeOnset]? {
        if let cached = onsetCache[song.id] { return cached }
        guard state(for: song) == .ready else { return nil }
        let url = Self.stemURL(for: song)
        let onsets = await Task.detached(priority: .utility) { () -> [KaraokeOnset]? in
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let stem = KaraokeStemFile.decodeMono(data) else { return nil }
            return KaraokeOnsetDetector.onsets(in: stem.samples, sampleRate: stem.header.sampleRate)
        }.value
        if let onsets {
            if onsetCache.count > 20 { onsetCache.removeAll() }
            onsetCache[song.id] = onsets
        }
        return onsets
    }

    // MARK: Cache

    nonisolated static var cacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KaraokeStems", isDirectory: true)
    }

    /// Keyed by song, file identity and model build, so an edited file or a
    /// new model never reuses a stale stem.
    nonisolated static func stemURL(for song: Song) -> URL {
        let modified = song.lastModified.map { Int($0.timeIntervalSince1970) } ?? 0
        let cue = song.cueStartTime.flatMap { Int(exactly: ($0 * 1000).rounded(.towardZero)) }.map { "-c\($0)" } ?? ""
        let name = "\(song.id)-\(song.fileSize)-\(modified)\(cue)-\(KaraokeVocalModel.cacheVersion).kvst"
        return cacheDirectory.appendingPathComponent(name)
    }

    nonisolated static func cacheSizeBytes(in directory: URL = cacheDirectory) throws -> Int64 {
        let files: [URL]
        do { files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey]) }
        catch CocoaError.fileReadNoSuchFile { return 0 }
        return try files.reduce(0) { total, url in
            do { return total + Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
            catch CocoaError.fileReadNoSuchFile { return total }
        }
    }

    /// 伴唱一直开着时每首歌都留一份人声轨,缓存会越攒越多:超过上限就从最久没用过的删起
    /// (装进播放图时会更新修改时间),`keeping` 里的(正在放、接下来要放的)不删。
    func trimCache(maximumBytes: Int64, keeping: [Song]) async {
        let removed = await Task.detached(priority: .utility) { () -> Int in
            // 缓存目录与要留的文件名也在这里取:取目录要查文件系统,启动时磁盘忙,在主线程上卡过两百毫秒。
            let directory = Self.cacheDirectory
            let kept = Set(keeping.map { Self.stemURL(for: $0).lastPathComponent })
            let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: Array(keys)
            ) else { return 0 }
            var entries = files.compactMap { url -> (url: URL, size: Int64, used: Date)? in
                guard url.pathExtension == "kvst", let values = try? url.resourceValues(forKeys: keys) else { return nil }
                return (url: url, size: Int64(values.fileSize ?? 0), used: values.contentModificationDate ?? .distantPast)
            }
            var total = entries.reduce(Int64(0)) { $0 + $1.size }
            guard total > maximumBytes else { return 0 }
            entries.sort { $0.used < $1.used }
            var removed = 0
            for entry in entries {
                guard total > maximumBytes else { break }
                guard !kept.contains(entry.url.lastPathComponent) else { continue }
                if (try? FileManager.default.removeItem(at: entry.url)) != nil {
                    total -= entry.size
                    removed += 1
                }
            }
            return removed
        }.value
        guard removed > 0 else { return }
        cacheRevision &+= 1
        // 删掉的歌回到「没分离」:没有记录的歌 `state(for:)` 按文件在不在判断。
        songStates = songStates.filter { $0.value != .ready }
        onsetCache.removeAll()
        plog("🎤 Karaoke: trimmed \(removed) cached stems to stay under \(maximumBytes / 1_000_000) MB")
    }

    func cancelSeparations() {
        for job in jobs.values { job.cancel() }
        jobs.removeAll()
        jobIDs.removeAll()
        liveStem = nil
        songStates.removeAll()
        songFailureReasons.removeAll()
        holdReasons.removeAll()
        onsetCache.removeAll()
        unloadIdleSeparatorNow()
    }

    func clearCache() async throws {
        cancelSeparations()
        // 等旧任务关闭临时音轨后再清理，避免误删新任务正在写的文件。
        let id = UUID()
        try await preparationGate.acquire(id)
        defer { preparationGate.release(id) }
        try await Task.detached(priority: .utility) { try Self.removeCachedStems() }.value
        cacheRevision &+= 1
    }

    nonisolated static func removeCachedStems(in directory: URL = cacheDirectory) throws {
        do { try FileManager.default.removeItem(at: directory) }
        catch CocoaError.fileNoSuchFile {}
    }

    // MARK: Work

    /// Locating, compiling and loading the model takes a second or two;
    /// never on the main thread.
    private func loadSeparator() async throws -> KaraokeVocalSeparator {
        separatorIdleUnloadTask?.cancel()
        separatorIdleUnloadTask = nil
        if let separator { return separator }
        let load = separatorLoad ?? startLoadingSeparator()
        separatorLoad = load
        do {
            let created = try await load.value
            // Not kept when the model was removed meanwhile.
            if separatorLoad == load {
                separatorLoad = nil
                separator = created
            }
            return created
        } catch {
            if separatorLoad == load { separatorLoad = nil }
            throw error
        }
    }

    private func startLoadingSeparator() -> Task<KaraokeVocalSeparator, Error> {
        let computeUnits = KaraokeModelLoadGuard.beginLoad()
        runsModelOnCPU = computeUnits == .cpuOnly
        let unitsName = computeUnits == .cpuOnly ? "cpuOnly" : "cpuAndGPU"
        plog("🎤 Karaoke: loading vocal model units=\(unitsName)")
        return Task.detached(priority: .userInitiated) {
            defer { KaraokeModelLoadGuard.endLoad() }
            let startedAt = Date()
            let separator = try KaraokeVocalSeparator(
                modelURL: KaraokeVocalModel.resolveModelURL(),
                computeUnits: computeUnits
            )
            plog("🎤 Karaoke: vocal model loaded units=\(unitsName) in \(String(format: "%.1f", Date().timeIntervalSince(startedAt)))s")
            return separator
        }
    }
}

private final class KaraokeStemPCMReader: @unchecked Sendable {
    let format: AVAudioFormat
    let frames: Int
    let sampleRate: Double
    var failure: Error?
    private let data: Data
    private let buffer: AVAudioPCMBuffer
    private var offset = 0

    init(url: URL, preview: KaraokeStemFile.Preview? = nil) throws {
        let data = try preview?.read() ?? Data(contentsOf: url, options: .mappedIfSafe)
        guard let header = KaraokeStemFile.header(of: data), header.sampleRate > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: header.sampleRate, channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw KaraokeSeparationError.unreadableAudio
        }
        self.data = data
        self.format = format
        self.buffer = buffer
        frames = header.frames
        sampleRate = header.sampleRate
    }

    func read(frames requested: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        try Task.checkCancellation()
        guard offset < frames else { return nil }
        let count = min(frames - offset, Int(min(8192, requested)))
        guard count > 0, let samples = KaraokeStemFile.decodeFrames(data, range: offset..<(offset + count)),
              let channels = buffer.floatChannelData else { throw KaraokeSeparationError.unreadableAudio }
        samples.left.withUnsafeBufferPointer { channels[0].update(from: $0.baseAddress!, count: count) }
        samples.right.withUnsafeBufferPointer { channels[1].update(from: $0.baseAddress!, count: count) }
        buffer.frameLength = AVAudioFrameCount(count)
        offset += count
        return buffer
    }
}
