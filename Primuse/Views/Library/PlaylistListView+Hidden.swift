import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#endif

/// 歌单页的「隐藏」(#589)。藏起来的歌单、智能歌单与分组不在主列表里列,主列表最下面一行「已隐藏的歌单」点进去是
/// 同一个 `PlaylistListView`,只列藏起来的那些(怎么分见 `PlaylistVisibility.pageSections`):iPhone / iPad 推进一页,
/// Mac 在同一页里切过去,页头有返回。筛选框只筛这一页列出来的:主列表搜不到藏起来的,隐藏页里搜得到。
/// 「隐藏」「取消隐藏」在长按 / 右键菜单(`PlaylistHideButton`)和多选栏里;隐藏页里没有新建、排序、多选。
extension PlaylistListView {
    init(showsHiddenPlaylists: Bool) {
        self.init()
        self.showsHiddenPlaylists = showsHiddenPlaylists
    }

    /// 这一页列的是藏起来的那些。
    var isHiddenScope: Bool {
        showsHiddenPlaylists || showsHiddenInPlace
    }

    var playlistVisibility: PlaylistVisibility {
        PlaylistHiddenState.shared.visibility
    }

    /// 主列表(多选、全选)里的普通歌单与智能歌单:本身和所在分组都没藏的。
    var visiblePlaylists: [Playlist] {
        playlistVisibility.visible(playlists, grouping: grouping)
    }

    var visibleSmartPlaylists: [SmartPlaylist] {
        playlistVisibility.visible(smartPlaylists, grouping: grouping)
    }

    /// 「移到分组」里列的分组:主列表里不列藏起来的;隐藏页里全列,移到没藏的分组就回到主列表。
    var movableGroups: [PlaylistGrouping.Group] {
        guard !isHiddenScope else { return grouping.groups }
        return grouping.groups.filter { !playlistVisibility.isGroupHidden($0.id) }
    }

    /// 未分组那一节的标题:有(没藏的)分组时叫「未分组」,只有智能歌单和歌单时叫「歌单」,只有歌单时不写;
    /// 隐藏页里那一节是本身藏起来的歌单,叫「歌单」。
    var ungroupedSectionTitle: LocalizedStringKey? {
        if !isHiddenScope, !movableGroups.isEmpty { return "playlist_group_ungrouped" }
        return isHiddenScope || !smartPlaylists.isEmpty ? "playlists_section" : nil
    }

    var selectedReferences: [String] {
        selectedPlaylistIDs.map { PlaylistGrouping.reference(id: $0) }
            + selectedSmartPlaylistIDs.map { PlaylistGrouping.reference(id: $0, smart: true) }
    }

    /// 多选栏里的「隐藏」:选中的一起藏起来,退出多选。栏里本来就挤,只放图标。
    var hideSelectionButton: some View {
        Button {
            PlaylistHiddenState.shared.setHidden(true, selectedReferences)
            playlistSelection = []
            isManagingPlaylists = false
        } label: {
            Label("playlist_hide", systemImage: "eye.slash")
                .labelStyle(.iconOnly)
        }
        .help(Text("playlist_hide"))
        .disabled(playlistSelection.isEmpty)
    }

    /// 「已隐藏的歌单」那一行上的数(不看筛选框和离线筛选)。
    private var hiddenEntryCount: Int {
        playlistVisibility.pageSections(
            playlists: playlists, smartPlaylists: smartPlaylists, grouping: grouping, hiddenPage: true
        ).entryCount
    }

    /// 主列表那一行在不在:一张都没藏、在筛选、排序或多选时不在。
    private var showsHiddenPlaylistsEntry: Bool {
        !isHiddenScope && findQuery == nil && !isOrderingPlaylists && !isManagingPlaylists
    }

    private func hiddenPlaylistsLabel(_ count: Int) -> some View {
        HStack(spacing: 8) {
            Label("playlist_hidden_title", systemImage: "eye.slash")
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            if PlaylistHiddenState.shared.requiresAuthentication {
                Image(systemName: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text(verbatim: count.formatted())
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func openHiddenPlaylists() {
        Task { @MainActor in
            if await PlaylistHiddenState.shared.authenticateHiddenAccess() {
                #if os(iOS)
                showsHiddenNavigation = true
                #elseif os(macOS)
                findText = ""
                showsHiddenInPlace = true
                #endif
            }
        }
    }

    /// iPhone / iPad 主列表最下面那一节:验证设备主人身份(Face ID / Touch ID / 密码)后再推进「已隐藏的歌单」。Mac 的那一行见 `macHiddenPlaylistsRow`。
    @ViewBuilder
    var hiddenPlaylistsSection: some View {
        #if os(iOS)
        let count = showsHiddenPlaylistsEntry ? hiddenEntryCount : 0
        if count > 0 {
            Section {
                Button {
                    openHiddenPlaylists()
                } label: {
                    HStack(spacing: 8) {
                        hiddenPlaylistsLabel(count)
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .foregroundStyle(.primary)
                .accessibilityIdentifier("playlists.hidden")
            }
        }
        #endif
    }

    /// 封面网格模式底部的「已隐藏的歌单」整行入口。
    @ViewBuilder
    var hiddenPlaylistsGridRow: some View {
        #if os(iOS)
        let count = showsHiddenPlaylistsEntry ? hiddenEntryCount : 0
        if count > 0 {
            Button {
                openHiddenPlaylists()
            } label: {
                HStack(spacing: 8) {
                    hiddenPlaylistsLabel(count)
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                .background(Color(uiColor: .tertiarySystemFill), in: .rect(cornerRadius: 12))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .accessibilityIdentifier("playlists.hidden")
        }
        #endif
    }

    /// 这一页一项都没列出来时:在筛选就是「没有结果」,隐藏页里是「没有隐藏的歌单」。
    @ViewBuilder
    func pageEmptyOverlay(isEmpty: Bool) -> some View {
        if isEmpty, findQuery != nil {
            ContentUnavailableView.search(text: findText)
        } else if isEmpty, isHiddenScope {
            ContentUnavailableView("playlist_hidden_empty", systemImage: "eye.slash")
        }
    }

    #if os(macOS)
    @ViewBuilder
    var macPageHeader: some View {
        if isHiddenScope {
            macHiddenPlaylistsHeader
        } else {
            macPlaylistsHeader
        }
    }

    /// Mac 歌单页最下面那一行:验证设备主人身份后在同一页里切到「已隐藏的歌单」。
    @ViewBuilder
    var macHiddenPlaylistsRow: some View {
        let count = showsHiddenPlaylistsEntry ? hiddenEntryCount : 0
        if count > 0 {
            Button {
                openHiddenPlaylists()
            } label: {
                HStack(spacing: 8) {
                    hiddenPlaylistsLabel(count)
                    Image(systemName: "chevron.forward")
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .font(.subheadline.weight(.semibold))
            .accessibilityIdentifier("playlists.hidden")
        }
    }

    /// 「已隐藏的歌单」的页头:标题、筛选框,右边是返回(标题栏的返回、⌘[ 也走它)。
    private var macHiddenPlaylistsHeader: some View {
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("tab_playlists")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.8)
                    .textCase(.uppercase)
                    .foregroundStyle(PMColor.textMuted)
                Text("playlist_hidden_title")
                    .font(.system(size: 32, weight: .bold))
                    .tracking(-0.5)
                    .foregroundStyle(PMColor.text)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            MacLibraryFindField(text: $findText, prompt: "filter_playlists_placeholder", width: 180)
            MacNavigationBackButton(accessibilityIdentifier: "playlists.hidden.back") {
                findText = ""
                showsHiddenInPlace = false
            }
        }
    }
    #endif
}

private struct PlaylistHiddenScopeModifier: ViewModifier {
    let isHiddenScope: Bool
    @Binding var showsHiddenNavigation: Bool
    @Binding var showsHiddenInPlace: Bool
    let onMacBack: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var didAutoPrompt = false

    func body(content: Content) -> some View {
        if isHiddenScope {
            let state = PlaylistHiddenState.shared
            let isUnlocked = state.hiddenContentAccessible
            let showsPrivacyShield = !isUnlocked
                || (state.requiresAuthentication && scenePhase != .active && !state.isAuthenticatingHiddenAccess)
            ZStack {
                if isUnlocked {
                    content
                }
                if showsPrivacyShield {
                    PlaylistHiddenLockedView(
                        showsUnlockButton: !isUnlocked,
                        onUnlock: unlock,
                        onMacInlineBack: onMacBack
                    )
                }
            }
            .onAppear {
                if !isUnlocked, scenePhase == .active, !didAutoPrompt {
                    didAutoPrompt = true
                    unlock()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    didAutoPrompt = false
                    PlaylistHiddenState.shared.lockHiddenAccess()
                } else if phase == .active, !isUnlocked, !didAutoPrompt {
                    didAutoPrompt = true
                    unlock()
                }
            }
            .onChange(of: state.isHiddenAccessUnlocked) { _, unlocked in
                if unlocked { didAutoPrompt = false }
            }
        } else {
            content
                .onAppear {
                    PlaylistHiddenState.shared.lockHiddenAccess()
                }
                #if os(iOS)
                .navigationDestination(isPresented: $showsHiddenNavigation) {
                    PlaylistListView(showsHiddenPlaylists: true)
                        .navigationTitle("playlist_hidden_title")
                        .minimalNavigationDetail()
                }
                .onChange(of: showsHiddenNavigation) { _, isShown in
                    if !isShown { PlaylistHiddenState.shared.lockHiddenAccess() }
                }
                #elseif os(macOS)
                .onChange(of: showsHiddenInPlace) { _, isShown in
                    if !isShown { PlaylistHiddenState.shared.lockHiddenAccess() }
                }
                #endif
        }
    }

    private func unlock() {
        Task { @MainActor in
            _ = await PlaylistHiddenState.shared.authenticateHiddenAccess()
        }
    }
}

private struct PlaylistHiddenProtectionModifier: ViewModifier {
    let reference: String?
    var onMacInlineBack: (() -> Void)? = nil
    @Environment(\.scenePhase) private var scenePhase
    @State private var isLocallyUnlocked = false
    @State private var didAutoPrompt = false

    private var isProtected: Bool {
        guard let reference else { return false }
        return PlaylistHiddenState.shared.isProtected(reference)
    }

    private var isUnlocked: Bool {
        !isProtected || PlaylistHiddenState.shared.isHiddenAccessUnlocked || isLocallyUnlocked
    }

    private var showsPrivacyShield: Bool {
        isProtected && (!isUnlocked || (scenePhase != .active && !PlaylistHiddenState.shared.isAuthenticatingHiddenAccess))
    }

    func body(content: Content) -> some View {
        ZStack {
            if isUnlocked {
                content
            }
            if showsPrivacyShield {
                PlaylistHiddenLockedView(
                    showsUnlockButton: !isUnlocked,
                    onUnlock: unlock,
                    onMacInlineBack: onMacInlineBack
                )
            }
        }
        .onAppear {
            if isProtected, !isUnlocked, scenePhase == .active, !didAutoPrompt {
                didAutoPrompt = true
                unlock()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                isLocallyUnlocked = false
                didAutoPrompt = false
                PlaylistHiddenState.shared.lockHiddenAccess()
            } else if phase == .active, isProtected, !isUnlocked, !didAutoPrompt {
                didAutoPrompt = true
                unlock()
            }
        }
        .onChange(of: isProtected) { _, protected in
            // 正看着的这张刚被藏起来(Mac 侧栏右键、别的设备同步过来)或刚打开验证:这一页先不锁,离开或切到后台再锁。
            isLocallyUnlocked = protected && scenePhase == .active
            if !protected { didAutoPrompt = false }
        }
    }

    private func unlock() {
        Task { @MainActor in
            if await PlaylistHiddenState.shared.authenticateHiddenDetail() {
                isLocallyUnlocked = true
            }
        }
    }
}

private struct PlaylistHiddenLockedView: View {
    let showsUnlockButton: Bool
    let onUnlock: () -> Void
    var onMacInlineBack: (() -> Void)? = nil

    var body: some View {
        ZStack {
            #if os(macOS)
            PMColor.bg.ignoresSafeArea()
            if let onMacInlineBack {
                VStack(spacing: 0) {
                    HStack {
                        Spacer()
                        MacNavigationBackButton(
                            accessibilityIdentifier: "playlists.hidden.locked.back",
                            action: onMacInlineBack
                        )
                    }
                    .padding(.horizontal, 36)
                    .padding(.top, 32)
                    Spacer()
                }
            }
            #else
            Color(uiColor: .systemBackground).ignoresSafeArea()
            #endif
            ContentUnavailableView {
                Label("playlist_hidden_locked_title", systemImage: "lock.fill")
            } description: {
                Text("playlist_hidden_locked_desc")
            } actions: {
                if showsUnlockButton {
                    Button("playlist_hidden_unlock", action: onUnlock)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("playlists.hidden.unlock")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(iOS)
        .navigationTitle("playlist_hidden_title")
        .minimalNavigationDetail()
        #endif
    }
}

extension View {
    func playlistHiddenScope(
        isHiddenScope: Bool,
        showsHiddenNavigation: Binding<Bool>,
        showsHiddenInPlace: Binding<Bool>,
        onMacBack: @escaping () -> Void
    ) -> some View {
        modifier(PlaylistHiddenScopeModifier(
            isHiddenScope: isHiddenScope,
            showsHiddenNavigation: showsHiddenNavigation,
            showsHiddenInPlace: showsHiddenInPlace,
            onMacBack: onMacBack
        ))
    }

    func playlistHiddenProtection(reference: String?, onMacInlineBack: (() -> Void)? = nil) -> some View {
        modifier(PlaylistHiddenProtectionModifier(reference: reference, onMacInlineBack: onMacInlineBack))
    }
}
