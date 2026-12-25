#if os(iOS)
import PrimuseKit
import SwiftUI

/// 播放页上关于歌曲电台的那一句：正在生成、在等服务器、开始了、没找到。收起播放页后由底部的提示条接着说
/// （`SongRadioStarter`）。同一块地方一次只说一句：正说着别的（播放出错、歌词对不上）时先不画，等它说完。
struct SongRadioPlayerNotice: View {
    var isCovered = false

    @Environment(\.playerSurfaceIsAwake) private var isAwake
    @State private var spot = UUID()
    private let starter = SongRadioStarter.shared

    /// 画不画得出；播放页收着是 nil。
    private var showsNotice: Bool? { isAwake ? !isCovered : nil }

    var body: some View {
        ZStack(alignment: .top) {
            // 没有话要说时也得有个东西在，「出现」「消失」才会来。
            Color.clear.frame(width: 0, height: 0)
            if showsNotice == true, let notice = starter.pageNotice {
                capsule(notice)
                    .padding(.bottom, 8)
                    .pmToastTransition(edge: .top)
            }
        }
        .onAppear { starter.pageSpot(spot, showsNotice: showsNotice) }
        .onChange(of: showsNotice) { _, shows in starter.pageSpot(spot, showsNotice: shows) }
        .onDisappear { starter.pageSpot(spot, showsNotice: nil) }
    }

    @ViewBuilder
    private func capsule(_ notice: PMToastItem) -> some View {
        if let action = notice.action {
            PMToastCapsule(
                message: notice.message, systemImage: notice.systemImage, showsProgress: notice.showsProgress,
                isCompact: true
            ) {
                Spacer(minLength: 8)
                PMToastActionButton(title: action.title) { action.perform() }
            }
        } else {
            PMToastCapsule(
                message: notice.message, systemImage: notice.systemImage, showsProgress: notice.showsProgress,
                isCompact: true
            ) {
                EmptyView()
            }
        }
    }
}

/// 普通播放页（含全屏歌词）上的那一处：浮在各种版式上面，不挤动版面。全屏效果里的另有一处，排在它顶上那一列里。
/// 歌词开关和出错提示只在这一层读，整页不跟着重算。
struct SongRadioPageNotice: View {
    let lyrics: NowPlayingLyricsPresentation
    let placement: SongRadioNoticePlacement

    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        let showsLyrics = lyrics.isVisible
        let showsError = player.lastPlaybackError != nil && placement.showsErrorsOnTop(showsLyrics: showsLyrics)
        SongRadioPlayerNotice(isCovered: showsError || lyrics.showsCheckPrompt)
            .padding(.horizontal, 16)
            .padding(.top, placement.topInset(showsLyrics: showsLyrics))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// 那一句放在哪里。等服务器可能要一分多钟，压着哪颗键，哪颗键就一直点不到，所以放在顶上那排按钮的下面。
struct SongRadioNoticePlacement: Equatable {
    /// 状态栏、灵动岛那一截有多高。
    let safeTop: CGFloat
    /// 竖版播放器（Duo 分栏的每一栏也是）、手机横屏那副骨架，或者 iPad 横屏的两栏。
    let layoutMode: NowPlayingPlayerLayoutMode
    /// 开着转轮：竖屏顶上多一行转盘和「回到播放器」。
    let hasCarouselDial: Bool
    let isLyricsImmersive: Bool

    /// 离播放页顶端多远。
    func topInset(showsLyrics: Bool) -> CGFloat {
        // 横屏和全屏歌词顶上是一排 44 高的圆钮，上沿离安全区 8；下面再隔 8。
        if layoutMode != .portrait || (showsLyrics && isLyricsImmersive) { return max(safeTop, 10) + 60 }
        // 竖屏歌词：把手那一行（21）下面是小封面、歌名和几颗键（44 加下边距 6）。
        if showsLyrics { return safeTop + 79 }
        // 竖屏封面：顶上只有把手；开着转轮时是转盘那一行（上沿 4、高 34）。
        return safeTop + (hasCarouselDial ? 46 : 28)
    }

    /// 这副版式出错时在顶上说：手机横屏不说，全屏歌词和铺满的歌词也不说。
    func showsErrorsOnTop(showsLyrics: Bool) -> Bool {
        switch layoutMode {
        case .portrait: !(showsLyrics && isLyricsImmersive)
        case .wideLandscape: !showsLyrics
        case .compactLandscape: false
        }
    }
}
#endif
