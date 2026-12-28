import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 首页艺术家的人像卡片：颜色从照片里来，照片停在肩膀附近，没有照片时写首字，窄屏宽屏都摆得齐。
@MainActor
final class HomeArtistCardTests: XCTestCase {
    private var window: UIWindow?
    private var originalWindow: UIWindow?
    private var files: [URL] = []
    /// 测试没有自己备好时是一个空的。
    private var library: MusicLibrary?

    override func tearDown() async throws {
        closeWindow()
        library = nil
        files.forEach { try? FileManager.default.removeItem(at: $0) }
        files = []
        try await super.tearDown()
    }

    func testTheBandIsTintedByThePhotoWhichIsCutBelowTheShoulders() async throws {
        let blue = LiquidBackdropColor(red: 0.12, green: 0.28, blue: 0.86)
        // 竖着的照片：最上面一点和下面三成是白的，这两处都不该露出来。
        let photo = picture(size: CGSize(width: 300, height: 400), color: blue, whiteAbove: 14, whiteBelow: 280)
        let artist = Artist(id: "home-card-\(UUID().uuidString)", name: "Paper Lantern", songCount: 12)
        let stored = await MetadataAssetStore.shared.storeArtistImage(try XCTUnwrap(photo.pngData()), forArtistID: artist.id)
        files.append(MetadataAssetStore.shared.artworkDirectoryURL.appendingPathComponent("artist")
            .appendingPathComponent(try XCTUnwrap(stored)))

        for scheme in [ColorScheme.light, .dark] {
            let tone = HomeArtistCardTone.tone(for: .picture(blue), isDark: scheme == .dark)
            let view = try host(
                HomeArtistPortraitCard(artist: artist, side: 120, detail: "12"),
                size: CGSize(width: 120, height: 168), scheme: scheme
            )
            let card = try await settle(view) {
                self.distance($0.color(104, 10), tone.band) < 0.06 && self.distance($0.color(60, 70), blue) < 0.06
            }
            XCTAssertLessThan(distance(card.color(104, 10), tone.band), 0.06, "The band takes its hue from the photo, \(scheme)")
            // 同一高度 y=43：左侧仍在斜切色带内，右侧已扬起露出下方照片。
            XCTAssertLessThan(distance(card.color(18, 43), tone.band), 0.06, "Left side of diagonal band, \(scheme)")
            XCTAssertLessThan(distance(card.color(102, 43), blue), 0.06, "Right side below raised diagonal, \(scheme)")
            for y in [48, 70, 116] {
                XCTAssertLessThan(distance(card.color(60, y), blue), 0.06, "y=\(y), \(scheme)")
            }
        }
    }

    func testAnArtistWithoutAPhotoBorrowsAnAlbumCoverAndItsColour() async throws {
        let library = makeLibrary()
        self.library = library
        let name = "Borrowed Cover \(UUID().uuidString)"
        library.addSongs([Song(id: UUID().uuidString, title: "Slow Ferry", artistName: name,
                               fileFormat: .mp3, filePath: "/slow-ferry.mp3", sourceID: name)])
        await library.waitForPendingIndex()
        let artist = try XCTUnwrap(library.visibleArtists.first { $0.name == name })
        let song = try XCTUnwrap(library.preferredArtworkSong(forArtistID: artist.id))
        let green = LiquidBackdropColor(red: 0.10, green: 0.62, blue: 0.28)
        let cover = picture(size: CGSize(width: 300, height: 300), color: green)
        await MetadataAssetStore.shared.cacheCover(try XCTUnwrap(cover.pngData()), forSongID: song.id)
        files.append(MetadataAssetStore.shared.artworkDirectoryURL
            .appendingPathComponent(MetadataAssetStore.shared.expectedCoverFileName(for: song.id)))

        let tone = HomeArtistCardTone.tone(for: .picture(green), isDark: false)
        let view = try host(HomeArtistPortraitCard(artist: artist, side: 120, detail: "1"), size: CGSize(width: 120, height: 168))
        let card = try await settle(view) {
            self.distance($0.color(104, 10), tone.band) < 0.06 && self.distance($0.color(60, 80), green) < 0.06
        }
        XCTAssertLessThan(distance(card.color(104, 10), tone.band), 0.06)
        for y in [48, 80, 116] { XCTAssertLessThan(distance(card.color(60, y), green), 0.06, "y=\(y)") }
    }

    func testTheDiagonalBandPrintsTitleAlbumCountAndRankWatermark() async throws {
        let blue = LiquidBackdropColor(red: 0.12, green: 0.28, blue: 0.86)
        let portrait = picture(size: CGSize(width: 300, height: 300), color: blue)
        let artist = Artist(id: "home-masthead-\(UUID().uuidString)", name: "Jay Chou", albumCount: 19, songCount: 283)
        let storedPortrait = await MetadataAssetStore.shared.storeArtistImage(try XCTUnwrap(portrait.pngData()), forArtistID: artist.id)
        files.append(MetadataAssetStore.shared.artworkDirectoryURL.appendingPathComponent("artist")
            .appendingPathComponent(try XCTUnwrap(storedPortrait)))

        for scheme in [ColorScheme.light, .dark] {
            let tone = HomeArtistCardTone.tone(for: .picture(blue), isDark: scheme == .dark)
            let view = try host(
                HomeArtistPortraitCard(artist: artist, side: 132, detail: "283", rank: 1),
                size: CGSize(width: 132, height: 170), scheme: scheme
            )
            func inkPixels(_ rendered: RenderedPixels, in rect: CGRect, threshold: Double = 0.12) -> Int {
                var count = 0
                for y in Int(rect.minY)..<Int(rect.maxY) {
                    for x in Int(rect.minX)..<Int(rect.maxX) where distance(rendered.color(x, y), tone.band) > threshold {
                        count += 1
                    }
                }
                return count
            }
            let card = try await settle(view) {
                self.distance($0.color(66, 80), blue) < 0.06
                    && inkPixels($0, in: CGRect(x: 8, y: 5, width: 76, height: 16)) > 30
                    && inkPixels($0, in: CGRect(x: 8, y: 20, width: 72, height: 14), threshold: 0.10) > 15
                    && inkPixels($0, in: CGRect(x: 92, y: 2, width: 34, height: 28), threshold: 0.04) > 25
            }
            XCTAssertGreaterThan(inkPixels(card, in: CGRect(x: 8, y: 5, width: 76, height: 16)), 30, "Top-left artist name, \(scheme)")
            XCTAssertGreaterThan(inkPixels(card, in: CGRect(x: 8, y: 20, width: 72, height: 14), threshold: 0.10), 15, "Second-line album count, \(scheme)")
            XCTAssertGreaterThan(inkPixels(card, in: CGRect(x: 92, y: 2, width: 34, height: 28), threshold: 0.04), 25, "Top-right watermark rank, \(scheme)")
        }
    }

    func testAForegroundCutoutPopsOutOverTheDiagonalBand() async throws {
        let teal = LiquidBackdropColor(red: 0.08, green: 0.45, blue: 0.62)
        let coral = LiquidBackdropColor(red: 0.94, green: 0.28, blue: 0.22)
        let portrait = picture(size: CGSize(width: 240, height: 240), color: teal)
        let artist = Artist(id: "home-cutout-\(UUID().uuidString)", name: "Khalil", albumCount: 11, songCount: 165)

        // 构造单通道 8 位人像蒙版（居中头部跨过斜切线），并用橙红前景图合成透明抠图。
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(kCFAllocatorDefault, 120, 120, kCVPixelFormatType_OneComponent8, nil, &pixelBuffer),
            kCVReturnSuccess
        )
        let mask = try XCTUnwrap(pixelBuffer)
        CVPixelBufferLockBaseAddress(mask, [])
        let bpr = CVPixelBufferGetBytesPerRow(mask)
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(mask)).assumingMemoryBound(to: UInt8.self)
        for row in 0..<120 {
            for col in 0..<120 {
                let dx = Double(col - 68) / 24.0
                let dy = Double(row - 52) / 44.0
                base[row * bpr + col] = (dx * dx + dy * dy <= 1.0) ? 255 : 0
            }
        }
        CVPixelBufferUnlockBaseAddress(mask, [])

        let coralCG = try XCTUnwrap(picture(size: CGSize(width: 240, height: 240), color: coral).cgImage)
        let cutoutCG = try XCTUnwrap(
            HomeArtistCutoutExtractor.compositeIfEligible(
                working: coralCG,
                maskBuffer: mask,
                aspectRatio: 1.0,
                hasAlbumSubtitle: true
            )
        )
        HomeArtistCardSamples.shared.rememberCutoutImage(
            cutoutCG,
            for: artist.id,
            picture: portrait,
            hasAlbumSubtitle: true
        )

        let stored = await MetadataAssetStore.shared.storeArtistImage(try XCTUnwrap(portrait.pngData()), forArtistID: artist.id)
        files.append(MetadataAssetStore.shared.artworkDirectoryURL.appendingPathComponent("artist")
            .appendingPathComponent(try XCTUnwrap(stored)))

        let view = try host(
            HomeArtistPortraitCard(artist: artist, side: 132, detail: "165", rank: 1),
            size: CGSize(width: 132, height: 170)
        )
        // (74, 41) 位于斜切线（y≈48）上方 7pt：没有破界层时应为顶栏色，启用破界层后被人物前景覆盖为 coral。
        let card = try await settle(view) {
            self.distance($0.color(74, 41), coral) < 0.08
        }
        XCTAssertLessThan(distance(card.color(74, 41), coral), 0.08, "Head pops out above the diagonal band")
    }

    func testBrandBandAndThisIsCardStylesRenderDistinctLayouts() async throws {
        let teal = LiquidBackdropColor(red: 0.08, green: 0.56, blue: 0.48)
        let portrait = picture(size: CGSize(width: 240, height: 240), color: teal)
        let artist = Artist(id: "home-styles-\(UUID().uuidString)", name: "Taylor Swift", albumCount: 14, songCount: 256)
        let stored = await MetadataAssetStore.shared.storeArtistImage(try XCTUnwrap(portrait.pngData()), forArtistID: artist.id)
        files.append(MetadataAssetStore.shared.artworkDirectoryURL.appendingPathComponent("artist")
            .appendingPathComponent(try XCTUnwrap(stored)))

        let tone = HomeArtistCardTone.tone(for: .picture(teal), isDark: false)

        // 1. 品牌顶栏（TR-6GOST4MA）：平切 1/3 顶栏（左右同高均为色带），下方 2/3 满铺照片。
        let brandView = try host(
            HomeArtistPortraitCard(artist: artist, side: 132, detail: "256", cardStyle: .brandBand),
            size: CGSize(width: 132, height: 170)
        )
        let brandCard = try await settle(brandView) {
            self.distance($0.color(20, 10), tone.band) < 0.06
                && self.distance($0.color(112, 38), tone.band) < 0.06
                && self.distance($0.color(66, 84), teal) < 0.06
        }
        XCTAssertLessThan(distance(brandCard.color(112, 38), tone.band), 0.06, "Flat horizontal band stays band-colored on right")
        XCTAssertLessThan(distance(brandCard.color(66, 84), teal), 0.06, "Full-bleed photo below flat band")

        // 2. THIS IS 撞色（TR-3EBSAH7V）：上白下彩双色背景 + 居中内嵌方图。
        let paper = LiquidBackdropColor(red: 0.992, green: 0.992, blue: 0.992)
        let thisIsView = try host(
            HomeArtistPortraitCard(artist: artist, side: 132, detail: "256", cardStyle: .thisIs),
            size: CGSize(width: 132, height: 170)
        )
        let thisIsCard = try await settle(thisIsView) {
            self.distance($0.color(8, 36), paper) < 0.05
                && self.distance($0.color(8, 92), tone.posterBlock) < 0.07
                && self.distance($0.color(66, 66), teal) < 0.06
        }
        XCTAssertLessThan(distance(thisIsCard.color(8, 36), paper), 0.05, "Upper margin is crisp white paper")
        XCTAssertLessThan(distance(thisIsCard.color(8, 92), tone.posterBlock), 0.07, "Lower margin is vivid poster color block")
        XCTAssertLessThan(distance(thisIsCard.color(66, 66), teal), 0.06, "Centered inset square photo")
    }

    func testAnArtistWithoutAnyPictureGetsAnInitialInsteadOfAnEmptyCard() async throws {
        let artist = Artist(id: "home-card-\(UUID().uuidString)", name: "Quiet Harbor")
        for scheme in [ColorScheme.light, .dark] {
            let tone = HomeArtistCardTone.tone(for: .name(artist.name), isDark: scheme == .dark)
            let view = try host(
                HomeArtistPortraitCard(artist: artist, side: 120, detail: "0"),
                size: CGSize(width: 120, height: 168), scheme: scheme
            )
            let card = try await settle(view) { self.showsInitial($0, tone) }
            XCTAssertLessThan(distance(card.color(104, 10), tone.band), 0.03, "\(scheme)")
            XCTAssertLessThan(distance(card.color(8, 110), tone.ground), 0.03, "\(scheme)")
            XCTAssertGreaterThan(letterPixels(card, tone), 60, "The initial has to be there, \(scheme)")
        }
    }

    /// 切一下顶上的筛选，首页的卡片就整个重建一遍：没有图的不能每次都先空一下，再露出首字。
    func testACardBuiltAgainStartsWithItsInitial() async throws {
        let artist = Artist(id: "home-card-\(UUID().uuidString)", name: "Quiet Harbor")
        let tone = HomeArtistCardTone.tone(for: .name(artist.name), isDark: false)
        func build() throws -> UIView {
            try host(HomeArtistPortraitCard(artist: artist, side: 120, detail: "0"), size: CGSize(width: 120, height: 168))
        }
        let settled = try await settle(try build()) { self.showsInitial($0, tone) }
        XCTAssertTrue(showsInitial(settled, tone))
        let firstFrame = try RenderedPixels(of: try build())
        XCTAssertTrue(showsInitial(firstFrame, tone), "The card must not start blank again")
    }

    /// 换回自动、又没有一张封面可借：卡片不能停在空着的两块颜色上。
    func testACardWhosePhotoIsRemovedGoesBackToItsInitial() async throws {
        let library = makeLibrary()
        self.library = library
        await library.whenReady()
        let artist = Artist(id: "home-card-\(UUID().uuidString)", name: "Quiet Harbor")
        let owner = LibraryArtworkOwner(kind: .artist, id: artist.id)
        let blue = LiquidBackdropColor(red: 0.12, green: 0.28, blue: 0.86)
        let photo = try XCTUnwrap(picture(size: CGSize(width: 301, height: 301), color: blue).pngData())
        let contentID = try XCTUnwrap(MetadataAssetStore.shared.storeCustomArtworkSync(photo))
        files.append(MetadataAssetStore.shared.customArtworkDirectoryURL.appendingPathComponent(contentID + ".jpg"))
        XCTAssertTrue(library.setUploadedArtwork(contentID: contentID, for: owner))

        let view = try host(HomeArtistPortraitCard(artist: artist, side: 120, detail: "0"), size: CGSize(width: 120, height: 168))
        let tinted = HomeArtistCardTone.tone(for: .picture(blue), isDark: false)
        let shown = try await settle(view) {
            self.distance($0.color(104, 10), tinted.band) < 0.06 && self.distance($0.color(60, 80), blue) < 0.06
        }
        XCTAssertLessThan(distance(shown.color(60, 80), blue), 0.06)
        XCTAssertLessThan(distance(shown.color(104, 10), tinted.band), 0.06)

        XCTAssertTrue(library.setAutomaticArtwork(for: owner))
        let tone = HomeArtistCardTone.tone(for: .name(artist.name), isDark: false)
        let left = try await settle(view) { self.showsInitial($0, tone) }
        XCTAssertLessThan(distance(left.color(104, 10), tone.band), 0.03, "The band must not keep the colour of a photo that is gone")
        XCTAssertGreaterThan(letterPixels(left, tone), 60)
        XCTAssertEqual(HomeArtistCardSamples.shared.sample(for: artist.id)?.hasPicture, false)
    }

    /// MusicKit 自己画的封面读不出像素：那也是有图。颜色用随封面给的，一种都没给就不上颜色，都不能照名字另挑一种。
    func testACoverDrawnByMusicKitIsAPictureToo() async throws {
        let library = makeLibrary()
        self.library = library
        // 按名字定的颜色是绿的，和下面两种都分得清。
        let coloured = "Paper Lantern", plain = "Slow Ferry Band"
        library.addSongs([
            try AppleMusicCoverFixture.song(artist: coloured, background: "1f47db"),
            try AppleMusicCoverFixture.song(artist: plain),
        ])
        await library.waitForPendingIndex()
        let blue = LiquidBackdropColor(red: 0.12, green: 0.28, blue: 0.86)
        for (name, source) in [(coloured, HomeArtistCardTone.Source.picture(blue)), (plain, .colorless)] {
            let artist = try XCTUnwrap(library.visibleArtists.first { $0.name == name })
            let view = try host(HomeArtistPortraitCard(artist: artist, side: 120, detail: "1"), size: CGSize(width: 120, height: 168))
            let band = HomeArtistCardTone.tone(for: source, isDark: false).band
            func measured() -> HomeArtistCardSample? { HomeArtistCardSamples.shared.sample(for: artist.id) }
            _ = try await settle(view) { measured()?.hasPicture == true && self.distance($0.color(104, 10), band) < 0.06 }
            // 比等照片的那一会儿还久，这时候也不能改主意。
            try await Task.sleep(for: .milliseconds(1_000))
            let card = try RenderedPixels(of: view)
            XCTAssertLessThan(distance(card.color(104, 10), band), 0.06, name)
            XCTAssertEqual(measured()?.aspectRatio, 1, "\(name): the cover counts as a square picture, so no initial is drawn")
            if source == .colorless { XCTAssertEqual(measured()?.source, .colorless) }
        }
    }

    func testCardsAreTheSameSizeWhateverTheNameIs() {
        let names = ["Io", "The Exceptionally Long-Winded Orchestra of the Northern Lighthouse Keepers", "雾港夜航船与远方的灯塔管弦乐团"]
        func size(_ card: HomeArtistPortraitCard, width: CGFloat) -> CGSize {
            UIHostingController(rootView: environments(card)).sizeThatFits(in: CGSize(width: width, height: 1_000))
        }
        for side in [CGFloat(88), 132, 160] {
            for name in names {
                let fitted = size(HomeArtistPortraitCard(artist: Artist(id: name, name: name), side: side, detail: "3"), width: 1_000)
                XCTAssertEqual(fitted.width, side, accuracy: 0.5, name)
                // 横排每行的高度是定死的，卡片不能比它高。
                XCTAssertLessThanOrEqual(fitted.height, HomeArtistPortraitCard.carouselRowHeight(width: side), name)
            }
        }
        // 网格里跟着列宽走，画面始终是方的。
        for name in names {
            let fitted = size(HomeArtistPortraitCard(artist: Artist(id: name, name: name), detail: "3"), width: 106)
            XCTAssertEqual(fitted.width, 106, accuracy: 0.5, name)
            XCTAssertGreaterThan(fitted.height, 106, name)
            XCTAssertLessThanOrEqual(fitted.height, HomeArtistPortraitCard.carouselRowHeight(width: 106), name)
        }
    }

    /// 首页还没装好时的占位自己数列数，和真网格数得不一样，换上真卡片时整页会跳一下。
    func testThePlaceholderCountsColumnsLikeTheRealGrid() async throws {
        let widths: [(Double, HomeGridCanvas)] = [
            (280, .narrow), (335, .narrow), (350, .narrow), (376, .narrow), (590, .pad), (794, .wide), (1326, .pad),
        ]
        for (width, canvas) in widths {
            let probe = GridProbe()
            let tracks = HomeGridPolicy.tracks(for: .topArtists, on: canvas, coverWidth: 0, artistStyle: .portraitCard)
            let grid = LazyVGrid(columns: tracks.gridItems(), spacing: 20) {
                ForEach(0..<24, id: \.self) { index in
                    Color.red.frame(height: 10)
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX.rounded() } action: { probe.left[index] = $0 }
                }
            }
            _ = try host(grid, size: CGSize(width: width, height: 400))
            let expected = tracks.columnCount(width: width)
            for _ in 0..<20 where probe.columns != expected { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(probe.columns, expected, "\(width)")
        }
    }

    func testAColourIsKeptPerArtistUntilThePictureChanges() async throws {
        let samples = HomeArtistCardSamples(capacity: 2)
        let blue = picture(size: CGSize(width: 90, height: 120), color: .init(red: 0.12, green: 0.28, blue: 0.86))
        let grey = picture(size: CGSize(width: 120, height: 120), color: .init(red: 0.5, green: 0.5, blue: 0.5))

        let first = await samples.sample(for: "a", picture: .init(image: blue))
        XCTAssertEqual(try XCTUnwrap(first.aspectRatio), 0.75, accuracy: 0.001)
        guard case .picture(let color) = first.source else { return XCTFail("A blue photo has a colour") }
        XCTAssertGreaterThan(color.blue, color.red + 0.2)
        XCTAssertEqual(samples.sample(for: "a"), first)

        let colourless = await samples.sample(for: "b", picture: .init(image: grey))
        XCTAssertEqual(colourless.source, .colorless, "A grey photo must not be mistaken for a missing one")
        XCTAssertTrue(colourless.hasPicture)
        let changed = await samples.sample(for: "a", picture: .init(image: grey))
        XCTAssertEqual(changed.source, .colorless)
        XCTAssertEqual(samples.sample(for: "a"), changed)

        _ = await samples.sample(for: "c", picture: .init(image: blue))
        XCTAssertNil(samples.sample(for: "a"), "The oldest one makes room")
        XCTAssertNotNil(samples.sample(for: "b"))
        XCTAssertNotNil(samples.sample(for: "c"))
    }

    func testAPictureWithoutPixelsIsNotAMissingOne() async {
        let samples = HomeArtistCardSamples()
        let drawn = await samples.sample(for: "a", picture: .init(image: nil))
        XCTAssertEqual(drawn, HomeArtistCardSample(source: .colorless, aspectRatio: 1))
        XCTAssertEqual(samples.sample(for: "a"), drawn)
    }

    func testAnArtistWithoutAPictureIsRememberedUntilOneArrives() async {
        let samples = HomeArtistCardSamples()
        let blue = picture(size: CGSize(width: 90, height: 120), color: .init(red: 0.12, green: 0.28, blue: 0.86))
        let missing = samples.sampleWithoutPicture(for: "a", name: "Quiet Harbor")
        XCTAssertFalse(missing.hasPicture)
        XCTAssertEqual(missing.source, .name("Quiet Harbor"))
        XCTAssertEqual(samples.sample(for: "a"), missing)

        let arrived = await samples.sample(for: "a", picture: .init(image: blue))
        XCTAssertTrue(arrived.hasPicture)
        XCTAssertEqual(samples.sample(for: "a"), arrived)
        // 图又没了，同一张再来还得认得出是图。
        XCTAssertEqual(samples.sampleWithoutPicture(for: "a", name: "Quiet Harbor"), missing)
        let back = await samples.sample(for: "a", picture: .init(image: blue))
        XCTAssertEqual(back, arrived)
    }

    /// 借来的封面先到、照片后到。先开始量的不一定先量完，记下的只能是最后报上来的那张，
    /// 不然下次重建的第一帧是封面的颜色和形状。
    func testOnlyTheLastReportIsRemembered() async {
        let blue = LiquidBackdropColor(red: 0.12, green: 0.28, blue: 0.86)
        // 大图量得慢，先报上来的后量完。
        let cover = picture(size: CGSize(width: 3_000, height: 3_000), color: .init(red: 0.86, green: 0.12, blue: 0.16))
        let photo = picture(size: CGSize(width: 30, height: 40), color: blue)
        let samples = HomeArtistCardSamples()
        func report(_ image: UIImage) async -> Task<HomeArtistCardSample, Never> {
            let started = StartedFlag()
            let task = Task { () -> HomeArtistCardSample in
                started.isSet = true
                return await samples.sample(for: "a", picture: .init(image: image))
            }
            while !started.isSet { await Task.yield() }
            return task
        }
        let early = await report(cover)
        let late = await report(photo)
        let measured = await late.value
        let overtaken = await early.value
        XCTAssertNotEqual(measured, overtaken)
        XCTAssertEqual(samples.sample(for: "a"), measured)

        let slow = await report(cover)
        let missing = samples.sampleWithoutPicture(for: "a", name: "Quiet Harbor")
        _ = await slow.value
        XCTAssertEqual(samples.sample(for: "a"), missing, "A picture that is gone must not come back when its colour is ready")
    }

    func testPickingAStyleChangesNothingElseInTheLayout() async throws {
        let suite = "home-artist-style-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var layout = HomeSectionLayoutConfiguration()
        layout.setStyle(.grid, for: .topArtists)
        layout.setItemCount(12, for: .topArtists)
        defaults.set(layout.encoded(), forKey: HomeSectionLayoutConfiguration.storageKey)
        func stored() -> HomeSectionLayoutConfiguration {
            .decode(defaults.string(forKey: HomeSectionLayoutConfiguration.storageKey) ?? "")
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        window.rootViewController = UIHostingController(rootView: HomeArtistStylePicker().padding().defaultAppStorage(defaults))
        window.makeKeyAndVisible()
        defer {
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }
        for style in [HomeArtistStyle.portraitCard, .round] {
            let identifier = "home.edit.artistStyle." + style.rawValue
            var button: NSObject?
            for _ in 0..<40 where button == nil {
                try await Task.sleep(for: .milliseconds(50))
                window.layoutIfNeeded()
                button = AccessibilityTreeForTests.first(in: window) {
                    $0.responds(to: NSSelectorFromString("accessibilityIdentifier"))
                        && ($0.value(forKey: "accessibilityIdentifier") as? String) == identifier
                }
            }
            XCTAssertTrue(try XCTUnwrap(button, identifier).accessibilityActivate(), identifier)
            for _ in 0..<40 where stored().artistStyle != style { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(stored().artistStyle, style)
            XCTAssertEqual(stored().style(for: .topArtists), .grid)
            XCTAssertEqual(stored().itemCount(for: .topArtists), 12)
        }
        XCTAssertEqual(stored(), layout, "Going back to the round photos leaves nothing behind")
    }

    func testTheStyleHasNamesIsFoundInSettingsAndTravelsWithTheLayout() {
        for style in HomeArtistStyle.allCases {
            XCTAssertNotEqual(NSLocalizedString(style.titleKey, comment: ""), style.titleKey)
        }
        for style in HomeFreeformDisplayStyle.allCases {
            XCTAssertNotEqual(HomeFreeformText.string(style.titleKey), style.titleKey)
        }
        XCTAssertEqual(SettingsCatalog.byID["home.artistStyle"]?.iosPage, .home)
        for query in ["人像", "歌手", "portrait", NSLocalizedString(HomeArtistStyle.round.titleKey, comment: "")] {
            XCTAssertTrue(SettingsCatalog.search(query).contains { $0.id == "home.artistStyle" }, query)
        }
        XCTAssertTrue(InterfaceLayoutSync.keys.contains(HomeSectionLayoutConfiguration.storageKey))
    }

    // MARK: - 工具

    /// 每一格的左边在哪。不同的左边有几个，就是几列。
    @MainActor private final class GridProbe {
        var left: [Int: CGFloat] = [:]
        var columns: Int { Set(left.values).count }
    }

    /// 主线程上的一个记号。
    @MainActor private final class StartedFlag {
        var isSet = false
    }

    private func distance(_ one: LiquidBackdropColor, _ other: LiquidBackdropColor) -> Double {
        RenderedPixels.distance(one, other)
    }

    /// 边长 120 的卡片上，颜色下面那一块里有多少点是首字的颜色。
    private func letterPixels(_ card: RenderedPixels, _ tone: HomeArtistCardTone) -> Int {
        var count = 0
        for y in 44..<116 {
            for x in 20..<100 where distance(card.color(x, y), tone.letter) < 0.05 { count += 1 }
        }
        return count
    }

    private func showsInitial(_ card: RenderedPixels, _ tone: HomeArtistCardTone) -> Bool {
        distance(card.color(104, 10), tone.band) < 0.03 && letterPixels(card, tone) > 60
    }

    /// 一张图：中间是 `color`，上面 `whiteAbove` 以上、`whiteBelow` 以下是白的。
    private func picture(size: CGSize, color: LiquidBackdropColor, whiteAbove: CGFloat = 0, whiteBelow: CGFloat? = nil) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor(red: color.red, green: color.green, blue: color.blue, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: whiteAbove, width: size.width, height: (whiteBelow ?? size.height) - whiteAbove))
        }
    }

    private func environments(_ view: some View) -> some View {
        let library = library ?? makeLibrary()
        self.library = library
        return view
            .environment(library)
            .environment(SourceManager(sourcesProvider: { [] }))
    }

    private func makeLibrary() -> MusicLibrary {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        files.append(directory)
        return closingAtTeardown(MusicLibrary(storageDirectory: directory))
    }

    private func host(_ view: some View, size: CGSize, scheme: ColorScheme = .light) throws -> UIView {
        closeWindow()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        originalWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let host = UIHostingController(rootView: environments(
            view.frame(width: size.width, height: size.height, alignment: .topLeading)
                .background(scheme == .dark ? Color.black : Color.white)
        ))
        host.safeAreaRegions = []
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        self.window = window
        // 曲库关掉之前先收起界面，别让卡片去读一个正在关的曲库。
        addTeardownBlock { @MainActor [weak self] in self?.closeWindow() }
        return host.view
    }

    private func closeWindow() {
        guard let window else { return }
        window.isHidden = true
        window.rootViewController = nil
        self.window = nil
        originalWindow?.makeKeyAndVisible()
        originalWindow = nil
    }

    /// 等画面变成要的样子；等不到就交出最后一次的，由断言说明差在哪。
    private func settle(_ view: UIView, until isReady: (RenderedPixels) -> Bool) async throws -> RenderedPixels {
        var last = try RenderedPixels(of: view)
        for _ in 0..<50 where !isReady(last) {
            try await Task.sleep(for: .milliseconds(100))
            last = try RenderedPixels(of: view)
        }
        return last
    }
}
