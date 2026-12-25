@preconcurrency import AVFoundation
import Foundation
import PrimuseKit
import SFBAudioEngine

/// 一次整首分析的结果和各段耗时（DEBUG 日志、耗时测试用）。
struct SongScriptAnalysisReport: Sendable {
    var script: SongScript?
    /// 解码加转采样率。
    var decodeSeconds: TimeInterval = 0
    /// 逐帧前端（`SongScriptAnalyzer.append`）。
    var featureSeconds: TimeInterval = 0
    /// SoundAnalysis。
    var soundSeconds: TimeInterval = 0
    /// 节拍、段落、分组、贴类型（`finish`）。
    var structureSeconds: TimeInterval = 0
    /// 限速与发热暂停歇掉的时间（不算计算）。
    var pausedSeconds: TimeInterval = 0
    /// 从开始到结束的墙钟时间。
    var wallSeconds: TimeInterval = 0
    /// 喂进分析器的长度。
    var analyzedSeconds: TimeInterval = 0
    var soundAvailable = false

    var computeSeconds: TimeInterval { decodeSeconds + featureSeconds + soundSeconds + structureSeconds }
}

/// 读本机文件做整首分析：解码一遍，转成 22050 Hz 单声道，同时喂 Kit 的分析器和声音分类器。
///
/// - `file://`：先用播放时的 FFmpeg 解码器（跳到分析区间起点），打不开再退 SFB（从头解、丢掉区间之前的）。
/// - `ipod-library://`（系统资料库导入的非 DRM 歌）：AVAssetReader 直接按区间读出 22050 Hz 单声道。
/// - 只在这里的串行队列上跑，不碰主线程，也不占协作线程池；按预算限速、发热暂停、可取消。
enum SongScriptFileAnalyzer {
    private static let lane = DispatchQueue(label: "com.welape.primuse.songscript", qos: .utility)
    static let chunkFrames: AVAudioFrameCount = 8192
    enum Failure: Error { case unreadable }

    static func analyze(
        url: URL,
        window: SongScriptAnalysisPolicy.Window,
        budget: SongScriptWorkBudget,
        qos: DispatchQoS = .utility,
        tagsSound: Bool = true
    ) async throws -> SongScriptAnalysisReport {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let work = DispatchWorkItem(qos: qos, flags: .enforceQoS) {
                    continuation.resume(with: Result {
                        try run(url: url, window: window, budget: budget, tagsSound: tagsSound)
                    })
                }
                lane.async(execute: work)
            }
        } onCancel: {
            budget.cancel()
        }
    }

    static func run(
        url: URL,
        window: SongScriptAnalysisPolicy.Window,
        budget: SongScriptWorkBudget,
        tagsSound: Bool
    ) throws -> SongScriptAnalysisReport {
        try budget.check()
        budget.beginWork()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: SongScriptAnalyzer.sampleRate, channels: 1) else {
            throw Failure.unreadable
        }
        let analyzer = SongScriptAnalyzer(startTime: window.songStart)
        let tagger = tagsSound ? SongScriptSoundTagger(format: format) : nil
        var report = SongScriptAnalysisReport()
        report.soundAvailable = tagger != nil
        let limit = (window.fileEnd.map { $0 - window.fileStart } ?? SongScriptAnalysisPolicy.maximumDuration + 1)
        let maximumFrames = AVAudioFramePosition(min(limit, SongScriptAnalysisPolicy.maximumDuration + 1)
            * SongScriptAnalyzer.sampleRate)
        var fed: AVAudioFramePosition = 0
        let sink: (AVAudioPCMBuffer) throws -> Bool = { buffer in
            let room = maximumFrames - fed
            guard room > 0 else { return true }
            if AVAudioFramePosition(buffer.frameLength) > room { buffer.frameLength = AVAudioFrameCount(room) }
            guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return false }
            var mark = ProcessInfo.processInfo.systemUptime
            analyzer.append(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            let now = ProcessInfo.processInfo.systemUptime
            report.featureSeconds += now - mark
            mark = now
            tagger?.analyze(buffer)
            report.soundSeconds += ProcessInfo.processInfo.systemUptime - mark
            fed += AVAudioFramePosition(buffer.frameLength)
            mark = ProcessInfo.processInfo.systemUptime
            try budget.pace()
            report.pausedSeconds += ProcessInfo.processInfo.systemUptime - mark
            return fed >= maximumFrames
        }
        let started = ProcessInfo.processInfo.systemUptime
        if url.isFileURL {
            try decodeFile(url: url, window: window, target: format, budget: budget, sink: sink)
        } else {
            try readAsset(url: url, window: window, target: format, budget: budget, sink: sink)
        }
        try budget.check()
        report.decodeSeconds = max(0, ProcessInfo.processInfo.systemUptime - started
            - report.featureSeconds - report.soundSeconds - report.pausedSeconds)
        report.analyzedSeconds = analyzer.analyzedDuration
        let structureStart = ProcessInfo.processInfo.systemUptime
        var script = analyzer.finish()
        if var finished = script, let tagger {
            let soundStart = ProcessInfo.processInfo.systemUptime
            if let windows = tagger.finish() { finished.attachCues(windows) }
            report.soundSeconds += ProcessInfo.processInfo.systemUptime - soundStart
            script = finished
        }
        report.structureSeconds = ProcessInfo.processInfo.systemUptime - structureStart
        report.wallSeconds = ProcessInfo.processInfo.systemUptime - started
        report.script = script
        return report
    }

    // MARK: 文件

    private static func decodeFile(
        url: URL,
        window: SongScriptAnalysisPolicy.Window,
        target: AVAudioFormat,
        budget: SongScriptWorkBudget,
        sink: (AVAudioPCMBuffer) throws -> Bool
    ) throws {
        do {
            var bridge = try FFmpegDecoderBridge(url: url, ioTimeout: 10)
            budget.install(bridge)
            defer { budget.install(nil) }
            var origin = 0.0
            if window.fileStart > 0.05 {
                do {
                    try bridge.seek(toTime: window.fileStart)
                    origin = window.fileStart
                } catch {
                    try budget.check()
                    // seekToTime may close the bridge when packet-scan reopen fails; reopen at 0.
                    bridge = try FFmpegDecoderBridge(url: url, ioTimeout: 10)
                    budget.install(bridge)
                    origin = 0
                }
            }
            var anchored = false
            let source = PullSource {
                try budget.check()
                return try autoreleasepool {
                    let result = try bridge.readNextBuffer()
                    guard let buffer = result.buffer, buffer.frameLength > 0 else { return nil }
                    if !anchored {
                        anchored = true
                        if result.hasPresentationTime, result.presentationTime.isFinite { origin = result.presentationTime }
                    }
                    return buffer
                }
            }
            try convert(source: source, origin: { origin }, window: window, target: target, sink: sink)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try budget.check()
            // FFmpeg 打不开的（个别格式、个别编译选项）交给 SFB，从头解，丢掉区间之前的。
            let decoder: AudioDecoder
            if AudioFormat.from(fileExtension: url.pathExtension)?.isTrackerModule == true {
                decoder = try AudioDecoder(url: url, decoderName: .module)
            } else {
                decoder = try AudioDecoder(url: url)
            }
            try decoder.open()
            defer { try? decoder.close() }
            guard let scratch = AVAudioPCMBuffer(pcmFormat: decoder.processingFormat, frameCapacity: chunkFrames) else {
                throw Failure.unreadable
            }
            let source = PullSource {
                try budget.check()
                try decoder.decode(into: scratch, length: chunkFrames)
                guard scratch.frameLength > 0,
                      let copy = AVAudioPCMBuffer(pcmFormat: scratch.format, frameCapacity: scratch.frameLength) else {
                    return nil
                }
                copy.frameLength = scratch.frameLength
                let channels = Int(scratch.format.channelCount)
                let bytes = Int(scratch.frameLength) * Int(scratch.format.streamDescription.pointee.mBytesPerFrame)
                let from = UnsafeMutableAudioBufferListPointer(scratch.mutableAudioBufferList)
                let to = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
                for index in 0..<min(from.count, to.count, max(channels, 1)) {
                    if let source = from[index].mData, let destination = to[index].mData {
                        memcpy(destination, source, min(bytes, Int(from[index].mDataByteSize)))
                    }
                }
                return copy
            }
            try convert(source: source, origin: { 0 }, window: window, target: target, sink: sink)
        }
    }

    /// 解码器给的缓冲（任意格式）→ 22050 Hz 单声道，裁到分析区间，一块块交给 `sink`。
    private static func convert(
        source: PullSource,
        origin: () -> TimeInterval,
        window: SongScriptAnalysisPolicy.Window,
        target: AVAudioFormat,
        sink: (AVAudioPCMBuffer) throws -> Bool
    ) throws {
        guard let first = try source.read() else { throw Failure.unreadable }
        source.pushBack(first)
        guard let converter = AVAudioConverter(from: first.format, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: chunkFrames) else {
            throw Failure.unreadable
        }
        converter.downmix = true
        let rate = target.sampleRate
        // 第一个样本在文件里的时间：FFmpeg 跳过去以后按它给的时间戳，否则是 0。
        var skip = AVAudioFramePosition(max(0, (window.fileStart - origin()) * rate).rounded())
        var emptyPasses = 0
        while true {
            let status: AVAudioConverterOutputStatus = try autoreleasepool {
                output.frameLength = 0
                var conversionError: NSError?
                let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                    do {
                        guard let buffer = try source.read() else {
                            inputStatus.pointee = .endOfStream
                            return nil
                        }
                        inputStatus.pointee = .haveData
                        return buffer
                    } catch {
                        source.failure = error
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                }
                if let failure = source.failure { throw failure }
                if let conversionError { throw conversionError }
                guard status != .error else { throw Failure.unreadable }
                return status
            }
            if output.frameLength > 0 {
                emptyPasses = 0
                if skip >= AVAudioFramePosition(output.frameLength) {
                    skip -= AVAudioFramePosition(output.frameLength)
                } else {
                    if skip > 0, let channel = output.floatChannelData?[0] {
                        let keep = Int(output.frameLength) - Int(skip)
                        memmove(channel, channel + Int(skip), keep * MemoryLayout<Float>.size)
                        output.frameLength = AVAudioFrameCount(keep)
                        skip = 0
                    }
                    let done = try autoreleasepool { try sink(output) }
                    if done { return }
                }
            } else {
                emptyPasses += 1
            }
            if status == .endOfStream { return }
            guard emptyPasses < 3 else { return }
        }
    }

    // MARK: 系统资料库

    private static func readAsset(
        url: URL,
        window: SongScriptAnalysisPolicy.Window,
        target: AVAudioFormat,
        budget: SongScriptWorkBudget,
        sink: (AVAudioPCMBuffer) throws -> Bool
    ) throws {
        let asset = AVURLAsset(url: url)
        let loaded = TrackBox()
        let semaphore = DispatchSemaphore(value: 0)
        asset.loadTracks(withMediaType: .audio) { tracks, _ in
            loaded.track = tracks?.first
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + 10) == .success, let track = loaded.track else {
            throw Failure.unreadable
        }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: target.sampleRate,
            AVNumberOfChannelsKey: 1,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.unreadable }
        reader.add(output)
        let start = CMTime(seconds: window.fileStart, preferredTimescale: 48_000)
        let duration = window.fileEnd.map { CMTime(seconds: $0 - window.fileStart, preferredTimescale: 48_000) }
        reader.timeRange = CMTimeRange(start: start, duration: duration ?? .positiveInfinity)
        guard reader.startReading() else { throw Failure.unreadable }
        defer { if reader.status == .reading { reader.cancelReading() } }
        guard let chunk = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: chunkFrames) else { throw Failure.unreadable }
        while true {
            let shouldContinue: Bool = try autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { return false }
                try budget.check()
                let frames = CMSampleBufferGetNumSamples(sample)
                guard frames > 0, let block = CMSampleBufferGetDataBuffer(sample) else { return true }
                let available = min(frames, CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size)
                var offset = 0
                while offset < available {
                    let count = min(available - offset, Int(chunkFrames))
                    guard let channel = chunk.floatChannelData?[0] else { throw Failure.unreadable }
                    let status = CMBlockBufferCopyDataBytes(
                        block, atOffset: offset * MemoryLayout<Float>.size,
                        dataLength: count * MemoryLayout<Float>.size, destination: channel
                    )
                    guard status == kCMBlockBufferNoErr else { throw Failure.unreadable }
                    chunk.frameLength = AVAudioFrameCount(count)
                    if try sink(chunk) { return false }
                    offset += count
                }
                return true
            }
            if !shouldContinue { break }
        }
        if reader.status == .failed { throw reader.error ?? Failure.unreadable }
    }

    private final class TrackBox: @unchecked Sendable {
        var track: AVAssetTrack?
    }

    /// 给 AVAudioConverter 拉数据的源：可以把读出来的第一块塞回去（先拿它定格式）。
    private final class PullSource {
        private let next: () throws -> AVAudioPCMBuffer?
        private var held: AVAudioPCMBuffer?
        var failure: Error?

        init(_ next: @escaping () throws -> AVAudioPCMBuffer?) {
            self.next = next
        }

        func pushBack(_ buffer: AVAudioPCMBuffer) { held = buffer }

        func read() throws -> AVAudioPCMBuffer? {
            if let held {
                self.held = nil
                return held
            }
            return try next()
        }
    }
}
