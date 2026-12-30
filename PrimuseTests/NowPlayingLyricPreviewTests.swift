import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// 封面下那句歌词逐字亮(`NowPlayingLyricPreviewWordTiming`):字内扫光、拖动进度条之后、
/// 只有正在唱的那句逐字亮,以及逐字时间用不上时照旧整句亮。歌词都是编的。
@MainActor
final class NowPlayingLyricPreviewTests: XCTestCase {
    func testFirstLyricDragKeepsPriorityOverLateLoadingAndPlaybackTicks() async {
        let presentation = NowPlayingLyricsPresentation()
        XCTAssertTrue(PlayerCoveredSettlePolicy.beginHiddenLayout(presentation, isVisible: false, mounted: false))
        presentation.isVisible = true
        await presentation.prepareHiddenRows(count: 120)
        XCTAssertNil(presentation.hiddenRowLimit)
        XCTAssertFalse(PlayerCoveredSettlePolicy.beginHiddenLayout(presentation, isVisible: false, mounted: false))
        presentation.isVisible = false
        XCTAssertFalse(PlayerCoveredSettlePolicy.beginHiddenLayout(presentation, isVisible: false, mounted: true))
        XCTAssertEqual(presentation.rowCount(for: 120), 120)
        let canSnap = PlayerCoveredSettlePolicy.allowsLyricSnap
        XCTAssertFalse(canSnap(true, false, 12, 3))
        XCTAssertFalse(canSnap(false, true, 12, 3))
        XCTAssertFalse(canSnap(false, false, 0.5, 3))
        XCTAssertTrue(canSnap(false, false, 3, 3))
    }

    private var lookahead: TimeInterval { NowPlayingLyricPreviewWordTiming.lookahead }
    /// 和 `NowPlayingLyricPreview` 换句用的提前量一致。
    private var previewLookahead: TimeInterval { 0.25 }

    /// 前面十秒前奏;两句之间只空两秒,不算间奏。
    private static let harbor = LyricLine(
        id: "harbor",
        timestamp: 10,
        text: "Paper boats drift home",
        syllables: [
            LyricSyllable(text: "Paper ", start: 10.0, end: 10.4),
            LyricSyllable(text: "boats ", start: 10.5, end: 10.9),
            LyricSyllable(text: "drift ", start: 11.0, end: 11.4),
            LyricSyllable(text: "home", start: 11.5, end: 12.0),
        ]
    )
    private static let harborStarts: [TimeInterval] = [10.0, 10.5, 11.0, 11.5]
    private static let lantern = LyricLine(
        id: "lantern",
        timestamp: 14,
        text: "Lanterns hum along the pier",
        syllables: [
            LyricSyllable(text: "Lanterns ", start: 14.0, end: 14.5),
            LyricSyllable(text: "hum ", start: 14.6, end: 14.9),
            LyricSyllable(text: "along ", start: 15.0, end: 15.3),
            LyricSyllable(text: "the ", start: 15.4, end: 15.5),
            LyricSyllable(text: "pier", start: 15.6, end: 16.0),
        ]
    )
    private static let plain = LyricLine(id: "plain", timestamp: 18, text: "Gulls trace the evening tide")
    private static let lyrics = [harbor, lantern, plain]

    func testShortWordsStartSweepingAtTheirLookahead() throws {
        let timing = try XCTUnwrap(NowPlayingLyricPreviewWordTiming(line: Self.harbor))
        XCTAssertEqual(timing.words.count, 4)
        for (index, start) in Self.harborStarts.enumerated() {
            let lit = start - lookahead
            XCTAssertEqual(timing.startedCount(at: lit.nextDown), index, "word \(index) lit too early")
            XCTAssertEqual(timing.startedCount(at: lit), index + 1, "word \(index) not lit on time")
        }
        XCTAssertEqual(timing.startedCount(at: 0), 0)
        XCTAssertEqual(timing.startedCount(at: 30), 4)

        XCTAssertEqual(timing.words.map(\.text), ["Paper ", "boats ", "drift ", "home"])
        let paper = timing.words[0]
        XCTAssertEqual(paper.progress(at: 9.8), 0)
        XCTAssertGreaterThan(paper.progress(at: 10), 0)
        XCTAssertLessThan(paper.progress(at: 10), paper.progress(at: 10.2))
        XCTAssertLessThan(paper.progress(at: 10.2), 1)
        XCTAssertEqual(paper.progress(at: 10.4), 1)
        XCTAssertTrue(timing.words.dropFirst().allSatisfy { $0.progress(at: 10.4) == 0 })
    }

    func testHeldWordFillsGraduallyWithoutMovingTheText() throws {
        let timing = try XCTUnwrap(NowPlayingLyricPreviewWordTiming(line: LyricLine(
            timestamp: 1, text: "田", syllables: [LyricSyllable(text: "田", start: 1, end: 5)]
        )))
        let frames = try [1.0, 2, 3, 4, 5, 2].map { try render(timing, at: $0) }
        let counts = frames.map { $0.left + $0.right }
        XCTAssertEqual(counts[0], 0)
        for index in 1...4 { XCTAssertGreaterThan(counts[index], counts[index - 1]) }
        XCTAssertEqual(counts[5], counts[1])
        XCTAssertTrue(frames.allSatisfy { $0.size == frames[0].size })
    }

    func testTheNextGlyphStaysDimUntilItsOwnSweep() throws {
        let timing = try XCTUnwrap(NowPlayingLyricPreviewWordTiming(line: LyricLine(
            timestamp: 1, text: "云帆", syllables: [
                .init(text: "云", start: 1, end: 2), .init(text: "帆", start: 3, end: 4)
            ]
        )))
        let gap = try render(timing, at: 2.5)
        let second = try render(timing, at: 3.5)
        let end = try render(timing, at: 4)
        XCTAssertGreaterThan(gap.left, 0)
        XCTAssertEqual(gap.right, 0)
        XCTAssertEqual(second.left, gap.left)
        XCTAssertGreaterThan(second.right, 0)
        XCTAssertLessThan(second.right, end.right)
        XCTAssertEqual(gap.size, end.size)
    }

    private func render(
        _ timing: NowPlayingLyricPreviewWordTiming,
        at time: TimeInterval
    ) throws -> (size: CGSize, left: Int, right: Int) {
        let text = LyricPreviewWord.markedText(for: timing) { string, _ in
            Text(verbatim: string).font(.system(size: 72, weight: .bold))
        }
        let preview = text.foregroundStyle(.gray.opacity(0.4))
            .overlay(alignment: .leading) { text.textRenderer(LyricPreviewSweepRenderer(timing: timing, time: time)) }
            .foregroundStyle(.white)
            .lineLimit(1)
            .background(.black)
        let image = try XCTUnwrap(ImageRenderer(content: preview).cgImage)
        let width = image.width
        let height = image.height
        let size = CGSize(width: width, height: height)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(image, in: CGRect(origin: .zero, size: size))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return withExtendedLifetime(context) {
            var left = 0
            var right = 0
            for pixel in 0..<(width * height) where bytes[pixel] > 150 {
                if pixel % width < width / 2 { left += 1 } else { right += 1 }
            }
            return (size, left, right)
        }
    }

    /// 调度器按字的边界切换绘制时钟，不在每一帧重建整句。
    func testClockSchedulingFollowsWordBoundaries() throws {
        let timing = try XCTUnwrap(NowPlayingLyricPreviewWordTiming(line: Self.harbor))
        let maximum: TimeInterval = 0.25
        let appearsAt = 10 - previewLookahead
        let stopAt: TimeInterval = 13
        var now = appearsAt
        var count = timing.startedCount(at: now)
        XCTAssertEqual(count, 0, "the line appears before its first word, all words dim")
        var wakes = 0
        var litAt: [Int: TimeInterval] = [:]
        while now < stopAt {
            let wait = timing.wait(at: now, maximum: maximum)
            XCTAssertGreaterThanOrEqual(wait, NowPlayingLyricPreviewWordTiming.minimumWait)
            XCTAssertLessThanOrEqual(wait, maximum)
            now += wait
            wakes += 1
            let next = timing.startedCount(at: now)
            if next != count {
                XCTAssertEqual(next, count + 1)
                litAt[next] = now
                count = next
            }
        }
        for (index, start) in Self.harborStarts.enumerated() {
            let lit = try XCTUnwrap(litAt[index + 1], "word \(index) never lit")
            XCTAssertGreaterThanOrEqual(lit, start - lookahead)
            XCTAssertLessThanOrEqual(lit, start - lookahead + NowPlayingLyricPreviewWordTiming.minimumWait + 1e-9)
        }
        // 每 0.25 秒一次,加上每个字至多两次(落在字上,或差一点时再补 0.02 秒);按屏幕刷新率要两百次上下。
        let polls = Int(((stopAt - appearsAt) / maximum).rounded(.up))
        XCTAssertLessThanOrEqual(wakes, Self.harborStarts.count * 2 + polls)
    }

    #if os(iOS) && DEBUG
    /// 播放页跟手下移、正在收起时，扫光停在原处，不和整页的位移抢帧；拖回去以后接着扫。
    func testSweepRestsWhileThePlayerIsPulledDownOrClosing() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let player = AudioPlayerService(
            library: makePlaylistFixtureLibrary(at: directory), playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Drawing a preview must not start audio") }
        )
        player.currentSong = Song(id: "lantern", title: "Lantern", duration: 180, fileFormat: .flac,
                                  filePath: directory.appendingPathComponent("lantern.flac").path, sourceID: "fixture")
        player.duration = 180
        player.currentTime = 5
        player.isPlaying = true
        let probe = LyricRowBuildProbe(), motion = NowPlayingSurfaceMotion()
        let held = LyricLine(id: "held", timestamp: 1, text: "Lantern",
                             syllables: [LyricSyllable(text: "Lantern", start: 1, end: 120)])
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NowPlayingLyricPreview(
            lyrics: [held], player: player, songID: "lantern", lyricsRevision: 1, isSceneActive: true,
            surfaceMotion: motion, tint: .white, statusTint: .gray, lineHeight: 24, highlightsWords: true, onTap: {}
        ).environment(\.lyricRowBuildProbe, probe))
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
            player.isPlaying = false
            player.currentSong = nil
            defaults.removePersistentDomain(forName: suite)
        }
        func sweeps() async throws -> Bool {
            let start = probe.sweptFrames
            for _ in 0..<150 where probe.sweptFrames < start + 5 { try await Task.sleep(for: .milliseconds(20)) }
            return probe.sweptFrames >= start + 5
        }
        for isDismissing in [false, true] {
            let isSweeping = try await sweeps()
            XCTAssertTrue(isSweeping)
            motion.isDragging = !isDismissing
            motion.isDismissing = isDismissing
            try await Task.sleep(for: .milliseconds(200))
            let rested = probe.sweptFrames
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(probe.sweptFrames, rested, "dismissing=\(isDismissing)")
            motion.isDragging = false
            motion.isDismissing = false
        }
        let resumes = try await sweeps()
        XCTAssertTrue(resumes)
    }
    #endif

    func testSeekingRecomputesFromThePlaybackTimeAlone() throws {
        let timing = try XCTUnwrap(NowPlayingLyricPreviewWordTiming(line: Self.harbor))
        XCTAssertEqual(timing.startedCount(at: 11.6), 4)

        // 往回拖到第一个字中间。
        XCTAssertEqual(timing.startedCount(at: 10.2), 1)
        XCTAssertTrue(timing.isSweeping(at: 10.2))
        XCTAssertTrue(timing.words.dropFirst().allSatisfy { $0.progress(at: 10.2) == 0 })
        XCTAssertEqual(timing.wait(at: 10.2, maximum: 0.25), 10.5 - lookahead - 10.2, accuracy: 1e-9)

        // 往前拖过两个字、拖回这一句之前。
        XCTAssertEqual(timing.startedCount(at: 11.05), 3)
        XCTAssertEqual(timing.startedCount(at: 9), 0)

        // 唱完以后照样隔 0.25 秒看一眼,唱完再往回拖也跟得上。
        XCTAssertFalse(timing.isSweeping(at: 12.5))
        XCTAssertEqual(timing.wait(at: 12.5, maximum: 0.25), 0.25)

        // 一个字拖得很长时也不会一觉睡到下一个字。
        let held = try XCTUnwrap(NowPlayingLyricPreviewWordTiming(line: LyricLine(
            id: "held",
            timestamp: 20,
            text: "Stay awhile",
            syllables: [
                LyricSyllable(text: "Stay ", start: 20, end: 23),
                LyricSyllable(text: "awhile", start: 23.2, end: 24),
            ]
        )))
        XCTAssertEqual(held.wait(at: 20.5, maximum: 0.25), 0.25)

        XCTAssertEqual(timing.startedCount(at: .nan), 0)
        XCTAssertEqual(timing.wait(at: .nan, maximum: 0.25), 0.25)
    }

    func testOnlyTheCurrentLineOfSingleAndMultiLinePreviewsHighlightsWords() throws {
        let lyrics = Self.lyrics

        // 前奏提示和开唱前的心跳点里没有句子。
        let intro = display(at: 2)
        guard case .intro = intro else { return XCTFail("expected an intro message, got \(intro)") }
        XCTAssertNil(NowPlayingLyricPreviewWordTiming.forDisplay(intro, in: lyrics, isEnabled: true))
        let anticipation = display(at: 9)
        guard case .anticipation = anticipation else { return XCTFail("expected dots, got \(anticipation)") }
        XCTAssertNil(NowPlayingLyricPreviewWordTiming.forDisplay(anticipation, in: lyrics, isEnabled: true))

        // 这一句刚换上、第一个字还没到:整句暗。
        let leadIn = display(at: 9.8)
        XCTAssertEqual(leadIn, .line(0))
        let leadInTiming = try XCTUnwrap(NowPlayingLyricPreviewWordTiming.forDisplay(leadIn, in: lyrics, isEnabled: true))
        XCTAssertTrue(leadInTiming.words.allSatisfy { $0.progress(at: 9.8) == 0 })

        // 一行:正在唱的那句逐字;关着时(横屏那一行)照旧整句。
        let singing = display(at: 10.6)
        XCTAssertEqual(singing, .line(0))
        XCTAssertEqual(NowPlayingLyricPreviewWordTiming.forDisplay(singing, in: lyrics, isEnabled: true)?.words.map(\.text).joined(),
                       Self.harbor.text)
        XCTAssertNil(NowPlayingLyricPreviewWordTiming.forDisplay(singing, in: lyrics, isEnabled: false))

        // 唱完到下一句之间的短空当:还是这一句,整句亮,和原来一样。
        let gap = display(at: 13)
        XCTAssertEqual(gap, .line(0))
        let gapTiming = try XCTUnwrap(NowPlayingLyricPreviewWordTiming.forDisplay(gap, in: lyrics, isEnabled: true))
        XCTAssertTrue(gapTiming.words.allSatisfy { $0.progress(at: 13) == 1 })

        // 多行:只有正在唱的那格,唱过的和接下来的照旧整句。
        let rows = NowPlayingLyricPreviewPolicy.rows(
            for: display(at: 14.6),
            in: lyrics,
            at: 14.6,
            lookahead: previewLookahead,
            rowCount: 3
        )
        XCTAssertEqual(rows, [.line(0, .past), .line(1, .current), .line(2, .upcoming)])
        let timings = rows.map { NowPlayingLyricPreviewWordTiming.forRow($0, in: lyrics, isEnabled: true) }
        XCTAssertNil(timings[0])
        XCTAssertEqual(timings[1]?.words.map(\.text).joined(), Self.lantern.text)
        XCTAssertNil(timings[2])
        XCTAssertNil(NowPlayingLyricPreviewWordTiming.forRow(.line(1, .current), in: lyrics, isEnabled: false))
        XCTAssertNil(NowPlayingLyricPreviewWordTiming.forRow(.status, in: lyrics, isEnabled: true))
        XCTAssertNil(NowPlayingLyricPreviewWordTiming.forRow(.blank, in: lyrics, isEnabled: true))

        // 正在唱的那句没有逐字时间:照旧整句。
        let plain = display(at: 18.5)
        XCTAssertEqual(plain, .line(2))
        XCTAssertNil(NowPlayingLyricPreviewWordTiming.forDisplay(plain, in: lyrics, isEnabled: true))
        XCTAssertNil(NowPlayingLyricPreviewWordTiming.forRow(.line(2, .current), in: lyrics, isEnabled: true))
    }

    func testFallsBackToTheWholeLineWhenWordTimingIsUnusable() {
        XCTAssertNil(NowPlayingLyricPreviewWordTiming(line: Self.plain))
        // 正文换成了别的字,逐字时间还是原来那份。
        XCTAssertNil(NowPlayingLyricPreviewWordTiming(line: line("Kaze no oto", [("Wind ", 5), ("chime", 5.5)])))
        // 逐字时间只盖住正文的一部分。
        XCTAssertNil(NowPlayingLyricPreviewWordTiming(line: line("Paper boats drift home", [("Paper ", 1), ("boats", 1.5)])))
        // 时间不是有限值。
        XCTAssertNil(NowPlayingLyricPreviewWordTiming(line: line("Paper boats", [("Paper ", .nan), ("boats", 1.5)])))
        XCTAssertNil(NowPlayingLyricPreviewWordTiming(line: line("Paper boats", [("Paper ", 1), ("boats", .infinity)])))
        // 正文只有空白。
        XCTAssertNil(NowPlayingLyricPreviewWordTiming(line: line("   ", [(" ", 1)])))
        XCTAssertNil(NowPlayingLyricPreviewWordTiming(line: LyricLine(id: "empty", timestamp: 1, text: "Paper", syllables: [])))
    }

    func testSpacingAndOrderDifferencesStillLineUpWithTheText() throws {
        let spaced = try XCTUnwrap(NowPlayingLyricPreviewWordTiming(line: line(" Quiet  rooftops ", [("Quiet", 3), ("rooftops", 3.5)])))
        XCTAssertEqual(spaced.words.map(\.text), [" Quiet  ", "rooftops "])

        // 后一个字的时间比前一个早:跟着前一个字一起亮,不会先亮后面的字。
        let shuffled = try XCTUnwrap(NowPlayingLyricPreviewWordTiming(line: line("one two three", [("one ", 1.0), ("two ", 0.8), ("three", 1.2)])))
        XCTAssertEqual(shuffled.startedCount(at: (1.0 - lookahead).nextDown), 0)
        XCTAssertEqual(shuffled.startedCount(at: 1.0 - lookahead), 2)
        XCTAssertEqual(shuffled.startedCount(at: 1.2 - lookahead), 3)
    }

    /// 切开的片段按整句判断中日韩字体:单看第一个字会当成中文,整句有假名是日文。
    func testSplitTextKeepsTheWholeLineFontLanguage() throws {
        let timing = try XCTUnwrap(NowPlayingLyricPreviewWordTiming(line: line(
            "青い鍵の箱",
            [("青", 7), ("い", 7.2), ("鍵", 7.4), ("の", 7.6), ("箱", 7.8)]
        )))
        XCTAssertEqual(timing.words.map(\.text).joined(), "青い鍵の箱")
        XCTAssertEqual(LyricsFontLanguage.cjkLanguage(in: "青"), .chinese)
        XCTAssertEqual(timing.cjkLanguage, .japanese)
    }

    private func display(at time: TimeInterval) -> NowPlayingLyricPreviewPolicy.Display {
        NowPlayingLyricPreviewPolicy.resolve(in: Self.lyrics, at: time, lookahead: previewLookahead).display
    }

    private func line(_ text: String, _ words: [(String, TimeInterval)]) -> LyricLine {
        LyricLine(
            id: text,
            timestamp: words.first?.1 ?? 1,
            text: text,
            syllables: words.map { LyricSyllable(text: $0.0, start: $0.1, end: $0.1 + 0.3) }
        )
    }
}
