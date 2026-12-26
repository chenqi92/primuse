@preconcurrency import AVFoundation
import Foundation
import PrimuseKit
import SFBAudioEngine

actor ReplayGainAnalysisService {
    static let shared = ReplayGainAnalysisService()

    private struct PendingJob {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<ReplayGainLoudnessMeasurement, Error>] = [:]
        var cancelledWaiters: Set<UUID> = []
    }

    private var pending: [String: PendingJob] = [:]
    private var preparations: [UUID: Set<String>] = [:]
    private var stateRevision: UInt64 = 0
    private var stateWaiters: [UUID: CheckedContinuation<UInt64, Never>] = [:]
    private let supportsSong: @MainActor @Sendable (Song) -> Bool
    private let cachedMeasurement: @Sendable (Song, URL?) async -> ReplayGainLoudnessMeasurement?
    private let storeMeasurement: @Sendable (ReplayGainLoudnessMeasurement, Song, URL) async -> Void
    private let analyzeFile: @Sendable (URL, Song) async throws -> ReplayGainLoudnessMeasurement

    init(
        supportsSong: @escaping @MainActor @Sendable (Song) -> Bool = ReplayGainAnalysisService.supports,
        cachedMeasurement: @escaping @Sendable (Song, URL?) async -> ReplayGainLoudnessMeasurement? = { song, url in
            await ReplayGainAnalysisCache.shared.measurement(for: song, fileURL: url)
        },
        storeMeasurement: @escaping @Sendable (ReplayGainLoudnessMeasurement, Song, URL) async -> Void = { value, song, url in
            await ReplayGainAnalysisCache.shared.store(value, for: song, fileURL: url)
        },
        analyzeFile: @escaping @Sendable (URL, Song) async throws -> ReplayGainLoudnessMeasurement = { url, song in
            try await ReplayGainFileAnalyzer.analyze(url: url, song: song)
        }
    ) {
        self.supportsSong = supportsSong
        self.cachedMeasurement = cachedMeasurement
        self.storeMeasurement = storeMeasurement
        self.analyzeFile = analyzeFile
    }

    typealias Status = ReplayGainAnalysisStatus

    @MainActor static func supports(_ song: Song) -> Bool {
        ReplayGainPolicy.supports(song, contentKind: SpokenWordStore.shared.kind(for: song))
    }

    func status(for song: Song) async -> Status {
        await statusSnapshot(for: song).status
    }

    func statusSnapshot(for song: Song) async -> (status: Status, revision: UInt64) {
        let revision = stateRevision
        guard await supportsSong(song) else { return (.unavailable, revision) }
        if await cachedMeasurement(song, nil) != nil { return (.cached, stateRevision) }
        let key = ReplayGainAnalysisCache.key(for: song)
        if pending[key] != nil { return (.analyzing, stateRevision) }
        let queued = preparations.values.contains { $0.contains(key) }
        return (queued ? .queued : .unavailable, stateRevision)
    }

    /// 挂起等待分析状态发生变更，避免界面侧按固定周期轮询。任务取消时立刻解除等待。
    func waitForStateChange(after revision: UInt64) async -> UInt64 {
        if stateRevision != revision || Task.isCancelled { return stateRevision }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if stateRevision != revision || Task.isCancelled {
                    continuation.resume(returning: stateRevision)
                    return
                }
                stateWaiters[waiterID] = continuation
            }
        } onCancel: {
            Task { await self.cancelStateWaiter(waiterID) }
        }
    }

    private func cancelStateWaiter(_ waiterID: UUID) {
        if let continuation = stateWaiters.removeValue(forKey: waiterID) {
            continuation.resume(returning: stateRevision)
        }
    }

    private func signalStateChange() {
        stateRevision &+= 1
        let revision = stateRevision
        let waiters = stateWaiters
        stateWaiters.removeAll(keepingCapacity: true)
        for continuation in waiters.values {
            continuation.resume(returning: revision)
        }
    }

    func pendingWaiterCount(for song: Song) -> Int {
        pending[ReplayGainAnalysisCache.key(for: song)]?.waiters.count ?? 0
    }

    /// Produces cache entries only. Playback takes a snapshot before starting
    /// and must never be changed by an analysis finishing later.
    func prepare(
        _ songs: [Song],
        knownFiles: [String: URL] = [:],
        audioFile: @MainActor @Sendable (Song) async throws -> KaraokeAudioFile?
    ) async throws {
        let songs = await MainActor.run { songs.filter { Self.supports($0) && !$0.isStreamDescriptor } }
        let preparationID = UUID()
        preparations[preparationID] = Set(songs.map { ReplayGainAnalysisCache.key(for: $0) })
        signalStateChange()
        defer {
            preparations[preparationID] = nil
            signalStateChange()
        }
        for song in songs {
            try Task.checkCancellation()
            guard await Self.supports(song) else { continue }
            let key = ReplayGainAnalysisCache.key(for: song)
            defer {
                preparations[preparationID]?.remove(key)
                signalStateChange()
            }
            let local = knownFiles[key]
            if await ReplayGainAnalysisCache.shared.measurement(for: song, fileURL: local) != nil { continue }
            do {
                guard let file = try await audioFile(song) else { continue }
                defer { if file.removeAfterDecoding { try? FileManager.default.removeItem(at: file.url) } }
                try Task.checkCancellation()
                _ = try await analyze(song, url: file.url)
                plog("ReplayGain analysis cached for '\(song.title)'")
            } catch {
                try Task.checkCancellation()
                plog("ReplayGain analysis unavailable: \(type(of: error))")
            }
        }
    }

    func analyze(_ song: Song, url: URL) async throws -> ReplayGainLoudnessMeasurement {
        try Task.checkCancellation()
        guard await supportsSong(song) else { throw ReplayGainFileAnalyzer.Failure.unsupportedContent }
        if let cached = await cachedMeasurement(song, url) { return cached }
        try Task.checkCancellation()
        let key = ReplayGainAnalysisCache.key(for: song)
        let jobID: UUID
        if let existing = pending[key], !existing.task.isCancelled {
            jobID = existing.id
        } else {
            let newID = UUID()
            let analyzeFile = self.analyzeFile
            let storeMeasurement = self.storeMeasurement
            let task = Task<Void, Never> { [weak self] in
                let result: Result<ReplayGainLoudnessMeasurement, Error>
                do {
                    let value = try await analyzeFile(url, song)
                    try Task.checkCancellation()
                    await storeMeasurement(value, song, url)
                    result = .success(value)
                } catch {
                    result = .failure(error)
                }
                await self?.finishPendingJob(key: key, jobID: newID, result: result)
            }
            pending[key] = PendingJob(id: newID, task: task)
            jobID = newID
            signalStateChange()
        }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                registerWaiter(
                    key: key,
                    jobID: jobID,
                    waiterID: waiterID,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { await self.cancelWaiter(key: key, jobID: jobID, waiterID: waiterID) }
        }
    }

    private func registerWaiter(
        key: String,
        jobID: UUID,
        waiterID: UUID,
        continuation: CheckedContinuation<ReplayGainLoudnessMeasurement, Error>
    ) {
        guard var job = pending[key], job.id == jobID else {
            continuation.resume(throwing: CancellationError())
            return
        }
        if Task.isCancelled || job.cancelledWaiters.remove(waiterID) != nil {
            pending[key] = job
            continuation.resume(throwing: CancellationError())
            cancelPendingJobIfUnwatched(key: key, jobID: jobID)
            return
        }
        job.waiters[waiterID] = continuation
        pending[key] = job
    }

    private func cancelWaiter(key: String, jobID: UUID, waiterID: UUID) {
        guard var job = pending[key], job.id == jobID else { return }
        if let continuation = job.waiters.removeValue(forKey: waiterID) {
            pending[key] = job
            continuation.resume(throwing: CancellationError())
            cancelPendingJobIfUnwatched(key: key, jobID: jobID)
        } else {
            job.cancelledWaiters.insert(waiterID)
            pending[key] = job
        }
    }

    private func cancelPendingJobIfUnwatched(key: String, jobID: UUID) {
        guard let job = pending[key], job.id == jobID, job.waiters.isEmpty else { return }
        pending[key] = nil
        job.task.cancel()
        signalStateChange()
    }

    private func finishPendingJob(
        key: String,
        jobID: UUID,
        result: Result<ReplayGainLoudnessMeasurement, Error>
    ) {
        guard let job = pending[key], job.id == jobID else { return }
        pending[key] = nil
        signalStateChange()
        for continuation in job.waiters.values {
            continuation.resume(with: result)
        }
    }

    static func cachedAdjustment(for song: Song, mode: ReplayGainMode, album: [Song], url: URL? = nil) async -> ReplayGainAdjustment {
        await cachedSnapshot(for: song, mode: mode, album: album, url: url)?.values ?? .init()
    }

    static func cachedSnapshot(for song: Song, mode: ReplayGainMode, album: [Song], url: URL? = nil) async -> ReplayGainPlaybackSnapshot? {
        guard await supports(song) else { return nil }
        guard let track = await ReplayGainAnalysisCache.shared.measurement(for: song, fileURL: url) else { return nil }
        if mode == .album, !album.isEmpty,
           let measurement = await ReplayGainAnalysisCache.shared.albumMeasurement(for: album) {
            return .init(mode: .album, values: measurement.adjustment, origin: .analysis)
        }
        return .init(mode: .track, values: track.adjustment, origin: .analysis)
    }
}

final class ReplayGainAnalysisBudget: @unchecked Sendable {
    private let lock = NSCondition()
    private var cancelled = false
    private var bridge: FFmpegDecoderBridge?
    private var workStarted = ProcessInfo.processInfo.systemUptime
    static let dutyCycle = 0.15

    func cancel() {
        lock.lock()
        cancelled = true
        bridge?.cancel()
        lock.broadcast()
        lock.unlock()
    }

    func install(_ value: FFmpegDecoderBridge?) {
        lock.lock()
        bridge = value
        if cancelled { bridge?.cancel() }
        lock.unlock()
    }

    func check() throws {
        lock.lock()
        let value = cancelled
        lock.unlock()
        if value { throw CancellationError() }
    }

    func beginWork() { workStarted = ProcessInfo.processInfo.systemUptime }

    /// Utility QoS sets priority, not a CPU limit. Account for decoding and
    /// measurement together, and let cancellation wake the worker immediately.
    func pace() throws {
        let work = ProcessInfo.processInfo.systemUptime - workStarted
        guard work >= 0.005 else { return try check() }
        let effectiveDuty = PlaybackResourcePriorityController.effectiveBackgroundDutyCycle(base: Self.dutyCycle)
        let deadline = ProcessInfo.processInfo.systemUptime + work * (1 / effectiveDuty - 1)
        lock.lock()
        defer { lock.unlock() }
        while !cancelled {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { break }
            _ = lock.wait(until: Date(timeIntervalSinceNow: remaining))
        }
        if cancelled { throw CancellationError() }
        workStarted = ProcessInfo.processInfo.systemUptime
    }
}

enum ReplayGainFileAnalyzer {
    // Synchronous file decoders never run on the main actor or the
    // cooperative pool. Serialize jobs and pace their work on this lane.
    private static let lane = DispatchQueue(label: "com.welape.primuse.replaygain", qos: .utility)
    enum Failure: Error { case unreadable, unsupportedChannels, unsupportedContent, incomplete }

    static func analyze(url: URL, song: Song) async throws -> ReplayGainLoudnessMeasurement {
        guard url.isFileURL else { throw Failure.unreadable }
        let cancellation = ReplayGainAnalysisBudget()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lane.async {
                    continuation.resume(with: Result {
                        try cancellation.check()
                        cancellation.beginWork()
                        let cueStart = max(0, song.cueStartTime.flatMap { $0.isFinite ? $0 : nil } ?? 0)
                        var accumulator = Accumulator(song: song)
                        do {
                            try analyzeWithFFmpeg(
                                url: url,
                                cueStart: cueStart,
                                cancellation: cancellation,
                                accumulator: &accumulator
                            )
                        } catch {
                            try cancellation.check()
                            // SFB also handles tracker modules and formats
                            // unavailable in a particular FFmpeg build.
                            accumulator = Accumulator(song: song)
                            let decoder: AudioDecoder
                            if AudioFormat.from(fileExtension: url.pathExtension)?.isTrackerModule == true {
                                decoder = try AudioDecoder(url: url, decoderName: .module)
                            } else {
                                decoder = try AudioDecoder(url: url)
                            }
                            try decoder.open()
                            defer { try? decoder.close() }
                            if cueStart > 0.05, decoder.supportsSeeking {
                                let rate = decoder.processingFormat.sampleRate
                                if rate.isFinite, rate > 0 {
                                    let targetFrame = AVAudioFramePosition((cueStart * rate).rounded(.down))
                                    if targetFrame > 0, (try? decoder.seek(to: targetFrame)) != nil {
                                        accumulator.anchor(at: Double(targetFrame) / rate)
                                    }
                                }
                            }
                            guard let buffer = AVAudioPCMBuffer(pcmFormat: decoder.processingFormat, frameCapacity: 8192) else {
                                throw Failure.unreadable
                            }
                            while true {
                                try cancellation.check()
                                let finished = try autoreleasepool { () -> Bool in
                                    try decoder.decode(into: buffer, length: 8192)
                                    if buffer.frameLength == 0 { return true }
                                    return try accumulator.append(buffer)
                                }
                                if finished { break }
                                try cancellation.pace()
                            }
                        }
                        try cancellation.check()
                        guard let value = accumulator.analyzer?.measurement else { throw Failure.incomplete }
                        return value
                    })
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    private enum FFmpegReadOutcome {
        case continueReading
        case finished
        case retryFromBeginning
    }

    private static func analyzeWithFFmpeg(
        url: URL,
        cueStart: Double,
        cancellation: ReplayGainAnalysisBudget,
        accumulator: inout Accumulator
    ) throws {
        var bridge = try FFmpegDecoderBridge(url: url, ioTimeout: 10)
        cancellation.install(bridge)
        defer { cancellation.install(nil) }
        var soughtToStart = false
        if cueStart > 0.05 {
            do {
                try bridge.seek(toTime: cueStart)
                soughtToStart = true
            } catch {
                try cancellation.check()
                // seekToTime may close the decoder if packet-scan reopen fails; reopen from 0.
                bridge = try FFmpegDecoderBridge(url: url, ioTimeout: 10)
                cancellation.install(bridge)
            }
        }
        var anchored = false
        while true {
            try cancellation.check()
            let outcome: FFmpegReadOutcome = try autoreleasepool {
                let result = try bridge.readNextBuffer()
                guard let buffer = result.buffer, buffer.frameLength > 0 else { return .finished }
                if !anchored {
                    anchored = true
                    if soughtToStart {
                        if result.hasPresentationTime, result.presentationTime.isFinite {
                            if result.presentationTime > cueStart + 0.05 {
                                return .retryFromBeginning
                            }
                            accumulator.anchor(at: result.presentationTime)
                        } else {
                            accumulator.anchor(at: cueStart)
                        }
                    }
                }
                return try accumulator.append(buffer) ? .finished : .continueReading
            }
            switch outcome {
            case .continueReading:
                try cancellation.pace()
            case .finished:
                return
            case .retryFromBeginning:
                accumulator = Accumulator(song: accumulator.song)
                bridge = try FFmpegDecoderBridge(url: url, ioTimeout: 10)
                cancellation.install(bridge)
                soughtToStart = false
                anchored = true
            }
        }
    }

    private struct Accumulator {
        let song: Song
        var analyzer: ReplayGainLoudnessAnalyzer?
        private var elapsed = 0.0
        private var sampleRate: Double?

        init(song: Song) { self.song = song }

        mutating func anchor(at seconds: Double) {
            elapsed = max(0, seconds)
        }

        mutating func append(_ buffer: AVAudioPCMBuffer) throws -> Bool {
            let format = buffer.format
            let rate = format.sampleRate
            guard rate.isFinite, (8000...768000).contains(rate) else { throw Failure.unreadable }
            let channels = Int(format.channelCount)
            if let sampleRate, sampleRate != rate { throw Failure.unreadable }
            sampleRate = rate
            if analyzer == nil {
                analyzer = ReplayGainLoudnessAnalyzer(sampleRate: rate, channelWeights: try weights(format))
            }
            let frames = Int(buffer.frameLength)
            let start = max(0, song.cueStartTime.flatMap { $0.isFinite ? $0 : nil } ?? 0)
            let end = song.cueEndTime.flatMap { $0.isFinite && $0 > start ? $0 : nil } ?? .infinity
            let lower = Int(min(Double(frames), max(0, ((start - elapsed) * rate).rounded(.up))))
            let upper = Int(min(Double(frames), max(0, ((end - elapsed) * rate).rounded(.up))))
            defer { elapsed += Double(frames) / rate }
            guard upper > lower else { return elapsed >= end }
            let buffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            var planar = Array(repeating: [Float](), count: channels)
            for channel in 0..<channels {
                let data = buffers[format.isInterleaved ? 0 : channel].mData
                guard let data else { throw Failure.unreadable }
                planar[channel].reserveCapacity(upper - lower)
                for frame in lower..<upper {
                    let offset = format.isInterleaved ? frame * channels + channel : frame
                    let sample: Float
                    switch format.commonFormat {
                    case .pcmFormatFloat32: sample = data.assumingMemoryBound(to: Float.self)[offset]
                    case .pcmFormatFloat64: sample = Float(data.assumingMemoryBound(to: Double.self)[offset])
                    case .pcmFormatInt16: sample = Float(data.assumingMemoryBound(to: Int16.self)[offset]) / 32768
                    case .pcmFormatInt32: sample = Float(Double(data.assumingMemoryBound(to: Int32.self)[offset]) / 2147483648)
                    default: throw Failure.unreadable
                    }
                    planar[channel].append(sample)
                }
            }
            analyzer?.append(planarSamples: planar)
            return elapsed + Double(frames) / rate >= end
        }

        private func weights(_ format: AVAudioFormat) throws -> [Double] {
            let count = Int(format.channelCount)
            if count <= 2 { return Array(repeating: 1, count: count) }
            // Expand Core Audio's named layouts so LFE is excluded and rear /
            // side channels receive the BS.1770 surround weighting.
            guard let layout = format.channelLayout else { throw Failure.unsupportedChannels }
            var tag = layout.layoutTag
            if tag == kAudioChannelLayoutTag_UseChannelDescriptions {
                guard layout.layout.pointee.mNumberChannelDescriptions == count else { throw Failure.unsupportedChannels }
                return weights(descriptions: UnsafeRawPointer(layout.layout), count: count)
            }
            var size: UInt32 = 0
            guard AudioFormatGetPropertyInfo(kAudioFormatProperty_ChannelLayoutForTag, 4, &tag, &size) == noErr else {
                throw Failure.unsupportedChannels
            }
            let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioChannelLayout>.alignment)
            defer { storage.deallocate() }
            guard AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutForTag, 4, &tag, &size, storage) == noErr else {
                throw Failure.unsupportedChannels
            }
            let expanded = storage.assumingMemoryBound(to: AudioChannelLayout.self)
            guard expanded.pointee.mNumberChannelDescriptions == count else { throw Failure.unsupportedChannels }
            return weights(descriptions: UnsafeRawPointer(storage), count: count)
        }

        private func weights(descriptions storage: UnsafeRawPointer, count: Int) -> [Double] {
            let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
            let descriptions = storage.advanced(by: offset).assumingMemoryBound(to: AudioChannelDescription.self)
            return (0..<count).map { channel in
                switch descriptions[channel].mChannelLabel {
                case kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LFE2: return 0
                case kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
                     kAudioChannelLabel_LeftSurroundDirect, kAudioChannelLabel_RightSurroundDirect,
                     kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight,
                     kAudioChannelLabel_CenterSurround: return 1.41
                default: return 1
                }
            }
        }
    }
}
