import SwiftUI
#if os(macOS)
import AppKit
#endif

/// 勾选圈的摆放方式。
enum SongSelectionStyle: Equatable {
    /// 插在行首（列表 / 表格行）。
    case leading
    /// 浮在右上角（网格 tile —— 插行首会把整块封面挤歪）。
    case overlay
}

enum SongSelectionLayoutMetrics {
    static let baseSymbolSize: CGFloat = 20
    static let maximumSymbolSize: CGFloat = 28
    static let leadingSlotWidth: CGFloat = 28
    static let minimumRowHeight: CGFloat = 44

    static func symbolSize(forScaledValue value: CGFloat) -> CGFloat {
        guard value.isFinite else { return baseSymbolSize }
        return min(max(value, baseSymbolSize), maximumSymbolSize)
    }
}

/// 勾选圈本体。尺寸对齐系统 editMode 的圆圈，换页面也不会忽大忽小。
struct SongSelectionCheckmark: View {
    let isSelected: Bool
    @ScaledMetric(relativeTo: .body) private var scaledSymbolSize =
        SongSelectionLayoutMetrics.baseSymbolSize

    private var symbolSize: CGFloat {
        SongSelectionLayoutMetrics.symbolSize(forScaledValue: scaledSymbolSize)
    }

    var body: some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: symbolSize))
            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.45))
            .accessibilityHidden(true)
    }
}

/// A real logical-leading column keeps the selection mark centered without
/// covering artwork, and lets SwiftUI mirror the column automatically in RTL.
struct SongSelectionLeadingSlot: View {
    let isSelected: Bool

    var body: some View {
        SongSelectionCheckmark(isSelected: isSelected)
            .frame(width: SongSelectionLayoutMetrics.leadingSlotWidth, alignment: .center)
            .frame(minHeight: SongSelectionLayoutMetrics.minimumRowHeight, alignment: .center)
            .allowsHitTesting(false)
    }
}

extension View {
    /// 行画着的时候攥住自己的勾选状态（`membership(for:)`、`groupMembership(for:)` 给的那个）。模型只留最近几百个，
    /// 读一下就放手的话，滚过去的行再「全选」时收不到通知，勾选圈一直是旧的。`selection-state-not-held` 会查。
    func holdsSelectionState(_ state: AnyObject?) -> some View {
        modifier(SongSelectionStateHolder(state: state))
    }
}

private struct SongSelectionStateHolder: ViewModifier {
    let state: AnyObject?

    func body(content: Content) -> some View { content }
}

private struct SongSelectableModifier: ViewModifier {
    let songID: String
    let selection: SongSelectionModel
    let style: SongSelectionStyle
    let orderedIDs: () -> [String]
    let defaultAction: (() -> Void)?

    @ViewBuilder
    func body(content: Content) -> some View {
        let isActive = selection.isActive

        #if os(iOS)
        let membership = isActive ? selection.membership(for: songID) : nil
        // Keep the row and its context-menu host alive while a menu action
        // enters selection; replacing the subtree races menu dismissal.
        iosContent(content, isActive: isActive, isSelected: membership?.isSelected == true)
            .holdsSelectionState(membership)
        #else
        // Mac 上单击选中的那一首不进多选(`selectQuietly`),也要画选中底色。
        let membership = isActive || selection.hasSelection ? selection.membership(for: songID) : nil
        let isSelected = membership?.isSelected == true
        let drag = MacSongRowDragSource(songID: songID, selection: selection, orderedIDs: orderedIDs)
        if isActive {
            activeContent(content, isSelected: isSelected)
                .modifier(drag)
                .holdsSelectionState(membership)
        } else {
            inactiveContent(content)
                .modifier(MacSongSelectionHighlight(isSelected: isSelected))
                .modifier(drag)
                .holdsSelectionState(membership)
        }
        #endif
    }

    #if os(iOS)
    private func iosContent(_ content: Content, isActive: Bool, isSelected: Bool) -> some View {
        Group {
            switch style {
            case .leading:
                HStack(alignment: .center, spacing: isActive ? 12 : 0) {
                    if isActive {
                        SongSelectionLeadingSlot(isSelected: isSelected)
                            .pmSlideTransition(edge: .leading)
                    }
                    content
                }
            case .overlay:
                content.overlay(alignment: .topTrailing) {
                    if isActive {
                        SongSelectionCheckmark(isSelected: isSelected)
                            .background(Circle().fill(.background).padding(2))
                            .padding(10)
                            .allowsHitTesting(false)
                            .pmFadeTransition()
                    }
                }
            }
        }
        // 每行自己动：勾选列长出来、行右移 12pt 都在这一行内部。选择态的开关在
        // SongSelectionModel 里裸赋值，动画只能挂在这里，不能包进 model。
        .pmAnimation(.list, value: isActive)
        .overlay {
            if isActive, defaultAction == nil {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { handleTap() }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(isActive
            ? Text(isSelected ? "library_folder_selection_all" : "library_folder_selection_none")
            : Text(verbatim: ""))
        .accessibilityAddTraits(isActive ? (isSelected ? [.isButton, .isSelected] : .isButton) : [])
        // 长按留给行自己的单曲菜单，菜单首项「选择」进入多选。
        .accessibilityActions {
            Button("batch_select") {
                if selection.isActive {
                    handleTap()
                } else {
                    selection.activate(seed: songID)
                }
            }
            if !isActive, let defaultAction {
                Button("play", action: defaultAction)
            }
        }
    }
    #endif

    @ViewBuilder
    private func inactiveContent(_ content: Content) -> some View {
        let base = content
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityAction(named: Text("batch_select")) {
                selection.activate(seed: songID)
            }
        #if os(macOS)
        // ⌘ 点、⇧ 点加选、连选(「单击歌曲」设为播放时进入多选);不按修饰键时这层手势认不出来,
        // 单击、双击、拖动、右键照旧交给行自己(行的点按走 `performRowPrimaryAction`)。
        let modifierClick = TapGesture().modifiers(.command).onEnded { beginSelectionFromModifierClick() }
            .exclusively(before: TapGesture().modifiers(.shift).onEnded { beginSelectionFromModifierClick() })
        if let defaultAction {
            base
                .highPriorityGesture(modifierClick)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(.default, defaultAction)
        } else {
            base
                .highPriorityGesture(modifierClick)
        }
        #else
        base
        #endif
    }

    #if os(macOS)
    private func beginSelectionFromModifierClick() {
        let flags = NSEvent.modifierFlags
        let clickSelects = SongRowClickBehavior.current().clickSelects
        var click = SongSelectionDesktopClick.resolve(
            isSelecting: selection.isActive, command: flags.contains(.command), shift: flags.contains(.shift),
            clickSelects: clickSelects
        )
        // 手势认出来时按键可能已经松开:照 ⌘ 点处理。
        if click == .rowAction || click == .selectQuietly {
            click = clickSelects ? .toggle : .beginSelection
        }
        selection.apply(click, songID: songID, orderedIDs: orderedIDs)
    }
    #endif

    @ViewBuilder
    private func activeContent(_ content: Content, isSelected: Bool) -> some View {
        #if os(macOS)
        content
            .modifier(MacSongSelectionHighlight(isSelected: isSelected))
            .overlay {
                // 一个点按手势按点了几下分:单击立刻选中,不用等双击超时;双击的第二下播放。
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if let click = SongRowPointerClick.current(), click.clickCount >= 2,
                           !click.command, !click.shift {
                            defaultAction?()
                        } else {
                            handleTap()
                        }
                    }
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityValue(
                Text(isSelected
                     ? "library_folder_selection_all"
                     : "library_folder_selection_none")
            )
            .accessibilityAddTraits(
                isSelected ? [.isButton, .isSelected] : .isButton
            )
            .accessibilityAction(named: Text("batch_select")) {
                handleTap()
            }
        #else
        switch style {
        case .leading:
            HStack(alignment: .center, spacing: 12) {
                SongSelectionLeadingSlot(isSelected: isSelected)
                content
            }
            .overlay {
                if defaultAction == nil {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { handleTap() }
                }
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityValue(
                Text(isSelected
                     ? "library_folder_selection_all"
                     : "library_folder_selection_none")
            )
            .accessibilityAddTraits(
                isSelected ? [.isButton, .isSelected] : .isButton
            )
            .accessibilityAction(named: Text("batch_select")) {
                handleTap()
            }
        case .overlay:
            content
                .overlay(alignment: .topTrailing) {
                    SongSelectionCheckmark(isSelected: isSelected)
                        .background(Circle().fill(.background).padding(2))
                        .padding(10)
                        .allowsHitTesting(false)
                }
                .overlay {
                    if defaultAction == nil {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { handleTap() }
                    }
                }
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
                .accessibilityValue(
                    Text(isSelected
                         ? "library_folder_selection_all"
                         : "library_folder_selection_none")
                )
                .accessibilityAddTraits(
                    isSelected ? [.isButton, .isSelected] : .isButton
                )
                .accessibilityAction(named: Text("batch_select")) {
                    handleTap()
                }
        }
        #endif
    }

    private func handleTap() {
        #if os(macOS)
        // Shift 连选是 Mac 上表格的肌肉记忆。SwiftUI 的 tap 手势不带修饰键
        // 信息，直接读当前全局修饰键状态。
        let flags = NSEvent.modifierFlags
        let click = SongSelectionDesktopClick.resolve(
            isSelecting: true, command: flags.contains(.command), shift: flags.contains(.shift)
        )
        selection.apply(click, songID: songID, orderedIDs: orderedIDs)
        #else
        selection.toggle(songID)
        #endif
    }
}

#if os(macOS)
/// Mac 上选中的那一行:中性底色加左边一道品牌色,和正在播放那一行的品牌色底色分得开。
struct MacSongSelectionHighlight: ViewModifier {
    let isSelected: Bool

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? PMColor.rowSelected : .clear)
            }
            .overlay(alignment: .leading) {
                if isSelected {
                    Capsule()
                        .fill(PMColor.brand)
                        .frame(width: 3)
                        .padding(.vertical, 5)
                        .allowsHitTesting(false)
                }
            }
    }
}
#endif

/// 给 `songSelectable(defaultAction:)` 用：只在 Mac 上给默认动作。
/// iPhone 的多选靠不传默认动作时盖在整行上的勾选层（行尾的「⋯」也被它盖住），传了就没有这一层。
enum SongSelectableDefaultAction {
    static func macOnly(_ action: @escaping () -> Void) -> (() -> Void)? {
        #if os(macOS)
        return action
        #else
        return nil
        #endif
    }
}

extension View {
    /// 让一行歌参与多选。非选择模式下完全透明 —— 既不改布局也不拦手势。
    ///
    /// - Parameters:
    ///   - orderedIDs: 列表当前顺序，仅在 macOS Shift 连选时求值，所以传闭包
    ///     而不是数组，避免每帧为万首曲库建一次数组。
    func songSelectable(
        songID: String,
        selection: SongSelectionModel,
        style: SongSelectionStyle = .leading,
        orderedIDs: @escaping () -> [String],
        defaultAction: (() -> Void)? = nil
    ) -> some View {
        modifier(SongSelectableModifier(
            songID: songID,
            selection: selection,
            style: style,
            orderedIDs: orderedIDs,
            defaultAction: defaultAction
        ))
    }
}
