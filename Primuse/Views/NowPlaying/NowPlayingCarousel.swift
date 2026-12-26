import PrimuseKit
import SwiftUI
#if os(iOS)
import QuartzCore
#endif

// MARK: - 面里的横向控件告诉转轮别翻页

private struct NowPlayingCarouselControlEditingKey: EnvironmentKey {
    static var defaultValue: (Bool) -> Void { { _ in } }
}

private struct NowPlayingCarouselGestureRegionsKey: EnvironmentKey {
    static let defaultValue: NowPlayingCarouselGestureRegions? = nil
}

private struct NowPlayingCarouselTapGuardKey: EnvironmentKey {
    static let defaultValue: NowPlayingCarouselTapGuard? = nil
}

extension EnvironmentValues {
    /// 嵌在播放页转轮里的横向滑杆、可拖的曲线按下 / 松开时调用,转轮在这期间不认横滑。
    /// 不在转轮里时是空操作(设置页、全屏卡拉 OK、macOS 都一样)。
    var nowPlayingCarouselControlEditing: (Bool) -> Void {
        get { self[NowPlayingCarouselControlEditingKey.self] }
        set { self[NowPlayingCarouselControlEditingKey.self] = newValue }
    }

    /// 转轮记下的「横向内容区」:从这些地方起手的横滑留给内容自己(横向滚动条、滑杆),不翻页。
    /// 不在转轮里时为 nil。
    var nowPlayingCarouselGestureRegions: NowPlayingCarouselGestureRegions? {
        get { self[NowPlayingCarouselGestureRegionsKey.self] }
        set { self[NowPlayingCarouselGestureRegionsKey.self] = newValue }
    }

    /// 转轮面里的按钮动作先问它这一下算不算点(见 `NowPlayingCarouselTapGuard`)。不在转轮里时为 nil,照常执行。
    var nowPlayingCarouselTapGuard: NowPlayingCarouselTapGuard? {
        get { self[NowPlayingCarouselTapGuardKey.self] }
        set { self[NowPlayingCarouselTapGuardKey.self] = newValue }
    }
}

/// 横拖翻页带出来的松手不算点(规则见 `NowPlayingCarouselTapPolicy`)。面跟着手指整页平移,按钮在页里跟着走,
/// 松手时还落在按钮里;点按手势挪过就不认了,按钮不会,所以面里按钮的动作都经 `perform` 过这一道。
/// 只在动作里问,不进 body,不可观察。
@MainActor
final class NowPlayingCarouselTapGuard {
    /// 转轮给:这一刻的松手是不是拖动带出来的。
    fileprivate var swallowsCurrentTap: () -> Bool = { false }

    var swallowsTap: Bool { swallowsCurrentTap() }
}

extension Optional where Wrapped == NowPlayingCarouselTapGuard {
    /// 执行面里一颗按钮的动作;这一下是横拖翻页带出来的就不执行。不在转轮里(nil)时照常执行。
    @MainActor
    func perform(_ action: () -> Void) {
        if self?.swallowsTap == true { return }
        action()
    }
}

/// 面里横向内容区在屏幕上的位置。拖动时逐帧都可能写(面在滚动),不可观察,只在手势起手时读一次。
@MainActor
final class NowPlayingCarouselGestureRegions {
    private var frames: [UUID: CGRect] = [:]

    func set(_ id: UUID, frame: CGRect) {
        frames[id] = frame
    }

    func remove(_ id: UUID) {
        frames[id] = nil
    }

    func contains(_ point: CGPoint) -> Bool {
        frames.values.contains { $0.contains(point) }
    }
}

private struct NowPlayingCarouselHorizontalRegion: ViewModifier {
    @Environment(\.nowPlayingCarouselGestureRegions) private var regions
    @State private var id = UUID()

    func body(content: Content) -> some View {
        if let regions {
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    regions.set(id, frame: frame)
                }
                .onDisappear { regions.remove(id) }
        } else {
            content
        }
    }
}

extension View {
    /// 横向滚动条、滑杆这类横向内容:在转轮里从这里起手的横滑不翻页。不在转轮里时什么也不做。
    func nowPlayingCarouselHorizontalRegion() -> some View {
        modifier(NowPlayingCarouselHorizontalRegion())
    }
}

// MARK: - 面与卡片的名字、图标

extension NowPlayingCarouselPanel {
    var titleKey: LocalizedStringKey {
        switch self {
        case .sound: "player_carousel_face_sound"
        case .explore: "player_carousel_face_explore"
        case .upNext: "player_carousel_face_up_next"
        case .stage: "player_carousel_face_stage"
        case .lyrics: "player_carousel_face_lyrics"
        case .comments: "player_carousel_face_comments"
        }
    }

    var localizedTitle: String {
        switch self {
        case .sound: String(localized: "player_carousel_face_sound")
        case .explore: String(localized: "player_carousel_face_explore")
        case .upNext: String(localized: "player_carousel_face_up_next")
        case .stage: String(localized: "player_carousel_face_stage")
        case .lyrics: String(localized: "player_carousel_face_lyrics")
        case .comments: String(localized: "player_carousel_face_comments")
        }
    }

    /// 一句话说这一面是干什么的(设置页副标题)。
    var summaryKey: LocalizedStringKey {
        switch self {
        case .sound: "player_carousel_face_sound_summary"
        case .explore: "player_carousel_face_explore_summary"
        case .upNext: "player_carousel_face_up_next_summary"
        case .stage: "player_carousel_face_stage_summary"
        case .lyrics: "player_carousel_face_lyrics_summary"
        case .comments: "player_carousel_face_comments_summary"
        }
    }

    var symbolName: String {
        switch self {
        case .sound: "slider.horizontal.3"
        case .explore: "sparkles"
        case .upNext: "list.bullet.indent"
        case .stage: "music.mic"
        // 和播放页的歌词键同一个图标。
        case .lyrics: "text.bubble"
        case .comments: "bubble.left.and.text.bubble.right"
        }
    }

    /// 设置页图标底色、面里卡片图标与转动途中占位的主色。
    var tint: Color {
        switch self {
        case .sound: Color(red: 0.30, green: 0.52, blue: 1.0)
        case .explore: Color(red: 1.0, green: 0.60, blue: 0.20)
        case .upNext: Color(red: 0.20, green: 0.72, blue: 0.58)
        case .stage: Color(red: 1.0, green: 0.30, blue: 0.48)
        case .lyrics: Color(red: 0.62, green: 0.42, blue: 1.0)
        case .comments: Color(red: 0.22, green: 0.64, blue: 0.96)
        }
    }
}

extension NowPlayingCarouselCard {
    var titleKey: LocalizedStringKey {
        switch self {
        case .equalizer: "equalizer"
        case .audioEffects: "audio_effects"
        case .speedAndPitch: "player_carousel_card_speed_pitch"
        case .outputAndQuality: "player_carousel_card_output_quality"
        case .album: "player_carousel_card_album"
        case .artist: "player_carousel_card_artist"
        case .similarSongs: "similar_songs"
        case .playbackModes: "player_carousel_card_playback_modes"
        case .queue: "queue_title"
        case .karaoke: "karaoke_title"
        case .fullscreenEffects: "player_carousel_card_fullscreen_effects"
        }
    }

    var symbolName: String {
        switch self {
        case .equalizer: "slider.vertical.3"
        case .audioEffects: "waveform"
        case .speedAndPitch: "speedometer"
        case .outputAndQuality: "hifispeaker"
        case .album: "square.stack"
        case .artist: "music.mic"
        case .similarSongs: "sparkles"
        case .playbackModes: "repeat"
        case .queue: "list.bullet"
        case .karaoke: "music.mic.circle"
        case .fullscreenEffects: "viewfinder.rectangular"
        }
    }
}

#if os(iOS)

// MARK: - 状态

/// 转轮停在哪一面、整条挪开了多少。播放页本体只读 `settledPage`(换页时才变)。
///
/// 拖动、松手转到位都不走 SwiftUI 的动画:手指拖动时直接写 `offset`,松手后自己开一个 80–120Hz 的
/// CADisplayLink 按弹簧逐帧写(SwiftUI 的属性动画在 iPhone 上只有 60Hz,见 `PlayerOverlayMotion`)。
/// 拖动中这条链接也开着:没有谁要高刷时 iPhone 的屏幕按默认的 60Hz 走,跟手的这一段就比松手后那一段、
/// 比系统的滚动明显不顺。拖动中链接不写偏移(偏移照旧由手势回调当场写),只让屏幕按高刷走。
/// 逐帧变的 `offset` 只有页的位移和底下那层玻璃读,转轮本身、顶栏、各面的内容和整页播放器都不跟着重算。
@MainActor
@Observable
final class NowPlayingCarouselState {
    private var selection = (page: NowPlayingCarouselPage.player, origin: 0.0)
    private var position = 0.0
    private(set) var isDragging = false
    /// 手指最近一次在转轮上挪动、横拖翻页起手或松手的时刻。转盘上的格子是按钮:横滑从它上面起手时，
    /// 松手那一下按钮也会触发、跳到那一面。拖过的这一下不算点。不参与界面刷新。
    @ObservationIgnored private var lastDragActivityAt: Date?
    /// 最近一次横拖翻页起手或松手的时刻。面里的按钮只认这个:上下滚完列表马上点一行照常算点。
    @ObservationIgnored private var lastPageDragAt: Date?
    /// 转到位的那一段在走(含拖回原处、首次回弹)。
    private(set) var isSettling = false
    /// 转到位途中刚离开的那一页;转到位清掉。途中它还露在外面,得挂着。
    private(set) var departingPage: NowPlayingCarouselPage?
    /// 上一次真正停稳的那一页:各面「停稳才干活」(卡拉 OK 真身、频谱、效果缩略图、相似歌曲)以它为准。
    /// 拖动、转到位途中不变,转到位那一刻才换:手指一按、一松都不让面里的内容重建。
    private(set) var restingPage: NowPlayingCarouselPage = .player
    var topBarStage: NowPlayingCarouselTopBarPolicy.HideStage = .visible
    /// 相邻的预热面。经过播放器时暂留另一侧，空闲后收回。
    private(set) var warmPanels: Set<NowPlayingCarouselPanel> = []
    /// 从舞台进卡拉 OK 全屏时,面里那一份先卸下(会话停掉),全屏那一份才挂上;全屏收起后再挂回来。
    var isKaraokeHandedOff = false
    /// 临时指定的全屏效果(从调音、接下来进全屏时)。只给这一次全屏用,不写回用户选定的效果。
    var fullscreenEffectOverride: FullscreenPlayerEffect?

    /// 转轮暂时不能转(转横屏、进全屏歌词)时停在的那一面;能转了再转回去。
    @ObservationIgnored private(set) var suspendedPage: NowPlayingCarouselPage?
    /// 从某一面进了原生全屏歌词:退出后收起歌词、回到那一面。
    @ObservationIgnored var restoresFaceAfterImmersiveLyrics = false
    /// 转横屏时从某一面进的全屏去了哪儿:转回竖屏时收起(卡拉 OK 全屏要另外收)。
    @ObservationIgnored var landscapeDestination: NowPlayingCarouselFullscreenDestination?
    /// 手势认方向的记录,拖动时每一帧都写,不可观察。
    @ObservationIgnored var gestureStart: CGPoint?
    @ObservationIgnored var gestureAxis: NowPlayingCarouselPolicy.Axis?
    @ObservationIgnored var gestureAllowed = false
    @ObservationIgnored var isControlEditing = false
    /// 这一次拖动起手时整条已经挪开的量(上一次还没转到位就又按住了)。
    @ObservationIgnored private var gestureBaseOffset: Double = 0
    @ObservationIgnored var canOpenLyricsPage = false
    /// 转轮这一刻的页序(容器给):换页时按它算从哪儿转过来、哪几页相邻。
    @ObservationIgnored var pages: [NowPlayingCarouselPage] = [.player]
    /// 减弱动态效果:松手不接手指的速度,两页交叉淡入淡出(容器给)。
    @ObservationIgnored var reducesMotion = false
    let gestureRegions = NowPlayingCarouselGestureRegions()
    /// 面里的按钮问它这一下算不算点(经环境交给各面)。
    let tapGuard = NowPlayingCarouselTapGuard()
    /// 相似歌曲按种子歌的 LRU 缓存:来回翻面不再整库重算、也不再问一遍 Last.fm。
    @ObservationIgnored var similarCache = NowPlayingCarouselSimilarCache()

    @ObservationIgnored private var run: NowPlayingCarouselOffsetRun?
    @ObservationIgnored private var link: CADisplayLink?
    /// 最近一帧的显示时刻;中途换目标时按这一刻的速度接着走。
    @ObservationIgnored private var lastFrameTime: CFTimeInterval?
    #if DEBUG
    /// 诊断模式下拖动、转到位各记一行实际帧率(链接回调次数与手势送来的位移次数),真机上看跟手那一段到没到高刷。
    @ObservationIgnored private var motionStats: NowPlayingCarouselMotionStats?
    #endif

    init() {
        tapGuard.swallowsCurrentTap = { [weak self] in self?.isFinishingPageDrag() ?? false }
    }
}

extension NowPlayingCarouselState {
    var settledPage: NowPlayingCarouselPage { selection.page }
    // 换页时只换槽位和原点。逐帧位置不动，旧槽位就不会先收到一次新页的偏移。
    private(set) var offset: Double {
        get { position - selection.origin }
        set { position = selection.origin + newValue }
    }
    var isAwayFromPlayer: Bool { settledPage != .player }
    var hasActiveDisplayLink: Bool { link != nil }
    func progress(slot: Int) -> Double {
        NowPlayingCarouselPagingPolicy.progress(slot: slot, offset: offset, pageCount: pages.count)
    }

    /// 停着的那一面;转轮暂时不能转时是它停着的那一面。
    var currentOrSuspendedPage: NowPlayingCarouselPage { settledPage != .player ? settledPage : (suspendedPage ?? .player) }

    /// 松手后的那一段:不回弹,接着手指的速度转到位(`releaseVelocity`)。点转盘、点返回也用它。
    static let releaseSpring = Spring(duration: 0.42, bounce: 0)
    /// 减弱动态效果时的交叉淡入淡出。
    static let reducedMotionSpring = Spring(duration: 0.3, bounce: 0)
    static let hintSpring = Spring(response: 0.42, dampingRatio: 0.7)
    /// 停稳多久以后预先挂上相邻的面:让开刚停稳那一下「停稳才干活」的那些事。
    static let warmUpDelay: Duration = .milliseconds(800)
    /// 相邻两面一面一面挂,中间隔一会儿,每次只多建一面。
    static let warmUpStagger: Duration = .milliseconds(200)

    // MARK: 拖动

    /// 相邻页的动画可以接着拖。跨页跳转只挂了两端，先落到目标页。
    func beginDrag() {
        UserScrollActivityMonitor.shared.recordInteraction()
        lastDragActivityAt = Date()
        lastPageDragAt = lastDragActivityAt
        let isJump = departingIndex.map { abs(distance(from: $0, to: settledIndex ?? $0)) > 1 } ?? false
        stopRun()
        withoutAnimation {
            if isJump { offset = 0 }
            if !isJump, let panel = departingPage?.panel { warm(panel) }
            departingPage = nil
            isSettling = false
            isDragging = true
        }
        gestureBaseOffset = offset
        // 跟手这一段也让屏幕按 80–120Hz 刷(见类型说明),松手后同一条链接接着推弹簧。
        startLink()
        #if DEBUG
        beginMotionStats("drag")
        #endif
    }

    /// 拖动中。`translation` 是手指的横向位移(已换成「往右为正」),首尾衔接。
    func drag(translation: Double, pageWidth: Double) {
        guard isDragging, pageWidth > 0, let index = settledIndex else { return }
        let dragged = NowPlayingCarouselPolicy.dragOffset(
            translation: translation - gestureBaseOffset * pageWidth, pageWidth: pageWidth, pageCount: pages.count
        )
        guard dragged != offset else { return }
        // 预热没赶上时只补手指正要露出的那一面，折返越过原点时再补另一面。
        if dragged != 0, offset == 0 || offset.sign != dragged.sign {
            let adjacent = NowPlayingCarouselPolicy.wrapped(index + (dragged > 0 ? 1 : -1), pageCount: pages.count)
            if let panel = pages[adjacent].panel { warm(panel) }
        }
        offset = dragged
        #if DEBUG
        motionStats?.touches += 1
        #endif
    }

    /// 手指在转轮上挪过(拖动手势挪够 10 点才回调，所以一定不是点按)，不管这一下能不能翻页。
    func noteTouchMovement() {
        lastDragActivityAt = Date()
    }

    /// 这一下是不是刚拖过:正在横拖，或手指挪动 / 松手不久(见 `NowPlayingCarouselTapPolicy`)。
    func isFinishingDrag(now: Date = Date()) -> Bool {
        NowPlayingCarouselTapPolicy.swallowsTap(isDragging: isDragging, lastDragActivity: lastDragActivityAt, now: now)
    }

    /// 两侧面里的按钮用:这一下松手是不是横拖翻页带出来的(正在横拖,或刚起手 / 松手不久)。
    /// 面跟着手指整页平移,按钮被带着走,松手时还落在按钮里;只是上下滚过列表不算。
    func isFinishingPageDrag(now: Date = Date()) -> Bool {
        NowPlayingCarouselTapPolicy.swallowsTap(isDragging: isDragging, lastDragActivity: lastPageDragAt, now: now)
    }

    func endDrag(translation: Double, predictedEndTranslation: Double, velocity: Double, pageWidth: Double) {
        lastDragActivityAt = Date()
        lastPageDragAt = lastDragActivityAt
        guard let index = settledIndex, pageWidth > 0 else {
            settle(on: settledPage)
            return
        }
        let base = gestureBaseOffset * pageWidth
        let landing = NowPlayingCarouselPolicy.landing(
            current: index,
            translation: translation - base,
            predictedEndTranslation: predictedEndTranslation - base,
            pageWidth: pageWidth,
            pageCount: pages.count
        )
        let relative = reducesMotion ? 0 : NowPlayingCarouselPolicy.releaseVelocity(
            position: offset, target: landing.step,
            velocity: velocity,
            pageWidth: pageWidth
        )
        // 弹簧的速度按偏移每秒走多少页算:相对速度乘上还剩的距离。
        move(
            to: pages[landing.index], step: landing.step,
            initialVelocity: relative * (Double(landing.step) - offset),
            spring: reducesMotion ? Self.reducedMotionSpring : Self.releaseSpring
        )
    }

    // MARK: 换页

    func settle(on page: NowPlayingCarouselPage, animated: Bool = true) {
        if animated {
            move(to: page, initialVelocity: nil, spring: reducesMotion ? Self.reducedMotionSpring : Self.releaseSpring)
        } else {
            snap(to: page)
        }
    }

    func returnToPlayer(animated: Bool = true) {
        guard settledPage != .player || isDragging || isSettling || offset != 0 || departingPage != nil || link != nil else { return }
        settle(on: .player, animated: animated)
    }

    /// 内屏接手精简歌词后，由横屏决定回竖屏时是否仍看歌词。其他面保留原来的落点。
    func suspend(transferringLyricsTo destination: NowPlayingLyricsPresentation? = nil) {
        if let destination, currentOrSuspendedPage == .panel(.lyrics) {
            suspendedPage = nil
            destination.isVisible = true
        } else if settledPage != .player { suspendedPage = settledPage }
        returnToPlayer(animated: false)
        if !warmPanels.isEmpty { warmPanels = [] }
    }

    /// 又能转了:回到暂停前那一面(那一面这时还在转轮里的话)。
    func resume(in pages: [NowPlayingCarouselPage]) {
        guard let page = suspendedPage else { return }
        suspendedPage = nil
        if settledPage == .player, pages.contains(page) { settle(on: page, animated: false) }
    }

    /// 收进休眠:转回播放器,忘掉暂停时停着的那一面和临时的全屏去向,预先挂上的面也卸下。
    func reset() {
        topBarStage = .visible
        suspendedPage = nil
        restoresFaceAfterImmersiveLyrics = false
        landscapeDestination = nil
        isKaraokeHandedOff = false
        fullscreenEffectOverride = nil
        isControlEditing = false
        resetGesture()
        similarCache.clear()
        returnToPlayer(animated: false)
        if !warmPanels.isEmpty { warmPanels = [] }
    }

    func resetGesture() {
        gestureStart = nil
        gestureAxis = nil
        gestureAllowed = false
    }

    /// 页序变了(设置里改了排布、这首歌某一面没卡片了):预先挂的面只留还相邻的。
    func pagesDidChange(_ newPages: [NowPlayingCarouselPage]) {
        guard pages != newPages else { return }
        pages = newPages
        if isDragging || isSettling {
            resetGesture()
            snap(to: pages.contains(settledPage) ? settledPage : .player)
        } else { trimWarmPanels() }
    }

    func trimWarmPanels() {
        let neighbors = neighborPanels(of: settledPage)
        if !warmPanels.isSubset(of: neighbors) { warmPanels = warmPanels.intersection(neighbors) }
    }

    /// 预先挂上停着那一页旁边的一面。
    func warm(_ panel: NowPlayingCarouselPanel) {
        guard !warmPanels.contains(panel), neighborPanels(of: settledPage).contains(panel) else { return }
        warmPanels.insert(panel)
    }

    /// 首次回弹:不换页,整条往一边挪一点(`target` 以页为单位)再回来。
    func nudge(to target: Double) {
        guard !isDragging else { return }
        animateOffset(to: target, initialVelocity: nil, spring: Self.hintSpring)
    }

    // MARK: 内部

    private var settledIndex: Int? { pages.firstIndex(of: settledPage) }
    private var departingIndex: Int? { departingPage.flatMap { pages.firstIndex(of: $0) } }

    private func neighborPanels(of page: NowPlayingCarouselPage) -> Set<NowPlayingCarouselPanel> {
        guard let index = pages.firstIndex(of: page) else { return [] }
        return Set(NowPlayingCarouselPagingPolicy.neighborIndices(of: index, pageCount: pages.count).compactMap { pages[$0].panel })
    }

    private func withoutAnimation(_ body: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, body)
    }

    private func distance(from: Int, to: Int) -> Int {
        NowPlayingCarouselPagingPolicy.distance(from: from, to: to, pageCount: pages.count)
    }

    private func move(to page: NowPlayingCarouselPage, step: Int? = nil, initialVelocity: Double?, spring: Spring) {
        guard let from = settledIndex, let to = pages.firstIndex(of: page) else {
            snap(to: page)
            return
        }
        let travel = step ?? distance(from: from, to: to)
        let velocity = initialVelocity ?? (abs(travel) > 1 ? 0 : currentVelocity)
        withoutAnimation {
            if to != from {
                departingPage = settledPage
                selection = (page, selection.origin + Double(travel.signum()))
            }
            isDragging = false
        }
        animateOffset(to: 0, initialVelocity: velocity, spring: spring)
    }

    private func snap(to page: NowPlayingCarouselPage) {
        stopRun()
        withoutAnimation {
            selection = (page, 0)
            position = 0
            isDragging = false
            isSettling = false
            departingPage = nil
            restingPage = page
            trimWarmPanels()
        }
    }

    private var currentVelocity: Double {
        guard let run = self.run, let time = lastFrameTime else { return 0 }
        return run.velocity(at: time)
    }

    private func animateOffset(to target: Double, initialVelocity: Double?, spring: Spring) {
        let velocity = initialVelocity ?? currentVelocity
        if abs(offset - target) < NowPlayingCarouselOffsetRun.valueEpsilon,
           abs(velocity) < NowPlayingCarouselOffsetRun.velocityEpsilon {
            stopRun()
            offset = target
            if target == 0 { finishSettling() }
            return
        }
        run = NowPlayingCarouselOffsetRun(from: offset, to: target, initialVelocity: velocity, spring: spring)
        UserScrollActivityMonitor.shared.recordInteraction(lasting: spring.duration)
        if !isSettling { isSettling = true }
        startLink()
        #if DEBUG
        beginMotionStats("settle")
        #endif
    }

    /// 从播放器滑向一侧再马上折返时，另一侧仍在。只复用已经挂好的面，跨页跳转不多挂。
    private func finishSettling() {
        var warm = warmPanels
        if let panel = departingPage?.panel { warm.insert(panel) }
        var keep = neighborPanels(of: settledPage)
        if departingPage == .player, let from = departingIndex, let to = settledIndex, abs(distance(from: from, to: to)) == 1 {
            let opposite = NowPlayingCarouselPolicy.wrapped(from - distance(from: from, to: to), pageCount: pages.count)
            if opposite != to, let panel = pages[opposite].panel { keep.insert(panel) }
        }
        warm.formIntersection(keep)
        if warm != warmPanels { warmPanels = warm }
        if departingPage != nil { departingPage = nil }
        if isSettling { isSettling = false }
        if restingPage != settledPage { restingPage = settledPage }
    }

    fileprivate func advance(_ link: CADisplayLink) {
        let time = link.targetTimestamp
        lastFrameTime = time
        #if DEBUG
        motionStats?.frames += 1
        #endif
        guard var run = self.run else {
            if !isDragging { stopLink() }
            return
        }
        // 第一帧从上一次上屏的时刻起算,换页那一下慢了也不会跳过开头。
        if run.startTime == nil { run.startTime = link.timestamp }
        let sample = run.sample(at: time)
        if sample.isSettled {
            self.run = nil
            offset = run.target
            stopLink()
            if run.target == 0 { finishSettling() }
        } else {
            self.run = run
            offset = sample.value
        }
    }

    private func stopRun() {
        run = nil
        stopLink()
    }

    private func startLink() {
        guard link == nil else { return }
        let link = CADisplayLink(
            target: NowPlayingCarouselDisplayLinkTarget(state: self),
            selector: #selector(NowPlayingCarouselDisplayLinkTarget.tick(_:))
        )
        // Info.plist 已开 CADisableMinimumFrameDurationOnPhone;低电量、发热时系统自己往下压。
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
        lastFrameTime = nil
        #if DEBUG
        endMotionStats()
        #endif
    }

    #if DEBUG
    /// 换一段(拖动 → 转到位)时先把上一段记下来。
    private func beginMotionStats(_ phase: String) {
        endMotionStats()
        motionStats = NowPlayingCarouselMotionStats(phase: phase, start: CACurrentMediaTime())
    }

    private func endMotionStats() {
        guard let stats = motionStats else { return }
        motionStats = nil
        stats.log()
    }
    #endif
}

#if DEBUG
/// 一段拖动或转到位的帧数。诊断模式(`FrameHitchMonitor` 在跑)才记,记法同播放页展开的 `player motion`。
private struct NowPlayingCarouselMotionStats {
    let phase: String
    let start: CFTimeInterval
    var frames = 0
    /// 拖动中手势送来、真的挪了位置的次数。
    var touches = 0

    @MainActor
    func log() {
        let elapsed = CACurrentMediaTime() - start
        guard elapsed > 0.1, FrameHitchMonitor.shared.isRunning else { return }
        plog(String(
            format: "🩺 carousel %@ %.0f fps (%d frames, %.0f moves/s, %.2fs)",
            phase, Double(frames) / elapsed, frames, Double(touches) / elapsed, elapsed
        ))
    }
}
#endif

/// 一段弹簧:偏移从 `from` 走到 `from + delta`,`startTime` 在第一帧上填。离终点与速度都小于阈值就算到位;
/// `Spring.settlingDuration` 把速度也压到同一阈值,要多等一截,只当兜底的上限。
private struct NowPlayingCarouselOffsetRun {
    /// 0.0005 页(整屏宽约 0.2 点)、每秒 0.012 页(约 5 点)以内算到位。
    static let valueEpsilon = 0.0005
    static let velocityEpsilon = 0.012

    let spring: Spring
    let from: Double
    let delta: Double
    let initialVelocity: Double
    let maximumDuration: TimeInterval
    var startTime: CFTimeInterval?

    init(from: Double, to target: Double, initialVelocity: Double, spring: Spring) {
        self.spring = spring
        self.from = from
        delta = target - from
        self.initialVelocity = initialVelocity.isFinite ? initialVelocity : 0
        let duration = spring.settlingDuration(
            target: delta,
            initialVelocity: self.initialVelocity,
            epsilon: Self.valueEpsilon
        )
        maximumDuration = duration.isFinite ? min(max(duration, 0.05), 2) : 1
    }

    var target: Double { from + delta }

    func sample(at time: CFTimeInterval) -> (value: Double, isSettled: Bool) {
        let elapsed = elapsed(at: time)
        let travelled = spring.value(target: delta, initialVelocity: initialVelocity, time: elapsed)
        let velocity = spring.velocity(target: delta, initialVelocity: initialVelocity, time: elapsed)
        let isSettled = elapsed >= maximumDuration
            || (abs(delta - travelled) < Self.valueEpsilon && abs(velocity) < Self.velocityEpsilon)
        return (from + travelled, isSettled)
    }

    func velocity(at time: CFTimeInterval) -> Double {
        spring.velocity(target: delta, initialVelocity: initialVelocity, time: elapsed(at: time))
    }

    private func elapsed(at time: CFTimeInterval) -> TimeInterval {
        startTime.map { max(0, time - $0) } ?? 0
    }
}

/// CADisplayLink 强引用 target;经这层弱引用转发,转轮没了链接自己停。
@MainActor
private final class NowPlayingCarouselDisplayLinkTarget: NSObject {
    weak var state: NowPlayingCarouselState?

    init(state: NowPlayingCarouselState) {
        self.state = state
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let state else {
            link.invalidate()
            return
        }
        state.advance(link)
    }
}

/// 某一面现在的状态。卡拉 OK 这种一挂上就开始干活的只在 `.settled` 时才挂真身。
enum NowPlayingCarouselPanelPhase: Hashable {
    /// 预先挂着、正被拖进来或转到位途中。
    case preview
    /// 停稳在这一面(之后拖动、转走的途中也还算,转到别的页停稳才换)。
    case settled
}

/// 一面要画成什么样:阶段、此刻露不露在外面、放哪几张卡。只在停稳、换卡时才变,拖动中不变。
struct NowPlayingCarouselFaceContext: Hashable {
    var phase: NowPlayingCarouselPanelPhase
    /// 播放页此刻露在外面(没收起、没被弹出页盖住)而且停在这一面:频谱这类持续干活的东西只在这时动。
    var isSurfaceExposed: Bool
    var cards: [NowPlayingCarouselCard]

    var isSettled: Bool { phase == .settled }
}

// MARK: - 容器

/// 播放页的转轮:播放器居中,两侧按设置排几面,左右滑动整页翻过去(页与页并排,上一页整页移走,
/// 不留边角;减弱动态效果时两页交叉淡入淡出)。
///
/// 播放器那一面始终挂着(身份不变,歌词 / 封面的转场照旧);两侧的面停着的那一页挂着,相邻的停稳一会儿后
/// 预先挂上(一面一面挂),翻页时只剩平移。`isActive` 为 false 时(横屏、歌词、有声内容等)只画播放器,
/// 不认横滑,结构不变;停着的那一面先记下,能转了再转回去。
struct NowPlayingCarouselContainer<Center: View>: View {
    let isActive: Bool
    let minimalLyrics: Bool
    let lyricsPresentation: NowPlayingLyricsPresentation?
    let configuration: NowPlayingCarouselConfiguration
    let cardSettings: NowPlayingCarouselCardSettings
    let cardContext: NowPlayingCarouselCardContext
    let state: NowPlayingCarouselState
    let size: CGSize
    let safeInsets: EdgeInsets
    let appearance: NowPlayingAppearance
    /// 播放页此刻露在外面:首次回弹提示只在这时做,面里的频谱也只在这时听。
    let isSurfaceExposed: Bool
    /// 卡拉 OK 全屏开着。收起时面里那一份挂回来。
    let isKaraokeCoverPresented: Bool
    /// 停在播放器上时,横滑只从这片区域起手才算(封面那一块;下面的进度条、音量条留给它们自己)。
    let playerSwipeRegion: (CGPoint) -> Bool
    let panel: (NowPlayingCarouselPanel, NowPlayingCarouselFaceContext) -> AnyView
    let center: Center

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isRenderingSceneActive) private var isRenderingSceneActive
    @GestureState private var isGestureActive = false
    @AppStorage(NowPlayingCarouselHintPolicy.shownStorageKey) private var hintShown = false

    init(
        isActive: Bool, minimalLyrics: Bool = false,
        lyricsPresentation: NowPlayingLyricsPresentation? = nil,
        configuration: NowPlayingCarouselConfiguration,
        cardSettings: NowPlayingCarouselCardSettings,
        cardContext: NowPlayingCarouselCardContext,
        state: NowPlayingCarouselState,
        size: CGSize,
        safeInsets: EdgeInsets,
        appearance: NowPlayingAppearance,
        isSurfaceExposed: Bool,
        isKaraokeCoverPresented: Bool,
        playerSwipeRegion: @escaping (CGPoint) -> Bool,
        panel: @escaping (NowPlayingCarouselPanel, NowPlayingCarouselFaceContext) -> AnyView,
        @ViewBuilder center: () -> Center
    ) {
        self.isActive = isActive
        self.minimalLyrics = minimalLyrics
        self.lyricsPresentation = lyricsPresentation
        self.configuration = configuration
        self.cardSettings = cardSettings
        self.cardContext = cardContext
        self.state = state
        self.size = size
        self.safeInsets = safeInsets
        self.appearance = appearance
        self.isSurfaceExposed = isSurfaceExposed
        self.isKaraokeCoverPresented = isKaraokeCoverPresented
        self.playerSwipeRegion = playerSwipeRegion
        self.panel = panel
        self.center = center()
    }

    /// 这一刻转得到的排布:当前这首一张卡都没有的面临时跳过(歌词那一面不分卡片,不跳)。
    private var visibleConfiguration: NowPlayingCarouselConfiguration {
        configuration.visible(cardSettings: cardSettings, in: cardContext)
    }

    private var showsDial: Bool { !minimalLyrics || configuration.leading.count + configuration.trailing.count > 1 }
    private var direction: CGFloat { layoutDirection == .rightToLeft ? -1 : 1 }

    /// 页里的横向滑杆按下 / 松开。
    private var controlEditingHandler: (Bool) -> Void {
        { [state] editing in
            MainActor.assumeIsolated {
                state.isControlEditing = editing
                if editing, state.isDragging { state.settle(on: state.settledPage) }
            }
        }
    }

    var body: some View {
        let visible = visibleConfiguration
        let pages = visible.pages
        let playerIndex = visible.playerPageIndex
        let settledIndex = pages.firstIndex(of: state.settledPage) ?? playerIndex
        let departingIndex = state.departingPage.flatMap { pages.firstIndex(of: $0) }
        let mounted = isActive ? mountedPanels(pages: pages, settledIndex: settledIndex, departingIndex: departingIndex) : []
        let slot = { NowPlayingCarouselPagingPolicy.slot(pageIndex: $0, settledIndex: settledIndex,
                                                        departingIndex: departingIndex, pageCount: pages.count) }
        let playerSlot = isActive ? slot(playerIndex) : 0
        let width = size.width

        ZStack {
            // 两侧页底下那层玻璃:不跟着页走,播放器移走多少就显出多少,两侧的面之间翻页时一直铺满,不出接缝。
            if isActive, showsDial, pages.count > 1 {
                NowPlayingCarouselFaceBackdrop(state: state, playerSlot: playerSlot, appearance: appearance)
            }

            center
                .overlay(alignment: .top) {
                    if isActive, showsDial, pages.count > 1 {
                        NowPlayingCarouselDial(page: .player, pages: pages, state: state,
                            lyricsPresentation: lyricsPresentation, appearance: appearance, safeInsets: safeInsets, width: width)
                    }
                }
                .modifier(NowPlayingCarouselPageMotion(
                    state: state, slot: playerSlot, width: width,
                    direction: Double(direction), reducesMotion: reduceMotion, isActive: isActive
                ))
                .allowsHitTesting(!isActive || settledIndex == playerIndex)
                .accessibilityHidden(isActive && settledIndex != playerIndex)

            ForEach(mounted, id: \.self) { kind in
                let index = pages.firstIndex(of: .panel(kind)) ?? settledIndex
                let isResting = state.restingPage == .panel(kind)
                let context = NowPlayingCarouselFaceContext(
                    phase: isResting ? .settled : .preview,
                    isSurfaceExposed: isSurfaceExposed && isResting,
                    cards: cardSettings.visibleCards(on: kind, in: cardContext)
                )
                NowPlayingCarouselPanelSlot(
                    key: .init(panel: kind, context: context, isLight: appearance.isLight, insets: safeInsets),
                    make: { panel(kind, context) }
                )
                .equatable()
                .overlay(alignment: .top) {
                    if showsDial && !(minimalLyrics && kind == .lyrics) {
                        NowPlayingCarouselDial(page: .panel(kind), pages: pages, state: state,
                            lyricsPresentation: lyricsPresentation, appearance: appearance, safeInsets: safeInsets, width: width,
                            cards: context.cards)
                    }
                }
                .modifier(NowPlayingCarouselPageMotion(
                    state: state, slot: slot(index),
                    width: width, direction: Double(direction), reducesMotion: reduceMotion, isActive: true,
                    freezesScrollingWhileDragging: index == settledIndex
                ))
                .allowsHitTesting(index == settledIndex)
                .accessibilityHidden(index != settledIndex)
            }
        }
        .modifier(NowPlayingCarouselTopBarHost(
            state: state, lyricsPresentation: lyricsPresentation, pageCount: pages.count,
            isActive: isActive && showsDial, isSurfaceExposed: isSurfaceExposed, safeInsets: safeInsets
        ))
        .contentShape(Rectangle())
        .simultaneousGesture(carouselDrag(settledIndex: settledIndex, playerIndex: playerIndex), including: isActive ? .all : .subviews)
        .environment(\.nowPlayingCarouselControlEditing, controlEditingHandler)
        .environment(\.nowPlayingCarouselGestureRegions, state.gestureRegions)
        .environment(\.nowPlayingCarouselTapGuard, state.tapGuard)
        .sensoryFeedback(.selection, trigger: state.settledPage)
        .onChange(of: isGestureActive) { _, active in
            // 手势被系统打断时没有 onEnded:弹回停着的那一页。
            guard !active else { return }
            state.resetGesture()
            if state.isDragging { state.settle(on: state.settledPage) }
        }
        .onChange(of: isActive && minimalLyrics, initial: true) { _, enabled in state.canOpenLyricsPage = enabled }
        .onChange(of: isActive) { _, active in
            if active { state.resume(in: pages) } else { state.suspend() }
        }
        .onChange(of: pages, initial: true) { _, newPages in
            state.pagesDidChange(newPages)
            if !newPages.contains(state.settledPage) { state.returnToPlayer(animated: false) }
        }
        .onChange(of: isActive && minimalLyrics && lyricsPresentation?.isVisible == true, initial: true) { _, transfer in
            guard transfer else { return }
            lyricsPresentation?.isVisible = false
            state.settle(on: .panel(.lyrics), animated: false)
        }
        .onChange(of: reduceMotion, initial: true) { _, reduces in state.reducesMotion = reduces }
        .onChange(of: isKaraokeCoverPresented) { _, presented in
            if !presented { state.isKaraokeHandedOff = false }
        }
        .onAppear {
            // 全屏效果收起后普通播放页重新装上:临时指定的效果用完了,停着的那一面照旧在。
            state.fullscreenEffectOverride = nil
            // 进全屏时面里的双指张开、滑杆还按着就被整页卸下,没机会说「松开了」;重新装上时一律当作没在调。
            state.isControlEditing = false
            state.canOpenLyricsPage = isActive && minimalLyrics
            if isActive { state.resume(in: pages) }
        }
        .onChange(of: isRenderingSceneActive) { _, active in if !active { state.haltDisplayMotion() } }
        .onReceive(NotificationCenter.default.publisher(for: .primuseMemoryPressure)) { _ in state.similarCache.clear() }
        .onDisappear {
            state.canOpenLyricsPage = false
            state.haltDisplayMotion()
        }
        .task(id: WarmUpKey(
            settledPage: state.settledPage, pages: pages,
            isReady: isActive && isSurfaceExposed && !state.isDragging && !state.isSettling
        )) {
            await warmUpNeighbors(pages: pages, settledIndex: settledIndex)
        }
        .task(id: hintTrigger) { await playHintIfNeeded(visible, pages: pages, settledIndex: settledIndex) }
        #if DEBUG
        .task {
            // 取证:`PRIMUSE_DEBUG_CAROUSEL_FACE=sound|explore|upNext|stage|lyrics` 让播放页一出现就停在那一面。
            guard let name = ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_CAROUSEL_FACE"],
                  let face = NowPlayingCarouselPanel(rawValue: name) else { return }
            try? await Task.sleep(for: .seconds(2))
            if pages.contains(.panel(face)) { state.settle(on: .panel(face)) }
        }
        #endif
    }

    /// 此刻要挂着的两侧面(规则见 `NowPlayingCarouselPagingPolicy.mountedIndices`)。
    private func mountedPanels(
        pages: [NowPlayingCarouselPage],
        settledIndex: Int,
        departingIndex: Int?
    ) -> [NowPlayingCarouselPanel] {
        let warm = Set(state.warmPanels.compactMap { pages.firstIndex(of: .panel($0)) })
        return NowPlayingCarouselPagingPolicy.mountedIndices(
            settledIndex: settledIndex,
            departingIndex: departingIndex,
            warmIndices: warm,
            pageCount: pages.count
        )
        .compactMap { pages[$0].panel }
    }

    private func carouselDrag(settledIndex: Int, playerIndex: Int) -> some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($isGestureActive) { _, active, _ in active = true }
            .onChanged { value in
                state.noteTouchMovement()
                if state.gestureStart != value.startLocation {
                    state.gestureStart = value.startLocation
                    state.gestureAxis = nil
                    let x = direction > 0 ? value.startLocation.x : size.width - value.startLocation.x
                    state.gestureAllowed = isActive && state.pages.count > 1 && !(lyricsPresentation?.isVisible ?? false)
                        && x >= safeInsets.leading && x <= size.width - safeInsets.trailing
                        && (settledIndex != playerIndex || playerSwipeRegion(value.startLocation))
                        && !state.gestureRegions.contains(value.startLocation)
                }
                guard state.gestureAllowed, !state.isControlEditing else { return }
                if state.gestureAxis == nil {
                    state.gestureAxis = NowPlayingCarouselPolicy.recognizedAxis(
                        translationX: Double(value.translation.width),
                        translationY: Double(value.translation.height)
                    )
                }
                guard state.gestureAxis == .horizontal else { return }
                if !state.isDragging { state.beginDrag() }
                state.drag(translation: Double(value.translation.width * direction), pageWidth: Double(size.width))
            }
            .onEnded { value in
                defer { state.resetGesture() }
                guard state.gestureAxis == .horizontal, state.isDragging else { return }
                state.endDrag(
                    translation: Double(value.translation.width * direction),
                    predictedEndTranslation: Double(value.predictedEndTranslation.width * direction),
                    velocity: Double(value.velocity.width * direction),
                    pageWidth: Double(size.width)
                )
            }
    }

    // MARK: 预先挂上相邻的面

    private struct WarmUpKey: Equatable {
        let settledPage: NowPlayingCarouselPage
        let pages: [NowPlayingCarouselPage]
        let isReady: Bool
    }

    /// 停稳一会儿后把相邻的面挂上,一面一面来;往那边翻时只剩平移,不在手指刚动的那一帧现建一整面。
    /// 拖动、转到位途中、播放页没露在外面(收着、被弹出页盖着)时不挂。
    private func warmUpNeighbors(pages: [NowPlayingCarouselPage], settledIndex: Int) async {
        guard isActive, isSurfaceExposed, !state.isDragging, !state.isSettling else { return }
        do { try await Task.sleep(for: NowPlayingCarouselState.warmUpDelay) } catch { return }
        guard !Task.isCancelled, !state.isDragging, !state.isSettling else { return }
        state.trimWarmPanels()
        for index in NowPlayingCarouselPagingPolicy.neighborIndices(of: settledIndex, pageCount: pages.count) {
            guard !Task.isCancelled else { return }
            guard let panel = pages[index].panel, !state.warmPanels.contains(panel) else { continue }
            state.warm(panel)
            do { try await Task.sleep(for: NowPlayingCarouselState.warmUpStagger) } catch { return }
        }
    }

    // MARK: 首次回弹

    /// 打开转轮后第一次停在露出来的播放器上（至少有两页时才提示）。
    private var hintTrigger: Bool {
        isActive && showsDial && isSurfaceExposed && !hintShown && state.pages.count > 1 && state.settledPage == .player
    }

    private var isLyricsHiddenForHint: Bool {
        !(lyricsPresentation?.isVisible ?? false)
    }

    /// 轻轻往右边、再往左边各露一点,让人知道两边有东西。只做一次;减弱动态效果时不动,只记下做过了。
    /// 做完才记下:记下那一刻 `hintTrigger` 变了,这个任务随之取消,不能先记再做。
    private func playHintIfNeeded(
        _ visible: NowPlayingCarouselConfiguration,
        pages: [NowPlayingCarouselPage],
        settledIndex: Int
    ) async {
        guard hintTrigger, isLyricsHiddenForHint else { return }
        let steps = NowPlayingCarouselHintPolicy.bounceSteps(
            hasLeading: !visible.leading.isEmpty, hasTrailing: !visible.trailing.isEmpty
        )
        guard !steps.isEmpty else { return }
        do { try await Task.sleep(for: .seconds(1.2)) } catch { return }
        guard hintTrigger, isLyricsHiddenForHint, !state.isDragging else { return }
        guard !reduceMotion else {
            hintShown = true
            return
        }
        // 露出来的是真的那一面:还没预先挂上的先挂上。
        for index in NowPlayingCarouselPagingPolicy.neighborIndices(of: settledIndex, pageCount: pages.count) {
            if let panel = pages[index].panel { state.warm(panel) }
        }
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        var isComplete = true
        for step in steps {
            guard !Task.isCancelled, !state.isDragging, state.settledPage == .player else {
                isComplete = false
                break
            }
            // 回弹的几步按手指位移的方向写,偏移和它反号。
            state.nudge(to: -step)
            guard step != 0 else { continue }
            do { try await Task.sleep(for: .milliseconds(420)) } catch { isComplete = false; break }
        }
        if isComplete {
            hintShown = true
        } else if !state.isDragging, state.offset != 0 || state.isSettling || state.hasActiveDisplayLink {
            // 引导被取消、遮挡或切页中断时直接静默归位，不再新启显示链接。
            state.settle(on: state.settledPage, animated: false)
        }
    }
}

// MARK: - 逐帧的几层

/// 一页的平移:只有这个修饰符读逐帧变的偏移,页里的内容不跟着重算。每帧只改一个平移(减弱动态效果时只改透明度),
/// 不做三维变换、不叠压暗层,整页不必另开离屏绘制;整页移出去以后不画。
private struct NowPlayingCarouselPageMotion: ViewModifier {
    let state: NowPlayingCarouselState
    /// 这一页排在停着那一页的第几格(`NowPlayingCarouselPagingPolicy.slot`)。
    let slot: Int
    let width: CGFloat
    /// 书写方向从右往左时整条镜像。
    let direction: Double
    let reducesMotion: Bool
    /// 转轮不转时(只画播放器)不读偏移,也就不随它重画。
    let isActive: Bool
    /// 两侧的面:横拖翻页时面里竖着滚的列表(接下来的队列、发现、调音)停住。手指难免带一点上下,
    /// 列表本来会跟着挪、松手后还顺着惯性滑一段,翻回来时位置已经变了。只在拖动起手、松手时变。
    var freezesScrollingWhileDragging = false

    func body(content: Content) -> some View {
        let progress = isActive ? state.progress(slot: slot) : 0
        let isOnScreen = NowPlayingCarouselPagingPolicy.isOnScreen(progress: progress)
        // 减弱动态效果时露着的页留在原处交叉淡入淡出;看不见的页照样挪到屏幕外,
        // 它们记下的横向内容区(滑杆、横向滚动条)才不会挡住停着那一页上的横滑。
        let shift = reducesMotion && isOnScreen ? 0 : CGFloat(progress * direction) * width
        // 整页一起平移，避免预排好的隐藏歌词逐行跟着横移更新几何信息。
        content
            .geometryGroup()
            .visualEffect { effect, _ in effect.offset(x: shift) }
            .opacity(reducesMotion
                ? NowPlayingCarouselPagingPolicy.crossfadeOpacity(progress: progress)
                : (isOnScreen ? 1 : 0))
            .scrollDisabled(freezesScrollingWhileDragging && state.isDragging)
    }
}

/// 两侧页底下那层半透明的玻璃:播放页背景(封面取色)不动,两侧的面压在这层上,看得出是另一页。
/// 不跟着页走,播放器移走多少就显出多少,只改颜色的深浅,不整层调透明度。
private struct NowPlayingCarouselFaceBackdrop: View {
    let state: NowPlayingCarouselState
    let playerSlot: Int
    let appearance: NowPlayingAppearance

    var body: some View {
        let amount = NowPlayingCarouselPagingPolicy.backdropAmount(
            playerProgress: state.progress(slot: playerSlot)
        )
        NowPlayingCarouselFaceBackground(appearance: appearance, amount: amount)
            .opacity(amount > 0.001 ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// 两侧的面按 (面, 状态, 深浅) 比较:转轮因为拖动、换页重算时,面里的内容不跟着重算。
///
/// 歌词那一面例外:里面的歌词、译文、罗马音是播放页自己的状态,换歌、译文到了都得跟着换,按这几样比较拦不住旧的。
/// 它每次跟着转轮重算(只在换页、按下松手时,不逐帧),里面的歌词列表按自己的输入比较,没变就不重算。
private struct NowPlayingCarouselPanelSlot: View, Equatable {
    struct Key: Equatable {
        let panel: NowPlayingCarouselPanel
        let context: NowPlayingCarouselFaceContext
        let isLight: Bool
        let insets: EdgeInsets
    }
    let key: Key
    let make: () -> AnyView

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.key == rhs.key && lhs.key.panel != .lyrics
    }

    var body: some View { make() }
}

// MARK: - 两侧普通面的外壳

/// 两侧普通面共用的外壳:顶上一行左边是转盘(当前这一面在转盘上写着名字),右边是进全屏与「回到播放器」,
/// 中间是内容,底下一条正在播放。双指张开也进全屏(去向由调用方按面定)。底下那层玻璃由转轮统一铺
/// (`NowPlayingCarouselFaceBackdrop`),不跟着页走。
struct NowPlayingCarouselPanelPage<Content: View>: View {
    let panel: NowPlayingCarouselPanel
    let side: NowPlayingCarouselConfiguration.Side
    let safeInsets: EdgeInsets
    let appearance: NowPlayingAppearance
    var showsNowPlayingStrip = true
    /// 双指张开进全屏。歌词那一面不进:双指缩放在歌词上是调字号。
    var expandsOnPinch = true
    let onExpand: () -> Void
    let onReturnToPlayer: () -> Void
    @ViewBuilder let content: Content

    /// 设置里可以关掉底下那一条正在播放,面里只留这一面自己的内容。
    @AppStorage(NowPlayingCarouselConfiguration.showsNowPlayingStripStorageKey)
    private var stripEnabled = NowPlayingCarouselConfiguration.showsNowPlayingStripByDefault

    var body: some View {
        let showsStrip = showsNowPlayingStrip && stripEnabled
        VStack(spacing: 0) {
            NowPlayingCarouselFaceHeader(
                side: side,
                safeInsets: safeInsets,
                appearance: appearance,
                onExpand: onExpand,
                onReturnToPlayer: onReturnToPlayer
            )
            .padding(.bottom, 12)

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // 没有那一条时内容一直铺到底,能滚的内容最后一行让开底部的横条。
                .safeAreaPadding(.bottom, showsStrip ? 0 : max(safeInsets.bottom, 12))

            if showsStrip {
                NowPlayingCarouselNowPlayingStrip(appearance: appearance, onTap: onReturnToPlayer)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .padding(.bottom, max(safeInsets.bottom, 12))
            }
        }
        .padding(.leading, safeInsets.leading)
        .padding(.trailing, safeInsets.trailing)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .nowPlayingCarouselPinchToExpand(onExpand, expands: expandsOnPinch)
    }
}

/// 两侧每一面最上面那一行:和转盘同一行,名字已经写在转盘上,这里只放右边两颗键(进全屏、回到播放器),
/// 左边让给转盘。卡拉 OK 舞台那一面也是这一行,随时看得到去别的面、回播放器的路。
struct NowPlayingCarouselFaceHeader: View {
    let side: NowPlayingCarouselConfiguration.Side
    let safeInsets: EdgeInsets
    let appearance: NowPlayingAppearance
    let onExpand: () -> Void
    let onReturnToPlayer: () -> Void

    var body: some View {
        HStack(spacing: NowPlayingCarouselDial.buttonSpacing) {
            Spacer(minLength: NowPlayingCarouselDial.buttonSpacing)

            NowPlayingCarouselHeaderButton(
                symbol: "arrow.up.left.and.arrow.down.right",
                label: "player_carousel_expand",
                appearance: appearance,
                action: onExpand
            )

            NowPlayingCarouselHeaderButton(
                symbol: side == .leading ? "chevron.forward" : "chevron.backward",
                label: "player_carousel_back",
                appearance: appearance,
                action: onReturnToPlayer
            )
        }
        .frame(height: NowPlayingCarouselDial.rowHeight)
        .padding(.top, safeInsets.top + NowPlayingCarouselDial.topInset)
        .padding(.horizontal, NowPlayingCarouselDial.edgeInset)
    }
}

/// 面标题栏右边的圆钮。
struct NowPlayingCarouselHeaderButton: View {
    let symbol: String
    let label: LocalizedStringKey
    let appearance: NowPlayingAppearance
    let action: () -> Void

    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard

    var body: some View {
        Button {
            tapGuard.perform(action)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(appearance.primary)
                .frame(width: NowPlayingCarouselDial.rowHeight, height: NowPlayingCarouselDial.rowHeight)
                .background(Circle().fill(appearance.primary.opacity(0.12)))
                .contentShape(Circle().inset(by: -5))
        }
        .buttonStyle(.pmPressable)
        .accessibilityLabel(Text(label))
    }
}

/// 底下的播放页背景(封面取色)是静止的;两侧的面压在一层半透明的玻璃上,看得出是另一页。
/// `amount` 是这层显出多少(0 看不见,1 铺满),乘在颜色上,不整层调透明度(那样要另开离屏绘制)。
struct NowPlayingCarouselFaceBackground: View {
    let appearance: NowPlayingAppearance
    var amount: Double = 1

    var body: some View {
        ZStack {
            (appearance.isLight ? Color.white.opacity(0.34 * amount) : Color.black.opacity(0.26 * amount))
            LinearGradient(
                colors: [appearance.primary.opacity(0.06 * amount), .clear],
                startPoint: .top,
                endPoint: .center
            )
        }
        .ignoresSafeArea()
    }
}

// MARK: - 双指张开进全屏

private struct NowPlayingCarouselPinchToExpand: ViewModifier {
    let onExpand: () -> Void
    /// 为假时不进全屏,只照样告诉转轮「两根手指按着」(面里的内容自己用双指,比如歌词缩放)。
    var expands = true

    @Environment(\.nowPlayingCarouselControlEditing) private var reportsControlEditing
    @GestureState private var isPinching = false
    @State private var hasFired = false
    /// 告诉过转轮「正按着」、还没说松开。
    @State private var isReportingEditing = false

    func body(content: Content) -> some View {
        content
            .simultaneousGesture(
                MagnifyGesture(minimumScaleDelta: 0.02)
                    .updating($isPinching) { _, pinching, _ in pinching = true }
                    .onChanged { value in
                        guard expands, !hasFired,
                              NowPlayingCarouselFullscreenPolicy.pinchCommits(magnification: Double(value.magnification))
                        else { return }
                        hasFired = true
                        onExpand()
                    }
            )
            // 两根手指按着的时候转轮不翻页;松开(或被系统打断)后再认横滑。
            .onChange(of: isPinching) { _, pinching in
                isReportingEditing = pinching
                reportsControlEditing(pinching)
                if !pinching { hasFired = false }
            }
            // 张开进了全屏、这一面跟着卸下时手指还没松:替它说一声松开了,不然转轮一直不认横滑。
            .onDisappear {
                guard isReportingEditing else { return }
                isReportingEditing = false
                reportsControlEditing(false)
            }
    }
}

extension View {
    /// 在转轮的面上双指张开过了门槛就进全屏,一次手势只进一次。`expands` 为假时只挡住两指按着时的翻页。
    func nowPlayingCarouselPinchToExpand(_ onExpand: @escaping () -> Void, expands: Bool = true) -> some View {
        modifier(NowPlayingCarouselPinchToExpand(onExpand: onExpand, expands: expands))
    }
}

// MARK: - 卡片

/// 面里一张卡片的底:圆角玻璃、标题行(图标、名字、右侧附件)、内容。
struct NowPlayingCarouselCardContainer<Accessory: View, Content: View>: View {
    let card: NowPlayingCarouselCard
    let appearance: NowPlayingAppearance
    var subtitle: String? = nil
    var contentPadding = true
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: card.symbolName)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(card.panel.tint)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(card.titleKey)
                        .font(.headline)
                        .foregroundStyle(appearance.primary)
                        .lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(verbatim: subtitle)
                            .font(.caption)
                            .foregroundStyle(appearance.secondary)
                            .lineLimit(1)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                accessory
            }
            .padding(.horizontal, 16)

            content
                .padding(.horizontal, contentPadding ? 16 : 0)
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(appearance.isLight ? Color.white.opacity(0.5) : Color.white.opacity(0.07))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(appearance.primary.opacity(0.08), lineWidth: 0.5)
                )
        }
    }
}

extension NowPlayingCarouselCardContainer where Accessory == EmptyView {
    init(
        card: NowPlayingCarouselCard,
        appearance: NowPlayingAppearance,
        subtitle: String? = nil,
        contentPadding: Bool = true,
        @ViewBuilder content: () -> Content
    ) {
        self.card = card
        self.appearance = appearance
        self.subtitle = subtitle
        self.contentPadding = contentPadding
        self.accessory = EmptyView()
        self.content = content()
    }
}

/// 一面里竖着排的几张卡片。翻页时卡片就在原位跟着整页平移,不再另做一遍升起、淡入
/// (那几层透明度与位移动画和翻页同时跑,每张卡都要另开离屏绘制)。
struct NowPlayingCarouselCardStack<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                content
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 16)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .nowPlayingCarouselHidesScrollEdges()
    }
}

extension View {
    /// 面里的卡片不在任何栏底下,系统的滚动边缘效果没有要让开的东西;iOS 27 上卡片里的开关、滑杆
    /// 还会把它招出来,最上面两张卡整块糊成毛玻璃。面里竖着滚的地方一律关掉。
    @ViewBuilder
    func nowPlayingCarouselHidesScrollEdges() -> some View {
        if #available(iOS 26.0, *) {
            scrollEdgeEffectHidden(true, for: .vertical)
        } else {
            self
        }
    }
}

// MARK: - 底下一条正在播放

/// 两侧页底部那一条:封面、歌名、播放 / 暂停、下一首,下沿一根细进度。点空白处回到播放器。
struct NowPlayingCarouselNowPlayingStrip: View {
    let appearance: NowPlayingAppearance
    let onTap: () -> Void

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard

    var body: some View {
        let song = player.currentSong
        HStack(spacing: 12) {
            // 照常读盘(同迷你条):关了 `loadsHighResolution` 只认内存里的缩略图,播放页开着时换歌这里一直是占位。
            CachedArtworkView(
                coverRef: song?.coverArtFileName,
                songID: song?.id ?? "",
                size: 44,
                cornerRadius: 9,
                sourceID: song?.sourceID,
                filePath: song?.filePath,
                fileFormat: song?.fileFormat,
                revisionToken: player.coverRevision
            )
            .artworkCrossfade()
            .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: song?.title ?? "")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(appearance.primary)
                    .lineLimit(1)
                Text(verbatim: song.flatMap { library.artistDisplayName(for: $0) } ?? song?.artistName ?? "")
                    .font(.caption)
                    .foregroundStyle(appearance.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                tapGuard.perform { player.togglePlayPause() }
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(appearance.primary)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(player.isPlaying ? LocalizedStringKey("pause") : LocalizedStringKey("play")))

            Button {
                tapGuard.perform { Task { await player.next() } }
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(appearance.primary)
                    .frame(width: 36, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("next"))
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(alignment: .bottom) {
                    NowPlayingCarouselStripProgress(appearance: appearance)
                        .padding(.horizontal, 18)
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(appearance.primary.opacity(0.08), lineWidth: 0.5)
                )
        }
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onTapGesture { tapGuard.perform(onTap) }
    }
}

/// 进度单独一层:只有它跟着播放时间刷新。
private struct NowPlayingCarouselStripProgress: View {
    let appearance: NowPlayingAppearance
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.playerSurfaceIsAwake) private var playerSurfaceIsAwake

    var body: some View {
        let duration = playerSurfaceIsAwake ? player.duration : 0
        let currentTime = playerSurfaceIsAwake ? player.currentTime : 0
        let fraction = duration > 0 ? min(max(currentTime / duration, 0), 1) : 0
        GeometryReader { geometry in
            Capsule()
                .fill(appearance.primary.opacity(0.12))
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(appearance.primary.opacity(0.7))
                        .frame(width: geometry.size.width * fraction)
                }
        }
        .frame(height: 2)
        .allowsHitTesting(false)
    }
}

// MARK: - 面里的小部件

struct NowPlayingCarouselSongRow: View {
    enum Leading {
        case artwork
        case trackNumber(Int)
    }

    let song: Song
    let detail: String?
    let leading: Leading
    let isCurrent: Bool
    let appearance: NowPlayingAppearance
    var horizontalPadding: CGFloat = 22
    var showsDuration = true

    @Environment(MusicLibrary.self) private var library

    var body: some View {
        HStack(spacing: 12) {
            switch leading {
            case .artwork:
                // 不能关 `loadsHighResolution`:关了只认内存里已有的缩略图,相似歌曲、艺人的其他歌
                // 多半没在别处画过,整列都是占位。40 点的图本来就只解码这么大。
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: 40,
                    cornerRadius: 8,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat
                )
                .frame(width: 40, height: 40)
            case .trackNumber(let number):
                Group {
                    if isCurrent {
                        SongRowPlayingWaveform(tint: appearance.primary, font: .system(size: 13, weight: .bold))
                    } else {
                        Text(number, format: .number.grouping(.never))
                            .font(.subheadline.monospacedDigit())
                    }
                }
                .foregroundStyle(isCurrent ? appearance.primary : appearance.tertiary)
                .frame(width: 26)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: song.title)
                    .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(appearance.primary)
                    .lineLimit(1)
                Text(verbatim: subtitle)
                    .font(.caption)
                    .foregroundStyle(appearance.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if showsDuration, song.duration > 0 {
                Text(Duration.seconds(song.duration).formatted(.time(pattern: .minuteSecond)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(appearance.tertiary)
            }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }

    private var subtitle: String {
        let artist = library.artistDisplayName(for: song) ?? song.artistName ?? ""
        guard let detail, !detail.isEmpty else { return artist }
        return artist.isEmpty ? detail : "\(artist) · \(detail)"
    }
}

struct NowPlayingCarouselRowButtonStyle: ButtonStyle {
    let appearance: NowPlayingAppearance
    var inset: CGFloat = 10

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(appearance.primary.opacity(configuration.isPressed ? 0.10 : 0))
                    .padding(.horizontal, inset)
            )
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

struct NowPlayingCarouselCapsuleButton: View {
    let title: LocalizedStringKey
    let symbol: String
    let isProminent: Bool
    /// 在忙时转圈；`cancelsWhileBusy` 的那颗照样能点，点了就是不等了。
    var isBusy = false, cancelsWhileBusy = false, isCompact = false
    let appearance: NowPlayingAppearance
    let action: () -> Void

    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard

    var body: some View {
        Button {
            tapGuard.perform(action)
        } label: {
            HStack(spacing: 6) {
                if isBusy {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: isCompact ? 11 : 13, weight: .bold))
                }
                Text(title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .font((isCompact ? Font.caption : Font.subheadline).weight(.semibold))
            .foregroundStyle(isProminent ? prominentInk : appearance.primary)
            .padding(.horizontal, isCompact ? 11 : 16)
            .padding(.vertical, isCompact ? 6 : 11)
            .frame(maxWidth: isCompact ? nil : .infinity)
            .background(
                Capsule().fill(isProminent ? appearance.primary : appearance.primary.opacity(0.12))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.pmPressable)
        .disabled(isBusy && !cancelsWhileBusy)
    }

    /// 实心钮上的字用底色的反色。
    private var prominentInk: Color {
        appearance.isLight ? .white : .black
    }
}

struct NowPlayingCarouselEmptyNote: View {
    let symbol: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey?
    let appearance: NowPlayingAppearance

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(appearance.tertiary)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(appearance.primary)
                .multilineTextAlignment(.center)
            if let message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(appearance.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 20)
    }
}

/// 还没算好时的几行骨架。
struct NowPlayingCarouselLoadingRows: View {
    let appearance: NowPlayingAppearance
    var count = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(0..<count, id: \.self) { index in
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .frame(width: 40, height: 40)
                    VStack(alignment: .leading, spacing: 6) {
                        Capsule().frame(width: CGFloat(150 - index * 9), height: 10)
                        Capsule().frame(width: CGFloat(96 + index * 7), height: 8)
                    }
                }
            }
        }
        .foregroundStyle(appearance.primary.opacity(0.08))
        .padding(.vertical, 4)
        .accessibilityHidden(true)
    }
}

/// 卡片里一行「这里现在用不了」的说明,可带一颗解决的按钮。
struct NowPlayingCarouselCardNotice: View {
    let message: String
    var actionTitle: LocalizedStringKey? = nil
    let appearance: NowPlayingAppearance
    var action: () -> Void = {}

    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "info.circle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(appearance.secondary)
                .accessibilityHidden(true)
            Text(verbatim: message)
                .font(.caption)
                .foregroundStyle(appearance.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let actionTitle {
                Button {
                    tapGuard.perform(action)
                } label: {
                    Text(actionTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(appearance.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(appearance.primary.opacity(0.12)))
                }
                .buttonStyle(.pmPressable)
            }
        }
    }
}

#endif
