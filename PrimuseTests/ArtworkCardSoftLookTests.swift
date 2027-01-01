import CoreGraphics
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 播放页卡片式封面的柔光 / 经典(`ArtworkCardSoftLook.swift`、`ArtworkCardSoftStage.swift`)。
@MainActor
final class ArtworkCardSoftLookTests: XCTestCase {
    private func solidImage(red: CGFloat, green: CGFloat, blue: CGFloat, side: Int = 64) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        return try XCTUnwrap(context.makeImage())
    }

    private func render<V: View>(_ view: V, size: CGSize) throws -> CGImage {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 1
        return try XCTUnwrap(renderer.cgImage)
    }

    private func rgbaPixels(of image: CGImage) throws -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return pixels
    }

    private func pixel(_ pixels: [UInt8], width: Int, x: Int, y: Int) -> (r: Int, g: Int, b: Int) {
        let offset = (y * width + x) * 4
        return (Int(pixels[offset]), Int(pixels[offset + 1]), Int(pixels[offset + 2]))
    }

    /// 经典样式(`softCard` 为 nil)这一层原样不动:柔光程度传多少都不影响画出来的像素。
    func testClassicFlightIgnoresCardEmphasis() throws {
        let rect = CGRect(x: 60, y: 60, width: 200, height: 200)
        func flight(_ emphasis: CGFloat) -> some View {
            ZStack {
                Color.black
                Color(red: 0.9, green: 0.3, blue: 0.1)
                    .modifier(LyricsArtworkFlight(
                        rect: rect, cornerRadius: 12, shadow: .init(opacity: 0.3, radius: 20, y: 8),
                        bottomFade: 0, trailingFade: 0, renderSize: 512, cardEmphasis: emphasis
                    ))
            }
        }
        let size = CGSize(width: 320, height: 320)
        let resting = try rgbaPixels(of: render(flight(0), size: size))
        let emphasized = try rgbaPixels(of: render(flight(1), size: size))
        XCTAssertEqual(resting, emphasized)
    }

    /// 柔光停在卡片位:卡片下面一截是封面自己的颜色(光晕);静止时边缘没有亮边,也不羽化发白;
    /// 飞到歌词小封面那头(程度 0)光晕收掉,和经典画出来的一样。
    func testSoftCardGlowsInArtworkColorAndHandsBackToClassicAtThumbnail() throws {
        let song = Song(id: "soft-card-\(UUID().uuidString)", title: "Glow", fileFormat: .mp3, filePath: "", sourceID: "test")
        let subject = try XCTUnwrap(ArtworkCardGlowSubject(song: song, coverRevision: 0))
        let glow = try XCTUnwrap(ArtworkCardGlowRenderer.render(from: solidImage(red: 0, green: 0.4, blue: 1)))
        ArtworkCardGlowLoader.store(glow, for: subject)
        let rect = CGRect(x: 100, y: 100, width: 200, height: 200)
        func flight(_ emphasis: CGFloat, soft: Bool) -> some View {
            ZStack {
                Color.black
                Color(red: 0, green: 0.4, blue: 1)
                    .modifier(LyricsArtworkFlight(
                        rect: rect, cornerRadius: 12, shadow: .init(opacity: 0.3, radius: 20, y: 8),
                        bottomFade: 0, trailingFade: 0, renderSize: 512, usesShadowSprite: true,
                        shadowCornerRadius: 30,
                        softCard: soft ? ArtworkCardSoftFlight(subject: subject, motion: .still, isLight: false) : nil,
                        cardEmphasis: emphasis
                    ))
            }
            .environment(\.colorScheme, .dark)
        }
        let size = CGSize(width: 400, height: 400)
        let width = Int(size.width)
        let card = try rgbaPixels(of: render(flight(1, soft: true), size: size))
        let thumbnail = try rgbaPixels(of: render(flight(0, soft: true), size: size))
        let classic = try rgbaPixels(of: render(flight(0, soft: false), size: size))

        // 卡片下沿往下 30 点:柔光那边是蓝色的光,收掉之后和经典一样是底色。
        let below = (x: Int(rect.midX), y: Int(rect.maxY) + 30)
        XCTAssertGreaterThan(pixel(card, width: width, x: below.x, y: below.y).b, 30)
        XCTAssertLessThan(pixel(thumbnail, width: width, x: below.x, y: below.y).b, 8)
        XCTAssertEqual(
            pixel(thumbnail, width: width, x: below.x, y: below.y).b,
            pixel(classic, width: width, x: below.x, y: below.y).b,
            accuracy: 2
        )
        // 上沿、左沿往里一两点:静止时没有白色亮边(红色通道不亮起来),边缘也不透出光晕变浅,和经典一样是封面本色。
        for edge in [(x: Int(rect.midX), y: Int(rect.minY)), (x: Int(rect.midX), y: Int(rect.minY) + 1),
                     (x: Int(rect.minX) + 1, y: Int(rect.midY)), (x: Int(rect.maxX) - 2, y: Int(rect.midY))] {
            let soft = pixel(card, width: width, x: edge.x, y: edge.y)
            let plain = pixel(classic, width: width, x: edge.x, y: edge.y)
            XCTAssertEqual(soft.r, plain.r, accuracy: 6, "\(edge)")
            XCTAssertEqual(soft.g, plain.g, accuracy: 6, "\(edge)")
            XCTAssertEqual(soft.b, plain.b, accuracy: 6, "\(edge)")
        }
        // 卡片正中:羽化、描边都不碰,和经典一样是封面本色。
        let center = (x: Int(rect.midX), y: Int(rect.midY))
        XCTAssertEqual(pixel(card, width: width, x: center.x, y: center.y).b, pixel(classic, width: width, x: center.x, y: center.y).b, accuracy: 2)
        XCTAssertEqual(pixel(card, width: width, x: center.x, y: center.y).g, pixel(classic, width: width, x: center.x, y: center.y).g, accuracy: 2)
    }

    /// iPhone 竖屏的原生宿主:经典时一层不加;柔光时光晕垫在投影下面、投影让给光晕,封面不加蒙版;
    /// 只在停在卡片位、在播放时浮动和滑流光,暂停停住(流光在原处淡出),关掉悬浮只停浮动;
    /// 飞向歌词小封面时浮动与流光停、光晕边缘收掉、投影还给小封面;换回经典时整个拆掉。
    func testNativeStageInstallsSoftLayersAndFloatsOnlyWhilePlayingAtTheCard() throws {
        let floatKey = "primuse.cardFloat"
        let turnKey = ArtworkCardRimView.sweepTurnKey
        let glintKey = ArtworkCardRimView.sweepOpacityKey
        let stage = NowPlayingCardArtworkStageView()
        stage.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        stage.installContentView(UIView(), renderSize: 512)
        let cover = CGRect(x: 32, y: 100, width: 300, height: 300)
        let compact = CGRect(x: 24, y: 60, width: 48, height: 48)
        func move(_ rect: CGRect, _ placement: LyricsArtworkPlacement) {
            stage.updatePose(rect: rect, cornerRadius: 12, shadow: .init(opacity: 0.3, radius: 20, y: 8), renderSize: 512,
                             placement: placement, artworkAppearsPlaying: true,
                             containerSize: stage.bounds.size, reduceMotion: false)
        }
        var environment = EnvironmentValues()
        environment.colorScheme = .dark
        func soft(floats: Bool, sweeps: Bool? = nil) -> ArtworkCardSoftStageInput {
            ArtworkCardSoftStageInput(subject: nil, motion: .init(floats: floats, sweeps: sweeps ?? floats), sourceManager: nil)
        }

        move(cover, .cover)
        XCTAssertNil(stage.softLayers)
        XCTAssertNil(stage.clipView.mask)
        XCTAssertEqual(stage.shadowContainerView.alpha, 0.3, accuracy: 0.001)
        XCTAssertNil(stage.floatView.layer.animation(forKey: floatKey))
        XCTAssertTrue(stage.clipView.superview === stage.floatView)

        stage.updateSoftCard(soft(floats: true), emphasis: 1, environment: environment)
        let layers = try XCTUnwrap(stage.softLayers)
        XCTAssertTrue(layers.glowView.superview === stage.moverView)
        XCTAssertNil(stage.clipView.mask)
        XCTAssertTrue(layers.rimView.superview === stage.floatView)
        XCTAssertEqual(stage.shadowContainerView.alpha, 0, accuracy: 0.001)
        XCTAssertEqual(layers.rimView.alpha, 1, accuracy: 0.001)
        XCTAssertGreaterThan(layers.glowView.alpha, 0.3)
        XCTAssertNotNil(stage.floatView.layer.animation(forKey: floatKey))
        // 流光:转动和明暗两段关键帧一直重复,限帧到每秒 30 帧以内,节奏照 Kit 里的那一份。
        XCTAssertTrue(layers.isSweeping)
        let sheen = layers.rimView.sheenSpec
        for key in [turnKey, glintKey] {
            let animation = try XCTUnwrap(layers.rimView.sheenGradient.animation(forKey: key) as? CAKeyframeAnimation)
            XCTAssertEqual(animation.duration, sheen.period, accuracy: 0.001)
            XCTAssertEqual(animation.repeatCount, .infinity)
            XCTAssertLessThanOrEqual(animation.preferredFrameRateRange.maximum, Float(sheen.framesPerSecond))
            XCTAssertEqual(animation.keyTimes?.count, sheen.keyframes().keyTimes.count)
        }
        XCTAssertEqual(layers.rimView.sheenLayer.opacity, 1)
        // 静止时深色外观边缘一点颜色都没有;流光只是白色,两头透明。
        let resting = try XCTUnwrap(layers.rimView.layer as? CAGradientLayer)
        XCTAssertTrue((resting.colors as? [CGColor] ?? []).allSatisfy { $0.alpha == 0 })
        let glints = layers.rimView.sheenGradient.colors as? [CGColor] ?? []
        XCTAssertEqual(glints.first?.alpha, 0)
        XCTAssertEqual(glints.last?.alpha, 0)
        XCTAssertGreaterThan(glints.map(\.alpha).max() ?? 0, 0.3)
        // 光晕比卡片大、往下挪了一点。
        XCTAssertGreaterThan(layers.glowView.bounds.width, 512)
        XCTAssertGreaterThan(layers.glowView.center.y, 256)

        // 暂停:浮动停住,流光停在原处淡出。
        stage.updateSoftCard(soft(floats: false), emphasis: 1, environment: environment)
        move(cover, .cover)
        XCTAssertNil(stage.floatView.layer.animation(forKey: floatKey))
        XCTAssertFalse(layers.isSweeping)
        XCTAssertNil(layers.rimView.sheenGradient.animation(forKey: turnKey))
        XCTAssertNil(layers.rimView.sheenGradient.animation(forKey: glintKey))
        XCTAssertEqual(layers.rimView.sheenLayer.opacity, 0)

        // 关掉「封面悬浮」:不浮,流光照样滑。
        stage.updateSoftCard(soft(floats: false, sweeps: true), emphasis: 1, environment: environment)
        move(cover, .cover)
        XCTAssertNil(stage.floatView.layer.animation(forKey: floatKey))
        XCTAssertTrue(layers.isSweeping)

        // 接着播:又浮起来。
        stage.updateSoftCard(soft(floats: true), emphasis: 1, environment: environment)
        move(cover, .cover)
        XCTAssertNotNil(stage.floatView.layer.animation(forKey: floatKey))

        // 浅色外观:静止时只有一道淡淡的暗下沿,上沿透明;流光照旧在滑。
        var light = environment
        light.colorScheme = .light
        stage.updateSoftCard(soft(floats: true), emphasis: 1, environment: light)
        move(cover, .cover)
        let lightColors = (layers.rimView.layer as? CAGradientLayer)?.colors as? [CGColor] ?? []
        XCTAssertEqual(lightColors.first?.alpha, 0)
        XCTAssertGreaterThan(lightColors.last?.alpha ?? 0, 0)
        XCTAssertTrue(layers.isSweeping)
        stage.updateSoftCard(soft(floats: true), emphasis: 1, environment: environment)

        // 飞向歌词小封面:浮动与流光停、光晕边缘收掉、投影还给小封面。
        stage.updateSoftCard(soft(floats: true), emphasis: 0, environment: environment)
        move(compact, .compactLyrics)
        XCTAssertNil(stage.floatView.layer.animation(forKey: floatKey))
        XCTAssertFalse(layers.isSweeping)
        XCTAssertEqual(layers.rimView.alpha, 0, accuracy: 0.001)
        XCTAssertEqual(layers.glowView.alpha, 0, accuracy: 0.001)
        XCTAssertEqual(stage.shadowContainerView.alpha, 0.3, accuracy: 0.001)

        // 换回经典:全部拆掉,投影照旧。
        stage.updateSoftCard(nil, emphasis: 0, environment: environment)
        move(cover, .cover)
        XCTAssertNil(stage.softLayers)
        XCTAssertNil(stage.clipView.mask)
        XCTAssertNil(layers.glowView.superview)
        XCTAssertNil(layers.rimView.superview)
        XCTAssertEqual(stage.shadowContainerView.alpha, 0.3, accuracy: 0.001)
        XCTAssertNil(stage.floatView.layer.animation(forKey: floatKey))
        XCTAssertFalse(layers.isSweeping)
        XCTAssertNil(layers.rimView.sheenGradient.animation(forKey: turnKey))
    }

    /// 光晕缓存有上限:连着换几十首歌,内存里只留最近的十几张。
    func testGlowCacheStaysBounded() throws {
        let glow = try XCTUnwrap(ArtworkCardGlowRenderer.render(red: 0.5, green: 0.2, blue: 0.2))
        for index in 0..<(ArtworkCardLookPolicy.glowCacheCapacity * 3) {
            let song = Song(id: "glow-bound-\(index)", title: "\(index)", fileFormat: .mp3, filePath: "", sourceID: "test")
            ArtworkCardGlowLoader.store(glow, for: try XCTUnwrap(ArtworkCardGlowSubject(song: song, coverRevision: 0)))
        }
        XCTAssertLessThanOrEqual(ArtworkCardGlowLoader.cachedCount, ArtworkCardLookPolicy.glowCacheCapacity)
        let last = Song(id: "glow-bound-\(ArtworkCardLookPolicy.glowCacheCapacity * 3 - 1)", title: "", fileFormat: .mp3, filePath: "", sourceID: "test")
        XCTAssertNotNil(ArtworkCardGlowLoader.cached(try XCTUnwrap(ArtworkCardGlowSubject(song: last, coverRevision: 0))))
        let first = Song(id: "glow-bound-0", title: "", fileFormat: .mp3, filePath: "", sourceID: "test")
        XCTAssertNil(ArtworkCardGlowLoader.cached(try XCTUnwrap(ArtworkCardGlowSubject(song: first, coverRevision: 0))))
        // 换了封面(版本号变了)就是另一张。
        XCTAssertNil(ArtworkCardGlowLoader.cached(try XCTUnwrap(ArtworkCardGlowSubject(song: last, coverRevision: 1))))
    }

    /// 两个设置随 iCloud、设置备份、扫码直传一起走,在设置搜索里搜得到。
    func testCardLookSettingsAreSyncedBackedUpAndSearchable() {
        for key in NowPlayingArtworkCardLook.preferenceKeys {
            XCTAssertTrue(InterfaceLayoutSync.keys.contains(key), key)
            XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key), key)
            XCTAssertTrue(ListeningShareSettingsPolicy.allowedKeys.contains(key), key)
        }
        let lookResults = SettingsCatalog.search("柔光").map(\.id)
        XCTAssertTrue(lookResults.contains("appearance.playerArtworkCardLook"))
        let floatResults = SettingsCatalog.search("悬浮").map(\.id)
        XCTAssertTrue(floatResults.contains("appearance.playerArtworkCardFloat"))
        #if os(iOS)
        // 手机上两行都在「封面样式」那一组里,搜到后落在那一行上。
        XCTAssertEqual(SettingsCatalog.byID["appearance.playerArtworkCardLook"]?.anchorID, "appearance.playerArtworkStyle")
        XCTAssertEqual(SettingsCatalog.byID["appearance.playerArtworkCardFloat"]?.anchorID, "appearance.playerArtworkStyle")
        XCTAssertEqual(SettingsCatalog.byID["appearance.playerTurntableCoverRotates"]?.anchorID, "appearance.playerArtworkStyle")
        #endif
        let turntableCoverKey = VinylPressingStyle.turntableCoverRotatesKey
        XCTAssertTrue(InterfaceLayoutSync.keys.contains(turntableCoverKey), turntableCoverKey)
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(turntableCoverKey), turntableCoverKey)
        XCTAssertTrue(ListeningShareSettingsPolicy.allowedKeys.contains(turntableCoverKey), turntableCoverKey)
        XCTAssertTrue(SettingsCatalog.search("封面跟随旋转").map(\.id).contains("appearance.playerTurntableCoverRotates"))
        let transitionKey = TurntableLyricsTransitionStyle.storageKey
        XCTAssertTrue(InterfaceLayoutSync.keys.contains(transitionKey), transitionKey)
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(transitionKey), transitionKey)
        XCTAssertTrue(ListeningShareSettingsPolicy.allowedKeys.contains(transitionKey), transitionKey)
        #if os(iOS)
        XCTAssertTrue(SettingsCatalog.search("声纹化词").map(\.id).contains("appearance.playerTurntableLyricsTransition"))
        #endif
    }
}
