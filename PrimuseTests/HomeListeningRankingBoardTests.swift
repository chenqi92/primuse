import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 首页「听歌排行」里,领奖台和名次榜什么时候左右排、什么时候上下叠。
@MainActor
final class HomeListeningRankingBoardTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        try await super.tearDown()
    }

    /// iPhone Duo 内屏横握:这一块占到整行时和 iPad 一样左右排,占半栏时放不下、上下叠;手机竖着拿照旧上下叠。
    func testUnfoldedPhoneGoesSideBySideOnlyInAFullRow() async throws {
        for (canvas, width, isSideBySide) in [
            (.wide, 827, true), (.wide, 766, true), (.wide, 393.5, false), (.wide, 363, false),
            (.narrow, 426, false), (.narrow, 353, false),
        ] as [(HomeGridCanvas, CGFloat, Bool)] {
            let probe = BoardProbe()
            try await host(BoardHarness(canvas: canvas, width: width, probe: probe))
            let label = "\(canvas.rawValue) \(width)"
            let podium = try XCTUnwrap(probe.podium, label)
            let card = try XCTUnwrap(probe.card, label)
            if isSideBySide {
                XCTAssertGreaterThanOrEqual(card.minX, podium.maxX, label)
                XCTAssertEqual(card.minY, podium.minY, accuracy: 1, label)
            } else {
                XCTAssertGreaterThanOrEqual(card.minY, podium.maxY, label)
            }
            XCTAssertLessThanOrEqual(max(podium.maxX, card.maxX), width + 1, "\(label):比这一栏还宽,首页会被撑开")
        }
    }

    func testSwipeCategoryStopsAtEdgesAndRespectsDirectionAndReversal() {
        let target = HomeListeningRankingSection.swipeTarget
        XCTAssertEqual(target(.songs, -80, 0, false), .artists)
        XCTAssertEqual(target(.artists, -44, -950, false), .albums)
        XCTAssertEqual(target(.albums, -85, 0, false), .folders)
        XCTAssertEqual(target(.folders, -110, 0, false), .folders)
        XCTAssertEqual(target(.songs, 90, 0, false), .songs)
        XCTAssertEqual(target(.artists, 90, 0, true), .albums)
        XCTAssertEqual(target(.albums, -65, 0, true), .artists)
        XCTAssertEqual(target(.albums, -120, 500, false), .albums)
        XCTAssertEqual(target(.artists, 15, 1000, false), .artists)
    }

    func testExpandedTwentyUsesTheWidthWithoutStretchingHalfABoard() async throws {
        XCTAssertFalse(HomeListeningRankingSection.expandsAcrossBoard(remainingRows: 2, expanded: false))
        for (width, expectedHeight) in [(CGFloat(760), CGFloat(9 * 60)), (CGFloat(385), CGFloat(17 * 60))] {
            let probe = BoardProbe()
            try await host(ListeningRankRows(fullWidth: HomeListeningRankingSection.expandsAcrossBoard(
                remainingRows: 17, expanded: true
            )) {
                ForEach(4...20, id: \.self) { place in
                    Text("Track \(place)").frame(maxWidth: .infinity).frame(height: 60)
                }
            }
            .frame(width: width)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { probe.card = $0 })
            XCTAssertEqual(try XCTUnwrap(probe.card).height, expectedHeight, accuracy: 1)
        }
    }

    /// iPad 和横屏的手机本来就想左右排,和画布是哪一种无关;竖着拿的手机不想。
    func testOtherDevicesKeepTheirChoice() {
        for canvas in HomeGridCanvas.allCases {
            XCTAssertTrue(HomeListeningRankingSection.prefersSideBySide(isPadOrLandscape: true, canvas: canvas), canvas.rawValue)
        }
        XCTAssertFalse(HomeListeningRankingSection.prefersSideBySide(isPadOrLandscape: false, canvas: .narrow))
        XCTAssertTrue(HomeListeningRankingSection.prefersSideBySide(isPadOrLandscape: false, canvas: .wide))
    }

    private func host(_ view: some View) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        self.window?.isHidden = true
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 900, height: 900)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        self.window = window
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
    }
}

@MainActor
private final class BoardProbe {
    var podium: CGRect?
    var card: CGRect?
}

/// 真实的领奖台和名次行,按首页那样交给 `ListeningRankBoardLayout` 排。Duo 内屏上各区块的尺寸等级是紧凑的,
/// 所以 `isPadOrLandscape` 是 false。
private struct BoardHarness: View {
    let canvas: HomeGridCanvas
    let width: CGFloat
    let probe: BoardProbe

    var body: some View {
        ListeningRankBoardLayout(
            prefersSideBySide: HomeListeningRankingSection.prefersSideBySide(isPadOrLandscape: false, canvas: canvas)
        ) {
            ListeningRankPodium(count: 3) { place in
                ListeningRankPodiumColumn(place: place, tintSong: nil) {
                    ListeningRankPodiumHeadline(
                        place: place, title: "Track \(place)", subtitle: "Fixture Artist", playCount: 24 - place, trend: nil
                    ) { size in
                        ListeningRankArtwork(song: nil, size: size)
                    }
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("home.rankingBoard.test")) } action: {
                probe.podium = $0
            }

            VStack(spacing: 0) {
                ForEach(3..<5, id: \.self) { position in
                    ListeningRankRowLabel(
                        position: position, title: "Track \(position)", subtitle: "Fixture Artist",
                        playCount: 12, listenedSeconds: 2_400, trend: nil, share: 0.4
                    ) {
                        ListeningRankArtwork(song: nil, size: 42)
                    }
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("home.rankingBoard.test")) } action: {
                probe.card = $0
            }
        }
        .frame(width: width, alignment: .topLeading)
        .coordinateSpace(.named("home.rankingBoard.test"))
    }
}
