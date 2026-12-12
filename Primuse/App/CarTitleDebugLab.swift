import Foundation
import PrimuseKit
#if DEBUG && os(iOS)
import CarPlay
import OSLog
import UIKit
#endif

extension AudioPlayerService {
    /// 调试夹具(`CarTitleDebugLab`)的歌词,系统歌词直接用它,不经加载器(不写歌词缓存、不联网)。
    /// 发布构建里和别的歌都是 nil。
    static func debugFixtureLyrics(for song: Song) -> [LyricLine]? {
        #if DEBUG && os(iOS)
        CarTitleDebugLab.fixtureLyrics(for: song)
        #else
        nil
        #endif
    }

    /// 正在播调试夹具时不存播放会话,下次启动仍恢复夹具之前那首。发布构建里恒为 false。
    var isPlayingDebugFixture: Bool {
        #if DEBUG && os(iOS)
        CarTitleDebugLab.isFixture(currentSong?.id)
        #else
        false
        #endif
    }
}

#if DEBUG && os(iOS)
/// 调试构建:在真机 + CarPlay 上看车机全屏播放页的主标题歌词跟不跟句(#424)。
/// - `PRIMUSE_DEBUG_CAR_TITLE_FIXTURE=1`:启动后播几乎无声的本地夹具(每首 10 分钟,每 3 秒一句带序号的歌词)。
///   夹具不进曲库、不记播放与听歌记录、不上报、不存播放会话,歌词也不经加载器;车机歌词位置临时当作「主标题」、
///   车机连上后自动打开播放页,都只在内存里,不写设置。
/// - `PRIMUSE_DEBUG_CAR_TITLE_VARIANT=<写法>[,<下一步>…]`:`default` 照正式代码发布;`keepIdentity` 歌词在车机主标题时
///   也照旧写曲目标识(修复之前的写法),拿来对照。每一步换一首新的夹具(新的条目,第 n 步的歌词是 n01、n02…),
///   持续 `PRIMUSE_DEBUG_CAR_TITLE_PERIOD=<秒>`(默认 70);第一步等车机全屏播放页出现时重新计时
///   (`PRIMUSE_DEBUG_CAR_TITLE_START=now` 时立即计时)。
/// - 运行中换一组:把一行 `run=<编号> schedule=<同上> period=<秒>` 写进 App 的 tmp/car-title-control.txt
///   (`devicectl device copy to`),读到就从第一步重来,读完删掉这个文件;车机全屏页不用重开。
/// - `PRIMUSE_DEBUG_CAR_TITLE_OSLOG=1`:每 2 秒读一次本进程的系统日志,CarPlay 限流的那一行抄进 primuse_debug.log。
@MainActor
enum CarTitleDebugLab {
    enum Variant: String {
        /// 歌词在车机主标题时也写曲目标识(修复之前的写法)。
        case keepIdentity
    }

    static let fixtureIDPrefix = "debug-car-title-fixture-"
    static let lineInterval: TimeInterval = 3
    static let firstLineTime: TimeInterval = 2
    static let fixtureDuration: TimeInterval = 600

    private static let environment = ProcessInfo.processInfo.environment
    static let isFixtureRequested = environment["PRIMUSE_DEBUG_CAR_TITLE_FIXTURE"] == "1"
    private static var schedule = parseSchedule(environment["PRIMUSE_DEBUG_CAR_TITLE_VARIANT"] ?? "default")
    private static var period = max(10, Double(environment["PRIMUSE_DEBUG_CAR_TITLE_PERIOD"] ?? "") ?? 70)
    private static var variant: Set<Variant> = schedule.first ?? []
    private static var serial = 0

    /// 这一步按修复之前的写法发布曲目标识。
    static var keepsItemIdentity: Bool { isFixtureRequested && variant.contains(.keepIdentity) }

    private static func parseSchedule(_ text: String) -> [Set<Variant>] {
        text.split(separator: ",").map { group in Set(group.split(separator: "+").compactMap { Variant(rawValue: String($0)) }) }
    }

    private static func describe(_ variant: Set<Variant>) -> String {
        variant.isEmpty ? "default" : variant.map(\.rawValue).sorted().joined(separator: "+")
    }

    /// 只在 `PRIMUSE_DEBUG_CAR_TITLE_FIXTURE=1` 时改:歌词放主标题、车机连上就打开播放页。不写回设置。
    static func overrideLayout(_ configuration: inout CarPlayLayoutConfiguration) {
        guard isFixtureRequested else { return }
        configuration.lyricsPosition = .title
        configuration.opensNowPlayingOnConnect = true
    }

    static func isFixture(_ songID: String?) -> Bool {
        isFixtureRequested && songID?.hasPrefix(fixtureIDPrefix) == true
    }

    /// 夹具的歌词;别的歌为 nil。夹具 id 是「前缀 + 步号 - 序号」,第 n 步的歌词从 n01 句起。
    static func fixtureLyrics(for song: Song) -> [LyricLine]? {
        guard isFixture(song.id),
              let stepText = song.id.dropFirst(fixtureIDPrefix.count).split(separator: "-").first,
              let stepNumber = Int(stepText) else { return nil }
        let count = min(98, Int((fixtureDuration - firstLineTime) / lineInterval))
        return (0..<count).map { index in
            LyricLine(
                id: "\(song.id)-\(index)",
                timestamp: firstLineTime + Double(index) * lineInterval,
                text: String(format: "Lyric %03d", stepNumber * 100 + index + 1),
                isSynchronized: true
            )
        }
    }

    static func runIfRequested() async {
        if environment["PRIMUSE_DEBUG_CAR_TITLE_OSLOG"] == "1" { startThrottleWatcher() }
        guard isFixtureRequested else { return }
        plog("🧪 car-title lab start schedule=\(schedule.map(describe)) period=\(Int(period))")
        _ = await AppServices.shared.awaitPlaybackSessionRestore()
        guard let url = writeFixtureAudio() else {
            plog("🧪 car-title fixture audio could not be written")
            return
        }
        ScrobbleService.shared.isSuspended = true
        await playStep(0, url: url)
        plog("🧪 car-title fixture playing playing=\(AppServices.shared.playerService.isPlaying)")
        Task { await runSchedule(url: url) }
    }

    /// 车机上全屏播放页在最上面。
    private static var isNowPlayingOnCarScreen: Bool {
        UIApplication.shared.connectedScenes.contains { scene in
            (scene as? CPTemplateApplicationScene)?.interfaceController.topTemplate is CPNowPlayingTemplate
        }
    }

    /// 第 `index` 步:换一首新的夹具(新的条目),按这一步的写法发布。
    private static func playStep(_ index: Int, url: URL) async {
        serial += 1
        variant = schedule.indices.contains(index) ? schedule[index] : []
        let song = Song(
            id: "\(fixtureIDPrefix)\(index)-\(serial)", title: "Car Title Probe \(index)", artistName: "Primuse Lab",
            duration: fixtureDuration, fileFormat: .wav, filePath: url.path, sourceID: "debug-car-title"
        )
        let player = AppServices.shared.playerService
        await player.play(song: song, from: url, bypassSystemMediaPlayback: true, shouldRecordPlaybackStart: false)
        player.updateNowPlayingArtwork(fixtureArtwork(green: index % 2 == 1))
        plog("🧪 car-title step=\(index) variant=\(describe(variant)) song=\(song.id) playing=\(player.isPlaying) onScreen=\(isNowPlayingOnCarScreen)")
    }

    /// 等车机全屏播放页出现后从第一步重新开始,之后每 `period` 秒换下一步。等全屏页时夹具快播完就重播第一步;
    /// 最后一步快播完时停下,免得接着播队列里的真歌。
    private static func runSchedule(url: URL) async {
        var stepStarted: Date? = environment["PRIMUSE_DEBUG_CAR_TITLE_START"] == "now" ? Date() : nil
        var index = 0
        var pausedAtEnd = false
        while true {
            try? await Task.sleep(for: .seconds(1))
            let player = AppServices.shared.playerService
            if let control = takeControlRequest() {
                schedule = parseSchedule(control["schedule"] ?? "default")
                period = max(10, Double(control["period"] ?? "") ?? period)
                plog("🧪 car-title control run=\(control["run"] ?? "-") schedule=\(schedule.map(describe)) period=\(Int(period))")
                index = 0
                pausedAtEnd = false
                await playStep(0, url: url)
                stepStarted = Date()
                continue
            }
            guard isFixture(player.currentSong?.id), !pausedAtEnd else { continue }
            if player.currentTime > fixtureDuration - 20 {
                if stepStarted == nil {
                    plog("🧪 car-title pre-roll restarted while waiting for the CarPlay now playing screen")
                    await playStep(0, url: url)
                } else {
                    player.pause()
                    pausedAtEnd = true
                    plog("🧪 car-title fixture paused before its end")
                }
                continue
            }
            guard let started = stepStarted else {
                guard isNowPlayingOnCarScreen else { continue }
                plog("🧪 car-title CarPlay now playing is on screen")
                await playStep(0, url: url)
                stepStarted = Date()
                continue
            }
            guard Date().timeIntervalSince(started) >= period, index + 1 < schedule.count else { continue }
            index += 1
            await playStep(index, url: url)
            stepStarted = Date()
        }
    }

    /// 读走 tmp/car-title-control.txt 里的一行 `键=值`(读完删掉);没有新的请求时为 nil。
    private static func takeControlRequest() -> [String: String]? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("car-title-control.txt")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: url)
        var fields: [String: String] = [:]
        for pair in text.split(whereSeparator: \.isWhitespace) {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { fields[String(parts[0])] = String(parts[1]) }
        }
        return fields.isEmpty ? nil : fields
    }

    /// 16 kHz 单声道 16 位、约 -70 dBFS 的 440 Hz 正弦(车机模拟器从 Mac 出声,几乎听不见)。放在临时目录,下次照用。
    private static func writeFixtureAudio() -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("car-title-fixture.wav")
        let sampleRate = 16_000
        let dataBytes = Int(fixtureDuration) * sampleRate * 2
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
           size == dataBytes + 44 {
            return url
        }
        var header = Data()
        func append32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { header.append(contentsOf: $0) } }
        func append16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { header.append(contentsOf: $0) } }
        header.append(contentsOf: Array("RIFF".utf8)); append32(36 + dataBytes)
        header.append(contentsOf: Array("WAVEfmt ".utf8)); append32(16); append16(1); append16(1)
        append32(sampleRate); append32(sampleRate * 2); append16(2); append16(16)
        header.append(contentsOf: Array("data".utf8)); append32(dataBytes)
        guard FileManager.default.createFile(atPath: url.path, contents: header),
              let handle = try? FileHandle(forWritingTo: url) else { return nil }
        defer { try? handle.close() }
        try? handle.seekToEnd()
        var second = [Int16](repeating: 0, count: sampleRate)
        for frame in 0..<sampleRate {
            second[frame] = Int16((10 * sin(2 * Double.pi * 440 * Double(frame) / Double(sampleRate))).rounded())
        }
        let chunk = second.withUnsafeBytes { Data($0) }
        for _ in 0..<Int(fixtureDuration) { handle.write(chunk) }
        return url
    }

    /// 蓝底封面,偶数步下边一条橙色、奇数步绿色,截图里看得出封面在不在、换没换。
    private static func fixtureArtwork(green: Bool) -> UIImage {
        let size = CGSize(width: 600, height: 600)
        return UIGraphicsImageRenderer(size: size).image { context in
            UIColor(red: 0.12, green: 0.35, blue: 0.75, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            (green ? UIColor(red: 0.15, green: 0.65, blue: 0.3, alpha: 1) : UIColor(red: 0.95, green: 0.6, blue: 0.15, alpha: 1)).setFill()
            context.fill(CGRect(x: 0, y: 420, width: 600, height: 180))
            ("PROBE" as NSString).draw(at: CGPoint(x: 120, y: 160), withAttributes: [
                .font: UIFont.systemFont(ofSize: 110, weight: .heavy), .foregroundColor: UIColor.white,
            ])
        }
    }

    /// 读本进程的系统日志:CarPlay 框架限流时记的那一行抄进 primuse_debug.log。
    private static func startThrottleWatcher() {
        Task.detached(priority: .utility) {
            guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else {
                plog("🧪 car-title oslog unavailable")
                return
            }
            plog("🧪 car-title oslog watcher started")
            var since = Date()
            var seen = 0
            let predicate = NSPredicate(
                format: "composedMessage CONTAINS[c] %@ OR composedMessage CONTAINS[c] %@",
                "metadata throttle", "throttle limit"
            )
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let entries = try? store.getEntries(at: store.position(date: since), matching: predicate) else { continue }
                var newest = since
                for entry in entries where entry.date > since {
                    newest = max(newest, entry.date)
                    seen += 1
                    let log = entry as? OSLogEntryLog
                    plog("🧪 car-title oslog#\(seen) at=\(entry.date.timeIntervalSince1970) \(log?.subsystem ?? "-")/\(log?.category ?? "-") \(entry.composedMessage)")
                }
                since = newest
            }
        }
    }
}
#endif
