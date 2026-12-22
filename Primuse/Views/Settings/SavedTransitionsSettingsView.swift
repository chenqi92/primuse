import SwiftUI
import PrimuseKit

/// 设置 › 播放 › 淡入淡出那一块的「存下的过渡」(#519)。两个设置页都只挂这一行:
/// iPhone、iPad 上是一行导航进列表;Mac 上是一行带「编辑」,点开弹框列表。
/// 淡入淡出关着时照样显示,好让人删;列表里说一句要打开才会用。存档最多 500 对。
struct SavedTransitionsSettingsRow: View {
    @Bindable var settings: PlaybackSettingsStore
    #if os(macOS)
    @State private var showsList = false
    #endif

    private var countText: String {
        "\(SavedSongTransitionStore.shared.listed.count)"
    }

    var body: some View {
        #if os(macOS)
        MacSTRow(String(localized: "saved_transitions"), help: String(localized: "saved_transitions_footer")) {
            Text(verbatim: countText)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            MacSTButton(title: String(localized: "edit")) { showsList = true }
        }
        .settingsAnchor("playback.savedTransitions")
        .disabled(settings.outputMode == .highFidelity)
        .sheet(isPresented: $showsList) {
            SavedTransitionsList(settings: settings)
                .frame(minWidth: 480, idealWidth: 520, minHeight: 420, idealHeight: 520)
        }
        #else
        NavigationLink {
            SavedTransitionsList(settings: settings)
        } label: {
            HStack {
                Text("saved_transitions")
                Spacer()
                Text(verbatim: countText)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .settingsAnchor("playback.savedTransitions")
        #endif
    }
}

/// 存下的过渡列表:每行「从 → 到」,下面写两首的艺人与混合时长;左滑或长按(Mac 上右键、行尾按钮)删除。
/// 列表上面是「随机播放时接上」的开关(#519 第三步)。
/// 只列存档里那至多 500 条,不碰曲库;歌不在曲库里了也照样列出、照样能删。
struct SavedTransitionsList: View {
    @Bindable var settings: PlaybackSettingsStore
    @Environment(\.dismiss) private var dismiss

    private var store: SavedSongTransitionStore { .shared }

    var body: some View {
        let records = store.listed
        #if os(macOS)
        VStack(spacing: 0) {
            MacSheetHeader(
                Text("saved_transitions"),
                systemImage: SavedTransitionEditor.symbol,
                onClose: { dismiss() }
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !settings.crossfadeEnabled { crossfadeOffNote }
                    MacSTGroup {
                        MacSTRow(
                            String(localized: "saved_transitions_in_shuffle"),
                            help: String(localized: "saved_transitions_in_shuffle_footer"),
                            divider: false
                        ) {
                            MacSTToggle(isOn: $settings.shuffleFollowsSavedTransitions)
                        }
                    }
                    if records.isEmpty {
                        emptyNote
                    } else {
                        MacSTGroup(lazyRows: true) {
                            ForEach(EnumeratedRows(records), id: \.element.pair) { index, record in
                                MacSTRow(Self.title(of: record), hint: Self.detail(of: record), divider: index > 0) {
                                    MacSTButton(title: String(localized: "delete"), destructive: true) { store.delete(record) }
                                }
                                .contextMenu { deleteButton(record) }
                            }
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            MacSheetFooter {
                Button(String(localized: "done")) { dismiss() }
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .background(PMColor.bg)
        .tint(PMColor.brand)
        #else
        List {
            if !settings.crossfadeEnabled {
                Section { crossfadeOffNote }
            }
            Section {
                Toggle(isOn: $settings.shuffleFollowsSavedTransitions) {
                    SettingsInfoLabel("saved_transitions_in_shuffle") {
                        Text("saved_transitions_in_shuffle_footer")
                    }
                }
            }
            Section {
                if records.isEmpty { emptyNote }
                ForEach(records, id: \.pair) { record in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: Self.title(of: record))
                            .lineLimit(2)
                        Text(verbatim: Self.detail(of: record))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) { deleteButton(record) }
                    .contextMenu { deleteButton(record) }
                }
            } header: {
                SettingsInfoHeader("saved_transitions") {
                    Text("saved_transitions_footer")
                }
            }
        }
        .navigationTitle(Text("saved_transitions"))
        #endif
    }

    private var crossfadeOffNote: some View {
        Text("saved_transition_crossfade_off")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var emptyNote: some View {
        Text("saved_transitions_empty")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func deleteButton(_ record: SavedSongTransitionRecord) -> some View {
        Button(role: .destructive) {
            store.delete(record)
        } label: {
            Label(String(localized: "delete"), systemImage: "trash")
        }
    }

    private static func title(of record: SavedSongTransitionRecord) -> String {
        "\(record.from.title) → \(record.to.title)"
    }

    /// 两首的艺人(有的话)和混合多长。
    private static func detail(of record: SavedSongTransitionRecord) -> String {
        var parts: [String] = []
        let artists = [record.from.artist, record.to.artist].filter { !$0.isEmpty }
        if !artists.isEmpty { parts.append(artists.joined(separator: " → ")) }
        if let transition = record.transition {
            parts.append(String(
                format: String(localized: "saved_transition_seconds %@"),
                transition.blendLength.formatted(.number.precision(.fractionLength(1)))
            ))
        }
        return parts.joined(separator: " · ")
    }
}
