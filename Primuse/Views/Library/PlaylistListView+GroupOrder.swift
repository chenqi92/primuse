import SwiftUI
import PrimuseKit

struct PlaylistGroupToggle: View {
    let group: PlaylistGrouping.Group
    let count: Int
    let isExpanded: Bool
    let canReorder: Bool
    let toggle: () -> Void
    let reorder: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                Text(verbatim: group.name)
                Spacer()
                Text(verbatim: count.formatted()).monospacedDigit()
                Image(systemName: isExpanded ? "chevron.down" : "chevron.forward")
            }
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
