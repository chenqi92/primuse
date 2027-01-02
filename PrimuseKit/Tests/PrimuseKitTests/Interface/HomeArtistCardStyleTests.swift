import Foundation
import Testing
@testable import PrimuseKit

@Suite("Home artists: round photos or portrait cards")
struct HomeArtistStyleStorageTests {
    /// 154 及以前的首页布局：只认得这几个字段，读进来再存回去，别的字段就没了。
    private struct LayoutOfAnOlderVersion: Codable {
        var styles: [String: String]
        var itemCounts: [String: Int]
        var rows: [String: Int]
        var columns: [String: Int]
        var coverSizes: [String: String]
    }

    @Test("Everyone keeps the round photos until they pick the cards")
    func roundIsTheDefault() {
        #expect(HomeArtistStyle.default == .round)
        #expect(HomeSectionLayoutConfiguration().artistStyle == .round)
        #expect(HomeSectionLayoutConfiguration.decode("").artistStyle == .round)
        #expect(HomeSectionLayoutConfiguration.decode(#"{"styles":{"topArtists":"grid"}}"#).artistStyle == .round)
        // 存下来的名字是给以后的版本和别的设备读的，改了名字，选过的样式就丢了。
        #expect(HomeArtistStyle.allCases.map(\.rawValue) == ["round", "portraitCard", "brandBand", "thisIs"])
        #expect(!HomeArtistStyle.round.isCard)
        #expect(HomeArtistStyle.round.resolvedCardStyle == .portraitCard)
        for cardStyle in [HomeArtistStyle.portraitCard, .brandBand, .thisIs] {
            #expect(cardStyle.isCard)
            #expect(cardStyle.resolvedCardStyle == cardStyle)
        }
    }

    @Test("The look is stored apart from the arrangement, and going back leaves nothing behind")
    func styleAndArrangementAreIndependent() {
        var layout = HomeSectionLayoutConfiguration()
        layout.setStyle(.grid, for: .topArtists)
        layout.setItemCount(12, for: .topArtists)
        layout.artistStyle = .portraitCard

        var restored = HomeSectionLayoutConfiguration.decode(layout.encoded())
        #expect(restored == layout)
        #expect(restored.artistStyle == .portraitCard)
        #expect(restored.style(for: .topArtists) == .grid)
        #expect(restored.itemCount(for: .topArtists) == 12)

        restored.advanceStyle(for: .topArtists)
        #expect(restored.style(for: .topArtists) == .carousel)
        #expect(restored.artistStyle == .portraitCard)

        restored.artistStyle = .round
        #expect(restored.styles.isEmpty)
    }

    @Test("An older version still sees the artists section, and does not lose the look when it saves")
    func olderVersionsKeepTheSectionAndTheLook() throws {
        var layout = HomeSectionLayoutConfiguration()
        layout.setStyle(.grid, for: .topArtists)
        layout.setRowCount(2, for: .topArtists)
        layout.artistStyle = .portraitCard

        var older = try JSONDecoder().decode(LayoutOfAnOlderVersion.self, from: Data(layout.encoded().utf8))
        // 老版本从这个键里读这一块怎么排，读到的必须还是它认得的横排或网格。
        #expect(older.styles[HomeSectionKind.topArtists.rawValue] == HomeSectionLayoutStyle.grid.rawValue)
        // 它拿自己的规则去认别的键：不能撞上哪一块的名字，否则会把那一块的排布换掉。
        let foreignKeys = older.styles.keys.filter { $0 != HomeSectionKind.topArtists.rawValue }
        #expect(foreignKeys.count == 1)
        #expect(foreignKeys.allSatisfy { HomeSectionKind(rawValue: $0) == nil })

        older.styles[HomeSectionKind.playlists.rawValue] = HomeSectionLayoutStyle.carousel.rawValue
        let saved = String(decoding: try JSONEncoder().encode(older), as: UTF8.self)
        let back = HomeSectionLayoutConfiguration.decode(saved)
        #expect(back.artistStyle == .portraitCard)
        #expect(back.style(for: .topArtists) == .grid)
        #expect(back.style(for: .playlists) == .carousel)
    }

    @Test("A look added by a newer version shows round photos and is not thrown away")
    func unknownLooksFallBack() {
        var layout = HomeSectionLayoutConfiguration()
        layout.styles[HomeSectionLayoutConfiguration.artistStyleKey] = "hologram"
        #expect(layout.artistStyle == .round)
        #expect(layout.style(for: .topArtists) == .carousel)
        layout.setItemCount(6, for: .topArtists)
        let back = HomeSectionLayoutConfiguration.decode(layout.encoded())
        #expect(back.styles[HomeSectionLayoutConfiguration.artistStyleKey] == "hologram")
    }

    @Test("Only cards in a row have a size to choose")
    func coverSizeFollowsTheLook() {
        var layout = HomeSectionLayoutConfiguration()
        #expect(!layout.supportsCoverSize(for: .topArtists))
        for cardStyle in [HomeArtistStyle.portraitCard, .brandBand, .thisIs] {
            layout.setStyle(.carousel, for: .topArtists)
            layout.artistStyle = cardStyle
            #expect(layout.supportsCoverSize(for: .topArtists), "\(cardStyle)")
            layout.setStyle(.grid, for: .topArtists)
            #expect(!layout.supportsCoverSize(for: .topArtists), "\(cardStyle)")
        }
        // 别的块不受影响。
        #expect(layout.supportsCoverSize(for: .radio))
        #expect(!layout.supportsCoverSize(for: .forYou))
    }

    @Test("In a home made of free blocks the cards are one more style, for artists only")
    func freeformStyle() {
        let artists = HomeFreeformBlockSource.dynamicFeed(.topArtists)
        #expect(HomeFreeformPolicy.supportedStyles(for: artists).contains(.artistCards))
        #expect(HomeFreeformPolicy.supportedStyles(for: artists).count == HomeFreeformDisplayStyle.allCases.count)
        #expect(HomeFreeformPolicy.defaultStyle(for: artists) == .colorBlocks, "Blocks nobody touched look the same as before")
        for feed in HomeFreeformDynamicFeedKind.allCases where feed != .topArtists {
            #expect(!HomeFreeformPolicy.supportedStyles(for: .dynamicFeed(feed)).contains(.artistCards), "\(feed.rawValue)")
        }
        #expect(!HomeFreeformPolicy.supportedStyles(for: .curatedGroup(entries: [])).contains(.artistCards))

        let block = HomeFreeformBlock(displayStyle: .artistCards, itemLimit: 50, rowCount: 9, source: artists)
        #expect(block.displayStyle == .artistCards)
        #expect(block.itemLimit == 20)
        #expect(block.rowCount == 2)
        #expect(HomeFreeformPolicy.supportsCoverSize(.artistCards))
        #expect(HomeWideArrangementPolicy.prefersFullWidth(block))
        // 换成别的来源就退回那种来源的默认样式。
        #expect(HomeFreeformBlock(displayStyle: .artistCards, source: .dynamicFeed(.recentlyPlayed)).displayStyle == .horizontalList)
    }

    @Test("A version that does not know a block's style keeps the block and everything around it")
    func unknownFreeformStylesKeepTheBlock() throws {
        var workspace = HomeFreeformWorkspace()
        workspace.createScheme(name: "Evening", blocks: [
            HomeFreeformBlock(id: "recent", displayStyle: .verticalList, source: .dynamicFeed(.recentlyPlayed)),
            HomeFreeformBlock(id: "artists", title: "Voices", displayStyle: .artistCards, itemLimit: 8,
                              source: .dynamicFeed(.topArtists)),
            HomeFreeformBlock(id: "albums", source: .dynamicFeed(.recentlyAddedAlbums)),
        ])
        let raw = workspace.encoded()
        #expect(HomeFreeformWorkspace.decode(raw) == workspace)

        // 老版本不认得 artistCards，就像这一版不认得下面这个名字。
        #expect(raw.contains(#""artistCards""#))
        let foreign = raw.replacingOccurrences(of: #""artistCards""#, with: #""styleOfTheFuture""#)
        let blocks = try #require(HomeFreeformWorkspace.decode(foreign).activeFreeformScheme?.blocks)
        #expect(blocks.map(\.id) == ["recent", "artists", "albums"])
        #expect(blocks[1].source == .dynamicFeed(.topArtists))
        #expect(blocks[1].title == "Voices")
        #expect(blocks[1].isVisible)
        #expect(blocks[1].displayStyle == .colorBlocks)
    }

    @Test("Freeform section header play buttons can be toggled all at once or per individual block")
    func freeformHeaderPlayButtonsGlobalAndSingleOverride() throws {
        let a = HomeFreeformBlock(id: "recent", source: .dynamicFeed(.recentlyPlayed))
        let b = HomeFreeformBlock(id: "forYou", source: .dynamicFeed(.forYou))
        var scheme = HomeFreeformScheme(id: "s1", name: "Daily", blocks: [a, b])

        #expect(scheme.showsHeaderPlayButtons)
        #expect(scheme.showsPlayButton(for: scheme.blocks[0]))
        #expect(scheme.showsPlayButton(for: scheme.blocks[1]))

        // 单独关掉第一块，第二块照常显示。
        scheme.setBlockHeaderPlayButton(false, blockID: "recent")
        #expect(!scheme.showsPlayButton(for: scheme.blocks[0]))
        #expect(scheme.showsPlayButton(for: scheme.blocks[1]))

        // 一次性关闭整套方案：全部区块右侧播放键隐藏；随后可再单独打开某一块。
        scheme.setAllHeaderPlayButtons(false)
        #expect(!scheme.showsHeaderPlayButtons)
        #expect(!scheme.showsPlayButton(for: scheme.blocks[0]))
        #expect(!scheme.showsPlayButton(for: scheme.blocks[1]))

        scheme.setBlockHeaderPlayButton(true, blockID: "forYou")
        #expect(!scheme.showsPlayButton(for: scheme.blocks[0]))
        #expect(scheme.showsPlayButton(for: scheme.blocks[1]))

        let workspace = HomeFreeformWorkspace(activeMode: .freeform(schemeID: "s1"), schemes: [scheme])
        let encoded = workspace.encoded()
        let restored = try #require(HomeFreeformWorkspace.decode(encoded).activeFreeformScheme)
        #expect(restored == scheme)
        #expect(!restored.showsPlayButton(for: restored.blocks[0]))
        #expect(restored.showsPlayButton(for: restored.blocks[1]))

        // 老版本存档没有这两个字段时默认开启右侧播放键。
        // 编码出来的字段先后不固定，这两个字段排在最后时后面没有逗号，两种位置都要去掉。
        let legacyJSON = encoded.replacingOccurrences(
            of: #",?"(showsHeaderPlayButtons":false|headerPlayButton":"shown")(?=\})|"(showsHeaderPlayButtons":false|headerPlayButton":"shown"),"#,
            with: "", options: .regularExpression
        )
        #expect(!legacyJSON.contains("showsHeaderPlayButtons") && !legacyJSON.contains(#""headerPlayButton":"shown""#))
        let legacy = try #require(HomeFreeformWorkspace.decode(legacyJSON).activeFreeformScheme)
        #expect(legacy.showsHeaderPlayButtons)
        #expect(legacy.showsPlayButton(for: legacy.blocks[0]))
        #expect(legacy.showsPlayButton(for: legacy.blocks[1]))
    }
}

@Suite("Home artists: how a portrait card is divided")
struct HomeArtistCardLayoutTests {
    @Test("An angled colour band on top and an overlapping picture viewport underneath, with no gap anywhere", arguments: [
        88.0, 100, 104, 107.5, 119.33, 132, 160, 172,
    ])
    func bandAndPicture(side: Double) {
        let layout = HomeArtistCardLayout(side: side)
        #expect(layout.bandLeadingHeight == layout.bandLeadingHeight.rounded(), "\(side)")
        #expect(layout.bandTrailingHeight == layout.bandTrailingHeight.rounded(), "\(side)")
        #expect(layout.bandLeadingHeight > layout.bandTrailingHeight, "Slants up from left to right")
        #expect(layout.photoTopY < layout.bandTrailingHeight, "Photo tucks under the entire diagonal with no seam")
        #expect(layout.photoTopY + layout.pictureHeight == side)
        #expect(layout.bandBottomY(atX: 0) == layout.bandLeadingHeight)
        #expect(layout.bandBottomY(atX: side) == layout.bandTrailingHeight)
        #expect(abs(layout.bandBottomY(atX: side * 0.5) - layout.bandHeight) <= 0.5)
    }

    @Test("A square photo keeps the head and is cut below the shoulders")
    func squarePhotos() {
        let layout = HomeArtistCardLayout(side: 132)
        let frame = layout.pictureFrame(aspectRatio: 1)
        #expect(frame == layout.pictureFrame(aspectRatio: nil), "The photo must not jump when it arrives")
        #expect(frame.height == 132)
        #expect(abs(frame.offset + 6.6) < 0.001)
        // 上面让掉一点点，下面多裁（斜切视口上移到 19%，肩膀露得更完整，下边仍比上边多裁两倍半以上）。
        let hiddenBelow = frame.height + frame.offset - layout.pictureHeight
        #expect(hiddenBelow > -frame.offset * 2.5)
    }

    @Test("Photos of any shape fill the card's width and never leave a strip empty", arguments: [
        0.02, 0.4, 0.66, 0.75, 1, 1.2, 1.5, 1.78, 3, 40,
    ])
    func otherShapes(aspectRatio: Double) {
        let layout = HomeArtistCardLayout(side: 160)
        let frame = layout.pictureFrame(aspectRatio: aspectRatio)
        #expect(frame.height >= layout.pictureHeight)
        #expect(frame.height <= 400, "A very tall picture must not blow up the card")
        #expect(frame.offset <= 0)
        #expect(frame.height + frame.offset >= layout.pictureHeight - 0.001, "The picture has to reach the lower edge")
        if aspectRatio >= 1.5 { #expect(frame.offset == 0, "A wide picture has nothing to trim at the top") }
    }

    @Test("Broken picture sizes count as square", arguments: [0, -2, Double.nan, .infinity])
    func brokenShapes(aspectRatio: Double) {
        let layout = HomeArtistCardLayout(side: 120)
        #expect(layout.pictureFrame(aspectRatio: aspectRatio) == layout.pictureFrame(aspectRatio: 1))
        #expect(HomeArtistCardLayout(side: aspectRatio).side == 0)
        #expect(HomeArtistCardLayout(side: aspectRatio).pictureFrame(aspectRatio: 1).height == 0)
    }

    @Test("Three cards per row on a phone, more on anything wider", arguments: [
        (280.0, HomeGridCanvas.narrow, 2), (335, .narrow, 3), (350, .narrow, 3), (376, .narrow, 3), (390, .narrow, 3),
        (426, .narrow, 3), (792, .compactHeight, 6), (812, .compactHeight, 6), (393.5, .wide, 3), (827, .wide, 6),
        (550, .pad, 4), (704, .pad, 5), (794, .pad, 6), (984, .pad, 7), (1326, .pad, 10),
    ])
    func gridColumns(width: Double, canvas: HomeGridCanvas, expected: Int) {
        let tracks = HomeGridPolicy.tracks(for: .topArtists, on: canvas, coverWidth: 0, artistStyle: .portraitCard)
        #expect(tracks.columnCount(width: width) == expected, "\(width)")
        let side = tracks.cellWidth(width: width)
        #expect(side >= HomeArtistCardLayout.minimumGridSide(isWide: canvas != .narrow), "\(width)")
        #expect(side < 150, "One card must not take half the page at \(width)")
        let round = HomeGridPolicy.tracks(for: .topArtists, on: canvas, coverWidth: 0)
        #expect(round.columnCount(width: width) >= expected, "the round photos keep their own, narrower columns")
    }

    @Test("A page that has not been measured yet still gets a column")
    func unmeasuredGrid() {
        for width in [0, -10, Double.nan, .infinity] {
            let tracks = HomeGridPolicy.tracks(for: .topArtists, on: .narrow, coverWidth: 0, artistStyle: .portraitCard)
            #expect(tracks.columnCount(width: width) == 1)
        }
    }

    @Test("Cards read the same small picture as the round photos and never ask a server for a larger one", arguments: [
        1.0, 2, 2.608, 3,
    ])
    func pictureSize(displayScale: Double) {
        for side in [88.0, 104, 108, 114, 128, 132, 148, 160, 172, 400] {
            let pictureSide = HomeArtistCardLayout.pictureSide(cardSide: side, displayScale: displayScale)
            #expect(pictureSide <= side)
            // 封面视图按「点数 × 倍率」向上取整挑档，这个数过了 480 才会去要大图，384 是它前面那一档。
            let pixels = Int((pictureSide * displayScale).rounded(.up))
            #expect(pixels <= 384)
            #expect(ArtistArtworkResolutionPolicy.requestedPixels(for: 384) == SubsonicArtworkPolicy.thumbnailPixels)
            if side * displayScale <= 384 { #expect(pictureSide == side, "\(side)") }
        }
        #expect(HomeArtistCardLayout.pictureSide(cardSide: 132, displayScale: 3) == 128)
        #expect(HomeArtistCardLayout.pictureSide(cardSide: 0, displayScale: 3) == 0)
        #expect(HomeArtistCardLayout.pictureSide(cardSide: 120, displayScale: 0) == 120)
    }

    @Test("The masthead fits inside the leading side of the diagonal band and formats ranks", arguments: [
        88.0, 100, 114, 120, 132, 148, 160, 172,
    ])
    func mastheadGeometryAndRanks(side: Double) {
        let layout = HomeArtistCardLayout(side: side)
        let masthead = layout.masthead
        #expect(masthead.showsMetaRow)
        #expect(masthead.topPadding + masthead.titleFontSize + masthead.lineSpacing + masthead.metaFontSize <= layout.bandLeadingHeight)
        #expect(masthead.watermarkFontSize > masthead.titleFontSize)
        #expect(HomeArtistCardLayout(side: 60).masthead.showsMetaRow == false)
        #expect(HomeArtistCardLayout(side: 0).masthead.titleFontSize == 0)
        #expect(HomeArtistCardLayout.rankText(1) == "01")
        #expect(HomeArtistCardLayout.rankText(12) == "12")
        #expect(HomeArtistCardLayout.rankText(105) == "105")
        #expect(HomeArtistCardLayout.rankText(0) == nil)
        #expect(HomeArtistCardLayout.rankText(nil) == nil)
    }

    @Test("Only clean portraits that cross the diagonal without covering the album label pop out in 3D")
    func cutoutPopOutPolicy() {
        // 居中半身人像：头顶越过斜切线，不压左上角文字。
        let centeredPortrait = HomeArtistCutoutPolicy.shouldPopOut(
            maskWidth: 100, maskHeight: 100, aspectRatio: 1.0, hasAlbumSubtitle: true
        ) { col, row in
            let dx = Double(col - 54) / 22.0
            let dy = Double(row - 52) / 38.0
            return dx * dx + dy * dy <= 1.0
        }
        #expect(centeredPortrait)

        // 非人像（如贴纸插画）：前景为 0，退回几何斜切。
        let noPerson = HomeArtistCutoutPolicy.shouldPopOut(
            maskWidth: 100, maskHeight: 100, aspectRatio: 1.0, hasAlbumSubtitle: true
        ) { _, _ in false }
        #expect(!noPerson)

        // 远景小人物全部在斜切线以下：无需生成破界覆叠层。
        let belowDiagonal = HomeArtistCutoutPolicy.shouldPopOut(
            maskWidth: 100, maskHeight: 100, aspectRatio: 1.0, hasAlbumSubtitle: false
        ) { col, row in
            (35...65).contains(col) && (58...95).contains(row)
        }
        #expect(!belowDiagonal)

        // 满画幅特写（>82%）不破界，避免把整条斜切顶栏盖没。
        let macroBlob = HomeArtistCutoutPolicy.shouldPopOut(
            maskWidth: 100, maskHeight: 100, aspectRatio: 1.0, hasAlbumSubtitle: false
        ) { col, row in
            (2...97).contains(col) && (2...97).contains(row)
        }
        #expect(!macroBlob)

        // 偏左高人像：有专辑副标题时若大面积压住专辑数字则避让；无副标题时允许破界。
        let farLeftMask: (Int, Int) -> Bool = { col, row in
            (6...40).contains(col) && (2...75).contains(row)
        }
        #expect(!HomeArtistCutoutPolicy.shouldPopOut(
            maskWidth: 100, maskHeight: 100, aspectRatio: 1.0, hasAlbumSubtitle: true, isForeground: farLeftMask
        ))
        #expect(HomeArtistCutoutPolicy.shouldPopOut(
            maskWidth: 100, maskHeight: 100, aspectRatio: 1.0, hasAlbumSubtitle: false, isForeground: farLeftMask
        ))

        // 原图顶边本身已把人物头顶截平的特写不做破界，避免在色带半空露出横切边缘。
        let severedTop: (Int, Int) -> Bool = { col, row in
            (36...74).contains(col) && (0...85).contains(row)
        }
        #expect(!HomeArtistCutoutPolicy.shouldPopOut(
            maskWidth: 100, maskHeight: 100, aspectRatio: 1.0, hasAlbumSubtitle: true, isForeground: severedTop
        ))
    }
}

@Suite("Home artists: colours of a portrait card")
struct HomeArtistCardToneTests {
    private static let vivid: [String: LiquidBackdropColor] = [
        "red": .init(red: 0.95, green: 0.08, blue: 0.10),
        "amber": .init(red: 0.88, green: 0.66, blue: 0.05),
        "yellow": .init(red: 1, green: 1, blue: 0),
        "green": .init(red: 0.10, green: 0.80, blue: 0.20),
        "teal": .init(red: 0.05, green: 0.55, blue: 0.55),
        "blue": .init(red: 0.05, green: 0.10, blue: 0.95),
        "violet": .init(red: 0.55, green: 0.10, blue: 0.85),
        "wine": .init(red: 0.24, green: 0.05, blue: 0.09),
    ]

    @Test("The band keeps the hue of the photo")
    func bandKeepsTheHue() {
        for (name, color) in Self.vivid {
            for isDark in [false, true] {
                let band = HomeArtistCardTone.tone(for: .picture(color), isDark: isDark).band
                let distance = abs(band.hsl.hue - color.hsl.hue)
                #expect(min(distance, 1 - distance) < 0.09, "\(name) dark=\(isDark)")
                #expect(saturation(band) > 0.08, "\(name) has to stay recognisable")
            }
        }
    }

    @Test("Bands are calm, and a whole row of them is equally bright")
    func bandsAreCalm() {
        for isDark in [false, true] {
            let bands = Self.vivid.values.map { HomeArtistCardTone.tone(for: .picture($0), isDark: isDark).band }
            for band in bands { #expect(saturation(band) < 0.5) }
            let brightness = bands.map(ProgressArtworkGradientPolicy.relativeLuminance)
            #expect((brightness.max() ?? 1) - (brightness.min() ?? 0) < 0.08, "dark=\(isDark)")
        }
        let light = luminance(.picture(.init(red: 0.2, green: 0.3, blue: 0.9)), isDark: false)
        let dark = luminance(.picture(.init(red: 0.2, green: 0.3, blue: 0.9)), isDark: true)
        #expect(dark < light, "On the black page the band is dimmer")
        #expect(light < 0.62, "It must not melt into a white page")
        #expect(dark > 0.25, "It must not sink into a black page")
    }

    @Test("Black and white photos get a grey band, greyish ones are not made colourful")
    func greyPhotos() {
        for isDark in [false, true] {
            let grey = HomeArtistCardTone.tone(for: .colorless, isDark: isDark)
            #expect(saturation(grey.band) < 0.01)
            #expect(HomeArtistCardTone.tone(for: .pending, isDark: isDark) == grey, "Nothing changes colour twice")
            let nearlyGrey = LiquidBackdropColor(red: 0.50, green: 0.505, blue: 0.51)
            #expect(HomeArtistCardTone.tone(for: .picture(nearlyGrey), isDark: isDark).band == grey.band)
        }
    }

    @Test("Of a cover's own colours the first one that is not grey counts")
    func coversWithoutReadablePixels() {
        let navy = LiquidBackdropColor(red: 0.04, green: 0.10, blue: 0.23)
        let gold = LiquidBackdropColor(red: 1, green: 0.84, blue: 0.29)
        let black = LiquidBackdropColor(red: 0.04, green: 0.04, blue: 0.045)
        let white = LiquidBackdropColor(red: 1, green: 1, blue: 1)
        // 背景色排在最前面，字再鲜艳也轮不到它。
        #expect(HomeArtistCardTone.Source(artworkColors: [navy, white, gold]) == .picture(navy))
        #expect(HomeArtistCardTone.Source(artworkColors: [black, white, gold]) == .picture(gold))
        #expect(HomeArtistCardTone.Source(artworkColors: [black, white]) == .colorless)
        #expect(HomeArtistCardTone.Source(artworkColors: []) == .colorless, "Not every cover comes with colours")
    }

    @Test("Without a picture the card gets a colour from the name, the same one every time")
    func namesHaveAColour() {
        // 色相是按 FNV-1a 另外算好的，不能改成调用被测的代码。
        let expected: [(name: String, hue: Double)] = [
            ("Paper Lantern", 5), ("林间信号", 2), ("Adeline Whitfield", 11), ("", 9),
        ]
        for (name, index) in expected {
            let tone = HomeArtistCardTone.tone(for: .name(name), isDark: false)
            #expect(abs(perceptualHue(tone.band) - index * 30) < 1.5, "\(name)")
            #expect(HomeArtistCardTone.tone(for: .name("  \(name.uppercased()) "), isDark: false) == tone, "\(name)")
            #expect(saturation(tone.band) > 0.08)
        }
        let hues = Set((0..<200).map { Int(perceptualHue(HomeArtistCardTone.tone(for: .name("Singer \($0)"), isDark: false).band).rounded()) })
        #expect(hues.count >= 10, "Neighbouring cards should not all look the same")
    }

    @Test("The initial can be read on its ground in light and dark, and the masthead ink can be read on the band")
    func initialsAndMastheadInksAreReadable() {
        let sources: [HomeArtistCardTone.Source] = Self.vivid.values.map(HomeArtistCardTone.Source.picture)
            + (0..<60).map { .name("Singer \($0)") }
            + [.pending, .colorless]
        for isDark in [false, true] {
            for source in sources {
                let tone = HomeArtistCardTone.tone(for: source, isDark: isDark)
                let letter = ProgressArtworkGradientPolicy.relativeLuminance(tone.letter)
                let ground = ProgressArtworkGradientPolicy.relativeLuminance(tone.ground)
                #expect((max(letter, ground) + 0.05) / (min(letter, ground) + 0.05) > 4.5, "\(source) dark=\(isDark)")
                let band = ProgressArtworkGradientPolicy.relativeLuminance(tone.band)
                let ink = ProgressArtworkGradientPolicy.relativeLuminance(tone.ink)
                let secondary = ProgressArtworkGradientPolicy.relativeLuminance(tone.secondaryInk)
                let posterBlock = ProgressArtworkGradientPolicy.relativeLuminance(tone.posterBlock)
                let posterInk = ProgressArtworkGradientPolicy.relativeLuminance(tone.posterInk)
                #expect((max(band, ink) + 0.05) / (min(band, ink) + 0.05) > 4.5, "Masthead ink \(source) dark=\(isDark)")
                #expect((max(band, secondary) + 0.05) / (min(band, secondary) + 0.05) > 3.0, "Masthead meta \(source) dark=\(isDark)")
                #expect((max(posterBlock, posterInk) + 0.05) / (min(posterBlock, posterInk) + 0.05) > 4.5, "Poster ink \(source) dark=\(isDark)")
                #expect(tone.band != tone.ground, "The band has to stand out from the ground")
            }
        }
    }

    @Test("The initial is the first letter, digit or character of the name")
    func monograms() {
        #expect(HomeArtistCardTone.monogram(for: "paper lantern") == "P")
        #expect(HomeArtistCardTone.monogram(for: "  “Élodie”") == "É")
        #expect(HomeArtistCardTone.monogram(for: "林间信号") == "林")
        #expect(HomeArtistCardTone.monogram(for: "북쪽 창가") == "북")
        #expect(HomeArtistCardTone.monogram(for: "7 Harbors") == "7")
        #expect(HomeArtistCardTone.monogram(for: "") == nil)
        #expect(HomeArtistCardTone.monogram(for: " …—! ") == nil)
    }

    private func luminance(_ source: HomeArtistCardTone.Source, isDark: Bool) -> Double {
        ProgressArtworkGradientPolicy.relativeLuminance(HomeArtistCardTone.tone(for: source, isDark: isDark).band)
    }

    private func saturation(_ color: LiquidBackdropColor) -> Double {
        let brightest = max(color.red, color.green, color.blue)
        return brightest > 0 ? (brightest - min(color.red, color.green, color.blue)) / brightest : 0
    }

    /// 0…360，和被测代码里的色相同一种量法，换成度。
    private func perceptualHue(_ color: LiquidBackdropColor) -> Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let (red, green, blue) = (linear(color.red), linear(color.green), linear(color.blue))
        let long = cbrt(0.4122214708 * red + 0.5363325363 * green + 0.0514459929 * blue)
        let medium = cbrt(0.2119034982 * red + 0.6806995451 * green + 0.1073969566 * blue)
        let short = cbrt(0.0883024619 * red + 0.2817188376 * green + 0.6299787005 * blue)
        let a = 1.9779984951 * long - 2.4285922050 * medium + 0.4505937099 * short
        let b = 0.0259040371 * long + 0.7827717662 * medium - 0.8086757660 * short
        let degrees = atan2(b, a) * 180 / .pi
        return degrees < -1.5 ? degrees + 360 : degrees
    }
}
