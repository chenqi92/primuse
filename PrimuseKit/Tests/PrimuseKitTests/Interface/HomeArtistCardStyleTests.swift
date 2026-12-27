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
        #expect(HomeArtistStyle.allCases.map(\.rawValue) == ["round", "portraitCard"])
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
        layout.artistStyle = .portraitCard
        #expect(layout.supportsCoverSize(for: .topArtists))
        layout.setStyle(.grid, for: .topArtists)
        #expect(!layout.supportsCoverSize(for: .topArtists))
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
}

@Suite("Home artists: how a portrait card is divided")
struct HomeArtistCardLayoutTests {
    @Test("A colour band on the upper third, the picture below it, no gap in between", arguments: [
        88.0, 100, 104, 107.5, 119.33, 132, 160, 172,
    ])
    func bandAndPicture(side: Double) {
        let layout = HomeArtistCardLayout(side: side)
        #expect(layout.bandHeight == layout.bandHeight.rounded(), "\(side)")
        #expect(abs(layout.bandHeight - side / 3) <= 0.5)
        #expect(layout.bandHeight + layout.pictureHeight == side)
    }

    @Test("A square photo keeps the head and is cut below the shoulders")
    func squarePhotos() {
        let layout = HomeArtistCardLayout(side: 132)
        let frame = layout.pictureFrame(aspectRatio: 1)
        #expect(frame == layout.pictureFrame(aspectRatio: nil), "The photo must not jump when it arrives")
        #expect(frame.height == 132)
        #expect(abs(frame.offset + 6.6) < 0.001)
        // 上面让掉一点点，下面多裁。
        let hiddenBelow = frame.height + frame.offset - layout.pictureHeight
        #expect(hiddenBelow > -frame.offset * 4)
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

    @Test("The discography stack stays inside the trailing half of the band, and hides on micro glyphs", arguments: [
        88.0, 100, 114, 120, 132, 148, 160, 172,
    ])
    func discographyStackGeometry(side: Double) {
        let layout = HomeArtistCardLayout(side: side)
        let stack = layout.discographyStack
        #expect(stack.coverSide > 0)
        #expect(stack.coverSide < layout.bandHeight - 4)
        let threeWidth = stack.totalWidth(count: 3)
        let minX = side - stack.trailingInset - threeWidth
        #expect(minX > side * 0.5, "The left half and center of the band remain clear at \(side)")
        #expect(stack.totalWidth(count: 0) == 0)
        #expect(stack.totalWidth(count: 9) == threeWidth)
        #expect(HomeArtistCardLayout(side: 15).discographyStack.coverSide == 0)
        #expect(HomeArtistCardLayout(side: 38).discographyStack.coverSide > 0)
    }
}

@Suite("Home artists: distinct album covers for the discography stack")
struct HomeArtistDiscographyPolicyTests {
    @Test("Tracks from the same album or sharing one cover file collapse to a single cover")
    func deduplicatesAlbumsAndSharedCoverReferences() {
        let songs = [
            Song(id: "s1", title: "Track 1", albumID: "alb-1", albumTitle: "Fantasy", artistName: "Jay",
                 trackNumber: 2, fileFormat: .flac, filePath: "/Jay/Fantasy/01.flac", sourceID: "nas"),
            Song(id: "s2", title: "Track 2", albumID: "alb-1", albumTitle: "Fantasy", artistName: "Jay",
                 trackNumber: 1, fileFormat: .flac, filePath: "/Jay/Fantasy/02.flac", sourceID: "nas"),
            Song(id: "s3", title: "Shared Cover A", albumID: "alb-2", albumTitle: "Album Two", artistName: "Jay",
                 fileFormat: .flac, filePath: "/Jay/Two/01.flac", sourceID: "nas", coverArtFileName: "/Jay/cover.jpg"),
            Song(id: "s4", title: "Shared Cover B", albumID: "alb-3", albumTitle: "Album Three", artistName: "Jay",
                 fileFormat: .flac, filePath: "/Jay/Three/01.flac", sourceID: "nas", coverArtFileName: "/Jay/cover.jpg"),
        ]
        let candidates = HomeArtistDiscographyPolicy.candidates(artistID: "artist-jay", songs: songs)
        #expect(candidates.count == 2)
        let fantasy = candidates.first { $0.albumID == "alb-1" }
        #expect(fantasy?.song.id == "s2", "Picks track 1 as the album representative")
    }

    @Test("A borrowed single album cover is not repeated in the top band, while other albums still appear")
    func excludesBorrowedFallbackAlbum() {
        let albumA1 = Song(id: "a1", title: "A1", albumID: "alb-a", albumTitle: "First", artistName: "Singer",
                           fileFormat: .mp3, filePath: "/First/01.mp3", sourceID: "src")
        let albumA2 = Song(id: "a2", title: "A2", albumID: "alb-a", albumTitle: "First", artistName: "Singer",
                           fileFormat: .mp3, filePath: "/First/02.mp3", sourceID: "src")
        #expect(HomeArtistDiscographyPolicy.candidates(
            artistID: "singer", songs: [albumA1, albumA2], borrowedSong: albumA1
        ).isEmpty)

        let albumB = Song(id: "b1", title: "B1", albumID: "alb-b", albumTitle: "Second", artistName: "Singer",
                          fileFormat: .mp3, filePath: "/Second/01.mp3", sourceID: "src")
        let albumC = Song(id: "c1", title: "C1", albumID: "alb-c", albumTitle: "Third", artistName: "Singer",
                          fileFormat: .mp3, filePath: "/Third/01.mp3", sourceID: "src")
        let remaining = HomeArtistDiscographyPolicy.candidates(
            artistID: "singer", songs: [albumA1, albumA2, albumB, albumC], borrowedSong: albumA1
        )
        #expect(Set(remaining.compactMap(\.albumID)) == ["alb-b", "alb-c"])
        #expect(remaining == HomeArtistDiscographyPolicy.candidates(
            artistID: "singer", songs: [albumC, albumB, albumA2, albumA1], borrowedSong: albumA1
        ), "Order is deterministic regardless of input track order")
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

    @Test("The initial can be read on its ground in light and dark")
    func initialsAreReadable() {
        let sources: [HomeArtistCardTone.Source] = (0..<60).map { .name("Singer \($0)") } + [.pending]
        for isDark in [false, true] {
            for source in sources {
                let tone = HomeArtistCardTone.tone(for: source, isDark: isDark)
                let letter = ProgressArtworkGradientPolicy.relativeLuminance(tone.letter)
                let ground = ProgressArtworkGradientPolicy.relativeLuminance(tone.ground)
                #expect((max(letter, ground) + 0.05) / (min(letter, ground) + 0.05) > 4.5, "\(source) dark=\(isDark)")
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
