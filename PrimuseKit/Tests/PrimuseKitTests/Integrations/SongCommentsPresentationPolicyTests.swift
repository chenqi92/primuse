import Foundation
import Testing
@testable import PrimuseKit

@Suite("SongCommentsPresentationPolicy")
struct SongCommentsPresentationPolicyTests {
    @Test("the comments entry exists with a comment server, with own comments, or both")
    func entryFollowsServersOrOwnComments() {
        #expect(!SongCommentsPresentationPolicy.offersComments(hasEnabledServers: false, ownCommentsEnabled: false))
        #expect(SongCommentsPresentationPolicy.offersComments(hasEnabledServers: true, ownCommentsEnabled: false))
        #expect(SongCommentsPresentationPolicy.offersComments(hasEnabledServers: false, ownCommentsEnabled: true))
        #expect(SongCommentsPresentationPolicy.offersComments(hasEnabledServers: true, ownCommentsEnabled: true))
    }

    @Test("spoken word and live radio never offer comments")
    func spokenWordAndRadioHaveNoComments() {
        for servers in [false, true] {
            for own in [false, true] {
                #expect(!SongCommentsPresentationPolicy.isAvailable(
                    hasEnabledServers: servers, ownCommentsEnabled: own, isSpokenWord: true, isLiveRadio: false))
                #expect(!SongCommentsPresentationPolicy.isAvailable(
                    hasEnabledServers: servers, ownCommentsEnabled: own, isSpokenWord: false, isLiveRadio: true))
                #expect(SongCommentsPresentationPolicy.isAvailable(
                    hasEnabledServers: servers, ownCommentsEnabled: own, isSpokenWord: false, isLiveRadio: false)
                    == (servers || own))
            }
        }
    }

    @Test("the comments page uses two columns only on wide, not short, canvases")
    func twoColumnsOnWideCanvases() {
        // iPhone 竖握、iPhone Duo 外屏竖握、内屏竖握的半屏都不分栏。
        for width in [393.0, 440, 466, 669, 699] {
            #expect(!SongCommentsPresentationPolicy.usesTwoColumns(width: width, isCompactHeight: false), "\(width)")
        }
        // Duo 内屏横握(约 890 / 951)、iPad 整页弹框分两栏。
        for width in [700.0, 890, 951, 1024] {
            #expect(SongCommentsPresentationPolicy.usesTwoColumns(width: width, isCompactHeight: false), "\(width)")
        }
        // 普通 iPhone 横握再宽也是紧凑高度,保持一栏。
        #expect(!SongCommentsPresentationPolicy.usesTwoColumns(width: 956, isCompactHeight: true))
        #expect(!SongCommentsPresentationPolicy.usesTwoColumns(width: .infinity, isCompactHeight: false))
    }

    @Test("the leading column stays readable and leaves the rest to all comments")
    func leadingColumnWidth() {
        #expect(SongCommentsPresentationPolicy.leadingColumnWidth(totalWidth: 700) == 320)
        #expect(SongCommentsPresentationPolicy.leadingColumnWidth(totalWidth: 890) == 890 * 0.44)
        #expect(SongCommentsPresentationPolicy.leadingColumnWidth(totalWidth: 1194) == 420)
        #expect(SongCommentsPresentationPolicy.leadingColumnWidth(totalWidth: 0) == 0)
    }

    @Test("the carousel keeps its comments face when only own comments are on")
    func carouselKeepsCommentsFaceForOwnComments() {
        var config = NowPlayingCarouselConfiguration.default
        config.insert(.comments, on: .trailing)
        let offers = SongCommentsPresentationPolicy.offersComments(hasEnabledServers: false, ownCommentsEnabled: true)
        let visible = config.visible(
            cardSettings: NowPlayingCarouselCardSettings(),
            in: NowPlayingCarouselCardContext(offersComments: offers)
        )
        #expect(visible.trailing.contains(.comments))
    }
}
