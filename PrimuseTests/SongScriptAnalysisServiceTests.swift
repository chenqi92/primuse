import AVFoundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 整首分析的 App 一侧：真解码一个现场生成的文件（44.1 kHz 双声道），走转采样率、Kit 分析与 SoundAnalysis，
/// 记各段耗时；缓存、去重、取消与发热暂停。
final class SongScriptAnalysisServiceTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("song-script-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testFourMinuteFileAnalysisTiming() async throws {
        let url = directory.appendingPathComponent("song.wav")
        let seconds = try Self.writeSong(to: url, repeats: 4)
        let window = SongScriptAnalysisPolicy.Window(fileStart: 0, fileEnd: nil, songOrigin: 0)
        let report = try await SongScriptFileAnalyzer.analyze(
            url: url, window: window, budget: SongScriptWorkBudget(dutyCycle: 1)
        )
        Self.log("wav \(Int(seconds)) s", report)
        let script = try XCTUnwrap(report.script)
        XCTAssertEqual(script.tempo, 120, accuracy: 1)
        XCTAssertGreaterThanOrEqual(script.segments.count, 4)
        XCTAssertEqual(report.analyzedSeconds, seconds, accuracy: 0.5)
        if report.soundAvailable {
            XCTAssertNotNil(script.cues)
        }
        XCTAssertLessThan(report.computeSeconds, 60)
    }

    func testCompressedFileAnalyses() async throws {
        let url = directory.appendingPathComponent("song.m4a")
        _ = try Self.writeSong(to: url, repeats: 1)
        let window = SongScriptAnalysisPolicy.Window(fileStart: 0, fileEnd: nil, songOrigin: 0)
        let report = try await SongScriptFileAnalyzer.analyze(
            url: url, window: window, budget: SongScriptWorkBudget(dutyCycle: 1)
        )
        Self.log("m4a", report)
        let script = try XCTUnwrap(report.script)
        XCTAssertEqual(script.tempo, 120, accuracy: 1)
    }

    /// CUE 分轨或播放时间段：只分析区间里的那一段，剧本时间按歌曲时间算。
    func testOnlyTheWindowIsAnalysed() async throws {
        let url = directory.appendingPathComponent("image.wav")
        _ = try Self.writeSong(to: url, repeats: 2)
        // 文件里从第 64.5 秒开始的那一首，从它自己的第 16 秒放到第 48 秒（播放时间段）。
        let window = SongScriptAnalysisPolicy.Window(fileStart: 80.5, fileEnd: 112.5, songOrigin: 64.5)
        let report = try await SongScriptFileAnalyzer.analyze(
            url: url, window: window, budget: SongScriptWorkBudget(dutyCycle: 1), tagsSound: false
        )
        let script = try XCTUnwrap(report.script)
        XCTAssertEqual(script.startTime, 16, accuracy: 0.001)
        XCTAssertEqual(report.analyzedSeconds, 32, accuracy: 0.2)
        let beats = script.beatTimes
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(beats.first), 16 - 0.3)
        XCTAssertLessThanOrEqual(try XCTUnwrap(beats.last), 48 + 0.3)
        XCTAssertEqual(script.tempo, 120, accuracy: 1)
    }

    func testServiceCachesAndJoinsTheSameJob() async throws {
        let url = directory.appendingPathComponent("cached.wav")
        let seconds = try Self.writeSong(to: url, repeats: 1)
        let store = SongScriptStore(directory: directory.appendingPathComponent("cache"))
        let service = SongScriptAnalysisService(store: store)
        let song = Song(id: "cached", title: "Cached", duration: seconds, fileFormat: .wav, filePath: url.path, sourceID: "local")
        let source = SongScriptSource(song: song, url: url)
        async let first = service.timeline(for: source, lane: .current)
        async let second = service.timeline(for: source, lane: .upcoming)
        let (a, b) = try await (first, second)
        let left = try XCTUnwrap(a)
        let right = try XCTUnwrap(b)
        XCTAssertEqual(left.identity, right.identity)
        XCTAssertEqual(left.script, right.script)
        let stored = await store.count()
        XCTAssertEqual(stored, 1)
        let started = Date()
        let cached = try await service.timeline(for: source, lane: .current)
        XCTAssertNotNil(cached)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
    }

    func testCancellationStopsTheJobAndStoresNothing() async throws {
        let url = directory.appendingPathComponent("long.wav")
        let seconds = try Self.writeSong(to: url, repeats: 4)
        let store = SongScriptStore(directory: directory.appendingPathComponent("cache"))
        let service = SongScriptAnalysisService(store: store)
        let song = Song(id: "long", title: "Long", duration: seconds, fileFormat: .wav, filePath: url.path, sourceID: "local")
        let task = Task { try await service.timeline(for: SongScriptSource(song: song, url: url), lane: .upcoming) }
        try await Task.sleep(for: .milliseconds(200))
        let started = Date()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("a cancelled analysis should not finish")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        // 取消宽限 2 秒，再加上打断解码的时间。
        XCTAssertLessThan(Date().timeIntervalSince(started), 6)
        let stored = await store.count()
        XCTAssertEqual(stored, 0)
    }

    func testSeriousThermalStatePausesUntilCancelled() async throws {
        let budget = SongScriptWorkBudget(dutyCycle: 1, thermalState: { .serious })
        let started = Date()
        let waiting = Task.detached { () -> Bool in
            do {
                try budget.pace()
                return false
            } catch {
                return error is CancellationError
            }
        }
        try await Task.sleep(for: .milliseconds(300))
        budget.cancel()
        let cancelled = await waiting.value
        XCTAssertTrue(cancelled)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.25)
    }

    func testDutyCycleRestsBetweenChunks() throws {
        let budget = SongScriptWorkBudget(dutyCycle: 0.5)
        budget.beginWork()
        let busyUntil = ProcessInfo.processInfo.systemUptime + 0.05
        while ProcessInfo.processInfo.systemUptime < busyUntil {}
        let started = ProcessInfo.processInfo.systemUptime
        try budget.pace()
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - started, 0.04)
    }

    // MARK: 合成的歌

    private static func log(_ name: String, _ report: SongScriptAnalysisReport) {
        let parts = [report.decodeSeconds, report.featureSeconds, report.soundSeconds, report.structureSeconds]
            .map { String(format: "%.3f", $0) }.joined(separator: " / ")
        let compute = String(format: "%.3f", report.computeSeconds)
        let wall = String(format: "%.3f", report.wallSeconds)
        let analyzed = String(format: "%.1f", report.analyzedSeconds)
        let tempo = report.script?.tempo ?? 0
        let segments = report.script?.segments.count ?? 0
        print("[song-script] app pipeline \(name): compute \(compute) s (decode / features / sound / structure = \(parts))")
        print("[song-script] app pipeline \(name): wall \(wall) s, analyzed \(analyzed) s, sound \(report.soundAvailable), tempo \(tempo), segments \(segments)")
    }

    /// 120 拍的 A-B-A-B（每段 8 小节）写成 44.1 kHz 双声道文件，重复 `repeats` 次，返回总长（秒）。
    /// `.m4a` 写成 AAC，其余写 16 位 PCM。
    @discardableResult
    static func writeSong(to url: URL, repeats: Int) throws -> TimeInterval {
        let rate = 44_100.0
        let block = synthesize(rate: rate)
        let settings: [String: Any]
        if url.pathExtension == "m4a" {
            settings = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
                        AVEncoderBitRateKey: 192_000]
        } else {
            settings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
                        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        }
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let chunk = 44_100
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk)))
        for _ in 0..<repeats {
            var offset = 0
            while offset < block.count {
                let count = min(chunk, block.count - offset)
                buffer.frameLength = AVAudioFrameCount(count)
                for channel in 0..<Int(format.channelCount) {
                    let destination = try XCTUnwrap(buffer.floatChannelData?[channel])
                    block.withUnsafeBufferPointer { source in
                        destination.update(from: source.baseAddress! + offset, count: count)
                    }
                }
                try file.write(from: buffer)
                offset += count
            }
        }
        return Double(block.count * repeats) / rate
    }

    /// 0.5 秒静音，然后 A（轻、纯音和弦、底鼓军鼓）B（另一组和弦、亮、加踩镲、更响）A B，各 16 秒。
    static func synthesize(rate: Double) -> [Float] {
        let lead = 0.5
        let total = Int((lead + 64) * rate)
        var samples = [Float](repeating: 0, count: total)
        var noise: UInt64 = 0x2545_F491_4F6C_DD1D
        func random() -> Float {
            noise ^= noise >> 12
            noise ^= noise << 25
            noise ^= noise >> 27
            return Float(Double((noise &* 0x2545_F491_4F6C_DD1D) >> 11) / 9_007_199_254_740_992.0 * 2 - 1)
        }
        let verse: [[Double]] = [[60, 64, 67], [57, 60, 64], [53, 57, 60], [55, 59, 62]]
        let chorus: [[Double]] = [[65, 69, 72], [67, 71, 74], [64, 67, 71], [69, 72, 76]]
        for section in 0..<4 {
            let loud = section % 2 == 1
            let start = lead + Double(section) * 16
            for bar in 0..<8 {
                let barStart = start + Double(bar) * 2
                let notes = (loud ? chorus : verse)[bar % 4].map { 440 * pow(2, ($0 - 69) / 12) }
                let first = Int(barStart * rate)
                for index in first..<min(total, first + Int(2 * rate)) {
                    let t = Double(index) / rate
                    var value = 0.0
                    for frequency in notes {
                        value += sin(2 * .pi * frequency * t)
                        if loud {
                            for harmonic in 2...4 { value += sin(2 * .pi * frequency * Double(harmonic) * t) / Double(harmonic) }
                        }
                    }
                    samples[index] += Float(value / 3 * (loud ? 0.3 : 0.12))
                }
                for beat in 0..<4 {
                    let hit = barStart + Double(beat) * 0.5
                    let base = Int(hit * rate)
                    for index in 0..<Int(0.15 * rate) where base + index < total {
                        let dt = Double(index) / rate
                        if beat % 2 == 0 {
                            let phase = 2 * .pi * (50 * dt + 60 * 0.03 * (1 - exp(-dt / 0.03)))
                            samples[base + index] += Float(sin(phase) * exp(-dt / 0.12)) * (loud ? 0.9 : 0.45)
                        } else {
                            samples[base + index] += random() * Float(exp(-dt / 0.09)) * (loud ? 0.5 : 0.25)
                        }
                    }
                    if loud {
                        for half in 0..<2 {
                            let hat = Int((hit + Double(half) * 0.25) * rate)
                            var previous: Float = 0
                            for index in 0..<Int(0.04 * rate) where hat + index < total {
                                let value = random()
                                samples[hat + index] += (value - previous) * 0.1 * Float(exp(-Double(index) / rate / 0.03))
                                previous = value
                            }
                        }
                    }
                }
            }
        }
        return samples
    }
}
