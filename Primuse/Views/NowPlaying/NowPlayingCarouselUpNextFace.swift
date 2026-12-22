#if os(iOS)
import PrimuseKit
import SwiftUI

extension EnvironmentValues {
    @Entry var upNextToolColumn: NowPlayingBarToolColumnPolicy.ColumnFrame? = nil
}

/// Duo 外屏把播放方式和队列样式放在系统留给竖栏的空间里，避开摄像头和实时活动。
struct NowPlayingCarouselUpNextFace: View {
    let context: NowPlayingCarouselFaceContext
    let appearance: NowPlayingAppearance
    let side: NowPlayingCarouselConfiguration.Side
    let safeInsets: EdgeInsets
    let onExpand: () -> Void
    let onReturn: () -> Void
    let onShowSleepTimer: () -> Void
    let onShowABRepeatEditor: () -> Void

    @Environment(AudioPlayerService.self) private var player
    @Environment(\.upNextToolColumn) private var toolColumn
    @Environment(\.colorScheme) private var scheme
    @AppStorage(QueueStyleButton.key) private var rack = false
    @AppStorage(NowPlayingCarouselConfiguration.showsNowPlayingStripStorageKey)
    private var stripEnabled = NowPlayingCarouselConfiguration.showsNowPlayingStripByDefault

    private var showsRack: Bool { showsQueue && rack && !player.queueEntries.isEmpty }
    private var palette: NowPlayingAppearance {
        showsRack ? NowPlayingAppearance(colorScheme: .dark, contrast: appearance.contrast) : appearance
    }

    var body: some View {
        let column = toolColumn.flatMap { $0.segment.length >= columnHeight ? $0 : nil }
        NowPlayingCarouselPanelPage(
            panel: .upNext, side: side, safeInsets: safeInsets, appearance: palette, showsNowPlayingStrip: !showsRack,
            onExpand: onExpand, onReturnToPlayer: onReturn
        ) {
            VStack(spacing: 8) {
                if showsModes && column == nil && !showsRack {
                    modes(vertical: false).padding(.horizontal, 14)
                }
                if showsQueue {
                    QueueView(player: player, isEmbedded: true, hasExternalStyleButton: showsModes || column != nil)
                        .environment(\.queueParksAtCurrent, !context.isSettled)
                        .environment(\.rackShowsTransport, stripEnabled)
                        .scrollContentBackground(.hidden)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Spacer(minLength: 0)
                }
                if showsModes && column == nil && showsRack {
                    modes(vertical: false).padding(.bottom, 6)
                }
            }
        }
        .overlay {
            if let column {
                modes(vertical: true)
                    .position(x: column.centerX, y: column.segment.minY + column.segment.length - columnHeight / 2)
            }
        }
        .background { if showsRack { QueueRackBackdrop() } }
        .environment(\.colorScheme, showsRack ? .dark : scheme)
    }

    private var showsModes: Bool { context.cards.contains(.playbackModes) }
    private var showsQueue: Bool { context.cards.contains(.queue) }
    private var columnHeight: Double { 8 + (showsModes ? 176 : 0) + (showsQueue ? 44 : 0) }

    // 使用播放页所在窗口的坐标。横滑时这一面在移动，不能拿面内的相对坐标去避让摄像头。
    static func columnFrame(
        _ toolColumn: HorizontalEdge?, size: CGSize, insets safeInsets: EdgeInsets, direction: LayoutDirection,
        occlusions: [OcclusionAvoidancePolicy.Region]
    ) -> NowPlayingBarToolColumnPolicy.ColumnFrame? {
        guard let toolColumn else { return nil }
        let width = toolColumn == .leading ? safeInsets.leading : safeInsets.trailing
        guard width >= 52 else { return nil }
        return NowPlayingBarToolColumnPolicy.columnFrame(
            isRight: (toolColumn == .trailing) == (direction == .leftToRight), barWidth: width,
            width: size.width, height: size.height, occlusions: occlusions,
            topInset: safeInsets.top, bottomInset: safeInsets.bottom
        )
    }

    private func modes(vertical: Bool) -> some View {
        NowPlayingCarouselPlaybackModesCard(
            appearance: palette, onShowSleepTimer: onShowSleepTimer, onShowABRepeatEditor: onShowABRepeatEditor,
            vertical: vertical, compact: showsRack, showsModes: showsModes, showsQueue: showsQueue && !player.queueEntries.isEmpty
        )
    }
}

/// 四颗状态键。点一下就切,长按看全部选项(循环方式、A-B 区间);睡眠定时点开定时面板,开着时写还剩多久。
private struct NowPlayingCarouselPlaybackModesCard: View {
    let appearance: NowPlayingAppearance
    let onShowSleepTimer: () -> Void
    let onShowABRepeatEditor: () -> Void

    @Environment(AudioPlayerService.self) private var player
    /// 横滑从这几颗键上起手时,松手那一下不算点(见 `NowPlayingCarouselTapGuard`)。
    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard

    let vertical: Bool
    let compact: Bool
    let showsModes: Bool
    let showsQueue: Bool

    var body: some View {
        if vertical || compact {
            let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 6))
            layout {
                if showsModes { keys }
                if showsQueue {
                    QueueStyleButton(inToolColumn: true)
                        .buttonStyle(.plain)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(appearance.primary)
                }
            }
            .modifier(NowPlayingToolCapsule(appearance: appearance))
        } else {
            NowPlayingCarouselCardContainer(card: .playbackModes, appearance: appearance) {
                if showsQueue {
                    QueueStyleButton(showsTitle: true)
                        .buttonStyle(.plain)
                        .foregroundStyle(appearance.primary)
                        .padding(.vertical, -10)
                }
            } content: {
                HStack(alignment: .top, spacing: 6) { keys }
            }
        }
    }

    @ViewBuilder private var keys: some View {
        shuffleKey
        repeatKey
        abRepeatKey
        sleepKey
    }

    // MARK: 随机

    private var shuffleKey: some View {
        let isOn = player.shuffleEnabled
        let isEnabled = isOn || player.queueCount >= 2
        return Button {
            tapGuard.perform {
                PMHaptics.playbackModeToggled()
                player.shuffleEnabled.toggle()
            }
        } label: {
            NowPlayingCarouselModeKeyFace(
                vertical: vertical || compact,
                symbol: "shuffle",
                caption: Text("play_mode_shuffle"),
                isActive: isOn,
                appearance: appearance
            )
        }
        .buttonStyle(.pmPressable)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityLabel(Text("play_mode_shuffle"))
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    // MARK: 循环

    private var repeatKey: some View {
        let behavior = player.repeatBehavior
        return Menu {
            Picker(selection: Binding(
                get: { player.repeatBehavior },
                set: { player.repeatBehavior = $0 }
            )) {
                ForEach(RepeatBehavior.choices(
                    includingEachTrackStops: player.supportsEachTrackStop || behavior.eachTrackStop != nil
                )) { option in
                    Label {
                        Text(option.titleKey)
                    } icon: {
                        Image(systemName: option.symbolName)
                    }
                    .tag(option)
                }
            } label: {
                Text("repeat")
            }
            .pickerStyle(.inline)
        } label: {
            NowPlayingCarouselModeKeyFace(
                vertical: vertical || compact,
                symbol: behavior.symbolName,
                caption: Text(behavior.isActive ? behavior.titleKey : LocalizedStringKey("repeat")),
                isActive: behavior.isActive,
                appearance: appearance
            )
        } primaryAction: {
            tapGuard.perform {
                PMHaptics.playbackModeToggled()
                player.repeatBehavior = behavior.next
            }
        }
        .buttonStyle(.pmPressable)
        .accessibilityLabel(Text("repeat"))
        .accessibilityValue(Text(behavior.titleKey))
    }

    // MARK: A-B

    private var abRepeatKey: some View {
        let state = player.abRepeat
        let canUse = player.canUseABRepeat
        let isEnabled = canUse || state.isActive
        return Menu {
            if canUse {
                Button(action: onShowABRepeatEditor) {
                    Label(
                        state.loop == nil
                            ? LocalizedStringKey("ab_repeat_choose_range")
                            : LocalizedStringKey("ab_repeat_edit_range"),
                        systemImage: "selection.pin.in.out"
                    )
                }
            }
            if state.isActive {
                Button(role: .destructive) {
                    PMHaptics.playbackModeToggled()
                    player.clearABRepeat()
                } label: {
                    Label("ab_repeat_off", systemImage: "xmark.circle")
                }
            }
        } label: {
            NowPlayingCarouselModeKeyFace(
                vertical: vertical || compact,
                symbol: Self.abSymbol(state),
                caption: Text(Self.abCaption(state)),
                isActive: state.isActive,
                appearance: appearance
            )
        } primaryAction: {
            tapGuard.perform {
                PMHaptics.playbackModeToggled()
                player.advanceABRepeat()
            }
        }
        .buttonStyle(.pmPressable)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityLabel(Text("ab_repeat"))
    }

    private static func abSymbol(_ state: ABRepeatState) -> String {
        switch state {
        case .off: "selection.pin.in.out"
        case .pointA: "a.circle"
        case .looping: "selection.pin.in.out"
        }
    }

    /// 关着时写「A-B 循环」;设了 A 写「设为 B 点」提示下一下;循环中写区间。
    private static func abCaption(_ state: ABRepeatState) -> LocalizedStringKey {
        switch state {
        case .off: "ab_repeat"
        case .pointA: "ab_repeat_set_b"
        case .looping(let loop): "player_carousel_ab_range \(loop.start.formattedDuration) \(loop.end.formattedDuration)"
        }
    }

    // MARK: 睡眠定时

    private var sleepKey: some View {
        let isActive = player.isSleepTimerActive
        return Button {
            tapGuard.perform(onShowSleepTimer)
        } label: {
            NowPlayingCarouselModeKeyFace(
                vertical: vertical || compact,
                symbol: isActive ? "moon.zzz.fill" : "moon.zzz",
                caption: sleepCaption,
                isActive: isActive,
                appearance: appearance
            )
        }
        .buttonStyle(.pmPressable)
        .accessibilityLabel(Text(isActive ? LocalizedStringKey("sleep_timer_active") : LocalizedStringKey("sleep_timer")))
        .accessibilityValue(Text(verbatim: SleepTimerStatusText.summary(player) ?? ""))
    }

    /// 定时开着:倒计时的写还剩多久(自己走),播完再停的写停在哪儿;关着写「睡眠定时器」。
    private var sleepCaption: Text {
        if let end = player.sleepTimerEndDate, end > .now {
            return Text(timerInterval: Date.now...end, countsDown: true, showsHours: true)
                .monospacedDigit()
        }
        if player.isSleepTimerActive {
            return Text(verbatim: SleepTimerStatusText.summary(player) ?? String(localized: "sleep_timer_active"))
        }
        return Text("sleep_timer")
    }
}

/// 一颗状态键的样子:圆钮在上,说明在下;开着时圆钮填上这一面的颜色。
private struct NowPlayingCarouselModeKeyFace: View {
    let vertical: Bool
    let symbol: String
    let caption: Text
    let isActive: Bool
    let appearance: NowPlayingAppearance

    var body: some View {
        let tint = NowPlayingCarouselPanel.upNext.tint
        if vertical {
            NowPlayingBarColumnIcon(symbol: symbol, appearance: appearance, size: 44, tint: tint, isSelected: isActive)
        } else {
            regularFace(tint: tint)
        }
    }

    private func regularFace(tint: Color) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(isActive ? Color.white : appearance.primary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 50, height: 50)
                .background(Circle().fill(isActive ? AnyShapeStyle(tint.gradient) : AnyShapeStyle(appearance.primary.opacity(0.1))))
                .shadow(color: isActive ? tint.opacity(0.35) : .clear, radius: 8, y: 3)
            caption
                .font(.caption2.weight(.medium))
                .foregroundStyle(isActive ? appearance.primary : appearance.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .pmAnimation(.control, value: isActive)
    }
}
#endif
