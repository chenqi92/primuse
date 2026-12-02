import Foundation
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

@MainActor
final class LyricsCascadeScrollTests: XCTestCase {
    func testLineLyricsCascadeKeepsTheSameScrollAnchorAsStandardMotion() async throws {
        try await checkCascadeScroll(wordTimed: false)
    }

    func testWordLyricsCascadeKeepsTheSameScrollAnchorAsStandardMotion() async throws {
        try await checkCascadeScroll(wordTimed: true)
    }

    private func checkCascadeScroll(wordTimed: Bool) async throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled || ProcessInfo.processInfo.isLowPowerModeEnabled,
                      "Cascade motion is disabled by the current accessibility or power setting")
        let suite = "LyricsCascadeScrollTests.\(UUID().uuidString)"
        let standardDefaults = try XCTUnwrap(UserDefaults(suiteName: suite + ".standard"))
        let cascadeDefaults = try XCTUnwrap(UserDefaults(suiteName: suite + ".cascade"))
        defer {
            standardDefaults.removePersistentDomain(forName: suite + ".standard")
            cascadeDefaults.removePersistentDomain(forName: suite + ".cascade")
        }
        for (defaults, motion) in [(standardDefaults, "standard"), (cascadeDefaults, "cascade")] {
            defaults.set(motion, forKey: PlayerAppearancePreferences.lyricsMotionKey)
            defaults.set(false, forKey: PlayerAppearancePreferences.showsLyricsInterludeKey)
        }
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: standardDefaults),
            activateAudioSession: { _ in }
        )
        player.currentTime = 4
        let lines = (0..<16).map { index in
            let text = index.isMultiple(of: 3)
                ? "A longer lyric that wraps across several lines before the next short phrase"
                : "A short lyric line"
            return LyricLine(
                timestamp: Double(index * 2),
                text: text,
                syllables: wordTimed ? [LyricSyllable(text: text, start: Double(index * 2), end: Double(index * 2 + 2))] : nil
            )
        }
        let translations = Dictionary(uniqueKeysWithValues: lines.map { ($0.id, "这是一行译文，用来验证长短句切换时的定位。") })
        func lyricsView(defaults: UserDefaults) -> some View {
            LyricsScrollView(
                document: PlayerLyricsDocument(lines), lyricsWritingDirection: .leftToRight, lyricsRevision: 0,
                isResolvingLyrics: false, player: player, songID: "cascade-regression",
                commentSongID: nil, commentAnchors: [:],
                isSceneActive: true, isScrapingCurrentSong: false, canTranscribeAudio: false,
                isScrapeActionUnavailable: true, onAutomaticScrape: {}, onTranscribeAudio: {},
                onBackgroundTap: {}, onShareLyricLine: { _ in },
                translatedTextByLineID: translations, translationActivity: .idle
            )
            .defaultAppStorage(defaults)
            .frame(width: 390, height: 340)
        }
        let host = UIHostingController(rootView: VStack(spacing: 0) {
            lyricsView(defaults: standardDefaults)
            lyricsView(defaults: cascadeDefaults)
        })
        host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 680)
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        @MainActor func scrollViews(in view: UIView) -> [UIScrollView] {
            if let scroll = view as? UIScrollView { return [scroll] }
            return view.subviews.flatMap { scrollViews(in: $0) }
        }
        let scrolls = scrollViews(in: host.view).sorted {
            $0.convert(.zero, to: host.view).y < $1.convert(.zero, to: host.view).y
        }
        XCTAssertEqual(scrolls.count, 2)
        let standard = try XCTUnwrap(scrolls.first)
        let cascade = try XCTUnwrap(scrolls.last)
        XCTAssertEqual(cascade.contentOffset.y, standard.contentOffset.y, accuracy: 1)
        for time in [6.0, 8, 10, 12] {
            let start = cascade.contentOffset.y
            player.currentTime = time
            var offsets: [CGFloat] = []
            for _ in 0..<65 {
                try await Task.sleep(for: .milliseconds(20))
                offsets.append(cascade.contentOffset.y)
            }
            let target = standard.contentOffset.y
            XCTAssertGreaterThan(target - start, 20, "The fixture must advance to a different row")
            XCTAssertEqual(cascade.contentOffset.y, target, accuracy: 2, "Cascade drift at \(time)s")
            XCTAssertLessThanOrEqual(try XCTUnwrap(offsets.max()), target + 2, "Cascade overshot its anchor at \(time)s")
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(offsets.min()), start - 2, "Cascade scrolled backwards at \(time)s")
        }
    }
}

final class PlayerLyricsColorPreferencesTests: XCTestCase {
    @MainActor
    func testQuickTrackButtonsStayReachableMidSongAndChangeOnlySourceVisibility() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let originalKeyWindow = scene.keyWindow
        let suite = "lyrics-quick-header." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = LyricsTranslationSettingsStore.shared
        let wasShown = settings.showsBundledTranslations
        let engineEnabled = settings.isEnabled
        let preparationRevision = settings.systemPreparationRequestRevision
        let readingMode = LyricsRomanizationSettingsStore.shared.displayMode
        let player = AudioPlayerService(playbackSettings: PlaybackSettingsStore(defaults: defaults), activateAudioSession: { _ in })
        player.currentTime = 43
        let lines = (0..<24).map { index in
            LyricLine(id: "lantern-" + String(index), timestamp: Double(index * 3), text: "纸灯映小桥",
                      manualTranslation: .init(text: "Paper lamps reflect on a bridge", source: .embeddedField),
                      romanization: "zhi deng ying xiao qiao")
        }
        let document = LyricBundledTranslationPolicy.presentation(of: lines, showsBundledTranslations: wasShown)
        let view = LyricsScrollView(document: PlayerLyricsDocument(document.lines), companionTracks: document.tracks,
                                    lyricsWritingDirection: .leftToRight, lyricsRevision: 1, isResolvingLyrics: false,
                                    player: player, songID: "fixture", isSceneActive: true, isScrapingCurrentSong: false,
                                    canTranscribeAudio: false, isScrapeActionUnavailable: true, onAutomaticScrape: {},
                                    onTranscribeAudio: {}, onBackgroundTap: {}, onShareLyricLine: { _ in },
                                    translatedTextByLineID: [:], translationActivity: .idle)
            .defaultAppStorage(defaults)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            originalKeyWindow?.makeKey()
            if settings.showsBundledTranslations != wasShown { settings.showsBundledTranslations = wasShown }
            defaults.removePersistentDomain(forName: suite)
        }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(650))
        var seen = Set<ObjectIdentifier>()
        var buttons: [String: NSObject] = [:]
        func visit(_ node: NSObject) {
            guard seen.insert(ObjectIdentifier(node)).inserted else { return }
            if node.responds(to: NSSelectorFromString("accessibilityIdentifier")),
               let identifier = node.value(forKey: "accessibilityIdentifier") as? String,
               ["lyricsBundledTranslationToggle", "lyricsRomanizationToggle"].contains(identifier) {
                buttons[identifier] = node
            }
            let count = node.accessibilityElementCount()
            if count > 0, count < 500 {
                for index in 0..<count {
                    if let child = node.accessibilityElement(at: index) as? NSObject { visit(child) }
                }
            }
            if let view = node as? UIView { view.subviews.filter { !$0.isHidden && $0.alpha > 0 }.forEach(visit) }
        }
        visit(window)
        let translation = try XCTUnwrap(buttons["lyricsBundledTranslationToggle"])
        let reading = try XCTUnwrap(buttons["lyricsRomanizationToggle"])
        let bounds = window.convert(window.bounds, to: nil)
        for button in [translation, reading] {
            XCTAssertTrue(bounds.contains(button.accessibilityFrame))
            XCTAssertLessThan(button.accessibilityFrame.midY, bounds.midY)
        }
        XCTAssertEqual(translation.accessibilityTraits.contains(.selected), wasShown)
        XCTAssertEqual(reading.accessibilityTraits.contains(.selected), readingMode != .hidden)
        XCTAssertTrue(translation.accessibilityActivate())
        XCTAssertEqual(settings.showsBundledTranslations, !wasShown)
        XCTAssertEqual(settings.isEnabled, engineEnabled)
        XCTAssertEqual(settings.systemPreparationRequestRevision, preparationRevision)
        XCTAssertEqual(LyricsRomanizationSettingsStore.shared.displayMode, readingMode)
    }

    @MainActor
    func testQuickReadingToggleRestoresOnlyModeAcrossRestartsWithoutEnablingGeneration() throws {
        let suite = "lyrics-reading-toggle." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = LyricsRomanizationSettingsStore(defaults: defaults)
        settings.isAutoGenerationEnabled = false
        settings.displayMode = .romanizationOnly
        settings.toggleVisibility()
        XCTAssertEqual(settings.displayMode, .hidden)
        let reloaded = LyricsRomanizationSettingsStore(defaults: defaults)
        reloaded.toggleVisibility()
        XCTAssertEqual(reloaded.displayMode, .romanizationOnly)
        XCTAssertFalse(reloaded.isAutoGenerationEnabled)
        reloaded.displayMode = .belowOriginal
        reloaded.toggleVisibility()
        reloaded.toggleVisibility()
        XCTAssertEqual(reloaded.displayMode, .belowOriginal)
    }

    @MainActor
    func testLineLyricsYieldFocusToInterludeAndResume() async throws {
        try await checkInterludeFocus(wordTimed: false)
    }

    @MainActor
    func testWordLyricsYieldFocusToInterludeAndResume() async throws {
        try await checkInterludeFocus(wordTimed: true)
    }

    @MainActor
    private func checkInterludeFocus(wordTimed: Bool) async throws {
        try XCTSkipIf(UIAccessibility.isReduceTransparencyEnabled,
                      "The current accessibility setting disables lyric blur")
        let suite = "InterludeFocus.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: PlayerAppearancePreferences.showsLyricsInterludeKey)
        defaults.set(true, forKey: PlayerAppearancePreferences.blursInactiveLyricsKey)
        defaults.set("standard", forKey: PlayerAppearancePreferences.lyricsMotionKey)
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            activateAudioSession: { _ in }
        )
        player.currentTime = 1
        let lines = [0.0, 20, 40].enumerated().map { index, time in
            let text = ["晚风点亮窗边的灯", "纸船载着星光回航", "清晨微光落在肩上"][index]
            return LyricLine(
                timestamp: time, text: text,
                syllables: wordTimed ? [.init(text: text, start: time, end: time + 2)] : nil
            )
        }
        let content = LyricsScrollView(
            document: PlayerLyricsDocument(lines), lyricsWritingDirection: .leftToRight, lyricsRevision: 0,
            isResolvingLyrics: false, player: player, songID: "interlude-focus",
            commentSongID: nil, commentAnchors: [:],
            isSceneActive: true, isScrapingCurrentSong: false, canTranscribeAudio: false,
            isScrapeActionUnavailable: true, onAutomaticScrape: {}, onTranscribeAudio: {},
            onBackgroundTap: {}, onShareLyricLine: { _ in },
            translatedTextByLineID: [:], translationActivity: .idle
        )
        .defaultAppStorage(defaults)
        .environment(\.colorScheme, .dark)
        .frame(width: 390, height: 540)
        .background(.black)
        let host = UIHostingController(rootView: content)
        host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 540)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        host.view.layoutIfNeeded()
        var brightPixelCounts: [Int] = []
        for (name, time) in [("singing", 1.8), ("interlude", 12.0), ("resumed", 21.8), ("hidden-marker", 12.0)] {
            if name == "hidden-marker" {
                defaults.set(false, forKey: PlayerAppearancePreferences.showsLyricsInterludeKey)
            }
            player.currentTime = time
            try await Task.sleep(for: .milliseconds(900))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(size: host.view.bounds.size, format: format).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let pixels = try rgbaPixels(from: XCTUnwrap(image.cgImage))
            brightPixelCounts.append(pixels.filter { $0.red > 190 && $0.blue > 190 }.count)
            let attachment = XCTAttachment(image: image)
            attachment.name = "\(wordTimed ? "word" : "line")-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertGreaterThan(brightPixelCounts[0], 500, "The singing lyric must be highlighted")
        XCTAssertLessThan(brightPixelCounts[1], brightPixelCounts[0] / 2,
                          "Only the small interlude marker may remain bright during the gap")
        XCTAssertGreaterThan(brightPixelCounts[2], brightPixelCounts[1] * 2,
                             "The next lyric must regain the highlight when singing resumes")
        XCTAssertGreaterThan(brightPixelCounts[3], brightPixelCounts[1] * 2,
                             "Disabling interlude markers keeps the previous lyric highlighted")
    }

    @MainActor
    func testHeldWordStretchesAsOneUnitAndOrdinaryWordsKeepTheirShape() throws {
        func render(duration: TimeInterval, progress: Double, animated: Bool = true) throws -> CGImage {
            let line = LyricLine(timestamp: 0, text: "MMMM", syllables: [.init(text: "MMMM", start: 0, end: duration)])
            let time = duration * progress
            let view = KaraokeLineView(line: line, isDuet: false, fontSize: 64, weight: .bold,
                activeColor: .white, inactiveColor: .white, timeAt: { _ in time }, fixedTime: time,
                isAnimationEnabled: animated)
                .padding(20).frame(width: 360, height: 150, alignment: .leading)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            return try XCTUnwrap(renderer.uiImage?.cgImage)
        }
        func geometry(_ image: CGImage) throws -> (top: Int, height: Int) {
            let pixels = try rgbaPixels(from: image)
            let ink = pixels.indices.filter { pixels[$0].alpha > 100 }
            let minX = try XCTUnwrap(ink.map { $0 % image.width }.min())
            let maxX = try XCTUnwrap(ink.map { $0 % image.width }.max())
            let quarter = max(1, (maxX - minX + 1) / 4)
            func top(in range: Range<Int>) throws -> Int {
                try XCTUnwrap(ink.first { range.contains($0 % image.width) }) / image.width
            }
            // Identical letters share a baseline throughout the sweep, including
            // letters that have not yet been highlighted.
            XCTAssertEqual(try top(in: minX..<(minX + quarter)), try top(in: (maxX - quarter)..<maxX))
            let top = try XCTUnwrap(ink.first) / image.width
            let bottom = try XCTUnwrap(ink.last) / image.width
            return (top, bottom - top + 1)
        }
        let still = try render(duration: 0.4, progress: 0, animated: false)
        let ordinary = try render(duration: 0.4, progress: 0.75)
        let earlyHeld = try render(duration: 2, progress: 0.15)
        let held = try render(duration: 2, progress: 0.75)
        let stillBounds = try geometry(still)
        let ordinaryBounds = try geometry(ordinary)
        let earlyBounds = try geometry(earlyHeld)
        let heldBounds = try geometry(held)
        XCTAssertLessThanOrEqual(ordinaryBounds.height - stillBounds.height, 2)
        XCTAssertGreaterThan(heldBounds.height, ordinaryBounds.height + 1)
        XCTAssertLessThan(heldBounds.top, earlyBounds.top)
        XCTAssertGreaterThan(heldBounds.height, earlyBounds.height)
        XCTAssertEqual(held.width, still.width)
        XCTAssertEqual(held.height, still.height)
        for (name, image) in [("ordinary-word", ordinary), ("held-word-early", earlyHeld), ("held-word-late", held)] {
            let attachment = XCTAttachment(image: UIImage(cgImage: image))
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testLyricsPulseIsSelectableWithoutChangingExistingPreferences() {
        XCTAssertEqual(PlayerLyricsMotion.allCases.map(\.rawValue), ["standard", "cascade", "pulse"])
        XCTAssertEqual(PlayerLyricsMotion.defaultValue, .standard)
        XCTAssertEqual(PlayerLyricsMotion(rawValue: "standard"), .standard)
        XCTAssertEqual(PlayerLyricsMotion(rawValue: "cascade"), .cascade)
        XCTAssertEqual(PlayerLyricsMotion(rawValue: "pulse"), .pulse)
    }

    func testTransportIconStylesFallBackToTheOriginalLook() {
        XCTAssertEqual(PlayerAppearancePreferences.playButtonStyle(rawValue: ""), .filledCircle)
        XCTAssertEqual(PlayerAppearancePreferences.playButtonStyle(rawValue: "sparkly"), .filledCircle)
        XCTAssertEqual(PlayerAppearancePreferences.skipButtonStyle(rawValue: ""), .standard)
        XCTAssertEqual(NowPlayingSkipButtonStyle.standard.symbol(forward: false), "backward.fill")
        XCTAssertEqual(NowPlayingSkipButtonStyle.standard.symbol(forward: true), "forward.fill")
        // 存进设置的是原始值,改名就丢了用户选的样式。
        XCTAssertEqual(
            NowPlayingPlayButtonStyle.allCases.map(\.rawValue),
            ["filledCircle", "plain", "outlinedCircle", "filledSquare", "largePlain"]
        )
        // 只有「大号无框」让上一首 / 下一首跟着放大,别的样式还是原来的字号。
        for style in NowPlayingPlayButtonStyle.allCases {
            XCTAssertEqual(NowPlayingSkipButtonStyle.pairingScale(with: style) > 1, style == .largePlain, style.rawValue)
        }
        XCTAssertGreaterThan(NowPlayingPlayPauseFace.largePlainGlyphScale, NowPlayingPlayPauseFace.plainGlyphScale)
        // 音量条默认还是系统样式;存的原始值改名就丢了用户的选择。
        XCTAssertEqual(PlayerAppearancePreferences.volumeBarStyle(rawValue: ""), .system)
        XCTAssertEqual(NowPlayingVolumeBarStyle.allCases.map(\.rawValue), ["system", "matchesProgress"])
        // 「跟进度条一致」照抄进度条的粗细、圆点与波浪,按住时也一样加粗。
        let dot = PlayerVolumeTrackStyle.matching(.forProgressStyle(.dot, glows: true))
        XCTAssertEqual(dot.restingHeight, 3)
        XCTAssertEqual(dot.activeHeight, 6)
        XCTAssertEqual(dot.knobDiameter, 9)
        XCTAssertTrue(dot.glows)
        XCTAssertTrue(PlayerVolumeTrackStyle.matching(.forProgressStyle(.wave)).isWave)
        XCTAssertNil(PlayerVolumeTrackStyle.matching(.forProgressStyle(.standard)).knobDiameter)
        XCTAssertGreaterThan(PlayerVolumeTrackStyle.system.height(isActive: true, reduceMotion: false), PlayerVolumeTrackStyle.system.restingHeight)
        XCTAssertEqual(
            NowPlayingSkipButtonStyle.allCases.map(\.rawValue),
            ["standard", "bold", "track", "filledCircle", "outlinedCircle"]
        )
        for style in NowPlayingSkipButtonStyle.allCases {
            // 上一首、下一首是一对:同一种写法,只是方向相反。
            XCTAssertEqual(
                style.symbol(forward: false).replacingOccurrences(of: "backward", with: "forward"),
                style.symbol(forward: true)
            )
            // 手机横屏那两颗自己有玻璃胶囊,不再套圆。
            XCTAssertFalse(style.glyphSymbol(forward: false).contains("circle"))
            XCTAssertFalse(style.glyphSymbol(forward: true).contains("circle"))
        }
    }

    func testLightAmbientOverlayKeepsDefaultAppearance() {
        let overlay = AmbientLightOverlayPolicy.resolve(
            hasArtworkTheme: true,
            usesIncreasedContrast: false,
            strength: AppThemePreferences.defaultAmbientStrength
        )

        XCTAssertEqual(overlay.topOpacity, 0.24, accuracy: 0.000_001)
        XCTAssertEqual(overlay.bottomOpacity, 0.10, accuracy: 0.000_001)
    }

    func testLightAmbientOverlayRevealsMoreArtworkColorAtHigherStrength() {
        let neutral = AmbientLightOverlayPolicy.resolve(
            hasArtworkTheme: true,
            usesIncreasedContrast: false,
            strength: 0
        )
        let vivid = AmbientLightOverlayPolicy.resolve(
            hasArtworkTheme: true,
            usesIncreasedContrast: false,
            strength: 1
        )

        XCTAssertGreaterThan(neutral.topOpacity, vivid.topOpacity)
        XCTAssertGreaterThan(neutral.bottomOpacity, vivid.bottomOpacity)
    }

    func testLightAmbientOverlayPreservesIncreasedContrastFloor() {
        let standard = AmbientLightOverlayPolicy.resolve(
            hasArtworkTheme: true,
            usesIncreasedContrast: false,
            strength: 1
        )
        let increased = AmbientLightOverlayPolicy.resolve(
            hasArtworkTheme: true,
            usesIncreasedContrast: true,
            strength: 1
        )

        XCTAssertGreaterThan(increased.topOpacity, standard.topOpacity)
        XCTAssertGreaterThan(increased.bottomOpacity, standard.bottomOpacity)
    }

    func testDefaultModePreservesExistingLyricsAppearance() {
        XCTAssertEqual(PlayerLyricsColorMode.defaultValue, .defaultColor)
        XCTAssertEqual(PlayerLyricsColorMode.defaultValue.rawValue, "default")
    }

    func testEveryInitialPickerColorIsValid() {
        let colors = [
            PlayerAppearancePreferences.defaultCustomLyricsColorHex,
            PlayerAppearancePreferences.defaultGradientLyricsStartColorHex,
            PlayerAppearancePreferences.defaultGradientLyricsEndColorHex,
        ]

        XCTAssertTrue(colors.allSatisfy(AppThemePreferences.isValidHex))
        XCTAssertNotEqual(colors[1], colors[2])
    }

    func testLyricsColorHexNormalizationAcceptsCommonInputFormats() {
        XCTAssertEqual(
            PlayerAppearancePreferences.normalizedLyricsColorHex(
                "  #ff375f  ",
                fallback: PlayerAppearancePreferences.defaultCustomLyricsColorHex
            ),
            "FF375F"
        )
    }

    func testLyricsColorHexNormalizationFallsBackFromInvalidStorage() {
        XCTAssertEqual(
            PlayerAppearancePreferences.normalizedLyricsColorHex(
                "not-a-color",
                fallback: PlayerAppearancePreferences.defaultGradientLyricsEndColorHex
            ),
            PlayerAppearancePreferences.defaultGradientLyricsEndColorHex
        )
    }

    @MainActor
    func testInactiveLyricsBlurRendersAcrossScriptsAndTimingFormats() throws {
        let samples: [(String, [String])] = [
            ("simplified", Array("风吹过窗前的树叶").map(String.init)),
            ("traditional", Array("風吹過窗前的樹葉").map(String.init)),
            ("english", ["Wind ", "passes ", "my ", "window"]),
        ]
        let radius = LyricDepthEffectPolicy.blurRadius(
            forRow: 3, activeRow: 1, isEnabled: true, isSynchronized: true
        )
        for locale in ["zh-Hans", "zh-Hant", "en"] {
            for (script, words) in samples {
                for wordTimed in [false, true] {
                    let line = LyricLine(
                        timestamp: 10,
                        text: words.joined(),
                        syllables: wordTimed ? words.enumerated().map { index, text in
                            LyricSyllable(text: text, start: 10 + Double(index), end: 11 + Double(index))
                        } : nil
                    )
                    func render(blur: Double) throws -> CGImage {
                        let content = Group {
                            if wordTimed {
                                KaraokeLineView(
                                    line: line,
                                    isDuet: false,
                                    fontSize: 26,
                                    weight: .semibold,
                                    activeColor: .white,
                                    inactiveColor: .white,
                                    timeAt: { _ in 0 },
                                    fixedTime: 0,
                                    isPlaybackActive: false,
                                    isAnimationEnabled: false,
                                    animatesSyllableBounce: false
                                )
                            } else {
                                Text(line.text)
                                    .font(.system(size: 26, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(width: 280, alignment: .leading)
                        .opacity(0.4)
                        .blur(radius: blur)
                        .padding(20)
                        .frame(width: 340, height: 140)
                        .environment(\.locale, Locale(identifier: locale))
                        let renderer = ImageRenderer(content: content)
                        renderer.scale = 1
                        return try XCTUnwrap(renderer.uiImage?.cgImage)
                    }
                    let sharp = try rgbaPixels(from: render(blur: 0))
                    let blurred = try rgbaPixels(from: render(blur: radius))
                    let label = "\(locale) / \(script) / \(wordTimed ? "word" : "line")"
                    let sharpInk = sharp.filter { $0.alpha > 5 }.count
                    let blurredInk = blurred.filter { $0.alpha > 5 }.count
                    XCTAssertGreaterThan(sharpInk, 100, label)
                    XCTAssertGreaterThan(blurredInk, sharpInk, "Blur must spread glyph edges: " + label)
                    XCTAssertLessThan(
                        try XCTUnwrap(blurred.map(\.alpha).max()),
                        try XCTUnwrap(sharp.map(\.alpha).max()),
                        "Blur must soften glyph peaks: " + label
                    )
                }
            }
        }
    }

    @MainActor
    func testWordLevelLyricsRenderOneContinuousGradient() throws {
        let line = LyricLine(
            timestamp: 0,
            text: "LEFT RIGHT",
            syllables: [
                LyricSyllable(text: "LEFT ", start: 0, end: 0.5),
                LyricSyllable(text: "RIGHT", start: 0.5, end: 1),
            ]
        )
        let content = KaraokeLineView(
            line: line,
            isDuet: false,
            fontSize: 54,
            weight: .bold,
            activeStyle: AnyShapeStyle(
                LinearGradient(
                    colors: [.red, .blue],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            ),
            inactiveColor: .clear,
            timeAt: { _ in 2 },
            fixedTime: 2,
            animatesSyllableBounce: false,
            isolatesAnimatedProgressFromLayout: true
        )
        .frame(width: 360, height: 90, alignment: .leading)

        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.uiImage?.cgImage)
        let pixels = try rgbaPixels(from: image)

        XCTAssertTrue(pixels.contains { $0.alpha > 40 && Int($0.red) - Int($0.blue) > 40 })
        XCTAssertTrue(pixels.contains { $0.alpha > 40 && Int($0.blue) - Int($0.red) > 40 })
    }

    @MainActor
    func testSimulatedWordTimingBadgeStaysAtTopMidSong() async throws {
        let suite = "SimulatedWordLyricsUI.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: PlayerAppearancePreferences.showsLyricsInterludeKey)
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            activateAudioSession: { _ in }
        )
        player.currentTime = 50
        let lines = (0..<30).map { index in
            LyricLine(id: "line-\(index)", timestamp: Double(index * 5), text: "清晨的微风 · \(index + 1)", isSynchronized: true)
        }
        let presentation = SimulatedWordLyricsPolicy.presentation(of: lines, enabled: true)
        let content = LyricsScrollView(
            document: PlayerLyricsDocument(presentation.lines), showsSimulatedWordTiming: presentation.isSimulated,
            lyricsWritingDirection: .leftToRight, lyricsRevision: 0,
            isResolvingLyrics: false, player: player, songID: "simulated-mid-song",
            commentSongID: nil, commentAnchors: [:],
            isSceneActive: true, isScrapingCurrentSong: false, canTranscribeAudio: false,
            isScrapeActionUnavailable: true, onAutomaticScrape: {}, onTranscribeAudio: {},
            onBackgroundTap: {}, onShareLyricLine: { _ in },
            translatedTextByLineID: [:], translationActivity: .idle
        )
        .defaultAppStorage(defaults)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
        .environment(\.colorScheme, .dark)
        .frame(width: 390, height: 540)
        .background(.black)
        let host = UIHostingController(rootView: content)
        host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 540)
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(600))
        @MainActor func scrollViews(in view: UIView) -> [UIScrollView] {
            if let scroll = view as? UIScrollView { return [scroll] }
            return view.subviews.flatMap { scrollViews(in: $0) }
        }
        let scroll = try XCTUnwrap(scrollViews(in: host.view).first)
        XCTAssertGreaterThan(scroll.contentOffset.y, 500, "The viewport must be well past the document header")
        let image = UIGraphicsImageRenderer(size: host.view.bounds.size).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "simulated-mid-song-top-badge"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testSimulatedWordLyricsRenderProgressAndTimingBadge() throws {
        let lines = [
            LyricLine(id: "first", timestamp: 0, text: "清晨的微风", isSynchronized: true),
            LyricLine(id: "next", timestamp: 5, text: "照亮新的旅程")
        ]
        let presentation = SimulatedWordLyricsPolicy.presentation(of: lines, enabled: true)
        let line = try XCTUnwrap(presentation.lines.first)
        func render(at time: Double) throws -> UIImage {
            let content = VStack(alignment: .leading, spacing: 24) {
                LyricsInfoBadges(
                    showsWordLevel: true, showsSimulatedWordTiming: presentation.isSimulated,
                    source: nil, foreground: .white.opacity(0.8), fill: .white.opacity(0.1)
                )
                KaraokeLineView(
                    line: line, isDuet: false, fontSize: 42, weight: .bold,
                    activeColor: .red, inactiveColor: .gray,
                    timeAt: { _ in time }, fixedTime: time,
                    animatesSyllableBounce: false, isolatesAnimatedProgressFromLayout: true
                )
                Text(lines[1].text).font(.system(size: 30)).foregroundStyle(.gray)
            }
            .padding(24)
            .frame(width: 390, height: 240, alignment: .topLeading)
            .background(.black)
            .environment(\.locale, Locale(identifier: "zh-Hans"))
            .id(time)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            return try XCTUnwrap(UIImage(data: XCTUnwrap(image.pngData())))
        }
        let before = try render(at: -1)
        let during = try render(at: 2)
        let finished = try render(at: 5)
        let counts = try [before, during, finished].map { image in
            let cgImage = try XCTUnwrap(image.cgImage)
            let pixels = try rgbaPixels(from: cgImage)
            let headerPixels = pixels.prefix(cgImage.width * 110)
            XCTAssertGreaterThan(headerPixels.filter {
                $0.red > 70 && abs(Int($0.red) - Int($0.blue)) < 4
            }.count, 100, "The timing badge remains visible throughout the sweep")
            return pixels.filter {
                $0.alpha > 40 && Int($0.red) - Int($0.blue) > 60
            }.count
        }
        XCTAssertEqual(counts[0], 0)
        XCTAssertGreaterThan(counts[1], counts[0])
        XCTAssertGreaterThan(counts[2], counts[1])
        for (name, image) in [("simulated-before", before), ("simulated-during", during), ("simulated-finished", finished)] {
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @MainActor
    func testWordLevelHighlightWaitsForFirstSyllableTimestamp() throws {
        let line = LyricLine(
            timestamp: 0,
            text: "First",
            syllables: [
                LyricSyllable(text: "First", start: 3.1, end: 3.6),
            ]
        )
        let beforeStart = KaraokeLineView(
            line: line,
            isDuet: false,
            fontSize: 54,
            weight: .bold,
            activeColor: .white,
            inactiveColor: .clear,
            timeAt: { _ in 0 },
            fixedTime: 0,
            animatesSyllableBounce: false,
            isolatesAnimatedProgressFromLayout: true
        )
        .frame(width: 240, height: 90, alignment: .leading)
        let afterStart = KaraokeLineView(
            line: line,
            isDuet: false,
            fontSize: 54,
            weight: .bold,
            activeColor: .white,
            inactiveColor: .clear,
            timeAt: { _ in 3.1 },
            fixedTime: 3.1,
            animatesSyllableBounce: false,
            isolatesAnimatedProgressFromLayout: true
        )
        .frame(width: 240, height: 90, alignment: .leading)

        let beforeRenderer = ImageRenderer(content: beforeStart)
        beforeRenderer.scale = 1
        let afterRenderer = ImageRenderer(content: afterStart)
        afterRenderer.scale = 1
        let beforeImage = try XCTUnwrap(beforeRenderer.uiImage?.cgImage)
        let afterImage = try XCTUnwrap(afterRenderer.uiImage?.cgImage)

        XCTAssertEqual(try alphaCoverage(in: beforeImage), 0)
        XCTAssertGreaterThan(try alphaCoverage(in: afterImage), 0)
    }

    @MainActor
    func testRightToLeftSyllablesPreserveCompletePersianWords() throws {
        let syllableTexts = ["انگار ", "نه ", "از ", "یه ", "شهر ", "دور"]
        let text = syllableTexts.joined()
        let line = LyricLine(
            timestamp: 0,
            text: text,
            syllables: syllableTexts.enumerated().map { index, text in
                LyricSyllable(text: text, start: Double(index), end: Double(index + 1))
            }
        )
        let font = Font.system(size: 54, weight: .bold)
        let content = KaraokeLineView(
            line: line,
            isDuet: false,
            fontSize: 54,
            weight: .bold,
            activeColor: .white,
            inactiveColor: .white,
            writingDirection: .rightToLeft,
            timeAt: { _ in 0 },
            fixedTime: 0,
            isAnimationEnabled: false,
            animatesSyllableBounce: false,
            isolatesAnimatedProgressFromLayout: true
        )
        .frame(width: 620, height: 90)

        let reference = Text(text)
            .font(font)
            .foregroundStyle(.white)
            .fixedSize()
            .environment(\.layoutDirection, .rightToLeft)
            .frame(width: 620, height: 90)

        let contentRenderer = ImageRenderer(content: content)
        contentRenderer.scale = 3
        let referenceRenderer = ImageRenderer(content: reference)
        referenceRenderer.scale = 3
        let renderedImage = try XCTUnwrap(contentRenderer.uiImage?.cgImage)
        let referenceImage = try XCTUnwrap(referenceRenderer.uiImage?.cgImage)
        let renderedCoverage = try alphaCoverage(in: renderedImage)
        let referenceCoverage = try alphaCoverage(in: referenceImage)

        XCTAssertEqual(
            renderedCoverage,
            referenceCoverage,
            accuracy: referenceCoverage * 0.02,
            "RTL karaoke layout must render the complete Persian syllable instead of an ellipsis"
        )
    }

    @MainActor
    func testHighlightedPersianWordsMatchInactiveGlyphCoverageAcrossWrapping() throws {
        let syllableTexts = ["منو ", "عِشقای ", "چِرکی ", "Primuse ", "میتواند ", "بالعالم"]
        let line = LyricLine(
            timestamp: 0,
            text: syllableTexts.joined(),
            syllables: syllableTexts.enumerated().map { index, text in
                LyricSyllable(text: text, start: Double(index), end: Double(index + 1))
            }
        )
        let active = KaraokeLineView(
            line: line,
            isDuet: false,
            fontSize: 42,
            weight: .bold,
            activeColor: .white,
            inactiveColor: .clear,
            writingDirection: .rightToLeft,
            timeAt: { _ in 10 },
            fixedTime: 10,
            animatesSyllableBounce: false,
            isolatesAnimatedProgressFromLayout: true
        )
        .frame(width: 330, height: 150, alignment: .top)
        let inactive = KaraokeLineView(
            line: line,
            isDuet: false,
            fontSize: 42,
            weight: .bold,
            activeColor: .clear,
            inactiveColor: .white,
            writingDirection: .rightToLeft,
            timeAt: { _ in 10 },
            fixedTime: 10,
            isAnimationEnabled: false,
            animatesSyllableBounce: false,
            isolatesAnimatedProgressFromLayout: true
        )
        .frame(width: 330, height: 150, alignment: .top)

        let activeRenderer = ImageRenderer(content: active)
        activeRenderer.scale = 3
        let inactiveRenderer = ImageRenderer(content: inactive)
        inactiveRenderer.scale = 3
        let activeImage = try XCTUnwrap(activeRenderer.uiImage?.cgImage)
        let inactiveImage = try XCTUnwrap(inactiveRenderer.uiImage?.cgImage)
        let activeCoverage = try alphaCoverage(in: activeImage)
        let inactiveCoverage = try alphaCoverage(in: inactiveImage)

        XCTAssertEqual(
            activeCoverage,
            inactiveCoverage,
            accuracy: inactiveCoverage * 0.02,
            "The active mask must not clip Persian, Arabic, or mixed-direction glyphs"
        )
    }

    @MainActor
    func testLyricFlowPlacementKeepsSubviewIdealWidth() throws {
        let content = LyricsFlowLayout(layoutDirection: .rightToLeft) {
            ProposalSensitiveGlyph {
                Color.white
            }
        }
        .frame(width: 100, height: 40, alignment: .topLeading)

        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.uiImage?.cgImage)

        XCTAssertGreaterThanOrEqual(
            try alphaBoundingWidth(in: image),
            79,
            "Measured ideal width must not be replaced by a constrained placement proposal"
        )
    }

    @MainActor
    func testKaraokeDeferredLayoutSurvivesLyricsClearingAndReplacement() throws {
        var snapshot = KaraokeLyricsSnapshot(lines: [
            LyricLine(id: "old-first", timestamp: 1, text: "First line"),
            LyricLine(id: "old-last", timestamp: 10, text: "Last line"),
        ])
        let stage = KaraokeLyricsStage(snapshot: snapshot, part: .all, time: 11, isPlaying: false)
        let deferredLayout = stage.body
        snapshot = KaraokeLyricsSnapshot()
        snapshot = KaraokeLyricsSnapshot(lines: [LyricLine(id: "new", timestamp: 1, text: "New")])

        let renderer = ImageRenderer(content: deferredLayout.frame(width: 360, height: 240))
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.uiImage?.cgImage)
        XCTAssertGreaterThan(try alphaCoverage(in: image), 100)
        XCTAssertEqual(snapshot.lines.count, 1)
    }

    @MainActor
    func testKaraokeEmptySnapshotRendersAfterStageWasCreated() throws {
        let stage = KaraokeLyricsStage(snapshot: KaraokeLyricsSnapshot(), part: .all, time: 11, isPlaying: false)
        let renderer = ImageRenderer(content: stage.frame(width: 360, height: 240))
        renderer.scale = 1
        // 画进测试自己清零的位图,不用 `uiImage`:整套测试里那条路返回的图会带着同尺寸的上一次渲染留下的像素
        // (单独跑、只和前一条一起跑都是 0,整类一起跑就不是),量不出这个舞台自己画了什么。
        let width = 360
        let height = 240
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        var rendered = false
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            renderer.render { _, draw in
                draw(context)
                rendered = true
            }
        }
        XCTAssertTrue(rendered, "the empty stage still renders")
        let coverage = stride(from: 3, to: bytes.count, by: 4).reduce(0.0) { $0 + Double(bytes[$1]) }
        XCTAssertEqual(coverage, 0, "an empty snapshot draws nothing")
    }

    private struct ProposalSensitiveGlyph: Layout {
        func sizeThatFits(
            proposal: ProposedViewSize,
            subviews: Subviews,
            cache: inout ()
        ) -> CGSize {
            CGSize(width: proposal.width == nil ? 80 : 20, height: 40)
        }

        func placeSubviews(
            in bounds: CGRect,
            proposal: ProposedViewSize,
            subviews: Subviews,
            cache: inout ()
        ) {
            for subview in subviews {
                subview.place(
                    at: bounds.origin,
                    anchor: .topLeading,
                    proposal: ProposedViewSize(bounds.size)
                )
            }
        }
    }

    private struct Pixel {
        let red: UInt8
        let blue: UInt8
        let alpha: UInt8
    }

    private func rgbaPixels(from image: CGImage) throws -> [Pixel] {
        let bytesPerPixel = 4
        let bytesPerRow = image.width * bytesPerPixel
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * image.height)
        let context = try XCTUnwrap(
            CGContext(
                data: &bytes,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))

        return stride(from: 0, to: bytes.count, by: bytesPerPixel).map { offset in
            Pixel(red: bytes[offset], blue: bytes[offset + 2], alpha: bytes[offset + 3])
        }
    }

    private func alphaCoverage(in image: CGImage) throws -> Double {
        let pixels = try rgbaPixels(from: image)
        return pixels.reduce(0) { $0 + Double($1.alpha) }
    }

    private func alphaBoundingWidth(in image: CGImage) throws -> Int {
        let pixels = try rgbaPixels(from: image)
        let occupiedColumns = pixels.enumerated().compactMap { index, pixel in
            pixel.alpha > 8 ? index % image.width : nil
        }
        let first = try XCTUnwrap(occupiedColumns.min())
        let last = try XCTUnwrap(occupiedColumns.max())
        return last - first + 1
    }
}

final class PlaybackSettingsLockScreenLyricsTests: XCTestCase {
    func testNewPlaybackSettingsEnableLockScreenLyrics() {
        XCTAssertTrue(PlaybackSettings().lockScreenLyricsEnabled)
    }

    func testRolloutEnablesExistingDisabledSettingOnlyOnce() throws {
        let suiteName = "PlaybackSettingsLockScreenLyricsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var existing = PlaybackSettings()
        existing.lockScreenLyricsEnabled = false
        existing.save(defaults: defaults)

        XCTAssertTrue(PlaybackSettings.applyLockScreenLyricsRolloutIfNeeded(defaults: defaults))
        XCTAssertTrue(PlaybackSettings.load(defaults: defaults).lockScreenLyricsEnabled)

        var optedOut = PlaybackSettings.load(defaults: defaults)
        optedOut.lockScreenLyricsEnabled = false
        optedOut.save(defaults: defaults)

        XCTAssertFalse(PlaybackSettings.applyLockScreenLyricsRolloutIfNeeded(defaults: defaults))
        XCTAssertFalse(PlaybackSettings.load(defaults: defaults).lockScreenLyricsEnabled)
    }
}

final class PlaybackSettingsCrossfadeDurationTests: XCTestCase {
    func testNewPlaybackSettingsUseCurrentDefaultDuration() {
        XCTAssertEqual(PlaybackSettings().crossfadeDuration, PlaybackSettings.defaultCrossfadeDuration)
    }

    func testRolloutMovesUnusedLegacyDefaultOnlyOnce() throws {
        let suiteName = "PlaybackSettingsCrossfadeDurationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var existing = PlaybackSettings()
        existing.crossfadeDuration = PlaybackSettings.legacyDefaultCrossfadeDuration
        existing.save(defaults: defaults)

        XCTAssertTrue(PlaybackSettings.applyCrossfadeDurationRolloutIfNeeded(defaults: defaults))
        XCTAssertEqual(
            PlaybackSettings.load(defaults: defaults).crossfadeDuration,
            PlaybackSettings.defaultCrossfadeDuration
        )

        var chosen = PlaybackSettings.load(defaults: defaults)
        chosen.crossfadeDuration = PlaybackSettings.legacyDefaultCrossfadeDuration
        chosen.save(defaults: defaults)

        XCTAssertFalse(PlaybackSettings.applyCrossfadeDurationRolloutIfNeeded(defaults: defaults))
        XCTAssertEqual(
            PlaybackSettings.load(defaults: defaults).crossfadeDuration,
            PlaybackSettings.legacyDefaultCrossfadeDuration
        )
    }

    func testRolloutKeepsDurationChosenWhileCrossfadeIsOn() throws {
        let suiteName = "PlaybackSettingsCrossfadeDurationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var existing = PlaybackSettings()
        existing.crossfadeEnabled = true
        existing.crossfadeDuration = PlaybackSettings.legacyDefaultCrossfadeDuration
        existing.save(defaults: defaults)

        XCTAssertFalse(PlaybackSettings.applyCrossfadeDurationRolloutIfNeeded(defaults: defaults))
        XCTAssertEqual(
            PlaybackSettings.load(defaults: defaults).crossfadeDuration,
            PlaybackSettings.legacyDefaultCrossfadeDuration
        )
    }
}

/// 「播放页样式与按钮」的一键套用:写进去的是这一套,打得上勾,恢复后和套用前一模一样。
@MainActor
final class NowPlayingStylePresetTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suite = "NowPlayingStylePresetTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func testConcisePresetWritesItsLookAndRestoresTheOldOne() {
        let defaults = makeDefaults()
        let backdrop = PlayerBackdropSettingsStore(defaults: defaults, registersWithCloud: false)
        // 套用前:改过播放键,随机键挪到了底栏,其余没碰过。
        defaults.set(NowPlayingPlayButtonStyle.outlinedCircle.rawValue, forKey: PlayerAppearancePreferences.playButtonStyleKey)
        let customLayout = NowPlayingControlLayout.default.placing(.shuffle, at: .bar(3))
        defaults.set(customLayout.encoded(), forKey: NowPlayingControlLayout.musicStorageKey)
        let before = NowPlayingStylePresetApplier.snapshot(defaults: defaults, backdrop: backdrop)

        XCTAssertFalse(NowPlayingStylePreset.concise.matches(defaults: defaults, backdropSource: backdrop.settings.source))
        NowPlayingStylePresetApplier.apply(.concise, defaults: defaults, backdrop: backdrop)

        XCTAssertTrue(NowPlayingStylePreset.concise.matches(defaults: defaults, backdropSource: backdrop.settings.source))
        XCTAssertFalse(NowPlayingStylePreset.standard.matches(defaults: defaults, backdropSource: backdrop.settings.source))
        XCTAssertEqual(defaults.string(forKey: PlayerAppearancePreferences.playButtonStyleKey), "largePlain")
        XCTAssertEqual(defaults.object(forKey: PlayerAppearancePreferences.showsAlbumInSubtitleKey) as? Bool, false)
        XCTAssertEqual(backdrop.settings.source, .liquid)
        let layout = NowPlayingControlLayout.decode(defaults.string(forKey: NowPlayingControlLayout.musicStorageKey) ?? "")
        XCTAssertNil(layout.action(in: .leadingEdge))
        XCTAssertNil(layout.action(in: .trailingEdge))
        XCTAssertEqual(layout.action(in: .header), .like)
        XCTAssertEqual(layout.bar, NowPlayingControlLayout.defaultBar)
        XCTAssertNotNil(defaults.string(forKey: NowPlayingStylePresetSnapshot.storageKey))

        NowPlayingStylePresetApplier.restore(defaults: defaults, backdrop: backdrop)
        XCTAssertEqual(NowPlayingStylePresetApplier.snapshot(defaults: defaults, backdrop: backdrop), before)
        XCTAssertEqual(backdrop.settings.source, .coverAmbient)
        // 没存过的键恢复后照样没存(以后改默认也跟得上)。
        XCTAssertNil(defaults.object(forKey: PlayerAppearancePreferences.volumeBarStyleKey))
        XCTAssertNil(defaults.string(forKey: NowPlayingStylePresetSnapshot.storageKey))
    }

    func testBoolStoredAsStringStillMatches() {
        let defaults = makeDefaults()
        let backdrop = PlayerBackdropSettingsStore(defaults: defaults, registersWithCloud: false)
        NowPlayingStylePresetApplier.apply(.concise, defaults: defaults, backdrop: backdrop)
        // 启动参数 `-primuse.player.showsAlbumInSubtitle NO` 进来的是字符串,播放页照样当成关。
        defaults.set("NO", forKey: PlayerAppearancePreferences.showsAlbumInSubtitleKey)
        XCTAssertTrue(NowPlayingStylePreset.concise.matches(defaults: defaults, backdropSource: backdrop.settings.source))
    }

    func testUntouchedSettingsAreTheDefaultPreset() {
        let defaults = makeDefaults()
        let backdrop = PlayerBackdropSettingsStore(defaults: defaults, registersWithCloud: false)
        XCTAssertTrue(NowPlayingStylePreset.standard.matches(defaults: defaults, backdropSource: backdrop.settings.source))
        XCTAssertEqual(Set(NowPlayingStylePreset.concise.values.keys), Set(NowPlayingStylePreset.defaultValues.keys))
    }
}

@MainActor
final class SystemVolumeSliderTests: XCTestCase {
    func testVerticalSwipeDoesNotChangeNativeVolumeOrLeakIntoNextDrag() {
        let view = VolumeView(frame: CGRect(x: 0, y: 0, width: 300, height: 24))
        let slider = view.installSlider(value: 0.65)
        let coordinator = SystemVolumeSlider.Coordinator()
        defer { coordinator.detach() }
        coordinator.configure(in: view, styleKey: key())
        view.layoutIfNeeded()
        XCTAssertTrue(view.hitTest(CGPoint(x: 150, y: 12), with: nil) === view.touchView)

        view.touchView.beginTracking(at: CGPoint(x: 150, y: 300))
        view.touchView.continueTracking(at: CGPoint(x: 153, y: 330))
        view.touchView.continueTracking(at: CGPoint(x: 0, y: 400))
        view.touchView.endTracking(cancelled: false)
        XCTAssertEqual(slider.value, 0.65, accuracy: 0.001)
        XCTAssertFalse(view.trackView.isActive)

        view.touchView.beginTracking(at: CGPoint(x: 10, y: 300))
        view.touchView.continueTracking(at: CGPoint(x: 30, y: 301))
        XCTAssertGreaterThan(slider.value, 0.65)
        XCTAssertLessThan(slider.value, 0.8)
        view.touchView.endTracking(cancelled: true)
        XCTAssertFalse(view.trackView.isActive)
    }

    func testTapAndCancelledTouchDoNotSetVolumeAtTouchLocation() {
        let view = VolumeView(frame: CGRect(x: 0, y: 0, width: 300, height: 24))
        let slider = view.installSlider(value: 0.7)
        let coordinator = SystemVolumeSlider.Coordinator()
        defer { coordinator.detach() }
        coordinator.configure(in: view, styleKey: key())
        for cancelled in [false, true] {
            view.touchView.beginTracking(at: .zero)
            view.touchView.endTracking(cancelled: cancelled)
            XCTAssertEqual(slider.value, 0.7, accuracy: 0.001)
            XCTAssertFalse(view.trackView.isActive)
        }
    }

    private final class VolumeView: PlayerSystemVolumeView {
        var testSlider: UISlider?
        override var volumeSlider: UISlider? { testSlider }

        func installSlider(value: Float = 0.25) -> UISlider {
            testSlider?.removeFromSuperview()
            let slider = UISlider(frame: bounds)
            slider.value = value
            let thumb = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { _ in }
            slider.setThumbImage(thumb, for: .normal)
            slider.setThumbImage(thumb, for: .highlighted)
            addSubview(slider)
            testSlider = slider
            setNeedsLayout()
            return slider
        }
    }

    private func key(
        style: PlayerVolumeTrackStyle = .matching(.standard), reduceMotion: Bool = true
    ) -> SystemVolumeSlider.StyleKey {
        SystemVolumeSlider.StyleKey(
            isLight: false, usesIncreasedContrast: false, trackStyle: style,
            fillTint: .white, fillGradient: [], reduceMotion: reduceMotion
        )
    }

    func testRealSystemVolumeViewKeepsItsNativeSliderAndTransparentImages() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let originalWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let controller = UIViewController()
        window.rootViewController = controller
        let view = PlayerSystemVolumeView(frame: CGRect(x: 24, y: 200, width: 300, height: 24))
        view.showsVolumeSlider = true
        controller.view.addSubview(view)
        let coordinator = SystemVolumeSlider.Coordinator()
        defer {
            coordinator.detach()
            window.isHidden = true
            originalWindow?.makeKeyAndVisible()
        }
        coordinator.configure(in: view, styleKey: key())
        window.makeKeyAndVisible()
        for _ in 0..<30 {
            view.setNeedsLayout()
            view.layoutIfNeeded()
            if view.volumeSlider != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }

        #if targetEnvironment(simulator)
        try XCTSkipIf(view.volumeSlider == nil, "iOS 模拟器不提供真实系统音量滑块；保留真机回归用例。")
        #endif
        let slider = try XCTUnwrap(view.volumeSlider,
            "window=\(window.bounds), view=\(view.frame), showsVolumeSlider=\(view.showsVolumeSlider), children=\(view.subviews.map { String(describing: type(of: $0)) })")
        XCTAssertTrue(coordinator.slider === slider)
        XCTAssertTrue(slider.isUserInteractionEnabled)
        XCTAssertFalse(view.trackView.isUserInteractionEnabled)
        XCTAssertFalse(view.trackView.isHidden)
        XCTAssertGreaterThan(view.trackView.bounds.height, view.bounds.height)
        for state: UIControl.State in [.normal, .highlighted, .disabled] {
            let track = try XCTUnwrap(view.maximumVolumeSliderImage(for: state))
            XCTAssertTrue(try pixels(of: track).allSatisfy { $0 == 0 })
        }
    }

    func testSliderCreatedAfterInitialConfigurationIsStyledOnLayout() throws {
        let view = VolumeView(frame: CGRect(x: 0, y: 0, width: 300, height: 24))
        let coordinator = SystemVolumeSlider.Coordinator()
        defer { coordinator.detach() }
        coordinator.configure(in: view, styleKey: key())
        XCTAssertNil(coordinator.slider)
        XCTAssertTrue(view.trackView.isHidden)

        let slider = view.installSlider()
        view.layoutIfNeeded()

        XCTAssertTrue(coordinator.slider === slider)
        XCTAssertFalse(view.trackView.isHidden)
        for state: UIControl.State in [.normal, .highlighted, .disabled] {
            XCTAssertNotNil(view.minimumVolumeSliderImage(for: state))
            XCTAssertNotNil(view.maximumVolumeSliderImage(for: state))
            XCTAssertNotNil(view.volumeThumbImage(for: state))
        }
        XCTAssertTrue(try pixels(of: render(view.trackView)).contains { $0 > 0 })
    }

    func testReplacingSliderMovesInteractionToTheNewControlWithoutAStyleChange() {
        let view = VolumeView(frame: CGRect(x: 0, y: 0, width: 300, height: 24))
        let oldSlider = view.installSlider()
        let coordinator = SystemVolumeSlider.Coordinator()
        defer { coordinator.detach() }
        coordinator.configure(in: view, styleKey: key())
        view.layoutIfNeeded()

        let replacement = view.installSlider(value: 0.7)
        view.layoutIfNeeded()
        XCTAssertTrue(coordinator.slider === replacement)
        oldSlider.sendActions(for: .touchDown)
        XCTAssertFalse(view.trackView.isActive)
        replacement.sendActions(for: .touchDown)
        XCTAssertTrue(view.trackView.isActive)
        replacement.sendActions(for: .touchCancel)
        XCTAssertFalse(view.trackView.isActive)
    }

    func testEmptyTrackSurvivesNativeTrackResetAndPressReleaseCycles() throws {
        let view = VolumeView(frame: CGRect(x: 0, y: 0, width: 300, height: 24))
        let slider = view.installSlider()
        let coordinator = SystemVolumeSlider.Coordinator()
        defer { coordinator.detach() }
        coordinator.configure(in: view, styleKey: key())
        view.layoutIfNeeded()
        let nativeTrack = slider.trackRect(forBounds: slider.bounds)
        let maximum = slider.thumbRect(forBounds: slider.bounds, trackRect: nativeTrack, value: 1)
        let sampleX = Int(maximum.midX - 30)
        let sampleY = Int(view.bounds.midY)

        for _ in 0..<3 {
            slider.setMaximumTrackImage(nil, for: .normal)
            slider.setMaximumTrackImage(nil, for: .highlighted)
            slider.maximumTrackTintColor = .clear
            for event: UIControl.Event in [.touchDown, .touchUpInside, .touchDown, .touchCancel] {
                slider.sendActions(for: event)
                let image = render(view.trackView)
                let bytes = try pixels(of: image)
                XCTAssertGreaterThan(bytes[(sampleY * 300 + sampleX) * 4 + 3], 30)
            }
        }
    }

    func testVolumeCapsulesMatchProgressRenderingAtZeroLowMiddleAndFullValues() throws {
        let view = VolumeView(frame: CGRect(x: 0, y: 0, width: 300, height: 24))
        let slider = view.installSlider()
        let coordinator = SystemVolumeSlider.Coordinator()
        defer { coordinator.detach() }
        var style = PlayerVolumeTrackStyle.matching(.standard)
        style.trackColor = .blue.opacity(0.3)
        coordinator.configure(in: view, styleKey: key(style: style))
        view.layoutIfNeeded()
        let nativeTrack = slider.trackRect(forBounds: slider.bounds)
        let minimum = slider.thumbRect(forBounds: slider.bounds, trackRect: nativeTrack, value: 0)
        let maximum = slider.thumbRect(forBounds: slider.bounds, trackRect: nativeTrack, value: 1)
        let width = maximum.midX - minimum.midX

        for reduceMotion in [false, true] {
            coordinator.configure(in: view, styleKey: key(style: style, reduceMotion: reduceMotion))
            for scale: CGFloat in [1, 3] {
                for active in [false, true] {
                    slider.sendActions(for: active ? .touchDown : .touchCancel)
                    let height = style.height(isActive: active, reduceMotion: reduceMotion)
                    for fraction: Float in [0, 0.01, 0.5, 1] {
                        slider.value = fraction
                        coordinator.synchronizeSlider()
                        let actual = render(view.trackView, scale: scale)
                        let reference = ImageRenderer(content:
                            ZStack(alignment: .topLeading) {
                                Capsule().fill(Color.blue.opacity(0.3))
                                    .frame(width: width, height: height)
                                Capsule().fill(Color.white)
                                    .frame(width: width * CGFloat(fraction), height: height)
                            }
                            .offset(x: minimum.midX, y: view.bounds.midY - height / 2)
                            .frame(width: 300, height: 24, alignment: .topLeading)
                        )
                        reference.scale = scale
                        let expected = try XCTUnwrap(reference.uiImage)
                        let actualPixels = try pixels(of: actual)
                        let expectedPixels = try pixels(of: expected)
                        XCTAssertEqual(actualPixels.count, expectedPixels.count)
                        let totalDifference = zip(actualPixels, expectedPixels).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                        let paintedPixels = stride(from: 3, to: expectedPixels.count, by: 4).filter { expectedPixels[$0] > 0 }.count
                        XCTAssertLessThan(Double(totalDifference) / Double(max(1, paintedPixels * 4)), 3,
                                          "scale=\(scale), reduceMotion=\(reduceMotion), active=\(active), volume=\(fraction)")
                        if fraction == 0.5, scale == 3, !reduceMotion {
                            for (name, image) in [("volume", actual), ("progress-reference", expected)] {
                                let attachment = XCTAttachment(image: image)
                                attachment.name = "\(name)-capsule-\(active ? "pressed" : "resting")"
                                attachment.lifetime = .keepAlways
                                add(attachment)
                            }
                        }
                    }
                }
            }
        }
    }

    func testAllStylesKeepTheirEmptyTrackWhenResizedAndReturnFromCancelledDrag() throws {
        let view = VolumeView(frame: CGRect(x: 0, y: 0, width: 300, height: 24))
        let slider = view.installSlider(value: 0.2)
        let coordinator = SystemVolumeSlider.Coordinator()
        defer { coordinator.detach() }
        let styles: [PlayerVolumeTrackStyle] = [
            .system, .matching(.standard), .matching(.forProgressStyle(.dot, glows: true)),
            .matching(.forProgressStyle(.wave, glows: true))
        ]
        for style in styles {
            coordinator.configure(in: view, styleKey: key(style: style))
            for width: CGFloat in [180, 420] {
                view.frame.size.width = width
                slider.frame = view.bounds
                view.setNeedsLayout()
                view.layoutIfNeeded()
                slider.sendActions(for: .touchDown)
                slider.sendActions(for: .touchCancel)
                XCTAssertFalse(view.trackView.isActive)
                let rect = slider.trackRect(forBounds: slider.bounds)
                let end = slider.thumbRect(forBounds: slider.bounds, trackRect: rect, value: 1)
                let bytes = try pixels(of: render(view.trackView))
                XCTAssertGreaterThan(bytes[(Int(view.bounds.midY) * Int(width) + Int(end.midX - 30)) * 4 + 3], 30)
            }
        }
    }

    func testTrackAndKnobStayCenteredWhenNativeSliderLayoutChanges() throws {
        let view = VolumeView(frame: CGRect(x: 0, y: 0, width: 300, height: 24))
        let slider = view.installSlider(value: 0.5)
        let coordinator = SystemVolumeSlider.Coordinator()
        defer { coordinator.detach() }
        coordinator.configure(in: view, styleKey: key(style: .system))
        view.layoutIfNeeded()

        for width: CGFloat in [180, 300, 420] {
            view.frame.size.width = width
            for nativeFrame in [
                CGRect(x: 0, y: -6, width: width, height: 31),
                CGRect(x: 0, y: 3, width: width, height: 24)
            ] {
                slider.frame = nativeFrame
                view.setNeedsLayout()
                view.layoutIfNeeded()
                for event: UIControl.Event in [.touchDown, .touchUpInside, .touchCancel] {
                    slider.sendActions(for: event)
                    let bytes = try pixels(of: render(view.trackView))
                    let paintedRows = (0..<24).filter { y in
                        (0..<Int(width)).contains { x in bytes[(y * Int(width) + x) * 4 + 3] > 30 }
                    }
                    let top = try XCTUnwrap(paintedRows.first)
                    let bottom = try XCTUnwrap(paintedRows.last)
                    XCTAssertEqual(CGFloat(top + bottom + 1) / 2, view.bounds.midY, accuracy: 0.5)
                    XCTAssertEqual(slider.frame, nativeFrame)
                    XCTAssertEqual(slider.value, 0.5)
                }
            }
        }
    }

    private func render(_ view: UIView, scale: CGFloat = 1) -> UIImage {
        view.contentScaleFactor = scale
        view.layer.displayIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let size = view.superview?.bounds.size ?? view.bounds.size
        return UIGraphicsImageRenderer(size: size, format: format).image {
            $0.cgContext.translateBy(x: view.frame.minX, y: view.frame.minY)
            view.layer.render(in: $0.cgContext)
        }
    }

    private func pixels(of image: UIImage) throws -> [UInt8] {
        let image = try XCTUnwrap(image.cgImage)
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return bytes
    }
}

@MainActor
final class PlayerTypographyAndTrackTests: XCTestCase {
    func testUnsetAndUnknownPreferencesPreserveTheExistingAppearance() {
        for rawValue in ["", "future-setting"] {
            let weight = PlayerLyricsWeight.resolved(rawValue)
            XCTAssertEqual(weight.resolve(.regular), .regular)
            XCTAssertEqual(weight.resolve(.semibold), .semibold)
            XCTAssertEqual(weight.resolve(.bold), .bold)
            XCTAssertEqual(ProgressSlider.TrackStyle.standard.applyingThickness(.resolved(rawValue)), .standard)
            XCTAssertEqual(PlayerVolumeTrackStyle.system.applyingThickness(.resolved(rawValue)), .system)
        }
    }

    func testLyricsWeightOverridesBothCurrentAndCompanionLinesAndInvalidatesMeasurement() {
        let original = LyricsTypeface.system
        var bold = original
        bold.weightSelection = .bold
        XCTAssertEqual(bold.font(size: 26, weight: .semibold), Font.system(size: 26, weight: .bold))
        XCTAssertEqual(bold.font(size: 16, weight: .medium), Font.system(size: 16, weight: .bold))
        XCTAssertNotEqual(LyricsFlowMeasurementKey(typeface: original), LyricsFlowMeasurementKey(typeface: bold))
        bold.family = .builtin(.pingFang)
        XCTAssertEqual(bold.font(size: 26), PlayerTextFont.builtin(.pingFang).font(size: 26, weight: .bold))
        bold.isAvailable = false
        XCTAssertEqual(bold.font(size: 26), Font.system(size: 26, weight: .bold))
    }

    func testLanguageFontsPreserveDefaultAndInvalidateWordLayout() {
        let original = LyricsTypeface(family: .builtin(.rounded))
        var multilingual = original
        multilingual.languageFonts = [.chinese: .builtin(.kaiti), .latin: .builtin(.georgia)]
        XCTAssertEqual(multilingual.resolved(for: .chinese).family, .builtin(.kaiti))
        XCTAssertEqual(multilingual.resolved(for: .latin).family, .builtin(.georgia))
        XCTAssertEqual(multilingual.resolved(for: .japanese).family, original.family)
        XCTAssertEqual(multilingual.resolved(for: nil).family, original.family)
        XCTAssertNotEqual(LyricsFlowMeasurementKey(typeface: original), LyricsFlowMeasurementKey(typeface: multilingual))
        let available = multilingual
        // 这台设备上画不出来的单独字体不进 languageFonts:这种文字跟默认字体走,不退回系统字体。
        multilingual.languageFonts[.chinese] = nil
        XCTAssertEqual(multilingual.resolved(for: .chinese).font(size: 26), original.font(size: 26))
        XCTAssertNotEqual(multilingual.resolved(for: .chinese).font(size: 26), Font.system(size: 26, weight: .regular))
        XCTAssertEqual(multilingual.resolved(for: .latin).font(size: 26), PlayerTextFont.builtin(.georgia).font(size: 26))
        XCTAssertNotEqual(LyricsFlowMeasurementKey(typeface: available), LyricsFlowMeasurementKey(typeface: multilingual))
    }

    func testEveryTrackStyleStillGrowsOnPressAndRetainsItsKnobAndHitTarget() {
        for appearance in NowPlayingProgressStyle.allCases {
            let base = ProgressSlider.TrackStyle.forProgressStyle(appearance)
            for thickness in PlayerTrackThickness.allCases {
                let track = base.applyingThickness(thickness)
                XCTAssertGreaterThan(track.restingHeight, 0)
                XCTAssertGreaterThan(track.draggingHeight, track.restingHeight)
                XCTAssertEqual(track.knobDiameter, base.knobDiameter)
                XCTAssertLessThan(track.draggingHeight, CGFloat(NowPlayingInteractionPolicy.minimumScrubHitTargetSize))
                let volume = PlayerVolumeTrackStyle.matching(base).applyingThickness(thickness)
                for reduceMotion in [false, true] {
                    XCTAssertGreaterThan(volume.height(isActive: true, reduceMotion: reduceMotion), volume.height(isActive: false, reduceMotion: reduceMotion))
                }
            }
        }
    }

    func testNewPreferencesJoinTheExistingInterfaceSyncSet() {
        for key in [PlayerAppearancePreferences.lyricsWeightKey,
                    LyricsFontLanguage.preferencesKey,
                    PlayerAppearancePreferences.progressThicknessKey,
                    PlayerAppearancePreferences.volumeThicknessKey] {
            XCTAssertTrue(InterfaceLayoutSync.keys.contains(key))
        }
    }

    func testSavedPreferencesChangeTheRenderedLyricsAndBothTracks() throws {
        let suite = "PlayerTypographyAndTrackTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let before = try renderSample(defaults: defaults)
        for (key, value) in [
            (PlayerAppearancePreferences.lyricsWeightKey, PlayerLyricsWeight.bold.rawValue),
            (PlayerAppearancePreferences.progressThicknessKey, PlayerTrackThickness.extraThick.rawValue),
            (PlayerAppearancePreferences.volumeThicknessKey, PlayerTrackThickness.thin.rawValue)
        ] {
            defaults.set(value, forKey: key)
            let changed = try renderSample(defaults: defaults)
            XCTAssertNotEqual(before.pngData(), changed.pngData(), "Saved preference did not affect rendering: \(key)")
            defaults.removeObject(forKey: key)
        }
        defaults.set(PlayerLyricsWeight.bold.rawValue, forKey: PlayerAppearancePreferences.lyricsWeightKey)
        defaults.set(PlayerTrackThickness.extraThick.rawValue, forKey: PlayerAppearancePreferences.progressThicknessKey)
        defaults.set(PlayerTrackThickness.thin.rawValue, forKey: PlayerAppearancePreferences.volumeThicknessKey)
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(reopened.string(forKey: PlayerAppearancePreferences.lyricsWeightKey), "bold")
        let after = try renderSample(defaults: reopened)
        XCTAssertEqual(before.size, after.size)
        XCTAssertNotEqual(before.pngData(), after.pngData())
        for (name, image) in [("default-appearance", before), ("bold-thick-progress-thin-volume", after)] {
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func renderSample(defaults: UserDefaults) throws -> UIImage {
        struct Sample: View {
            @Environment(\.lyricsTypeface) var typeface
            var body: some View {
                VStack(alignment: .leading, spacing: 20) {
                    Text("穿过人海，与你相遇")
                        .font(typeface.font(size: 26, weight: .semibold))
                    Text("A song for every moment")
                        .font(typeface.font(size: 18, weight: .medium))
                    ProgressSlider(value: 80, total: 200, fillTint: .blue, onSeek: { _ in })
                    VolumeSlider(value: .constant(0.62), fillTint: .blue)
                }
                .padding(24)
                .frame(width: 390, height: 250)
                .background(.white)
                .foregroundStyle(.black)
            }
        }
        let view = Sample()
            .modifier(LyricsTypefaceProvider())
            .defaultAppStorage(defaults)
            .environment(ThemeService())
            .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        return try XCTUnwrap(renderer.uiImage)
    }
}

/// 歌词颜色选「封面取色」：当前歌词跟着封面色走，别的行和别的档不受影响。
@MainActor
final class LyricsArtworkTintTests: XCTestCase {
    private let redCover = PlayerLyricsArtworkTint(red: 0.85, green: 0.12, blue: 0.1)

    func testArtworkModeColorsTheCurrentLineWithTheCoverTint() throws {
        let ink = try renderedInk(mode: .artwork) { $0.environment(\.playerLyricsArtworkTint, self.redCover) }
        XCTAssertGreaterThan(ink.red, 0.9)
        XCTAssertGreaterThan(ink.red - ink.green, 0.3, "当前歌词应是封面的红色,实际 \(ink)")
        XCTAssertGreaterThan(ink.red - ink.blue, 0.3, "当前歌词应是封面的红色,实际 \(ink)")
    }

    func testArtworkModeFallsBackToDefaultColorWithoutCoverTint() throws {
        let ink = try renderedInk(mode: .artwork) { $0 }
        assertWhite(ink)
    }

    func testOtherLinesAndOtherModesIgnoreTheCoverTint() throws {
        let inactive = try renderedInk(mode: .artwork, isActive: false) {
            $0.environment(\.playerLyricsArtworkTint, self.redCover)
        }
        assertWhite(inactive)
        let defaultMode = try renderedInk(mode: .defaultColor) {
            $0.environment(\.playerLyricsArtworkTint, self.redCover)
        }
        assertWhite(defaultMode)
    }

    /// App 根视图上主题服务在提供者里面才注入(`.environment(themeService)` 先挂)。
    /// 提供者要直接拿到主题服务,不能从环境里读,否则读成空、歌词一直是默认颜色。
    func testProviderReachesThemeServiceInjectedInsideIt() throws {
        let theme = ThemeService()
        theme.debugSetLyricsArtworkTint(redCover)
        let ink = try renderedInk(mode: .artwork) {
            $0.environment(theme).modifier(PlayerLyricsArtworkTintProvider(theme: theme))
        }
        XCTAssertGreaterThan(ink.red - ink.green, 0.3, "提供者没把封面色交给歌词,实际 \(ink)")
    }

    func testCoverTintStaysReadableOnLightAndDarkBackdrops() throws {
        let onDark = try XCTUnwrap(redCover.lyricColor(onDarkBackdrop: true))
        let onLight = try XCTUnwrap(redCover.lyricColor(onDarkBackdrop: false))
        let dark = try XCTUnwrap(PlayerLyricsArtworkTint(onDark))
        let light = try XCTUnwrap(PlayerLyricsArtworkTint(onLight))
        let black = ThemeAccentContrastPolicy.RGB.black
        let white = ThemeAccentContrastPolicy.RGB.white
        XCTAssertGreaterThan(ThemeAccentContrastPolicy.contrastRatio(rgb(dark), black), 7)
        XCTAssertGreaterThan(ThemeAccentContrastPolicy.contrastRatio(rgb(light), white), 4.5)
        // 灰色封面没有可跟的颜色。
        XCTAssertNil(PlayerLyricsArtworkTint(red: 0.5, green: 0.5, blue: 0.5).lyricColor(onDarkBackdrop: true))
        // 电视的调色板记的是十六进制色值。
        XCTAssertEqual(PlayerLyricsArtworkTint(hex: "#FF0000"), PlayerLyricsArtworkTint(red: 1, green: 0, blue: 0))
        XCTAssertNil(PlayerLyricsArtworkTint(hex: nil))
        XCTAssertNil(PlayerLyricsArtworkTint(hex: "not-a-color"))
    }

    func testStoredModeReadsTheSyncedPreference() throws {
        let suite = "LyricsArtworkTintTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(PlayerLyricsColorMode.stored(in: defaults), .defaultColor)
        defaults.set("artwork", forKey: PlayerAppearancePreferences.lyricsColorModeKey)
        XCTAssertEqual(PlayerLyricsColorMode.stored(in: defaults), .artwork)
        defaults.set("unknown", forKey: PlayerAppearancePreferences.lyricsColorModeKey)
        XCTAssertEqual(PlayerLyricsColorMode.stored(in: defaults), .defaultColor)
    }

    private struct Ink: CustomStringConvertible {
        let red: Double
        let green: Double
        let blue: Double
        var description: String { String(format: "(%.2f, %.2f, %.2f)", red, green, blue) }
    }

    private func rgb(_ tint: PlayerLyricsArtworkTint) -> ThemeAccentContrastPolicy.RGB {
        ThemeAccentContrastPolicy.RGB(red: tint.red, green: tint.green, blue: tint.blue)
    }

    private func assertWhite(_ ink: Ink, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThan(min(ink.red, ink.green, ink.blue), 0.9, "应是默认的白色,实际 \(ink)", file: file, line: line)
    }

    /// 黑底上画一行默认白色的当前歌词,取字心(最亮那些像素)的平均色。
    private func renderedInk<Wrapped: View>(
        mode: PlayerLyricsColorMode,
        isActive: Bool = true,
        wrap: (AnyView) -> Wrapped
    ) throws -> Ink {
        let suite = "LyricsArtworkTintTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(mode.rawValue, forKey: PlayerAppearancePreferences.lyricsColorModeKey)
        let line = AnyView(
            Text(verbatim: "\u{25A0}\u{25A0}\u{25A0}")
                .font(.system(size: 80, weight: .heavy))
                .currentLyricColor(.white, isActive: isActive)
        )
        let view = wrap(line)
            .padding(12)
            .background(.black)
            .defaultAppStorage(defaults)
            .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.uiImage?.cgImage)
        let bytesPerRow = image.width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * image.height)
        let sRGB = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: bytesPerRow, space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        var samples: [(Double, Double, Double)] = []
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            let r = Double(bytes[offset]) / 255, g = Double(bytes[offset + 1]) / 255, b = Double(bytes[offset + 2]) / 255
            if max(r, g, b) > 0.85 { samples.append((r, g, b)) }
        }
        XCTAssertGreaterThan(samples.count, 200, "没画出歌词")
        let count = Double(max(samples.count, 1))
        return Ink(
            red: samples.reduce(0) { $0 + $1.0 } / count,
            green: samples.reduce(0) { $0 + $1.1 } / count,
            blue: samples.reduce(0) { $0 + $1.2 } / count
        )
    }
}
