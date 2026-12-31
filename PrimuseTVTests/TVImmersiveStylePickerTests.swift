#if os(tvOS)
import Foundation
import PrimuseKit
import SwiftUI
import UIKit
import Vision
import XCTest
@testable import PrimuseTV

/// 沉浸风格选择页（展示窗版式）：预览窗什么时候换、各块摆在哪、底下那排怎么排、设置栏里出现哪几颗、合成频谱按什么节奏发。
@MainActor
final class TVImmersiveStylePickerTests: XCTestCase {
    func testEmbeddedDiscArtworkCanStayLevelWhileVinylPlays() async throws {
        let suite = "VinylFace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: ImmersiveVinylStereoPreferences.stereoStorageKey)
        defaults.set(false, forKey: VinylPressingStyle.turntableCoverRotatesKey)
        defaults.set(VinylPressingStyle.pictureDisc.rawValue, forKey: VinylPressingStyle.storageKey)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 400)).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 400, height: 400))
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 184, width: 400, height: 32))
        }
        let face = ImmersiveDiscFace(songID: "a", image: try XCTUnwrap(image.cgImage))
        let track = ImmersiveStageTrack(title: "A", artist: "B", album: "C", format: "FLAC",
                                        isPlaying: true, progress: 0.2, songID: "a")
        let deck = ImmersiveStereoTurntableView(track: track, palette: .fallback, diameter: 500,
                                               discStyle: .vinyl, discFace: face, isSpinning: true,
                                               reduceMotion: false) { _ in Color.white }
        window.rootViewController = UIHostingController(rootView: deck.defaultAppStorage(defaults))
        window.makeKeyAndVisible()
        // 盘面图横条在圆标外。先验证同曲默认忽略，再打开盘面图，最后关闭并回到封面。
        let sample = CGRect(x: window.bounds.midX - 184, y: window.bounds.midY - 6, width: 28, height: 12)
        let outsideStripe = sample.offsetBy(dx: 0, dy: -46)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertGreaterThan(brightPixelCount(in: window, rect: outsideStripe), 250)
        defaults.set(true, forKey: VinylPressingStyle.prefersDiscFaceKey)
        for _ in 0..<30 where brightPixelCount(in: window, rect: outsideStripe) > 80 {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertLessThan(brightPixelCount(in: window, rect: outsideStripe), 80)
        XCTAssertGreaterThan(brightPixelCount(in: window, rect: sample), 250)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertGreaterThan(brightPixelCount(in: window, rect: sample), 250)
        defaults.set(true, forKey: VinylPressingStyle.turntableCoverRotatesKey)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertLessThan(brightPixelCount(in: window, rect: sample), 80)
        defaults.set(false, forKey: VinylPressingStyle.turntableCoverRotatesKey)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertGreaterThan(brightPixelCount(in: window, rect: sample), 250)
        defaults.set(false, forKey: VinylPressingStyle.prefersDiscFaceKey)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertGreaterThan(brightPixelCount(in: window, rect: outsideStripe), 250)

        defaults.set(VinylPressingStyle.classicBlack.rawValue, forKey: VinylPressingStyle.storageKey)
        defaults.set(true, forKey: VinylPressingStyle.prefersDiscFaceKey)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertLessThan(brightPixelCount(in: window, rect: sample), 80)
        XCTAssertGreaterThan(brightPixelCount(in: window, rect: sample.offsetBy(dx: 100, dy: 0)), 250)
    }

    #if targetEnvironment(simulator)
    func testVinylPanelSwitchKeepsArtworkUprightAndPersistsAcrossReopening() async throws {
        typealias AXSetter = @convention(c) (Bool) -> Void
        let library = try XCTUnwrap(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
        defer { dlclose(library) }
        let symbols = ["_AXSSetAutomationEnabled", "_AXSApplicationAccessibilitySetEnabled"]
        let setters = try symbols.map { name in
            unsafeBitCast(try XCTUnwrap(dlsym(library, name)), to: AXSetter.self)
        }
        setters.forEach { $0(true) }
        defer { setters.forEach { $0(false) } }

        let suite = "VinylPanel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: ImmersiveVinylStereoPreferences.stereoStorageKey)
        defaults.set(VinylPressingStyle.splatter.rawValue, forKey: VinylPressingStyle.storageKey)
        let key = VinylPressingStyle.turntableCoverRotatesKey
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        let marker = UILabel()
        marker.text = "A"
        marker.textAlignment = .center
        marker.font = .boldSystemFont(ofSize: 88)
        marker.textColor = .white
        marker.backgroundColor = .systemIndigo
        var platter: ImmersiveVinylRotation?
        func content(_ style: ImmersiveDiscStyle, playing: Bool = true, reduceMotion: Bool = false) -> some View {
            let track = ImmersiveStageTrack(title: "A", artist: "B", album: "C", format: "FLAC",
                                            isPlaying: playing, progress: 0.2, songID: "a")
            return HStack {
                ImmersiveStereoTurntableView(track: track, palette: .fallback, diameter: 500, discStyle: style,
                                              isSpinning: playing, reduceMotion: reduceMotion) { _ in
                    ArtworkMarker(view: marker) { platter = $0 }
                }
                TVImmersiveDiscPanel(discStyle: .constant(style), discPosition: .init(defaults: defaults)) {}
            }
            .background(Color.black.ignoresSafeArea())
            .defaultAppStorage(defaults)
        }
        func labelAngle() throws -> CGFloat {
            let layer = try XCTUnwrap(marker.layer.presentation())
            let origin = layer.convert(CGPoint.zero, to: nil)
            let right = layer.convert(CGPoint(x: 100, y: 0), to: nil)
            return atan2(right.y - origin.y, right.x - origin.x)
        }
        func assertAligned(file: StaticString = #filePath, line: UInt = #line) throws {
            let angle = try XCTUnwrap(platter).radians
            let delta = try labelAngle() - angle
            XCTAssertEqual(atan2(sin(delta), cos(delta)), 0, accuracy: 0.035, file: file, line: line)
        }

        let host = UIHostingController(rootView: content(.vinyl))
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(650))
        let discToggleID = "immersiveVinylPrefersDiscFaceToggle"
        XCTAssertNil(panelSwitch(in: window, id: discToggleID))
        let toggle = try XCTUnwrap(panelSwitch(in: window))
        XCTAssertEqual(toggle.accessibilityLabel, String(localized: "vinyl_cover_rotates"))
        XCTAssertEqual(toggle.accessibilityValue, PMString("ext.tv.sources.status.enabled"))
        let initial = try labelAngle()
        try assertAligned()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertGreaterThan(try labelAngle() - initial, 0.04)
        try assertAligned()
        XCTAssertTrue(toggle.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, false)
        XCTAssertEqual(try labelAngle(), 0, accuracy: 0.001)
        try await Task.sleep(for: .milliseconds(850))
        XCTAssertEqual(try labelAngle(), 0, accuracy: 0.001)
        XCTAssertGreaterThan(try XCTUnwrap(platter).radians, initial + 0.15)

        defaults.set(VinylPressingStyle.automatic.rawValue, forKey: VinylPressingStyle.storageKey)
        try await Task.sleep(for: .milliseconds(350))
        let preferDisc = try XCTUnwrap(panelSwitch(in: window, id: discToggleID))
        XCTAssertEqual(preferDisc.accessibilityValue, PMString("ext.tv.sources.status.disabled"))
        XCTAssertTrue(preferDisc.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(defaults.bool(forKey: VinylPressingStyle.prefersDiscFaceKey))
        host.rootView = content(.compactDisc)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertNil(panelSwitch(in: window))
        XCTAssertNil(panelSwitch(in: window, id: discToggleID))
        defaults.set(VinylPressingStyle.pictureDisc.rawValue, forKey: VinylPressingStyle.storageKey)
        host.rootView = content(.vinyl)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(panelSwitch(in: window, id: discToggleID)?.accessibilityValue, PMString("ext.tv.sources.status.enabled"))
        let reopened = try XCTUnwrap(panelSwitch(in: window))
        XCTAssertEqual(reopened.accessibilityValue, PMString("ext.tv.sources.status.disabled"))
        XCTAssertEqual(try labelAngle(), 0, accuracy: 0.001)
        XCTAssertTrue(reopened.accessibilityActivate())
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, true)
        XCTAssertGreaterThan(try labelAngle(), 0.04)
        try assertAligned()
        defaults.set(VinylPressingStyle.classicBlack.rawValue, forKey: VinylPressingStyle.storageKey)
        try await Task.sleep(for: .milliseconds(350))
        try assertAligned()
        let beforePause = try labelAngle()
        host.rootView = content(.vinyl, playing: false)
        try await Task.sleep(for: .milliseconds(200))
        try assertAligned()
        try await Task.sleep(for: .seconds(TurntableChoreographyPolicy.spinDownDuration))
        let paused = try labelAngle()
        XCTAssertGreaterThan(paused, beforePause + 0.02)
        try assertAligned()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(try labelAngle(), paused, accuracy: 0.001)
        host.rootView = content(.vinyl)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertGreaterThan(try labelAngle() - paused, 0.04)
        try assertAligned()
        host.rootView = content(.vinyl, reduceMotion: true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(try labelAngle(), 0, accuracy: 0.001)

        defaults.set(true, forKey: ImmersiveVinylStereoPreferences.stereoStorageKey)
        host.rootView = content(.vinyl)
        try await Task.sleep(for: .milliseconds(750))
        let tilted = try labelAngle()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertGreaterThan(try labelAngle() - tilted, 0.05)
        XCTAssertTrue(try XCTUnwrap(panelSwitch(in: window)).accessibilityActivate())
        try await Task.sleep(for: .milliseconds(400))
        let fixed = try labelAngle()
        try await Task.sleep(for: .milliseconds(600))
        // 立体舞台本身有轻微的透视摆动。
        XCTAssertEqual(try labelAngle(), fixed, accuracy: 0.04)
        XCTAssertEqual(try labelAngle(), 0, accuracy: 0.08)
    }

    private struct ArtworkMarker: UIViewRepresentable {
        let view: UIView
        let onRotation: @MainActor (ImmersiveVinylRotation?) -> Void
        func makeUIView(context: Context) -> UIView { view }
        func updateUIView(_ uiView: UIView, context: Context) {
            onRotation(context.environment.immersiveVinylRotation)
        }
    }

    private func panelSwitch(in root: NSObject, id: String = "playerTurntableCoverRotatesToggle") -> NSObject? {
        var visited = Set<ObjectIdentifier>()
        func find(_ node: NSObject) -> NSObject? {
            guard visited.insert(ObjectIdentifier(node)).inserted else { return nil }
            if node.responds(to: NSSelectorFromString("accessibilityIdentifier")),
               node.value(forKey: "accessibilityIdentifier") as? String == id {
                return node
            }
            let count = node.accessibilityElementCount()
            if (1..<2_000).contains(count) {
                for index in 0..<count {
                    if let child = node.accessibilityElement(at: index) as? NSObject, let hit = find(child) { return hit }
                }
            }
            if let view = node as? UIView {
                for child in view.subviews where !child.isHidden {
                    if let hit = find(child) { return hit }
                }
            }
            return nil
        }
        return find(root)
    }
    #endif

    /// 焦点刚落下不换，停够才换；焦点不在效果上、或者落在正在预览的那一种上，都不换。
    func testPreviewSwitchesOnlyAfterFocusRests() {
        let schedule = TVImmersiveStylePreviewSchedule(previewed: .auroraVeil)
        XCTAssertNil(schedule.delay(toward: nil, now: 100))
        XCTAssertNil(schedule.delay(toward: .auroraVeil, now: 100))
        XCTAssertEqual(schedule.delay(toward: .radialPulse, now: 100), TVImmersiveStylePreviewSchedule.restDelay)
        XCTAssertEqual(TVImmersiveStylePreviewSchedule.restDelay, 0.35, accuracy: 0.0001)
        XCTAssertEqual(schedule.switchCount, 0)
        XCTAssertNil(schedule.lastSwitch)
    }

    /// 换场还没走完时不开始下一次（同一时刻最多新旧两套舞台），走完以后只等焦点停稳；
    /// 换成正在放的那一种不算一次换场。
    func testNextSwitchWaitsForTheRunningTransition() throws {
        var schedule = TVImmersiveStylePreviewSchedule(previewed: .native)
        schedule.commit(.radialPulse, at: 50)
        XCTAssertEqual(schedule.previewed, .radialPulse)
        XCTAssertEqual(schedule.switchCount, 1)
        XCTAssertEqual(schedule.lastSwitch, 50)

        let soon = try XCTUnwrap(schedule.delay(toward: .flyBrain, now: 50.1))
        XCTAssertEqual(soon, TVImmersiveStylePreviewSchedule.minimumSpacing - 0.1, accuracy: 0.0001)
        XCTAssertGreaterThan(soon, TVImmersiveStylePreviewSchedule.restDelay)
        XCTAssertGreaterThan(TVImmersiveStylePreviewSchedule.minimumSpacing, TVImmersiveStylePreviewSchedule.transitionDuration)
        XCTAssertEqual(schedule.delay(toward: .flyBrain, now: 52), TVImmersiveStylePreviewSchedule.restDelay)

        schedule.commit(.radialPulse, at: 53)
        XCTAssertEqual(schedule.switchCount, 1)
        XCTAssertEqual(schedule.lastSwitch, 50)
        schedule.commit(.flyBrain, at: 53)
        XCTAssertEqual(schedule.previewed, .flyBrain)
        XCTAssertEqual(schedule.switchCount, 2)
        XCTAssertEqual(schedule.lastSwitch, 53)
    }

    /// 底下那排按分组的顺序排开全部效果（和手机效果抽屉同一个顺序），原生打头；每组第一张写组名，
    /// 从第二组起每组前面多留一截空。
    func testStripListsEveryEffectInGroupOrder() {
        let entries = TVImmersiveStyleStrip.entries
        XCTAssertEqual(entries.map(\.effect), FullscreenPlayerEffect.groupedCases)
        XCTAssertEqual(Set(entries.map(\.effect)), Set(FullscreenPlayerEffect.allCases))
        XCTAssertEqual(entries.count, FullscreenPlayerEffect.allCases.count)
        XCTAssertEqual(entries.first?.effect, .native)

        let groups = FullscreenEffectCollection.allCases.filter { !$0.effects.isEmpty }
        XCTAssertEqual(entries.filter(\.startsGroup).map(\.collection), groups)
        XCTAssertEqual(entries.filter(\.hasGroupGap).count, groups.count - 1)
        XCTAssertFalse(entries[0].hasGroupGap)
        for collection in groups {
            let members = entries.filter { $0.collection == collection }
            XCTAssertEqual(members.map(\.effect), collection.effects)
            XCTAssertEqual(members.first?.startsGroup, true)
            XCTAssertEqual(members.first?.hasGroupGap, collection != groups.first)
            XCTAssertTrue(members.dropFirst().allSatisfy { !$0.startsGroup && !$0.hasGroupGap })
        }
    }

    /// 右上角那排：动态歌词背景只在背后预览或焦点是动态歌词时出现，排在最左边；轮换范围只在开着自动换效果时
    /// 出现，紧跟在自动换效果后面；「非全屏时也常亮」只在屏幕常亮选了常亮档时出现，排在最后。
    /// 预览原生时歌词换句过渡那颗挂提示。
    func testChipsFollowPreviewFocusRotationAndScreenIdle() {
        XCTAssertEqual(
            TVImmersiveStyleChip.visible(previewed: .radialPulse, focused: nil, rotation: .off, screenIdle: .system),
            [.frameRate, .motionIntensity, .rotation, .lyricsMotion, .screenIdle]
        )
        XCTAssertEqual(
            TVImmersiveStyleChip.visible(
                previewed: .radialPulse, focused: .auroraVeil, rotation: .perSong, screenIdle: .system
            ),
            [.frameRate, .motionIntensity, .rotation, .rotationScope, .lyricsMotion, .screenIdle]
        )
        XCTAssertEqual(
            TVImmersiveStyleChip.visible(previewed: .kineticLyrics, focused: .native, rotation: .off, screenIdle: .always),
            [.kineticScene, .frameRate, .motionIntensity, .rotation, .lyricsMotion, .screenIdle, .screenIdleOutsideImmersive]
        )
        XCTAssertEqual(
            TVImmersiveStyleChip.visible(
                previewed: .native, focused: .kineticLyrics, rotation: .minutes5, screenIdle: .extend15
            ),
            [
                .kineticScene, .frameRate, .motionIntensity, .rotation, .rotationScope, .lyricsMotion,
                .screenIdle, .screenIdleOutsideImmersive,
            ]
        )
        XCTAssertTrue(TVImmersiveStyleChip.showsLyricsMotionNativeNote(previewed: .native))
        XCTAssertFalse(TVImmersiveStyleChip.showsLyricsMotionNativeNote(previewed: .kineticLyrics))
    }

    /// 合成频谱按全屏页给引擎定的节奏算，预览窗里再封顶到每秒 15 次：哪一档、哪一种都不快过它。
    func testSyntheticSpectrumFollowsFrameRatePacing() {
        func interval(_ effect: FullscreenPlayerEffect, _ mode: ImmersiveFrameRateMode) -> TimeInterval {
            TVImmersiveStyleSpectrum.publishInterval(for: effect, frameRate: mode, displayMaximumFramesPerSecond: 60)
        }
        // 预览窗里封顶每秒 15 次:各档都不快过它。
        for mode in ImmersiveFrameRateMode.allCases {
            XCTAssertEqual(interval(.flyBrain, mode), 1.0 / 15, accuracy: 0.0001)
            XCTAssertEqual(interval(.radialPulse, mode), 1.0 / 15, accuracy: 0.0001)
        }
        XCTAssertEqual(TVImmersiveStyleSpectrum.previewMinimumInterval, 1.0 / 15, accuracy: 0.0001)
    }

    /// 发布任务一直发到被取消：两份频谱一样、取值在 0…1 之间、和静止的演示频谱不同。
    func testSyntheticSpectrumPublishesUntilCancelled() async throws {
        let spectrum = TVImmersiveStyleSpectrum()
        XCTAssertEqual(spectrum.levels, ImmersiveDemoStage.baseLevels)
        let task = Task { await spectrum.run(interval: 0.01) }
        try await Task.sleep(for: .milliseconds(150))
        task.cancel()
        await task.value
        XCTAssertEqual(spectrum.levels.count, ImmersiveDemoStage.baseLevels.count)
        XCTAssertEqual(spectrum.levels, spectrum.scheduledLevels)
        XCTAssertNotEqual(spectrum.levels, ImmersiveDemoStage.baseLevels)
        XCTAssertTrue(spectrum.levels.allSatisfy { $0 >= 0 && $0 <= 1 })
    }

    /// 1920×1080 上：预览窗是 16:9、整个在屏幕里，和左边那栏、底下那排都不重叠；那排贴着底边；左边那栏放得下大字。
    func testShowcaseLayoutKeepsWindowClearOfColumnAndStrip() {
        let canvas = CGSize(width: 1920, height: 1080)
        let layout = TVImmersiveStyleShowcaseLayout(canvas: canvas)
        let screen = CGRect(origin: .zero, size: canvas)
        XCTAssertTrue(screen.contains(layout.window))
        XCTAssertEqual(layout.window.width / layout.window.height, 16.0 / 9.0, accuracy: 0.001)
        XCTAssertGreaterThan(layout.window.width, 1100, "The preview window is the hero of the page")
        XCTAssertEqual(layout.window.maxX, canvas.width - TVImmersiveStyleShowcaseLayout.horizontalInset, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(
            layout.window.minY,
            TVImmersiveStyleShowcaseLayout.topInset + TVImmersiveStyleShowcaseLayout.toolbarHeight
        )
        XCTAssertLessThanOrEqual(layout.window.maxY, layout.strip.minY - TVImmersiveStyleShowcaseLayout.windowBottomGap + 0.5)
        XCTAssertLessThanOrEqual(layout.column.maxX, layout.window.minX - TVImmersiveStyleShowcaseLayout.columnGap + 0.5)
        XCTAssertGreaterThanOrEqual(layout.column.width, TVImmersiveStyleShowcaseLayout.minimumColumnWidth)
        XCTAssertFalse(layout.window.intersects(layout.column))
        XCTAssertFalse(layout.window.intersects(layout.strip))
        XCTAssertEqual(layout.strip.maxY, canvas.height - TVImmersiveStyleShowcaseLayout.bottomInset, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(
            layout.strip.height,
            TVImmersiveStyleShowcaseLayout.tileSize.height + TVImmersiveStyleShowcaseLayout.nameLineHeight
        )
        XCTAssertEqual(layout.windowScale, layout.window.width / canvas.width, accuracy: 0.0001)
    }

    /// 整页挂进窗口放一会儿：预览窗里跑着跟声音动的那种（合成频谱在发），舞台自己的字只出现在预览窗里，
    /// 底下那排缩略图不带字；那排贴着底边、只有一行、能横着滚；打开的动画放完以后左边那栏看得见效果名。
    func testPickerHostsLiveWindowAndCleanStrip() async throws {
        try await assertShowcase(selected: .radialPulse)
    }

    /// 选着原生打开：预览窗里是原生全屏的示意，底下那排停在开头（原生、封面驱动那一组），同样不带字。
    func testPickerOpensOnNativeWithCleanStrip() async throws {
        try await assertShowcase(selected: .native)
    }

    private func assertShowcase(selected: FullscreenPlayerEffect) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "TVImmersiveStylePickerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let library = MusicLibrary(storageDirectory: directory)
        let sources = SourcesStore(storageDirectoryURL: directory)
        let session = PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults, sessionStore: session)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: TVFullscreenEffectPicker(
            selectedRawValue: .constant(selected.rawValue),
            lyricsMotionEnabled: .constant(true),
            onDismiss: {}
        )
        .environment(store)
        .defaultAppStorage(defaults))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
            store.engine.stop()
            defaults.removePersistentDomain(forName: defaultsName)
        }
        let layout = TVImmersiveStyleShowcaseLayout(canvas: window.bounds.size)
        // 第一次排版要建预览窗的舞台和几张缩略图，忙的机器上要一两秒，打开的动画放完名字才看得见：轮询着等。
        let titleArea = CGRect(
            x: layout.column.minX,
            y: layout.column.minY + 56,
            width: min(420, layout.column.width),
            height: 56
        )
        var titleIsVisible = false
        for _ in 0..<32 where !titleIsVisible {
            try await Task.sleep(for: .milliseconds(250))
            titleIsVisible = brightPixelCount(in: window, rect: titleArea) > 60
        }
        XCTAssertTrue(titleIsVisible, "The effect name shows in the left column once the page has opened")

        host.view.layoutIfNeeded()
        let strip = try XCTUnwrap(scrollViews(in: host.view).max { $0.contentSize.width < $1.contentSize.width })
        let minimumWidth = CGFloat(FullscreenPlayerEffect.allCases.count) * TVImmersiveStyleShowcaseLayout.tileSize.width
        XCTAssertGreaterThan(strip.contentSize.width, minimumWidth, "Every effect must sit in the bottom strip")
        XCTAssertGreaterThan(strip.contentSize.width, strip.bounds.width, "The strip must scroll sideways")
        // 底部条打开时从下面弹簧升上来，弹簧的尾巴还在走时会差一两点：等它停稳再量。
        var stripFrame = strip.convert(strip.bounds, to: window)
        for _ in 0..<20 where abs(stripFrame.minY - layout.strip.minY) > 2 {
            try await Task.sleep(for: .milliseconds(100))
            host.view.layoutIfNeeded()
            stripFrame = strip.convert(strip.bounds, to: window)
        }
        XCTAssertEqual(stripFrame.minY, layout.strip.minY, accuracy: 2, "The strip sits along the bottom edge")
        XCTAssertLessThan(stripFrame.height, TVImmersiveStyleShowcaseLayout.tileSize.height * 2, "The strip stays a single row")
        XCTAssertFalse(stripFrame.intersects(layout.window), "The strip stays below the preview window")
        XCTAssertTrue(window.bounds.contains(layout.window))

        // 舞台自己画的歌名（没在放歌时是演示的「Primuse」）只认得出在预览窗里：缩略图都不带字。
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let stageTitles = try recognizedText(in: image).filter { $0.string.localizedCaseInsensitiveContains("Primuse") }
        XCTAssertFalse(stageTitles.isEmpty, "The live stage runs inside the preview window")
        for title in stageTitles {
            XCTAssertTrue(
                layout.window.insetBy(dx: -4, dy: -4).contains(title.frame),
                "Stage text must stay inside the preview window, found at \(title.frame)"
            )
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Immersive style picker (\(selected.rawValue))"
        attachment.lifetime = .keepAlways
        add(attachment)
        _ = await library.persistNowAndWait()
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }

    /// 截图里认得出的拉丁文字和它在窗口里的位置（点）。
    private func recognizedText(in image: UIImage) throws -> [(string: String, frame: CGRect)] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        let size = image.size
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let box = observation.boundingBox
            let frame = CGRect(
                x: box.minX * size.width,
                y: (1 - box.maxY) * size.height,
                width: box.width * size.width,
                height: box.height * size.height
            )
            return (candidate.string, frame)
        }
    }

    /// 窗口里这一块有多少近白的像素（效果名是白字，背后那块压暗了）。
    private func brightPixelCount(in window: UIWindow, rect: CGRect) -> Int {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(size: rect.size, format: format).image { _ in
            window.drawHierarchy(
                in: CGRect(origin: CGPoint(x: -rect.minX, y: -rect.minY), size: window.bounds.size),
                afterScreenUpdates: true
            )
        }
        guard let cgImage = image.cgImage else { return 0 }
        let width = cgImage.width
        let height = cgImage.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return 0 }
        return stride(from: 0, to: pixels.count, by: 4).filter { index in
            pixels[index] > 200 && pixels[index + 1] > 200 && pixels[index + 2] > 200
        }.count
    }
}
#endif
