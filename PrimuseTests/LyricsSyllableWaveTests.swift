import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// 歌词页的「逐字波浪」与「歌词行距」:设置的登记,以及两条排版路径(逐帧排版、Mac 用的布局隔离)真的按波浪画。
@MainActor
final class LyricsSyllableWaveTests: XCTestCase {
    func testWaveIsOffByDefaultAndTravelsWithSettings() throws {
        XCTAssertFalse(LyricSyllableWavePolicy.enabledByDefault)
        let key = LyricSyllableWavePolicy.preferenceKey
        XCTAssertTrue(InterfaceLayoutSync.keys.contains(key))
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key))
        XCTAssertTrue(ListeningShareSettingsPolicy.allowedKeys.contains(key))
        let definition = try XCTUnwrap(SettingsCatalog.byID["lyrics.syllableWave"])
        XCTAssertEqual(definition.iosPage, .lyrics)
        XCTAssertEqual(definition.macPage, .lyrics)
        for query in ["波浪", "逐字波浪", "wave"] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == "lyrics.syllableWave" }, query)
        }
    }

    /// 起伏的快慢与行距和波浪一样:默认是原来的样子,随 iCloud、设置备份与扫码直传走,设置里搜得到。
    func testWaveFeelAndLineSpacingTravelWithSettings() throws {
        XCTAssertEqual(LyricSyllableWaveFeel.defaultValue, .lively)
        XCTAssertEqual(LyricLineSpacing.defaultValue, .standard)
        for key in [LyricSyllableWaveFeel.preferenceKey, LyricLineSpacing.preferenceKey] {
            XCTAssertFalse(key.contains("."), key)
            XCTAssertTrue(InterfaceLayoutSync.keys.contains(key), key)
            XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key), key)
            XCTAssertTrue(ListeningShareSettingsPolicy.allowedKeys.contains(key), key)
        }
        let queries: [String: [String]] = [
            "lyrics.waveFeel": ["波浪", "平缓", "平滑", "gentle", "smooth"],
            "lyrics.lineSpacing": ["行距", "间距", "宽松", "line spacing"],
        ]
        for (id, terms) in queries {
            let definition = try XCTUnwrap(SettingsCatalog.byID[id], id)
            XCTAssertEqual(definition.iosPage, .lyrics, id)
            XCTAssertEqual(definition.macPage, .lyrics, id)
            for term in terms + [definition.title] {
                XCTAssertTrue(SettingsCatalog.search(term).contains { $0.id == id }, "\(id) \(term)")
            }
        }
        // 起伏那一行只在波浪打开时才有,搜索落到总是在的开关上。
        XCTAssertEqual(SettingsCatalog.byID["lyrics.waveFeel"]?.anchorID, "lyrics.syllableWave")
        XCTAssertEqual(SettingsCatalog.byID["lyrics.lineSpacing"]?.anchorID, "lyrics.lineSpacing")
        for key in LyricSyllableWaveFeel.allCases.map(\.titleKey) + LyricLineSpacing.allCases.map(\.titleKey) {
            XCTAssertNotEqual(Bundle.main.localizedString(forKey: key, value: nil, table: nil), key)
        }
    }

    /// 后一个字 0.3 秒开唱。0.28 秒时轻快的浪里它还在原位,平缓的浪里已经走到半路;两条排版路径都一样。
    func testGentleWaveLiftsTheNextWordBeforeItsTurn() throws {
        for isolated in [false, true] {
            let still = try inkTops(render(waves: false, isolated: isolated, time: nil, scale: 3))
            let lively = try inkTops(render(waves: true, isolated: isolated, time: 0.28, scale: 3))
            let gentle = try inkTops(render(waves: true, isolated: isolated, time: 0.28, feel: .gentle, scale: 3))
            XCTAssertLessThanOrEqual(abs(lively.right - still.right), 1, "isolated=\(isolated)")
            XCTAssertGreaterThanOrEqual(still.right - gentle.right, 3, "isolated=\(isolated)")
            // 正在唱的前一个字两种都在浪尖上,一样高。
            XCTAssertLessThanOrEqual(abs(lively.left - gentle.left), 1, "isolated=\(isolated)")
            XCTAssertGreaterThanOrEqual(still.left - gentle.left, 9, "isolated=\(isolated)")
        }
    }

    /// 前一个字 0–0.3 秒,后一个字 0.3–3 秒;1.5 秒时前一个字早唱完了。默认效果里它还浮着,波浪下它已经
    /// 落回,浪尖在正在唱的后一个字上。
    func testSungWordSettlesBackUnderTheWaveButStaysRaisedByDefault() throws {
        let still = try inkTops(render(waves: false, isolated: false, time: nil))
        XCTAssertLessThanOrEqual(abs(still.left - still.right), 1)

        let hold = try inkTops(render(waves: false, isolated: false, time: 1.5))
        XCTAssertGreaterThanOrEqual(still.left - hold.left, 3, "默认效果里唱过的字浮着")
        XCTAssertGreaterThanOrEqual(still.right - hold.right, 3)

        let wave = try inkTops(render(waves: true, isolated: false, time: 1.5))
        XCTAssertLessThanOrEqual(abs(wave.left - still.left), 1, "波浪下唱完的字落回原位")
        XCTAssertGreaterThanOrEqual(still.right - wave.right, 3, "正在唱的字在浪尖上")
        // 默认效果里前一个字是普通字(不带长音强调),浪尖和它浮到同一个高度。
        XCTAssertLessThanOrEqual(abs(wave.right - hold.left), 1, "浪尖和默认效果浮到同一个高度")
    }

    /// Mac 的歌词页走布局隔离(只有遮罩跟着时钟):默认不浮,打开波浪后暗字和亮字一起被托起。
    func testLayoutIsolatedLinesRideTheWaveToo() throws {
        let still = try inkTops(render(waves: false, isolated: true, time: nil))
        let plain = try inkTops(render(waves: false, isolated: true, time: 1.5))
        XCTAssertLessThanOrEqual(abs(plain.left - still.left), 1)
        XCTAssertLessThanOrEqual(abs(plain.right - still.right), 1)

        let wave = try inkTops(render(waves: true, isolated: true, time: 1.5))
        XCTAssertLessThanOrEqual(abs(wave.left - still.left), 1)
        XCTAssertGreaterThanOrEqual(still.right - wave.right, 3)
    }

    /// 波浪下长音不额外拉伸:唱了 2 秒的字和 0.4 秒的字在浪尖上一样高、一样大(独唱歌词里默认效果会拉伸长音)。
    func testHeldWordRidesTheSameWaveAsAShortOne() throws {
        func single(duration: TimeInterval) throws -> CGImage {
            let line = LyricLine(timestamp: 0, text: "MMMM", syllables: [.init(text: "MMMM", start: 0, end: duration)])
            return try image(KaraokeLineView(
                line: line, isDuet: false, fontSize: 64, weight: .bold,
                activeColor: .white, inactiveColor: .white,
                timeAt: { _ in 0.3 }, fixedTime: 0.3, wavesSyllables: true
            ))
        }
        let short = try inkBounds(single(duration: 0.4))
        let held = try inkBounds(single(duration: 2))
        XCTAssertLessThanOrEqual(abs(short.top - held.top), 1)
        XCTAssertLessThanOrEqual(abs(short.height - held.height), 1)
    }

    func testHeldNoteMovesBetweenPixelBoundaries() throws {
        let line = LyricLine(timestamp: 0, text: "M", syllables: [
            .init(text: "M", start: 0, end: 3, endTiming: .explicit)
        ])
        // 只量底字的透明度重心，避免高亮移动误判为字形上升。
        let centers = try (0...16).map { frame -> Double in
            let time = 2.2 + Double(frame) / 60
            let view = KaraokeLineView(
                line: line, isDuet: false, fontSize: 48, weight: .bold,
                activeColor: .clear, inactiveColor: .white,
                timeAt: { _ in time }, fixedTime: time
            )
            let renderer = ImageRenderer(content: view.padding(14))
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.uiImage?.cgImage)
            let ink = try alpha(of: image)
            var mass = 0, moment = 0
            for i in ink.indices {
                mass += Int(ink[i])
                moment += Int(ink[i]) * (i / image.width)
            }
            return Double(moment) / Double(mass)
        }
        let steps = zip(centers, centers.dropFirst()).map { first, second in first - second }
        XCTAssertGreaterThan(steps.reduce(0, +), 1)
        XCTAssertGreaterThan(steps.filter { $0 > 0.01 }.count, 11)
        XCTAssertLessThan(try XCTUnwrap(steps.max()), 0.48)
    }

    func testJoinedSweepAndLiftContinueAcrossTwoEqualWords() throws {
        let line = LyricLine(timestamp: 0, text: "MMMM", syllables: [
            .init(text: "MM", start: 0, end: 0.4, endTiming: .explicit),
            .init(text: "MM", start: 0.4, end: 0.8, endTiming: .explicit)
        ])
        func frame(_ t: Double, background: Color) throws -> CGImage {
            try image(KaraokeLineView(
                line: line, isDuet: false, fontSize: 64, weight: .bold,
                activeColor: .white, inactiveColor: background,
                timeAt: { _ in t }, fixedTime: t
            ), scale: 2)
        }
        let idle = try inkTops(frame(0, background: .white))
        let crossing = try inkTops(frame(0.4, background: .white))
        XCTAssertLessThan(crossing.right, idle.right)
        XCTAssertLessThan(crossing.left, crossing.right)
        let fill = try [0.34, 0.38, 0.4, 0.42, 0.46].map {
            try alpha(of: frame($0, background: .clear)).reduce(0) { $0 + Int($1) }
        }
        for (a, b) in zip(fill, fill.dropFirst()) { XCTAssertGreaterThan(b, a) }
    }

    // MARK: - 画图与量墨迹

    private func render(
        waves: Bool, isolated: Bool, time: TimeInterval?, feel: LyricSyllableWaveFeel = .lively, scale: CGFloat = 1
    ) throws -> CGImage {
        let line = LyricLine(timestamp: 0, text: "MMMM", syllables: [
            .init(text: "MM", start: 0, end: 0.3),
            .init(text: "MM", start: 0.3, end: 3),
        ])
        return try image(KaraokeLineView(
            line: line, isDuet: false, fontSize: 64, weight: .bold,
            activeColor: .white, inactiveColor: .white,
            timeAt: { _ in time ?? 0 }, fixedTime: time ?? 0,
            isAnimationEnabled: time != nil,
            isolatesAnimatedProgressFromLayout: isolated,
            wavesSyllables: waves,
            waveFeel: feel
        ), scale: scale)
    }

    private func image(_ view: KaraokeLineView, scale: CGFloat = 1) throws -> CGImage {
        let renderer = ImageRenderer(content: view.padding(24).frame(width: 420, height: 160, alignment: .leading))
        renderer.scale = scale
        return try XCTUnwrap(renderer.uiImage?.cgImage)
    }

    private func alpha(of image: CGImage) throws -> [UInt8] {
        let bytesPerRow = image.width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * image.height)
        let context = try XCTUnwrap(CGContext(
            data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return stride(from: 3, to: bytes.count, by: 4).map { bytes[$0] }
    }

    /// 左半与右半墨迹最高处的行号(越小越靠上)。
    private func inkTops(_ image: CGImage) throws -> (left: Int, right: Int) {
        let alpha = try alpha(of: image)
        let ink = alpha.indices.filter { alpha[$0] > 100 }
        let minX = try XCTUnwrap(ink.map { $0 % image.width }.min())
        let maxX = try XCTUnwrap(ink.map { $0 % image.width }.max())
        let middle = (minX + maxX) / 2
        let left = try XCTUnwrap(ink.first { $0 % image.width < middle - 2 }) / image.width
        let right = try XCTUnwrap(ink.first { $0 % image.width > middle + 2 }) / image.width
        return (left, right)
    }

    private func inkBounds(_ image: CGImage) throws -> (top: Int, height: Int) {
        let alpha = try alpha(of: image)
        let ink = alpha.indices.filter { alpha[$0] > 100 }
        let top = try XCTUnwrap(ink.first) / image.width
        let bottom = try XCTUnwrap(ink.last) / image.width
        return (top, bottom - top + 1)
    }

    /// 换句时只有卸任的旧句、接棒的新句及滚入视口边缘的新行需要建行，其余未变行通过 `LyricRowCellVisualState` 短路跳过重算。
    func testLineAdvanceOnlyRebuildsAffectedRowsInsteadOfEntireViewport() async throws {
        #if os(iOS)
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.session.role == .windowApplication }
        )
        let previous = scene.keyWindow
        let suite = "LyricsLineAdvanceIsolation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: PlayerAppearancePreferences.blursInactiveLyricsKey)
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            activateAudioSession: { _ in }
        )
        let lines = (0..<80).map { index in
            let start = Double(index * 6)
            return LyricLine(
                id: "line-\(index)",
                timestamp: start,
                text: "Midnight neon skyline \(index)",
                isSynchronized: true,
                syllables: [
                    .init(text: "Midnight ", start: start, end: start + 2.5),
                    .init(text: "neon skyline \(index)", start: start + 2.5, end: start + 5.2),
                ]
            )
        }
        let presentation = NowPlayingLyricsPresentation()
        presentation.isVisible = true
        player.currentTime = 151
        let lyrics = LyricsScrollView(
            document: PlayerLyricsDocument(lines),
            lyricsWritingDirection: .leftToRight,
            lyricsRevision: 0,
            isResolvingLyrics: false,
            player: player,
            songID: "skyline",
            isSceneActive: true,
            presentation: presentation,
            preparesHiddenPosition: true,
            isScrapingCurrentSong: false,
            canTranscribeAudio: false,
            isScrapeActionUnavailable: true,
            onAutomaticScrape: {},
            onTranscribeAudio: {},
            onBackgroundTap: {},
            onShareLyricLine: { _ in },
            translatedTextByLineID: [:],
            translationActivity: .idle
        )
        #if DEBUG
        let probe = LyricRowBuildProbe()
        #endif
        let host = UIHostingController(
            rootView: lyrics
                .equatable()
                .frame(width: 390, height: 760)
                #if DEBUG
                .environment(\.lyricRowBuildProbe, probe)
                #endif
                .defaultAppStorage(defaults)
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
            defaults.removePersistentDomain(forName: suite)
        }
        func findScrollView(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView { return scroll }
            return view.subviews.lazy.compactMap { findScrollView($0) }.first
        }
        host.view.layoutIfNeeded()
        for _ in 0..<40 where (findScrollView(host.view)?.contentOffset.y ?? 0) < 400 {
            try await Task.sleep(for: .milliseconds(40))
            host.view.layoutIfNeeded()
        }
        let scroll = try XCTUnwrap(findScrollView(host.view))
        var stableSamples = 0
        var prevSize = scroll.contentSize
        var prevOffset = scroll.contentOffset
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(40))
            host.view.layoutIfNeeded()
            if scroll.contentSize == prevSize && scroll.contentOffset == prevOffset {
                stableSamples += 1
                if stableSamples == 4 { break }
            } else {
                stableSamples = 0
                prevSize = scroll.contentSize
                prevOffset = scroll.contentOffset
            }
        }
        #if DEBUG
        var rebuiltIndices: [Int] = []
        XCTAssertGreaterThanOrEqual(probe.count, 10)
        defer { probe.onBuild = nil; player.isPlaying = false }
        probe.onBuild = { idx, _ in rebuiltIndices.append(idx) }
        for playing in [true, false] {
            rebuiltIndices.removeAll()
            player.isPlaying = playing
            for _ in 0..<6 {
                try await Task.sleep(for: .milliseconds(40))
                host.view.layoutIfNeeded()
            }
            XCTAssertEqual(Set(rebuiltIndices), [25], "切换播放状态只需更新当前逐字行，playing=\(playing)，重建了 \(rebuiltIndices)")
        }

        rebuiltIndices.removeAll()
        let initialBuilt = probe.count
        // 推进到下一句（第 25 句 -> 第 26 句）：不应把视口内十几到二十几行全部重算一遍。
        player.currentTime = 157
        for _ in 0..<6 {
            try await Task.sleep(for: .milliseconds(40))
            host.view.layoutIfNeeded()
        }
        probe.onBuild = nil
        let rebuiltOnLineAdvance = probe.count - initialBuilt
        XCTAssertGreaterThanOrEqual(rebuiltOnLineAdvance, 2)
        XCTAssertLessThanOrEqual(
            rebuiltOnLineAdvance, 6,
            "换句仅应重算新旧激活行及少量新滚入边缘行，实际重算 \(rebuiltOnLineAdvance) 行: \(rebuiltIndices)"
        )
        #endif
        #endif
    }
}
