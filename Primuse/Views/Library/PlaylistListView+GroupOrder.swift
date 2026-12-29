import SwiftUI
import PrimuseKit

private struct PlaylistGroupToggleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.62 : 1)
    }
}

struct PlaylistGroupToggle: View {
    let group: PlaylistGrouping.Group
    let count: Int
    let isExpanded: Bool
    let canReorder: Bool
    var leadingPadding: CGFloat = 0
    var verticalPadding: CGFloat = 0
    let toggle: () -> Void
    let reorder: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 10) {
                Image(systemName: isExpanded ? "folder.fill" : "folder")
                    .foregroundStyle(Color.accentColor)
                Text(verbatim: group.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(verbatim: count.formatted())
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Image(systemName: isExpanded ? "chevron.down" : "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, leadingPadding)
            .padding(.trailing, 8)
            .padding(.vertical, verticalPadding)
            #if os(iOS)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            #else
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(PlaylistGroupToggleButtonStyle())
        .contentShape(Rectangle())
        .accessibilityValue(Text(LocalizedStringKey(
            isExpanded ? "library_release_date_expanded" : "library_release_date_collapsed"
        )))
        .accessibilityIdentifier("playlistGroup.toggle.\(group.id)")
        .simultaneousGesture(LongPressGesture().onEnded { _ in reorder() }, isEnabled: canReorder)
        .accessibilityActions {
            if canReorder { Button("playlist_reorder", action: reorder) }
        }
        #if os(macOS)
        .contextMenu {
            if canReorder { Button("playlist_reorder", action: reorder) }
        }
        #endif
    }
}

struct PlaylistGroupOrder: Identifiable {
    let id: String
    let groups: [PlaylistGrouping.Group]
}

struct PlaylistGroupOrderSheet: View {
    let order: PlaylistGroupOrder
    @Binding var groupingRawValue: String
    @Environment(\.dismiss) private var dismiss
    @State private var draft: [PlaylistGrouping.Group]

    init(order: PlaylistGroupOrder, groupingRawValue: Binding<String>) {
        self.order = order
        _groupingRawValue = groupingRawValue
        _draft = State(initialValue: order.groups)
    }

    var body: some View {
        #if os(macOS)
        groupList
            .macFormSheet(title: Text("drag_to_reorder"), systemImage: "folder") {
                Button("cancel") { dismiss() }
                    .buttonStyle(.macSheet)
                    .keyboardShortcut(.cancelAction)
                Button("done", action: save)
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.defaultAction)
            }
            .frame(width: 420, height: 460)
        #else
        NavigationStack {
            groupList
                .environment(\.editMode, .constant(.active))
                .navigationTitle("drag_to_reorder")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("done", action: save)
                    }
                }
        }
        .presentationDetents([.medium, .large])
        #endif
    }

    private var groupList: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(draft) { group in
                    Label {
                        Text(verbatim: group.name)
                    } icon: {
                        Image(systemName: group.id == order.id ? "folder.fill" : "folder")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .accessibilityIdentifier("playlistGroup.order.\(group.id)")
                }
                .onMove { draft.move(fromOffsets: $0, toOffset: $1) }
            }
            .onAppear { proxy.scrollTo(order.id, anchor: .center) }
        }
    }

    private func save() {
        defer { dismiss() }
        let ids = draft.map(\.id)
        guard ids != order.groups.map(\.id) else { return }
        let visibility = PlaylistHiddenState.shared.visibility
        var updated = PlaylistGrouping.decode(groupingRawValue)
        updated.reorderGroups(ids.filter { !visibility.isGroupHidden($0) })
        groupingRawValue = updated.encoded()
    }
}

extension PlaylistListView {
    func groupHeader(
        _ section: GroupSection,
        in groups: [GroupSection],
        leadingPadding: CGFloat = 12,
        verticalPadding: CGFloat = 8
    ) -> some View {
        let group = section.group
        let isExpanded = visibleExpandedGroupID == group.id
        return HStack(spacing: 0) {
            PlaylistGroupToggle(
                group: group, count: section.count, isExpanded: isExpanded,
                canReorder: groups.count > 1 && !isHiddenScope && !isOrderingPlaylists && !isManagingPlaylists,
                leadingPadding: leadingPadding,
                verticalPadding: verticalPadding,
                toggle: {
                    guard groupOrder == nil else { return }
                    setExpandedGroup(isExpanded ? nil : group.id)
                },
                reorder: {
                    groupOrder = PlaylistGroupOrder(id: group.id, groups: groups.map(\.group))
                }
            )
            Menu {
                Button { playGroup(group.id) } label: {
                    Label("play_all", systemImage: "play.fill")
                }
                .disabled(section.count == 0)
                Divider()
                Button("playlist_group_rename") { editGroup(group) }
                PlaylistHideButton(groupID: group.id)
                Button("playlist_group_dissolve", role: .destructive) { dissolvingGroup = group }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    #if os(iOS)
                    .frame(width: 44, height: 50)
                    #else
                    .frame(width: 38, height: 38)
                    #endif
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 4)
            .accessibilityLabel(Text(verbatim: group.name + ", ") + Text("a11y_more_actions"))
            .accessibilityIdentifier("playlistGroup.more.\(group.id)")
            .disabled(isOrderingPlaylists)
        }
        .textCase(nil)
    }

    func playGroup(_ id: String) {
        let groups = grouping
        // 组里本身藏起来的不放(同组里列出来的那些)。
        let orderedPlaylists = ordered(playlists).filter { !playlistVisibility.contains(PlaylistGrouping.reference(id: $0.id)) }
        let smarts = smartPlaylists.filter { !playlistVisibility.contains(PlaylistGrouping.reference(id: $0.id, smart: true)) }
        Task {
            // 分组里的智能歌单先在曲库目录上匹配好(主线程外),再按分组里的先后接起来。
            var smartSongIDs: [String: [String]] = [:]
            for smart in smarts
            where groups.groupID(for: PlaylistGrouping.reference(id: smart.id, smart: true)) == id {
                // AI 歌单在模型不在内存里时先装回来再对;答不了就不播,不当成空歌单(U9b)。
                guard let ids = await PlaylistListCatalog.matchedSongIDs(smart, library: library) else {
                    LibraryReadFailureNotice.show()
                    return
                }
                smartSongIDs[smart.id] = ids
            }
            let songIDs = groups.playbackSongIDs(
                for: id, playlists: orderedPlaylists, smartPlaylists: smarts,
                songIDsForPlaylist: { library.songIDs(forPlaylist: $0.id) },
                songIDsForSmartPlaylist: { smartSongIDs[$0.id] ?? [] }
            )
            guard !songIDs.isEmpty else { return }
            await player.play(queueIDs: songIDs)
        }
    }

    func groupMoveMenu(references: [String]) -> some View {
        Menu {
            Button("playlist_group_ungrouped") { moveToGroup(references, groupID: nil) }
            ForEach(movableGroups) { group in
                Button { moveToGroup(references, groupID: group.id) } label: {
                    if references.allSatisfy({ grouping.groupID(for: $0) == group.id }) {
                        Label(group.name, systemImage: "checkmark")
                    } else {
                        Text(verbatim: group.name)
                    }
                }
            }
            Divider()
            Button("playlist_group_new") { editGroup(references: references) }
        } label: {
            Label("playlist_group_move", systemImage: "folder")
        }
    }

    func moveToGroup(_ references: [String], groupID: String?) {
        var updated = grouping
        updated.move(references, to: groupID)
        groupingRawValue = updated.encoded()
        if let groupID { setExpandedGroup(groupID) }
    }

    func editGroup(_ group: PlaylistGrouping.Group? = nil, references: [String] = []) {
        editingGroupID = group?.id
        groupName = group?.name ?? ""
        groupEditorReferences = references
        showsGroupEditor = true
    }

    func saveGroup() {
        var updated = grouping
        if let id = editingGroupID {
            updated.rename(id: id, name: groupName)
        } else if let id = updated.create(name: groupName) {
            updated.move(groupEditorReferences, to: id)
            setExpandedGroup(id)
        }
        groupingRawValue = updated.encoded()
    }
}
