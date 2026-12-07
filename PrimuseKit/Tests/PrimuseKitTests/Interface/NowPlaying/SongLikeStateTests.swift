import Foundation
import Testing
@testable import PrimuseKit

@Suite("Combined like / dislike control")
struct SongLikeStateTests {
    /// 曲库那一侧的两份记录,按曲库的规矩写:标不喜欢时先取消喜欢;两份都有时按喜欢算。
    private struct Records: Equatable {
        var liked: Bool
        var disliked: Bool

        var state: SongLikeState { SongLikeState(isLiked: liked, isDisliked: disliked && !liked) }

        mutating func apply(_ write: SongLikeWrite) {
            switch write {
            case .setLiked(let value):
                liked = value
            case .setDisliked(let value):
                if value { liked = false }
                disliked = value
            }
        }
    }

    @Test("Liked wins when both records exist, as in the library")
    func stateFromRecords() {
        #expect(SongLikeState(isLiked: false, isDisliked: false) == .neither)
        #expect(SongLikeState(isLiked: true, isDisliked: false) == .liked)
        #expect(SongLikeState(isLiked: false, isDisliked: true) == .disliked)
        #expect(SongLikeState(isLiked: true, isDisliked: true) == .liked)
    }

    @Test("A tap cycles neither, liked, disliked and back to neither")
    func tapCycle() {
        var state = SongLikeState.neither
        var seen: [SongLikeState] = []
        for _ in 0..<3 {
            state = state.next(dislikeAvailable: true)
            seen.append(state)
        }
        #expect(seen == [.liked, .disliked, .neither])
    }

    @Test("Without dislike the tap only toggles like")
    func tapCycleWithoutDislike() {
        #expect(SongLikeState.neither.next(dislikeAvailable: false) == .liked)
        #expect(SongLikeState.liked.next(dislikeAvailable: false) == .neither)
        // 别的设备标过的不喜欢,这里点一下回到都不选。
        #expect(SongLikeState.disliked.next(dislikeAvailable: false) == .neither)
    }

    @Test("The long-press menu lists all three states in order")
    func menuChoices() {
        #expect(SongLikeState.menuChoices == [.neither, .liked, .disliked])
        #expect(SongLikeState.menuChoices.map(\.titleKey) == ["like_state_neither", "like_state_liked", "like_state_disliked"])
        // 选现在这一档什么都不写。
        for state in SongLikeState.allCases {
            #expect(state.writes(to: state).isEmpty)
        }
    }

    @Test("Every change lands on the target and is never liked and disliked at once")
    func writesReachTheTargetWithoutBothRecords() {
        let starts = [
            Records(liked: false, disliked: false),
            Records(liked: true, disliked: false),
            Records(liked: false, disliked: true),
            // 两台设备合并来的:喜欢盖着一份旧的不喜欢。
            Records(liked: true, disliked: true),
        ]
        for start in starts {
            for target in SongLikeState.allCases where target != start.state {
                var records = start
                for write in start.state.writes(to: target) {
                    records.apply(write)
                    let both = records.liked && records.disliked
                    #expect(!both, "\(start) -> \(target) passed through both records")
                }
                #expect(records.state == target, "\(start) -> \(target)")
                #expect(records.liked == (target == .liked), "\(start) -> \(target)")
                #expect(records.disliked == (target == .disliked), "\(start) -> \(target)")
            }
        }
    }

    @Test("Writes remove before they add")
    func writeOrder() {
        #expect(SongLikeState.neither.writes(to: .liked) == [.setLiked(true)])
        #expect(SongLikeState.neither.writes(to: .disliked) == [.setDisliked(true)])
        #expect(SongLikeState.liked.writes(to: .disliked) == [.setLiked(false), .setDisliked(true)])
        #expect(SongLikeState.liked.writes(to: .neither) == [.setLiked(false), .setDisliked(false)])
        #expect(SongLikeState.disliked.writes(to: .liked) == [.setDisliked(false), .setLiked(true)])
        #expect(SongLikeState.disliked.writes(to: .neither) == [.setDisliked(false)])
    }

    @Test("Icons follow the like icon style")
    func symbols() {
        #expect(SongLikeState.allCases.map { $0.symbol(style: .heart) } == ["heart", "heart.fill", "heart.slash.fill"])
        #expect(SongLikeState.allCases.map { $0.symbol(style: .star) } == ["star", "star.fill", "star.slash.fill"])
    }

    @Test("The raw value is stable and a layout that holds it round-trips")
    func layoutWithTheCombinedControl() {
        #expect(NowPlayingControlAction.likeDislike.rawValue == "likeDislike")
        let header = NowPlayingControlLayout.decode(#"{"slots":{"header":"likeDislike"}}"#)
        #expect(header.action(in: .header) == .likeDislike)
        #expect(!header.placedActions.contains(.like))
        let bar = NowPlayingControlLayout.decode(#"{"bar":["lyrics","likeDislike","queue"]}"#)
        #expect(bar.bar == [.lyrics, .likeDislike, .queue])
        let placed = NowPlayingControlLayout.default.placing(.likeDislike, at: .bar(3))
        #expect(NowPlayingControlLayout.decode(placed.encoded()) == placed)
        #expect(placed.encoded().contains("likeDislike"))
        // 可以和分开的喜欢键同时摆。
        #expect(placed.action(in: .header) == .like)
        #expect(placed.bar.last == .likeDislike)
    }

    @Test("With the combined control on the page the More menu keeps dislike and does not add like")
    func moreMenu() {
        let layout = NowPlayingControlLayout.default.placing(.likeDislike, at: .slot(.header))
        #expect(layout.action(in: .header) == .likeDislike)
        // 喜欢在合成的那一颗里点得到,不往「更多」里补。
        #expect(!layout.menuFallback(on: .portrait).contains(.like))
        // 「更多」里的「不喜欢」(标完切歌)照样留着。
        #expect(!layout.menuSuppressed(on: .portrait).contains(.dislike))
        #expect(!NowPlayingControlAction.likeDislike.duplicatesMenuItem)
        // 合成的那一颗这块版面上看不见时,喜欢照旧补进「更多」。
        let hidden = NowPlayingControlLayout.default
            .placing(nil, at: .slot(.header))
            .placing(.likeDislike, at: .bar(3))
        let narrow = NowPlayingControlSurface.compactLandscape(showsTransportEdges: true, leadingLimit: 1)
        #expect(!hidden.visibleActions(on: narrow).contains(.likeDislike))
        #expect(hidden.menuFallback(on: narrow).contains(.like))
        #expect(!hidden.menuFallback(on: .portrait).contains(.like))
    }

    @Test("The fullscreen effect page can hold the combined control")
    func effectPage() {
        #expect(NowPlayingEffectPlayerControls.allows(.likeDislike))
    }
}
