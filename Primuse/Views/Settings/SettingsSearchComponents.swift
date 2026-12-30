import Observation
import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#endif

enum SettingsDestination: Hashable {
    case page(SettingsPage, String?)

    static func updatedPath(
        from current: [SettingsDestination],
        opening destination: SettingsDestination
    ) -> [SettingsDestination]? {
        guard current != [destination] else { return nil }
        return [destination]
    }
}

enum SettingsRootTitleDisplayPolicy {
    /// iOS 18 的 `.inlineLarge` 把大标题固定在导航栏首行左上角：iPad 收起侧栏时与左上角侧栏键争位，
    /// 推入子页与侧滑返回时和首行「‹ 设置」同位交叠。iOS 26 以下统一用标准大标题；iOS 26 起照旧，
    /// 只有极简模式左上角带返回键时才用标准大标题（`.inlineLarge` 会把返回键挤到标题右边）。
    static func usesInlineLargeTitle(
        isModernNavigationBar: Bool,
        hasLeadingAction: Bool
    ) -> Bool {
        isModernNavigationBar && !hasLeadingAction
    }
}

#if os(iOS)
struct SettingsRootTitleChrome: ViewModifier {
    let hasMinimalReturn: Bool

    private var usesInlineLargeTitle: Bool {
        let isModernNavigationBar: Bool
        if #available(iOS 26.0, *) {
            isModernNavigationBar = true
        } else {
            isModernNavigationBar = false
        }
        return SettingsRootTitleDisplayPolicy.usesInlineLargeTitle(
            isModernNavigationBar: isModernNavigationBar,
            hasLeadingAction: hasMinimalReturn
        )
    }

    func body(content: Content) -> some View {
        content.toolbarTitleDisplayMode(usesInlineLargeTitle ? .inlineLarge : .large)
    }
}

struct MinimalSettingsBackLabel: View {
    let title: String

    var body: some View {
        if #available(iOS 26.0, *) {
            Label {
                Text(verbatim: title)
            } icon: {
                Image(systemName: "chevron.backward")
            }
            .labelStyle(.titleAndIcon)
        } else {
            // iOS 18 导航栏按钮忽略 Label 的 .titleAndIcon，显式横排保留返回去处标题。
            HStack(spacing: 5) {
                Image(systemName: "chevron.backward")
                    .fontWeight(.semibold)
                Text(verbatim: title)
            }
        }
    }
}

private struct SettingsAnchorNavigationBarBackdrop: ViewModifier {
    let isAnchoredSubpage: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
        } else if isAnchoredSubpage {
            // 从设置搜索直达子页锚点时，页面就地滚向中部且系统刚收起 UISearchController；
            // 固定导航栏背景可见，避免转场帧里滚动行穿透到左上角「‹ 设置」底下。
            content.toolbarBackground(.visible, for: .navigationBar)
        } else {
            content
        }
    }
}
#endif

@MainActor
@Observable
final class SettingsSearchState {
    enum Content {
        case settings, recent, results
    }

    var query = ""
    var isPresented = false {
        didSet {
            if !isPresented { query = "" }
        }
    }

    var content: Content {
        guard isPresented else { return .settings }
        return query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .recent : .results
    }

    /// 只有正在展示搜索结果时才隐藏完整设置列表。搜索框处于激活状态但没有
    /// 查询词时, "最近使用" 只是列表顶部的附加分组, 完整列表照常显示。
    var showsSettingsRows: Bool { content != .results }

    /// 结束一次搜索会话: 收起搜索框并清空查询, 让设置页回到完整列表。
    func endSession() {
        query = ""
        isPresented = false
    }
}

struct SettingsSearchNavigationDismissal: ViewModifier {
    @Binding var path: [SettingsDestination]
    @Binding var pendingDestination: SettingsDestination?
    let search: SettingsSearchState
    @Environment(\.dismissSearch) private var dismissSearch

    static var defersNavigationWhileSearchingOnCurrentOS: Bool {
        #if os(iOS)
        if #available(iOS 26.0, *) { return false }
        return true
        #else
        return false
        #endif
    }

    static func route(
        _ destination: SettingsDestination,
        isSearchPresented: Bool,
        path: inout [SettingsDestination],
        pendingDestination: inout SettingsDestination?,
        defersWhileSearching: Bool = defersNavigationWhileSearchingOnCurrentOS
    ) {
        if isSearchPresented, defersWhileSearching {
            pendingDestination = destination
        } else if let updated = SettingsDestination.updatedPath(from: path, opening: destination) {
            path = updated
        }
    }

    func body(content: Content) -> some View {
        content
            // 等搜索框收完的那一小会儿不接受点按：第二下会落到换出来的列表上，推入另一页再被换掉。
            .allowsHitTesting(pendingDestination == nil)
            .onChange(of: !path.isEmpty) { _, isNavigating in
                guard isNavigating else { return }
                pendingDestination = nil
                guard search.isPresented else { return }
                // 在 searchable 的环境内结束系统搜索交互，避免返回时恢复搜索焦点并再次调整导航栏。
                endSearchImmediately()
            }
            .onChange(of: pendingDestination) { _, destination in
                guard destination != nil, search.isPresented else { return }
                endSearchImmediately()
            }
            .task(id: pendingDestination) {
                guard let destination = pendingDestination else { return }
                #if os(iOS)
                await waitUntilSearchControllerInactive()
                #endif
                guard !Task.isCancelled, pendingDestination == destination else { return }
                pendingDestination = nil
                if let updated = SettingsDestination.updatedPath(from: path, opening: destination) {
                    path = updated
                }
            }
            // 第一次打字前在后台把搜索索引建好。
            .task { SettingsCatalog.prewarmSearchIndex() }
    }

    private func endSearchImmediately() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            dismissSearch()
            search.endSession()
        }
    }

    #if os(iOS)
    @MainActor
    private func waitUntilSearchControllerInactive() async {
        await Task.yield()
        for _ in 0..<24 {
            guard !Task.isCancelled else { return }
            if !Self.hasActiveOrTransitioningSearchNavigation() {
                return
            }
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    @MainActor
    private static func hasActiveOrTransitioningSearchNavigation() -> Bool {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
        var stack = windows.compactMap(\.rootViewController)
        var visited = Set<ObjectIdentifier>()
        while let controller = stack.popLast() {
            guard visited.insert(ObjectIdentifier(controller)).inserted else { continue }
            // 别的标签里开着的搜索框也会出现在这里，不能算：只看下面在屏幕上的导航栈。
            if let presented = controller.presentedViewController { stack.append(presented) }
            if let navigation = controller as? UINavigationController,
               navigation.viewIfLoaded?.window != nil {
                if navigation.transitionCoordinator != nil { return true }
                for vc in navigation.viewControllers {
                    if vc.navigationItem.searchController?.isActive == true
                        || vc.navigationItem.searchController?.isBeingDismissed == true {
                        return true
                    }
                }
            }
            stack.append(contentsOf: controller.children)
        }
        return false
    }
    #endif
}

@MainActor
@Observable
final class SettingsNavigation {
    struct Request: Equatable {
        let token = UUID()
        let settingID: String
    }
    static let shared = SettingsNavigation()
    var request: Request?
    var activatedToken: UUID?
    var presentedToken: UUID?

    func open(_ id: String) {
        guard SettingsCatalog.byID[id] != nil else { return }
        SettingsSearchHistory.shared.record(id)
        #if os(macOS)
        SettingsWindowController.shared.show(settingID: id)
        #else
        request = Request(settingID: id)
        #endif
    }
}

@MainActor
@Observable
final class SettingsSearchHistory {
    static let shared = SettingsSearchHistory()
    private static let key = "primuse.settings.recentItems"
    private(set) var ids: [String]

    init() {
        ids = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
    }
    func record(_ id: String) {
        ids = SettingsRecentItems.recording(id, in: ids, availableIDs: Set(SettingsCatalog.byID.keys))
        UserDefaults.standard.set(ids, forKey: Self.key)
    }
    func clear() {
        ids = []
        UserDefaults.standard.removeObject(forKey: Self.key)
    }
}

struct SettingsSearchResultRow: View {
    let item: SettingDefinition
    @Environment(PlaybackSettingsStore.self) private var playback
    @Environment(MusicIntelligenceService.self) private var intelligence

    var body: some View {
        let status = SettingsActionService(playback: playback, showsIntelligence: intelligence.shouldExposeRemoteConfiguration).status(for: item.id)
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: item.page?.category.icon ?? "gearshape")
                .foregroundStyle(Color.accentColor)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.title).foregroundStyle(.primary)
                Text(verbatim: item.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let reason = status.reason {
                    Text(verbatim: reason).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if let value = status.value {
                Text(verbatim: value)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.result." + item.id)
    }
}

private struct SettingsFocusKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var settingsFocusedAnchor: String? {
        get { self[SettingsFocusKey.self] }
        set { self[SettingsFocusKey.self] = newValue }
    }
}

private struct SettingsHighlightKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

private extension EnvironmentValues {
    var settingsAnchorHighlight: String? {
        get { self[SettingsHighlightKey.self] }
        set { self[SettingsHighlightKey.self] = newValue }
    }
}

private struct SettingsAnchorPreference: PreferenceKey {
    static let defaultValue: Set<String> = []
    static func reduce(value: inout Set<String>, nextValue: () -> Set<String>) {
        value.formUnion(nextValue())
    }
}

private struct SettingsAnchorModifier: ViewModifier {
    let id: String
    @Environment(\.settingsAnchorHighlight) private var highlight

    func body(content: Content) -> some View {
        content
            .id(id)
            .background {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.accentColor.opacity(highlight == id ? 0.14 : 0))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .preference(key: SettingsAnchorPreference.self, value: [id])
    }
}

extension View {
    func settingsAnchor(_ id: String) -> some View {
        modifier(SettingsAnchorModifier(id: id))
    }
}

private struct SettingsAnchorArrival {
    struct Target: Equatable {
        let item: String
        let anchor: String
    }

    enum Step { case reveal, align }
    var target: Target?
    var revealed = false
    var finished = false

    mutating func next(for request: Target, mounted: Set<String>, canReveal: Bool) -> Step? {
        guard target == request, !finished else { return nil }
        if mounted.contains(request.anchor) {
            finished = true
            return .align
        }
        guard canReveal, !revealed else { return nil }
        revealed = true
        return .reveal
    }
}

struct SettingsFocusedPage<Content: View>: View {
    let itemID: String?
    var page: SettingsPage? = nil
    @ViewBuilder var content: () -> Content
    @Environment(PlaybackSettingsStore.self) private var playback
    @Environment(MusicIntelligenceService.self) private var intelligence
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var mountedAnchors: Set<String> = []
    @State private var arrival = SettingsAnchorArrival()
    @State private var highlight: SettingsAnchorArrival.Target?

    private var target: SettingsAnchorArrival.Target? {
        item.map { .init(item: $0.id, anchor: $0.anchorID) }
    }

    private var item: SettingDefinition? { itemID.flatMap { SettingsCatalog.byID[$0] } }

    private var fidelityRestricted: Bool {
        guard let page = item?.page ?? page else { return false }
        return playback.outputMode == .highFidelity && page == .effects
    }

    var body: some View {
        ScrollViewReader { proxy in
            content()
                .disabled(fidelityRestricted)
                .environment(\.settingsFocusedAnchor, item?.anchorID)
                .environment(\.settingsAnchorHighlight, highlight?.anchor)
                #if os(iOS)
                .modifier(SettingsAnchorNavigationBarBackdrop(isAnchoredSubpage: page != nil && item != nil))
                #endif
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let id = item?.id ?? page?.id,
                       let reason = SettingsActionService(playback: playback, showsIntelligence: intelligence.shouldExposeRemoteConfiguration).status(for: id).reason {
                        Label(reason, systemImage: "info.circle")
                            .font(.callout)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(.regularMaterial)
                    }
                }
                .task(id: target) {
                    let request = target
                    arrival = SettingsAnchorArrival(target: request)
                    highlight = nil
                    guard let request else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    locate(request, using: proxy, canReveal: true)
                }
                .onPreferenceChange(SettingsAnchorPreference.self) { anchors in
                    mountedAnchors = anchors
                    if let target { locate(target, using: proxy, canReveal: false) }
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting { arrival.finished = true }
                }
                .onDisappear {
                    arrival = SettingsAnchorArrival()
                    highlight = nil
                }
                .task(id: highlight) {
                    guard let current = highlight else { return }
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    guard !Task.isCancelled, current == highlight else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.3)) { highlight = nil }
                }
        }
    }

    private func locate(_ request: SettingsAnchorArrival.Target, using proxy: ScrollViewProxy, canReveal: Bool) {
        switch arrival.next(for: request, mounted: mountedAnchors, canReveal: canReveal) {
        case .reveal:
            proxy.scrollTo(request.anchor, anchor: .center)
        case .align:
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                proxy.scrollTo(request.anchor, anchor: .center)
            }
            highlight = request
        case nil:
            break
        }
    }
}
