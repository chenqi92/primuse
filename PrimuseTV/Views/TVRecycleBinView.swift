#if os(tvOS)
import PrimuseKit
import SwiftUI

// MARK: - 恢复类页面的共用版式

/// 最近删除和「这台 Apple TV 上移除的歌」共用的版式:氛围底上居中一块面板,顶上是标题、一行计数和一段说明,
/// 右边是操作按钮(最后一颗是「完成」);分隔线下面是列表,空了就是居中的空态。按 Menu 关闭。
struct TVRecoveryPanel<Actions: View, Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let tint: Color
    let title: String
    let subtitle: String
    let explanation: String
    @ViewBuilder var actions: () -> Actions
    @ViewBuilder var content: () -> Content

    var body: some View {
        ZStack {
            TVAmbientBackdrop(tint: tint, tint2: TVColor.brandSecondary, strength: 0.4)
            TVColor.bg.opacity(0.5).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 24) {
                HStack(alignment: .top, spacing: 32) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(verbatim: title)
                            .tvFont(size: 36, weight: .bold, relativeTo: .title2)
                            .foregroundStyle(TVColor.text)
                        if !subtitle.isEmpty {
                            Text(verbatim: subtitle)
                                .tvFont(.caption, weight: .semibold)
                                .foregroundStyle(TVColor.textMuted)
                                .lineLimit(1)
                        }
                        Text(verbatim: explanation)
                            .tvFont(.caption)
                            .foregroundStyle(TVColor.textFaint)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 16) { actions() }
                        .fixedSize()
                        .focusSection()
                }
                Rectangle().fill(TVColor.divider).frame(height: 1)
                content()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .padding(44)
            .frame(width: 1640, height: 900)
            .tvPanel(radius: 26)
        }
        .onExitCommand { dismiss() }
    }
}

/// 恢复类页面列表空了时的样子:居中一个淡色图标和一行字。
struct TVRecoveryEmptyState: View {
    let icon: String
    let title: String

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: icon)
                .font(.system(size: 64))
                .foregroundStyle(TVColor.textGhost)
            Text(verbatim: title)
                .tvFont(.rowTitle)
                .foregroundStyle(TVColor.textMuted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// 恢复列表里的一行。整行是一颗按钮(外面用不缩放的 `TVFocusButton`,全宽行缩放会被 ScrollView
/// 横向裁掉描边);右侧的恢复提示常驻,只按焦点换色,聚焦时左边的内容不会被挤动。
struct TVRecoveryRowLabel<Leading: View, Title: View>: View {
    let detail: String
    let actionTitle: String
    let focused: Bool
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var title: () -> Title

    var body: some View {
        HStack(spacing: 20) {
            leading()
            VStack(alignment: .leading, spacing: 4) {
                title()
                Text(verbatim: detail)
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textFaint)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Label(actionTitle, systemImage: "arrow.uturn.backward")
                .tvFont(.caption, weight: .semibold)
                .foregroundStyle(focused ? TVColor.ok : TVColor.textFaint)
                .fixedSize()
        }
        .padding(.horizontal, 22).padding(.vertical, 14)
        .background(focused ? TVColor.surfaceStrong : TVColor.surfaceSubtle)
    }
}

// MARK: - 最近删除

/// 音乐源页右栏「最近删除」(和 iPhone、Mac 同一个叫法):在这台 Apple TV 上移除的源,和在别的设备上删除、经 iCloud 同步过来的源。
/// 按下一行就恢复;恢复后焦点交给下一行(没有就往上找,全恢复完落到「完成」)。
struct TVRecycleBinView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedID: String?
    @State private var confirmsClearAll = false
    @State private var clearing = false
    @State private var clearFailureCount = 0

    private static let doneFocusID = "done"
    private static let clearAllFocusID = "clearAll"

    var body: some View {
        let deleted = store.deletedSources
        TVRecoveryPanel(
            tint: TVColor.brand,
            title: PMString("ext.tv.sources.recycleBin"),
            subtitle: deleted.isEmpty ? "" : PMString("ext.tv.sources.title", deleted.count),
            explanation: PMString("ext.tv.sources.recycleExplanation")
        ) {
            if !deleted.isEmpty {
                TVPillButton(
                    title: String(localized: "clear_all"),
                    systemImage: "trash",
                    focusBinding: $focusedID,
                    focusID: Self.clearAllFocusID
                ) { confirmsClearAll = true }
                .disabled(clearing)
            }
            TVPillButton(
                title: String(localized: "done"),
                systemImage: "xmark",
                focusBinding: $focusedID,
                focusID: Self.doneFocusID
            ) { dismiss() }
        } content: {
            if deleted.isEmpty {
                TVRecoveryEmptyState(icon: "trash", title: PMString("ext.tv.sources.recycleEmpty"))
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 10) {
                        ForEach(deleted) { source in
                            row(source)
                        }
                    }
                    // 给焦点描边留出的边距,不让 ScrollView 把它裁掉。
                    .padding(8)
                }
                .focusSection()
            }
        }
        .onAppear {
            let first = deleted.first?.id ?? Self.doneFocusID
            Task { @MainActor in
                await Task.yield()
                focusedID = first
            }
            #if DEBUG
            // 截图与真机核对用:打开就弹出「清除全部」的确认框(只看,不替用户确认)。
            if ProcessInfo.processInfo.environment["TV_RECENTLY_DELETED_CONFIRM"] == "1", !deleted.isEmpty {
                confirmsClearAll = true
            }
            #endif
        }
        // 语义和 iPhone、Mac 的「最近删除 → 清除全部」一致,范围只在这台 Apple TV 上。
        .confirmationDialog(
            String(localized: "recently_deleted_clear_all_confirm_title"),
            isPresented: $confirmsClearAll,
            titleVisibility: .visible
        ) {
            Button(String(localized: "clear_all"), role: .destructive) { clearAll() }
            Button(PMString("ext.tv.sources.cancel"), role: .cancel) {}
        } message: {
            Text(PMString("ext.tv.sources.clearAllMessage", deleted.count))
        }
        .alert(
            String(localized: "recently_deleted_clear_all_failed_title"),
            isPresented: Binding(get: { clearFailureCount > 0 }, set: { if !$0 { clearFailureCount = 0 } })
        ) {
            Button(PMString("ext.tv.sources.ok"), role: .cancel) {}
        } message: {
            Text(String(format: String(localized: "recently_deleted_clear_all_failed_format"), clearFailureCount))
        }
        .accessibilityIdentifier("tv.sources.recycleBin.page")
    }

    private func clearAll() {
        clearing = true
        Task { @MainActor in
            let result = await store.clearRecentlyDeletedSources()
            clearing = false
            clearFailureCount = result.failed
            await Task.yield()
            focusedID = store.deletedSources.first?.id ?? Self.doneFocusID
        }
    }

    private func row(_ source: TVSource) -> some View {
        TVFocusButton(
            radius: TVRadius.card, scale: 1, lift: 0,
            action: { restore(source.id) },
            focusBinding: $focusedID, focusID: source.id
        ) { focused in
            TVRecoveryRowLabel(
                detail: detail(for: source),
                actionTitle: PMString("ext.tv.sources.restore"),
                focused: focused
            ) {
                Image(systemName: source.iconName)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(source.color, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } title: {
                Text(verbatim: source.name)
                    .tvFont(.rowTitle)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(1)
            }
        }
    }

    /// 类型 · 从哪儿删的(在别的设备上删的再带上日期)。电视自己只做「从这台 Apple TV 移除」,
    /// 标着已删除的源都是别的设备删了、经 iCloud 同步过来的。
    private func detail(for source: TVSource) -> String {
        let type = MusicSourceType(rawValue: source.type)?.displayName ?? source.type.uppercased()
        guard let stored = store.source(id: source.id), stored.isDeleted else {
            return [type, PMString("ext.tv.sources.recycleRemovedHere")].joined(separator: " · ")
        }
        var parts = [type, PMString("ext.tv.sources.recycleDeletedElsewhere")]
        if let deletedAt = stored.deletedAt {
            parts.append(deletedAt.formatted(date: .abbreviated, time: .omitted))
        }
        return parts.joined(separator: " · ")
    }

    private func restore(_ id: String) {
        let previousOrder = store.deletedSources.map(\.id)
        store.restoreSource(id)
        let remaining = Set(store.deletedSources.map(\.id))
        var next = Self.doneFocusID
        if let index = previousOrder.firstIndex(of: id),
           let neighbor = previousOrder[index...].first(where: { remaining.contains($0) })
            ?? previousOrder[..<index].last(where: { remaining.contains($0) }) {
            next = neighbor
        }
        Task { @MainActor in
            await Task.yield()
            focusedID = next
        }
    }
}
#endif
