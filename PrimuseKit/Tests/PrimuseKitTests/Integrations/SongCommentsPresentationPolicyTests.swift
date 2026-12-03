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
