#if os(iOS)
import SwiftUI
import PrimuseKit
import UIKit

struct MiniPlayerView: View {
    var onTap: (() -> Void)? = nil
    var showsNextButton = true
    var showsSubtitle = false

    @Environment(\.pmHeightClass) private var heightClass
    /// 固定条高跟随 Dynamic Type，与 PadNowPlayingAccessory 一致。
    @ScaledMetric(relativeTo: .subheadline) private var contentHeight: CGFloat = 44

    static let artworkSize: CGFloat = 30
    static let artworkCornerRadius: CGFloat = 6
    static let horizontalPadding: CGFloat = 16
    static let willTraverse = Notification.Name("Primuse.miniPlayerWillTraverse")

    /// 全宽迷你条（贴着标签栏的那一条）里缩略图的位置：靠行首、上下居中。播放页的大封面从这里飞出去、收起时落回来。
    static func artworkFrame(inBar bar: CGRect, isRightToLeft: Bool) -> CGRect {
        let x = isRightToLeft ? bar.maxX - horizontalPadding - artworkSize : bar.minX + horizontalPadding
        return CGRect(x: x, y: bar.midY - artworkSize / 2, width: artworkSize, height: artworkSize)
    }

    var body: some View {
        HStack(spacing: 0) {
            MiniPlayerSwipeContent(
                onTap: { onTap?() },
                artworkSize: Self.artworkSize,
                artworkCornerRadius: Self.artworkCornerRadius,
                artworkTrailingSpacing: 8,
                titleFont: .subheadline,
                showsSubtitle: showsSubtitle,
                contentHeight: contentHeight
            )

            MiniPlayerTransportControls(showsNextButton: showsNextButton)
        }
        .padding(.horizontal, Self.horizontalPadding)
        // 手机横屏只收上下留白。条高由 ScaledMetric 决定、传输键仍是 44×44 命中区，
        // 两者都不动，省下来的是纯粹的余白。
        .padding(.vertical, heightClass.value(6, compact: 3))
    }
}

/// 播放页收起、落到迷你条的那一刻。迷你条有好几种外壳（系统底部附件、iPad、极简停靠条），
/// 有的挂在另一个宿主里，收起的一方只管发信号，各处的封面自己接住。
@MainActor
@Observable
final class NowPlayingCollapseSignal {
    private(set) var revision: UInt = 0

    private init() {}
}

extension NowPlayingCollapseSignal {
    static let shared = NowPlayingCollapseSignal()

    func landed() {
        revision &+= 1
    }
}

/// 迷你条胶囊在窗口里的位置:播放页从它长出来、收起时缩回它。iOS 26.1 起胶囊是系统的
/// 底部附件,和播放页不在同一个 SwiftUI 宿主里,SwiftUI 的坐标空间对不上,只能用 UIKit
/// 视图换算到窗口坐标。几种外壳(系统附件、iPad、极简停靠条、旧系统)各挂一个探针,
/// 用的时候取当前挂在窗口上、看得见的那一个。
@MainActor
final class NowPlayingCapsuleGeometry {
    static let shared = NowPlayingCapsuleGeometry()

    struct Placement {
        let bar: CGRect
        let artwork: CGRect
        let cornerRadius: CGFloat
    }

    private final class WeakView {
        weak var view: UIView?
        let artworkCornerRadius: CGFloat?

        init(_ view: UIView, artworkCornerRadius: CGFloat?) {
            self.view = view
            self.artworkCornerRadius = artworkCornerRadius
        }
    }

    private var probes: [WeakView] = []

    private init() {}

    func register(_ view: UIView, artworkCornerRadius: CGFloat? = nil) {
        probes.removeAll { $0.view == nil }
        probes.append(WeakView(view, artworkCornerRadius: artworkCornerRadius))
    }

    private func visibleBar(in window: UIWindow?) -> (UIWindow, CGRect)? {
        probes.removeAll { $0.view == nil }
        for probe in probes.reversed() {
            guard probe.artworkCornerRadius == nil, let view = probe.view, let owner = view.window,
                  window == nil || window === owner, Self.isVisible(view) else { continue }
            let frame = view.convert(view.bounds, to: nil)
            if frame.width > 40, frame.height > 20 { return (owner, frame) }
        }
        return nil
    }

    func frameInWindow() -> CGRect? { visibleBar(in: nil)?.1 }

    /// 系统底栏折叠时可能同时挂着两套布局，只认同一窗口内、落在当前胶囊里的封面。
    func placement(in window: UIWindow?) -> Placement? {
        guard let (owner, bar) = visibleBar(in: window) else { return nil }
        for probe in probes.reversed() {
            guard let radius = probe.artworkCornerRadius, let view = probe.view,
                  view.window === owner, Self.isVisible(view) else { continue }
            let frame = view.convert(view.bounds, to: nil)
            guard frame.width > 1, abs(frame.width - frame.height) < 1,
                  bar.insetBy(dx: -1, dy: -1).contains(frame) else { continue }
            return Placement(bar: bar, artwork: frame, cornerRadius: radius)
        }
        return Placement(bar: bar, artwork: .zero, cornerRadius: 0)
    }

    private static func isVisible(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let candidate = current {
            if candidate.isHidden || candidate.alpha < 0.01 { return false }
            current = candidate.superview
        }
        return true
    }
}

/// 挂在迷你条外壳背后、不接收触摸的探针视图。
struct NowPlayingCapsuleProbe: UIViewRepresentable {
    var artworkCornerRadius: CGFloat?

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        NowPlayingCapsuleGeometry.shared.register(view, artworkCornerRadius: artworkCornerRadius)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// 迷你条封面接住收起的播放页时轻轻弹一下;列表里把歌滑进队列、从菜单设为下一首时也这样弹一下,
/// 告诉人歌落到了这里(`QueueReceiptSignal`)。减少动态效果时不弹。
private struct MiniPlayerLandingPop: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.keyframeAnimator(
            initialValue: 1.0,
            trigger: reduceMotion
                ? 0
                : NowPlayingCollapseSignal.shared.revision &+ QueueReceiptSignal.shared.revision
        ) { view, scale in
            view.scaleEffect(scale)
        } keyframes: { _ in
            KeyframeTrack {
                CubicKeyframe(0.84, duration: 0.08)
                SpringKeyframe(1.0, duration: 0.5, spring: .bouncy(duration: 0.42, extraBounce: 0.12))
            }
        }
    }
}

struct MiniPlayerSwipeContent: View {
    @AppStorage(PlayerAppearancePreferences.miniPlayerLyricsKey) private var miniPlayerLyrics = false
    @AppStorage(PlayerAppearancePreferences.miniPlayerArtistInGapsKey) private var showsArtistInGaps = false
    var onTap: () -> Void
    var artworkSize: CGFloat
    var artworkCornerRadius: CGFloat
    var artworkTrailingSpacing: CGFloat = 10
    var titleFont: Font
    var showsSubtitle = false
    var contentHeight: CGFloat = 44
    /// 极简停靠条：字底下一道进度线，电台这一行写「正在直播」。
    var showsProgress = false
    /// 横滑的跟手反馈;nil 时用自己的一份(测量拖动每帧工作量的测试从外面传进来)。
    var swipeFeedback: MiniPlayerSwipeFeedback? = nil

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.playerCoversContent) private var playerCoversContent
    /// 拖动时每一帧都在变的位移与方向提示放在引用模型里,只由位移修饰符和提示图标读:
    /// 每帧只刷新那两处,封面、标题、副标题、读屏标签和长按菜单不跟着重算。
    @State private var ownSwipeFeedback = MiniPlayerSwipeFeedback()
    private var feedback: MiniPlayerSwipeFeedback { swipeFeedback ?? ownSwipeFeedback }
    @State private var contentWidth: CGFloat = 0
    @Environment(NowPlayingLibraryActions.self) private var sharedLibraryActions: NowPlayingLibraryActions?
    /// 长按菜单收起后保存还在进行(Apple Music 歌加进资料库),所以放在迷你条上,不放在菜单里。
    @State private var fallbackLibraryActions = NowPlayingLibraryActions()
    private var libraryActions: NowPlayingLibraryActions { sharedLibraryActions ?? fallbackLibraryActions }

    var body: some View {
        #if DEBUG
        let _ = MiniPlayerSwipeProbe.contentBodyEvaluated(feedback)
        #endif
        ZStack {
            HStack(spacing: 0) {
                if player.currentItemIsAudiobook {
                    // 书是竖的:同一块槽位里放 3:4 的书封。播客单集的封面是方的,走下面那一支,
                    // 和音乐一样占满槽位、圆角一致。
                    SpokenWordBookCover(
                        song: player.currentSong,
                        width: SpokenWordCoverLayout.width(forHeight: artworkSize),
                        cornerRadius: max(3, artworkCornerRadius * 0.6),
                        decodeSize: artworkSize * 2
                    )
                    .frame(width: artworkSize, height: artworkSize)
                    .modifier(MiniPlayerLandingPop())
                    .padding(.trailing, artworkTrailingSpacing)
                } else if player.currentItemIsAmbient, let song = player.currentSong {
                    // 环境音没有封面时和环境音页的声音卡同一个图案,不是一个灰色音符。
                    CachedArtworkView(
                        coverRef: song.coverArtFileName,
                        songID: song.id,
                        size: artworkSize,
                        cornerRadius: artworkCornerRadius,
                        sourceID: song.sourceID,
                        filePath: song.filePath,
                        fileFormat: song.fileFormat,
                        showsPlaceholder: false,
                        revisionToken: player.coverRevision
                    )
                    .frame(width: artworkSize, height: artworkSize)
                    .background {
                        AmbientSoundArtwork(song: song, symbolScale: 0.46, showsRipples: false)
                            .clipShape(RoundedRectangle(cornerRadius: artworkCornerRadius, style: .continuous))
                    }
                    .modifier(MiniPlayerLandingPop())
                    .padding(.trailing, artworkTrailingSpacing)
                } else {
                    CachedArtworkView(
                        coverRef: player.currentSong?.coverArtFileName,
                        songID: player.currentSong?.id ?? "",
                        size: artworkSize,
                        cornerRadius: artworkCornerRadius,
                        sourceID: player.currentSong?.sourceID,
                        filePath: player.currentSong?.filePath,
                        fileFormat: player.currentSong?.fileFormat,
                        placeholderIcon: isSpokenWord ? "antenna.radiowaves.left.and.right" : "music.note",
                        revisionToken: player.coverRevision
                    )
                    .artworkCrossfade()
                    .modifier(MiniPlayerLandingPop())
                    .background(NowPlayingCapsuleProbe(artworkCornerRadius: artworkCornerRadius))
                    .padding(.trailing, artworkTrailingSpacing)
                }

                VStack(alignment: .leading, spacing: 1) {
                    MarqueeText(
                        text: isSpokenWord ? SpokenWordPlayerText.bookTitle(player) : (player.currentSong?.title ?? ""),
                        font: titleFont.weight(.semibold),
                        isPaused: scenePhase != .active || playerCoversContent
                    )
                    .foregroundStyle(.primary)
                    .contentTransition(.opacity)
                    .allowsHitTesting(false)

                    if showsSubtitle || miniPlayerLyrics, let error = player.lastPlaybackError {
                        // A song picked from a list can fail with the player
                        // closed; this line is the only place left to say why.
                        Text(verbatim: error)
                            .font(.caption2)
                            .lineLimit(1)
                            .foregroundStyle(.orange)
                            .contentTransition(.opacity)
                    } else if showsSubtitle || miniPlayerLyrics, isDownloadingFromICloud, let song = player.currentSong {
                        Label {
                            Text(verbatim: player.iCloudDownloadStatusText(for: song.id))
                        } icon: {
                            Image(systemName: "icloud.and.arrow.down")
                        }
                            .font(.caption2)
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                            .contentTransition(.opacity)
                    } else if isSpokenWord {
                        // 有声内容总带这一行:第几章、本章还剩多久。书名已经在上面了。
                        MiniPlayerSpokenWordSubtitle()
                    } else if showsProgress, player.isLiveRadio {
                        MiniPlayerLiveRadioSubtitle()
                    } else if showsSubtitle || miniPlayerLyrics, let song = player.currentSong {
                        let artist = library.artistDisplayName(for: song) ?? ""
                        if miniPlayerLyrics,
                           FloatingLyricsService.shared.songID == song.id,
                           FloatingLyricsService.shared.hasTimedLyrics {
                            // 没有歌手名时也保留前奏的行高，第一句出现时歌名不会跳动。
                            Text(verbatim: miniPlayerLyric ?? artist)
                                .font(.caption2)
                                .lineLimit(1)
                                .foregroundStyle(.secondary)
                                .contentTransition(.opacity)
                                .accessibilityIdentifier("miniPlayerLyricLine")
                        } else if !artist.isEmpty {
                            MarqueeText(text: artist, font: .caption2, isPaused: scenePhase != .active || playerCoversContent)
                                .foregroundStyle(.secondary)
                                .contentTransition(.opacity)
                                .allowsHitTesting(false)
                                .accessibilityIdentifier("miniPlayerLyricLine")
                        }
                    }

                    if showsProgress, !player.isLiveRadio {
                        MiniPlayerProgressLine()
                            .padding(.top, 5)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .pmAnimation(.trackChange, value: player.currentSong?.id)
            }
            .modifier(MiniPlayerSwipeOffset(feedback: feedback))

            MiniPlayerSwipeHint(feedback: feedback)
        }
        .frame(maxWidth: .infinity, minHeight: contentHeight, maxHeight: contentHeight)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            contentWidth = width
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        // 贴着底边横滑时上滑回主屏会接走手势,没有结束回调:提示与位移照松手收回。
        .pmGesture(swipeGesture(containerWidth: contentWidth), attachment: .simultaneous) {
            feedback.settle(reduceMotion: reduceMotion)
        }
        // 长按:不点开播放页也能喜欢 / 不喜欢这首、去它的专辑或艺人、设睡眠定时。
        .contextMenu { MiniPlayerMenuItems(libraryActions: libraryActions) }
        .nowPlayingLibraryActionAlert(fallbackLibraryActions)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onTap() }
        .accessibilityActions {
            if allowsSwipe {
                Button("a11y_previous_track") { perform(.previous) }
                Button("a11y_next_track") { perform(.next) }
            }
        }
    }

    private var miniPlayerLyric: String? {
        let lyrics = FloatingLyricsService.shared
        return showsArtistInGaps ? lyrics.presentation.current : lyrics.miniPlayerLine
    }

    private var accessibilityLabel: String {
        var parts = [
            String(localized: "now_playing"),
            isSpokenWord ? SpokenWordPlayerText.bookTitle(player) : (player.currentSong?.title ?? "")
        ]
        if isSpokenWord, let part = SpokenWordPlayerText.partTitle(player) {
            parts.append(part)
        }
        if let error = player.lastPlaybackError {
            return (parts + [error]).filter { !$0.isEmpty }.joined(separator: ": ")
        }
        if isDownloadingFromICloud, let song = player.currentSong {
            parts.append(player.iCloudDownloadStatusText(for: song.id))
            return parts.filter { !$0.isEmpty }.joined(separator: ": ")
        }
        if miniPlayerLyrics, !isSpokenWord, !player.isLiveRadio,
           FloatingLyricsService.shared.songID == player.currentSong?.id,
           let line = miniPlayerLyric {
            parts.append(line)
        } else if let song = player.currentSong,
                  let artist = library.artistDisplayName(for: song),
                  !artist.isEmpty {
            parts.append(artist)
        }
        return parts.filter { !$0.isEmpty }.joined(separator: ": ")
    }

    /// 书不滑动换条目;播客可以:队列里的下一集就是下一档要听的节目。
    private var allowsSwipe: Bool {
        player.currentListeningSpace == .podcast
            || player.currentListeningSpace?.playbackFamily != .spokenWord
    }

    private var isSpokenWord: Bool {
        player.currentItemIsSpokenWord && !player.isLiveRadio
    }

    private var isDownloadingFromICloud: Bool {
        player.currentSong.map { player.iCloudDownloadingSongID == $0.id } ?? false
    }

    private func swipeGesture(containerWidth: CGFloat) -> some Gesture {
        let feedback = feedback
        // 有声书不滑动换条目:下一条是另一集甚至另一本,误触代价太大(播客除外)。
        // 这要读播放器和分类,一次拖动只在手指第一次动时问一次(`MiniPlayerSwipeTracker`)。
        return DragGesture(minimumDistance: MiniPlayerSwipePolicy.minimumGestureDistance)
            .onChanged { value in
                feedback.track(
                    swipeSample(value, containerWidth: containerWidth),
                    reduceMotion: reduceMotion,
                    allowsSwipe: { allowsSwipe }
                )
            }
            .onEnded { value in
                if let action = feedback.finish(
                    swipeSample(value, containerWidth: containerWidth),
                    reduceMotion: reduceMotion,
                    allowsSwipe: { allowsSwipe }
                ) {
                    perform(action)
                }
            }
    }

    private func swipeSample(
        _ value: DragGesture.Value,
        containerWidth: CGFloat
    ) -> MiniPlayerSwipeSample {
        MiniPlayerSwipeSample(
            translationX: value.translation.width,
            translationY: value.translation.height,
            velocityX: value.velocity.width,
            velocityY: value.velocity.height,
            startX: value.startLocation.x,
            containerWidth: containerWidth,
            isRightToLeft: layoutDirection == .rightToLeft
        )
    }

    private func perform(_ action: MiniPlayerSwipeAction) {
        #if DEBUG
        PlayerUIUpdateDiagnostics.begin(action == .next ? "miniSwipeNext" : "miniSwipePrevious")
        #endif
        NotificationCenter.default.post(name: MiniPlayerView.willTraverse, object: player)
        Task { @MainActor in
            let didAdvance = switch action {
            case .previous:
                await player.previous()
            case .next:
                await player.next()
            }
            if didAdvance {
                UISelectionFeedbackGenerator().selectionChanged()
            }
        }
    }
}

/// 迷你条横滑的跟手位移与方向提示。拖动时每一帧都在变:只有 `MiniPlayerSwipeOffset` 与 `MiniPlayerSwipeHint`
/// 读它,迷你条本身(封面、标题、副标题、读屏标签、长按菜单)不因拖动重算。
@MainActor
@Observable
final class MiniPlayerSwipeFeedback {
    private(set) var offset: CGFloat = 0
    private(set) var hint: MiniPlayerSwipeAction?
    @ObservationIgnored private var tracker: MiniPlayerSwipeTracker

    /// 播放页封面横滑切歌也用它(`NowPlayingArtworkSwipe`),只是门槛不同。
    init(metrics: TrackSwipeMetrics = .miniPlayer) {
        tracker = MiniPlayerSwipeTracker(metrics: metrics)
    }
}

extension MiniPlayerSwipeFeedback {
    /// 拖动中的一帧:画面没变(位移已顶到上限)就什么也不写。
    func track(_ sample: MiniPlayerSwipeSample, reduceMotion: Bool, allowsSwipe: () -> Bool) {
        guard tracker.track(sample, reduceMotion: reduceMotion, allowsSwipe: allowsSwipe) else { return }
        if hint != tracker.hint { hint = tracker.hint }
        let next = CGFloat(tracker.offset)
        if offset != next { offset = next }
    }

    /// 松手:收回反馈,返回该切到哪一首(不切为 nil)。
    func finish(_ sample: MiniPlayerSwipeSample, reduceMotion: Bool, allowsSwipe: () -> Bool) -> MiniPlayerSwipeAction? {
        let action = tracker.finish(sample, allowsSwipe: allowsSwipe)
        settle(reduceMotion: reduceMotion)
        return action
    }

    /// 回到原位:松手或被系统接走(贴着底边上滑回主屏,没有结束回调)。
    func settle(reduceMotion: Bool) {
        tracker.reset()
        guard offset != 0 || hint != nil else { return }
        if reduceMotion {
            offset = 0
            hint = nil
        } else {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                offset = 0
                hint = nil
            }
        }
    }
}

private struct MiniPlayerSwipeOffset: ViewModifier {
    let feedback: MiniPlayerSwipeFeedback

    func body(content: Content) -> some View {
        content.offset(x: feedback.offset)
    }
}

private struct MiniPlayerSwipeHint: View {
    let feedback: MiniPlayerSwipeFeedback

    var body: some View {
        if let hint = feedback.hint {
            Image(systemName: hint == .next ? "forward.fill" : "backward.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, alignment: hint == .next ? .trailing : .leading)
                .transition(.opacity)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

#if DEBUG
/// 测量用(只在调试构建):迷你条本身的 body 求值了几次。拖动每一帧都不该让它变。
/// `readsFeedbackInContentBody` 打开时 body 自己读位移与提示,和反馈放在迷你条自己的状态里时一样每帧重算,
/// 测试拿它和现在的做法在同一个构建里对照每帧的工作量。
@MainActor
enum MiniPlayerSwipeProbe {
    private(set) static var contentBodyEvaluations = 0
    /// 长按菜单的 body(读喜欢状态、按 id 查专辑与艺人)求值了几次:菜单没弹出时应当一直不动。
    private(set) static var menuBodyEvaluations = 0
    static var readsFeedbackInContentBody = false

    static func menuBodyEvaluated() {
        menuBodyEvaluations &+= 1
    }

    static func contentBodyEvaluated(_ feedback: MiniPlayerSwipeFeedback) {
        contentBodyEvaluations &+= 1
        PlayerUIUpdateDiagnostics.body("mini")
        if readsFeedbackInContentBody {
            _ = feedback.offset
            _ = feedback.hint
        }
    }
}
#endif

/// 迷你条上有声内容的第二行:「第 12 章 · 本章还剩约 18 分钟」。单独一个视图,
/// 播放时钟的高频刷新只落在这一行上。
private struct MiniPlayerSpokenWordSubtitle: View {
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        let parts = [
            // 只要章号:整本书的进度摘要要把每一章过一遍,这一行却随时钟每半秒重画一次。
            SpokenWordPlayerText.partPosition(player.spokenWordPartPosition),
            SpokenWordPlayerText.partRemaining(player),
        ].compactMap { $0 }
        Text(verbatim: parts.joined(separator: " · "))
            .font(.caption2.monospacedDigit())
            .lineLimit(1)
            .foregroundStyle(.secondary)
            // 章号、剩余分钟变了逐位翻过去,不是整行闪一下。
            .contentTransition(.numericText())
            .pmAnimation(.control, value: parts)
    }
}

/// 停靠条上电台的第二行:红点「正在直播」,电台推了曲目名就接在后面。
private struct MiniPlayerLiveRadioSubtitle: View {
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(Color.red)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text("minimal_radio_on_air")
                .foregroundStyle(Color.accentColor)
            if let title = player.radioMetadataTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty {
                Text(verbatim: "· " + title)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption2.weight(.medium))
        .lineLimit(1)
        .contentTransition(.opacity)
    }
}

/// 停靠条字底下的进度线。单独一个视图:播放时钟每半秒走一次,只重画这一条。
///
/// 时钟一跳接一段同长的线性动画,两跳首尾相接,线就是连续往前走的,不再半秒一顿;
/// 换歌、seek、暂停时直接跳到位(判定见 Kit 的 `PlaybackProgressAnimationPolicy`)。
private struct MiniPlayerProgressLine: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 上一次画到的读数。只用来判断这一次是不是正常推进,不参与绘制,不用 @State 免得多画一遍。
    @State private var previous = Reading()
    @AppStorage(PlayerAppearancePreferences.miniProgressFollowsPlayerKey) private var followsPlayer = false

    private final class Reading {
        var time: TimeInterval = 0
        var itemID: String?
    }

    private struct ReadingKey: Equatable {
        let time: TimeInterval
        let itemID: String?
    }

    var body: some View {
        let time = player.currentTime
        let itemID = player.currentSong?.id
        let fraction = CGFloat(PlaybackProgressAnimationPolicy.fraction(time: time, duration: player.duration))
        let animates = !reduceMotion && PlaybackProgressAnimationPolicy.animatesAdvance(
            from: previous.time,
            to: time,
            isSameItem: previous.itemID == itemID,
            isPlaying: player.isPlaying
        )
        // 这是跟时钟间隔配套的特例曲线(同播放页进度条),不属于 PMMotion 的任何一档。
        let advance: Animation? = animates ? .linear(duration: PlaybackProgressAnimationPolicy.clockTickInterval) : nil
        Group {
            if followsPlayer {
                MiniPlayerMatchedProgressTrack(
                    fraction: fraction, advance: advance,
                    isPlaying: player.isPlaying, isSpokenWord: player.currentItemIsSpokenWord
                )
            } else {
                Capsule()
                    .fill(Color.primary.opacity(0.12))
                    .frame(height: 3)
                    .overlay(alignment: .leading) {
                        GeometryReader { proxy in
                            Capsule()
                                .fill(Color.accentColor)
                                .frame(width: proxy.size.width * fraction)
                                .animation(advance, value: fraction)
                        }
                    }
            }
        }
            .frame(maxWidth: 220)
            .accessibilityHidden(true)
            .onChange(of: ReadingKey(time: time, itemID: itemID), initial: true) { _, reading in
                previous.time = reading.time
                previous.itemID = reading.itemID
            }
    }
}

/// 停靠条的进度线跟着播放页那根进度条画(REQ-602,默认关):粗细、圆点、波浪、发光和颜色都照「进度条」的设置,
/// 按停靠条的大小缩小。占的高度和默认那条一样,打开、关掉时上下的字不挪位置。
///
/// 停靠条一直在屏幕上,所以水流、呼吸这些动效不带过来,波浪是静止的;波浪和发光每半秒画一次,不逐帧画。
struct MiniPlayerMatchedProgressTrack: View {
    let fraction: CGFloat
    let advance: Animation?
    let isPlaying: Bool
    let isSpokenWord: Bool

    @Environment(ThemeService.self) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(PlayerAppearancePreferences.progressStyleKey) private var styleRawValue = NowPlayingProgressStyle.standard.rawValue
    @AppStorage(PlayerAppearancePreferences.progressThicknessKey) private var thicknessRawValue = PlayerTrackThickness.standard.rawValue
    @AppStorage(PlayerAppearancePreferences.progressGlowKey) private var glows = PlayerAppearancePreferences.progressGlowByDefault
    @AppStorage(PlayerAppearancePreferences.progressOpacityKey) private var storedOpacity = PlayerAppearancePreferences.progressOpacityByDefault
    @AppStorage(PlayerAppearancePreferences.progressArtworkColorsKey)
    private var usesArtworkColors = PlayerAppearancePreferences.progressArtworkColorsByDefault
    @AppStorage(PlayerAppearancePreferences.controlTintKey) private var controlTintRawValue = NowPlayingControlTint.theme.rawValue
    /// 有声书、播客的播放页有自己的版式:只有「进度条」那里也勾了有声书,才照音乐的样子画。
    @AppStorage(PlayerAppearancePreferences.progressStyleAppliesToAudiobooksKey)
    private var appliesToSpokenWord = PlayerAppearancePreferences.progressStyleAppliesToAudiobooksByDefault

    /// 停靠条里画多大:标准那条缩到原来的 3 点,圆点 7 点。
    static func track(style: NowPlayingProgressStyle, thickness: PlayerTrackThickness) -> ProgressSlider.TrackStyle {
        var track = ProgressSlider.TrackStyle.forProgressStyle(style).applyingThickness(thickness)
        track.restingHeight = min(6, max(2, track.restingHeight * 0.6))
        track.knobDiameter = track.knobDiameter.map { ($0 * 0.78).rounded() }
        return track
    }

    var body: some View {
        let appearance = NowPlayingAppearance(colorScheme: colorScheme, contrast: contrast)
        let increased = contrast == .increased
        let matchesMusic = !isSpokenWord || appliesToSpokenWord
        let track = Self.track(
            style: matchesMusic ? PlayerAppearancePreferences.progressStyle(rawValue: styleRawValue) : .standard,
            thickness: .resolved(thicknessRawValue)
        )
        let opacity = PlayerTrackOpacityPolicy.restingOpacity(stored: storedOpacity, usesIncreasedContrast: increased)
        let gradient = matchesMusic && usesArtworkColors ? theme.progressArtworkGradient.colors(isLight: appearance.isLight) : []
        let accent = nowPlayingPreviewAccent(appearance: appearance, theme: theme, controlTintRawValue: controlTintRawValue)
        let colors = (gradient.count >= 2 ? gradient : [accent, accent]).map { $0.opacity(opacity) }
        let fill = LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
        let remaining = appearance.primary.opacity(PlayerTrackOpacityPolicy.trackOpacity(
            baseTrackOpacity: increased ? 0.28 : 0.18, fillOpacity: opacity, usesIncreasedContrast: increased
        ))
        let animation = track.isWave || glows ? nil : advance
        Color.clear
            .frame(height: 3)
            .overlay {
                GeometryReader { proxy in
                    let filled = proxy.size.width * fraction
                    ZStack(alignment: .leading) {
                        Capsule().fill(remaining)
                            .frame(width: max(0, proxy.size.width - (track.isWave ? filled : 0)), height: track.restingHeight)
                            .offset(x: track.isWave ? filled : 0)
                        Group {
                            if track.isWave {
                                ProgressWaveShape(phase: 0, amplitude: 2)
                                    .stroke(fill, style: StrokeStyle(lineWidth: track.restingHeight, lineCap: .round, lineJoin: .round))
                                    .frame(width: filled)
                            } else {
                                Capsule().fill(fill).frame(width: filled, height: track.restingHeight)
                            }
                        }
                        if let knob = track.knobDiameter {
                            Circle().fill(colors[colors.count - 1])
                                .frame(width: knob, height: knob)
                                .offset(x: min(max(0, filled - knob / 2), max(0, proxy.size.width - knob)))
                        }
                    }
                    .frame(maxHeight: .infinity)
                    .animation(animation, value: fraction)
                    .modifier(ProgressGlow(color: colors[colors.count - 1], isEnabled: glows, isLit: isPlaying, isLight: appearance.isLight))
                }
            }
    }
}

/// 设置 › 播放器:停靠条的进度线要不要跟着播放页。带进度线的停靠条只在 iPhone 的极简模式和「只有首页」里有,
/// 标准导航的迷你条、iPad 的播放条没有这条线,不列出来。
struct MiniPlayerProgressStyleToggle: View {
    @AppStorage(AppNavigationMode.storageKey) private var navigationMode = AppNavigationMode.standard.rawValue
    @AppStorage(PlayerAppearancePreferences.miniProgressFollowsPlayerKey) private var followsPlayer = false

    var body: some View {
        if AppNavigationMode.resolve(navigationMode) != .standard, UIDevice.current.userInterfaceIdiom == .phone {
            Toggle(isOn: $followsPlayer) {
                SettingsInfoLabel("mini_progress_follows_player_title") { Text("mini_progress_follows_player_description") }
            }
            .accessibilityIdentifier("miniProgressFollowsPlayerToggle")
        }
    }
}

/// 极简停靠条右边:一颗辅助键(音乐是播放队列、电台是下一个台、有声是后退)和实心圆的大播放键。
struct MinimalDockTransportControls: View {
    let onShowQueue: () -> Void
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.colorScheme) private var colorScheme

    /// 大播放键要实色：玻璃底会把层级色（primary）淡成灰，这里按深浅色直接给黑白。
    private var playFill: Color { colorScheme == .dark ? .white : .black }
    private var playGlyph: Color { colorScheme == .dark ? .black : .white }

    var body: some View {
        HStack(spacing: 2) {
            secondaryButton
            playButton
        }
        .fixedSize()
    }

    @ViewBuilder
    private var secondaryButton: some View {
        if player.currentItemIsSpokenWord, !player.isLiveRadio {
            Button {
                PMHaptics.transportTapped()
                player.skipSpokenWordBackward()
            } label: {
                icon(player.spokenWordSkipBackwardSymbol)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "a11y_skip_backward"))
        } else if player.isLiveRadio {
            if player.canSwitchRadioStation {
                Button {
                    PMHaptics.transportTapped()
                    Task { await player.next() }
                } label: {
                    icon("forward.fill")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "radio_next_station"))
            }
        } else {
            Button(action: onShowQueue) {
                icon("list.bullet")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "queue_title"))
            .accessibilityIdentifier("minimal.dock.queue")
        }
    }

    private func icon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 19, weight: .medium))
            .foregroundStyle(.primary)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .contentTransition(.symbolEffect(.replace))
    }

    private var isActive: Bool {
        player.isPlaybackActive || player.isLoading
    }

    private var playButton: some View {
        Button {
            guard !(player.isLoading && !player.isLiveRadio) else { return }
            PMHaptics.transportTapped()
            player.togglePlayPause()
        } label: {
            ZStack {
                Circle()
                    .fill(playFill)
                if player.showsLoadingIndicator && !player.isLiveRadio {
                    ProgressView()
                        .controlSize(.small)
                        .tint(playGlyph)
                        .pmFadeTransition(motion: .control)
                } else {
                    Image(systemName: player.isLiveRadio && isActive
                        ? "stop.fill"
                        : (isActive ? "pause.fill" : "play.fill"))
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(playGlyph)
                        .contentTransition(.symbolEffect(.replace))
                        .pmFadeTransition(motion: .control)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(player.showsLoadingIndicator && !player.isLiveRadio)
        .accessibilityLabel(player.isLiveRadio && isActive
            ? String(localized: "radio_stop")
            : (isActive ? String(localized: "a11y_pause") : String(localized: "a11y_play")))
        .accessibilityIdentifier("minimal.dock.play")
    }
}

struct MiniPlayerTransportControls: View {
    var isInline = false
    var showsNextButton: Bool
    var regularIconSize: CGFloat = 20
    @Environment(AudioPlayerService.self) private var player

    private var iconFont: Font {
        isInline ? .subheadline : .system(size: regularIconSize, weight: .semibold)
    }

    var body: some View {
        HStack(spacing: isInline ? 0 : 4) {
            // 有声内容在播放键前放「后退」:漏听一句往回倒是听书最常按的键。
            // 前进与下一条目都不放 —— 下一条目是另一集甚至另一本,迷你条上误触代价太大。
            if player.currentItemIsSpokenWord, !player.isLiveRadio {
                Button {
                    PMHaptics.transportTapped()
                    player.skipSpokenWordBackward()
                } label: {
                    Image(systemName: player.spokenWordSkipBackwardSymbol)
                        .font(iconFont)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                        .contentTransition(.symbolEffect(.replace))
                }
                .accessibilityLabel(String(localized: "a11y_skip_backward"))
            }

            Button {
                guard !(player.isLoading && !player.isLiveRadio) else { return }
                PMHaptics.transportTapped()
                player.togglePlayPause()
            } label: {
                ZStack {
                    Image(systemName: "play.fill")
                        .font(iconFont)
                        .opacity(0)
                    if player.showsLoadingIndicator && !player.isLiveRadio {
                        ProgressView().controlSize(.small)
                            .pmFadeTransition(motion: .control)
                    } else {
                        Image(systemName: player.isLiveRadio && (player.isPlaybackActive || player.isLoading)
                            ? "stop.fill"
                            : (player.isPlaybackActive || player.isLoading ? "pause.fill" : "play.fill"))
                            .font(iconFont)
                            .contentTransition(.symbolEffect(.replace))
                            // ProgressView 与 Image 之间 symbolEffect 不生效, 这一跳只能走透明度。
                            .pmFadeTransition(motion: .control)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .disabled(player.showsLoadingIndicator && !player.isLiveRadio)
            .accessibilityLabel(player.isLiveRadio && (player.isPlaybackActive || player.isLoading)
                ? String(localized: "radio_stop")
                : (player.isPlaybackActive || player.isLoading
                    ? String(localized: "a11y_pause")
                    : String(localized: "a11y_play")))

            if player.currentItemIsSpokenWord, !player.isLiveRadio {
                EmptyView()
            } else if showsNextButton && (!player.isLiveRadio || player.canSwitchRadioStation) {
                Button {
                    PMHaptics.transportTapped()
                    NotificationCenter.default.post(name: MiniPlayerView.willTraverse, object: player)
                    Task { await player.next() }
                } label: {
                    Image(systemName: "forward.fill")
                        .font(iconFont)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(player.isLiveRadio
                    ? String(localized: "radio_next_station")
                    : String(localized: "a11y_next_track"))
            }
        }
        .fixedSize()
    }
}
#endif
