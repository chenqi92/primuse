import Observation
import PrimuseKit
import SwiftUI

/// 歌词顶栏只读微标的瞬态唤醒与交互保持状态。
///
/// 独立为引用对象后，仅顶栏叠层与遮罩叶子视图订阅显隐变化，3.5 秒自动淡出不会触发整棵歌词列表重算。
@MainActor
@Observable
final class LyricsTransientHeaderActivity {
    private(set) var activeWakeToken: UInt64 = 1
    private(set) var dismissedWakeToken: UInt64?
    private(set) var isHoldingInteraction = false
    @ObservationIgnored private var lastPointerLocation: CGPoint?
    @ObservationIgnored private var lastWakeUptime: TimeInterval = -.infinity

    init() {}
}

extension LyricsTransientHeaderActivity {
    private static let wakeThrottleInterval: TimeInterval = 0.4

    func wakeImmediate() {
        lastWakeUptime = ProcessInfo.processInfo.systemUptime
        activeWakeToken &+= 1
    }

    func wake() {
        let now = ProcessInfo.processInfo.systemUptime
        let isCurrentlyDismissed = dismissedWakeToken == activeWakeToken
        guard isCurrentlyDismissed || (now - lastWakeUptime) >= Self.wakeThrottleInterval else { return }
        lastWakeUptime = now
        activeWakeToken &+= 1
    }

    func setHoldingInteraction(_ holding: Bool) {
        guard isHoldingInteraction != holding else { return }
        isHoldingInteraction = holding
        wakeImmediate()
    }

    func recordPointerHover(location: CGPoint?) {
        guard let location else {
            lastPointerLocation = nil
            return
        }
        defer { lastPointerLocation = location }
        guard let previous = lastPointerLocation else {
            wake()
            return
        }
        let dx = Double(location.x - previous.x)
        let dy = Double(location.y - previous.y)
        if LyricsInfoBadgeVisibilityPolicy.shouldWakeForPointerDelta(dx: dx, dy: dy) {
            wake()
        }
    }

    func dismiss(token: UInt64) {
        guard token == activeWakeToken, dismissedWakeToken != token else { return }
        dismissedWakeToken = token
    }
}

/// 歌词顶栏的去胶囊只读属性微标（iOS、macOS、tvOS 共用）：标明「逐字 / 模拟逐字」与歌词来源。
struct LyricsInfoBadges: View {
    let state: LyricsInfoBadgeState
    let foreground: Color
    var showsLegibilityShadow = false

    init(
        state: LyricsInfoBadgeState,
        foreground: Color,
        showsLegibilityShadow: Bool = false
    ) {
        self.state = state
        self.foreground = foreground
        self.showsLegibilityShadow = showsLegibilityShadow
    }

    init(
        showsWordLevel: Bool,
        showsSimulatedWordTiming: Bool = false,
        source: LyricsSourceBadge?,
        foreground: Color,
        showsLegibilityShadow: Bool = false
    ) {
        self.state = LyricsInfoBadgeState.resolve(
            hasWordLevelLyrics: showsWordLevel,
            usesSimulatedWordTiming: showsSimulatedWordTiming,
            showsLyricsSource: true,
            isSpokenWord: false,
            source: source
        )
        self.foreground = foreground
        self.showsLegibilityShadow = showsLegibilityShadow
    }

    var body: some View {
        if !state.isEmpty {
            HStack(spacing: itemSpacing) {
                if let timing = state.timing {
                    timingLabel(timing)
                }
                if state.timing != nil, state.source != nil {
                    Text(verbatim: "·")
                        .font(textFont)
                        .foregroundStyle(foreground.opacity(0.55))
                        .accessibilityHidden(true)
                }
                if let source = state.source {
                    sourceLabel(source)
                }
            }
            .foregroundStyle(foreground)
            .padding(.vertical, verticalPadding)
            .shadow(
                color: showsLegibilityShadow ? .black.opacity(0.38) : .clear,
                radius: showsLegibilityShadow ? 6 : 0,
                y: showsLegibilityShadow ? 1 : 0
            )
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func timingLabel(_ timing: LyricsInfoBadgeState.TimingKind) -> some View {
        switch timing {
        case .simulatedWord:
            HStack(spacing: iconSpacing) {
                Image(systemName: "waveform")
                    .font(symbolFont)
                Text("lyrics_simulated_word_badge")
                    .font(textFont)
                    .lineLimit(1)
            }
            .accessibilityIdentifier("simulatedWordLyricsBadge")
        case .wordLevel:
            HStack(spacing: iconSpacing) {
                Image(systemName: "waveform")
                    .font(symbolFont)
                Text("lyrics_word_level_badge")
                    .font(textFont)
                    .lineLimit(1)
            }
        }
    }

    private func sourceLabel(_ source: LyricsSourceBadge) -> some View {
        let title = source.displayTitle
        return HStack(spacing: iconSpacing) {
            Image(systemName: source.symbolName)
                .font(symbolFont)
            Text(verbatim: title)
                .font(textFont)
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: String(
            format: String(localized: "lyrics_source_badge_a11y_format"),
            title
        )))
    }

    private var textFont: Font {
        #if os(tvOS)
        .caption.weight(.semibold)
        #else
        .caption.weight(.medium)
        #endif
    }

    private var symbolFont: Font {
        .caption2.weight(.semibold)
    }

    private var itemSpacing: CGFloat {
        #if os(tvOS)
        8
        #else
        6
        #endif
    }

    private var iconSpacing: CGFloat {
        #if os(tvOS)
        6
        #else
        4
        #endif
    }

    private var verticalPadding: CGFloat {
        #if os(tvOS)
        4
        #else
        3
        #endif
    }
}

/// 沉浸全屏效果页顶栏共用的只读歌词微标（随顶栏控件一同出现与收起）。
struct LyricsImmersiveInfoBadges: View {
    let hasWordLevelLyrics: Bool
    let showsSimulatedWordTiming: Bool
    let rawSource: LyricsSourceBadge?
    let isSpokenWord: Bool
    let foreground: Color
    var showsLegibilityShadow = false

    @AppStorage(PlayerAppearancePreferences.showsLyricsSourceKey)
    private var showsLyricsSource = PlayerAppearancePreferences.showsLyricsSourceByDefault

    init(
        lyrics: [LyricLine],
        showsSimulatedWordTiming: Bool,
        isSpokenWord: Bool,
        foreground: Color,
        showsLegibilityShadow: Bool = false
    ) {
        self.hasWordLevelLyrics = !lyrics.isEmpty && lyrics.contains(where: \.containsWordLevelContent)
        self.showsSimulatedWordTiming = showsSimulatedWordTiming
        self.rawSource = LyricsSourceBadge.resolve(lyrics)
        self.isSpokenWord = isSpokenWord
        self.foreground = foreground
        self.showsLegibilityShadow = showsLegibilityShadow
    }

    init(
        hasWordLevelLyrics: Bool,
        showsSimulatedWordTiming: Bool,
        rawSource: LyricsSourceBadge?,
        isSpokenWord: Bool,
        foreground: Color,
        showsLegibilityShadow: Bool = false
    ) {
        self.hasWordLevelLyrics = hasWordLevelLyrics
        self.showsSimulatedWordTiming = showsSimulatedWordTiming
        self.rawSource = rawSource
        self.isSpokenWord = isSpokenWord
        self.foreground = foreground
        self.showsLegibilityShadow = showsLegibilityShadow
    }

    var body: some View {
        let state = LyricsInfoBadgeState.resolve(
            hasWordLevelLyrics: hasWordLevelLyrics,
            usesSimulatedWordTiming: showsSimulatedWordTiming,
            showsLyricsSource: showsLyricsSource,
            isSpokenWord: isSpokenWord,
            source: rawSource
        )
        LyricsInfoBadges(
            state: state,
            foreground: foreground,
            showsLegibilityShadow: showsLegibilityShadow
        )
    }
}

/// 标准播放页顶栏的按需浮现歌词微标：切歌、加载完成或交互时显示，静默听歌 3.5 秒后自动淡出。
struct LyricsTransientInfoBadges<WakeValue: Equatable>: View {
    private struct SleepIdentity: Equatable {
        let token: UInt64
        let isPinned: Bool
        let isEmpty: Bool
        let isSceneActive: Bool
    }

    let activity: LyricsTransientHeaderActivity
    let state: LyricsInfoBadgeState
    let songID: String?
    var isSceneActive = true
    let externalWakeValue: WakeValue
    let foreground: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControlEnabled

    private var isPinnedOpen: Bool {
        LyricsInfoBadgeVisibilityPolicy.shouldStayPinnedOpen(
            isHoldingInteraction: activity.isHoldingInteraction,
            assistiveTechnologyEnabled: voiceOverEnabled || switchControlEnabled
        )
    }

    private var isVisible: Bool {
        isSceneActive && LyricsInfoBadgeVisibilityPolicy.isVisible(
            badgeState: state,
            isPinnedOpen: isPinnedOpen,
            activeWakeToken: activity.activeWakeToken,
            dismissedWakeToken: activity.dismissedWakeToken
        )
    }

    var body: some View {
        let sleepKey = SleepIdentity(
            token: activity.activeWakeToken,
            isPinned: isPinnedOpen,
            isEmpty: state.isEmpty,
            isSceneActive: isSceneActive
        )
        LyricsInfoBadges(state: state, foreground: foreground)
            .opacity(isVisible ? 1 : 0)
            .accessibilityHidden(!isVisible)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: isVisible)
            .onChange(of: songID) { _, _ in
                activity.wakeImmediate()
            }
            .onChange(of: state) { previous, current in
                if !current.isEmpty, previous != current {
                    activity.wakeImmediate()
                }
            }
            .onChange(of: isSceneActive) { wasActive, active in
                if active, !wasActive {
                    activity.wakeImmediate()
                }
            }
            .onChange(of: externalWakeValue) { _, _ in
                activity.wake()
            }
            .task(id: sleepKey) {
                guard isSceneActive, !state.isEmpty, !isPinnedOpen else { return }
                let token = activity.activeWakeToken
                do {
                    try await Task.sleep(for: .seconds(LyricsInfoBadgeVisibilityPolicy.transientVisibleDuration))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                activity.dismiss(token: token)
            }
    }
}

/// 歌词顶栏左区组合：多语种 / 译文 / 注音开关固定在最前，只读微标紧随其后（无按钮时贴齐歌词左缘），
/// 窄宽度自动折成两行，微标淡出时按钮不发生水平跳动。
struct LyricsTopLeadingHeader<WakeValue: Equatable>: View {
    let activity: LyricsTransientHeaderActivity
    let badgeState: LyricsInfoBadgeState
    let companionTracks: LyricBundledTranslationPolicy.Tracks
    let trackCatalog: LyricTrackCatalog
    let songID: String?
    var isSceneActive = true
    let externalWakeValue: WakeValue
    let buttonForeground: Color
    let buttonFill: Color
    let badgeForeground: Color
    var leadingPaddingWhenButtonsAbsent: CGFloat = 0
    var onInteraction: (() -> Void)? = nil

    private var hasCompanionButtons: Bool {
        trackCatalog.hasReplacementTracks
            || companionTracks.contains(.translation) || trackCatalog.hasSubtitleTracks
            || companionTracks.contains(.romanization) || trackCatalog.hasTransliteration
    }

    var body: some View {
        if !hasCompanionButtons {
            if !badgeState.isEmpty {
                transientBadges
                    .padding(.leading, leadingPaddingWhenButtonsAbsent)
            }
        } else if badgeState.isEmpty {
            companionButtons
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: horizontalSpacing) {
                    companionButtons
                    transientBadges
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 2) {
                    companionButtons
                    transientBadges
                        .padding(.leading, leadingPaddingWhenButtonsAbsent)
                }
            }
        }
    }

    private var horizontalSpacing: CGFloat {
        #if os(tvOS)
        12
        #else
        8
        #endif
    }

    private var companionButtons: some View {
        LyricsCompanionTrackButtons(
            tracks: companionTracks,
            catalog: trackCatalog,
            songID: songID,
            foreground: buttonForeground,
            fill: buttonFill,
            onInteraction: {
                activity.wakeImmediate()
                onInteraction?()
            }
        )
    }

    private var transientBadges: some View {
        LyricsTransientInfoBadges(
            activity: activity,
            state: badgeState,
            songID: songID,
            isSceneActive: isSceneActive,
            externalWakeValue: externalWakeValue,
            foreground: badgeForeground
        )
    }
}

/// 随顶栏可见状态动态让出顶部透明区的歌词纵向渐隐遮罩，确保滚动歌词不与固定顶栏重叠穿模。
struct LyricsAdaptiveTopClearMask: View {
    let activity: LyricsTransientHeaderActivity
    let badgeState: LyricsInfoBadgeState
    let hasPersistentTopControls: Bool
    let reservedTopHeight: CGFloat
    var baseTopClear: CGFloat = 0
    var fixedTopFade: CGFloat? = nil
    var fixedBottomFade: CGFloat? = nil
    var topFadeRatio: Double = 0.12
    var bottomFadeRatio: Double = 0.12

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControlEnabled

    private var badgesVisible: Bool {
        let pinned = LyricsInfoBadgeVisibilityPolicy.shouldStayPinnedOpen(
            isHoldingInteraction: activity.isHoldingInteraction,
            assistiveTechnologyEnabled: voiceOverEnabled || switchControlEnabled
        )
        return LyricsInfoBadgeVisibilityPolicy.isVisible(
            badgeState: badgeState,
            isPinnedOpen: pinned,
            activeWakeToken: activity.activeWakeToken,
            dismissedWakeToken: activity.dismissedWakeToken
        )
    }

    var body: some View {
        let headerClear = CGFloat(
            LyricsInfoBadgeVisibilityPolicy.topClearHeight(
                hasVisibleBadges: badgesVisible,
                hasVisibleControls: hasPersistentTopControls,
                reservedRowHeight: Double(reservedTopHeight)
            )
        )
        GeometryReader { geometry in
            let height = max(geometry.size.height, 1)
            let totalClear = min(max(0, baseTopClear + headerClear), height * 0.36)
            let topFade = fixedTopFade ?? max(20, height * topFadeRatio)
            let bottomFade = fixedBottomFade ?? max(20, height * bottomFadeRatio)
            let bodyHeight = max(0, height - totalClear - topFade - bottomFade)
            VStack(spacing: 0) {
                if totalClear > 0 {
                    Color.clear.frame(height: totalClear)
                }
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: topFade)
                Color.black
                    .frame(height: bodyHeight)
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: bottomFade)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: headerClear)
        }
    }
}

extension LyricsSourceBadge {
    /// 标签上写的字。服务器写它的类型,在线歌词源写源的名字;自定义源删掉了就用取到时记下的名字。
    var displayTitle: String {
        switch self {
        case .localEdit:
            return String(localized: "lyrics_source_badge_local_edit")
        case .file(let format?):
            return String(format: String(localized: "lyrics_source_badge_file_format"), format)
        case .file(.none):
            return String(localized: "lyrics_source_badge_file")
        case .embedded:
            return String(localized: "lyrics_source_badge_embedded")
        case .server(let sourceType):
            return MusicSourceType(rawValue: sourceType)?.displayName ?? sourceType
        case .online(let identifier, let name):
            let type = MusicScraperType(rawValue: identifier)
            if case .custom(let configID) = type, ScraperConfigStore.shared.config(for: configID) == nil {
                return name.isEmpty ? configID : name
            }
            return type.displayName
        case .appleMusic:
            return "Apple Music"
        }
    }

    var symbolName: String {
        switch self {
        case .localEdit: "pencil"
        case .file: "doc.text"
        case .embedded: "tag"
        case .server: "server.rack"
        case .online: "globe"
        case .appleMusic: "music.note"
        }
    }
}
