import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 智能歌单创建 / 编辑器。
///
/// 设计:
/// - 顶部一段 "名称" 编辑
/// - "规则" section: 每条规则一行 (字段 picker + 操作符 picker + 值输入框),
///   底部加 + 按钮新增, 左滑删除
/// - "组合方式" segmented control (AND / OR)
/// - "排序" + "排序方向"
/// - "上限" 数字输入 (可空)
/// - 底部 Save / Delete (编辑模式才有 delete)
struct SmartPlaylistEditorView: View {
    /// 编辑现有时传 existing; 创建新的传 nil。
    let existing: SmartPlaylist?

    @Environment(MusicLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var ruleGroups: [SmartPlaylistRuleGroup]
    @State private var sortField: SmartPlaylistSortField
    @State private var sortDirection: SmartPlaylistSortDirection
    @State private var limitText: String
    /// 多个规则组之间的组合方式 (AND = 所有组都满足 / OR = 任一组满足)。
    @State private var groupCombinator: SmartPlaylistCombinator

    @State private var showDeleteConfirm = false
    #if os(macOS)
    @State private var macPreview = SmartPlaylistEngine.PreviewSummary.empty
    @State private var hasLoadedMacPreview = false
    #endif

    init(existing: SmartPlaylist?) {
        self.existing = existing
        if let existing {
            let initialGroups = existing.effectiveRuleGroups
            _name = State(initialValue: existing.name)
            _ruleGroups = State(initialValue: initialGroups.isEmpty ? [Self.defaultGroup()] : initialGroups)
            _groupCombinator = State(initialValue: existing.effectiveGroupCombinator)
            _sortField = State(initialValue: existing.sortField)
            _sortDirection = State(initialValue: existing.sortDirection)
            _limitText = State(initialValue: existing.limit.map(String.init) ?? "")
        } else {
            // 新建从一条空规则开始 (空值规则在保存/预览时会被过滤掉, 等于"匹配全部"),
            // 不再预填 "70s Classic Rock" 示例模板 —— 那个模板在真实库里几乎匹配不到。
            _name = State(initialValue: "")
            _ruleGroups = State(initialValue: [Self.defaultGroup()])
            _groupCombinator = State(initialValue: .and)
            _sortField = State(initialValue: .dateAdded)
            _sortDirection = State(initialValue: .descending)
            _limitText = State(initialValue: "")
        }
    }

    private var isEditing: Bool { existing != nil }

    /// 简单 validation: 必须有名字才能保存。
    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        #if os(macOS)
        macBody
        #else
        iosBody
        #endif
    }

    private var iosBody: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("smart_playlist_name", text: $name)
                }

                if ruleGroups.count >= 2 {
                    Section {
                        Picker("smart_combinator", selection: $groupCombinator) {
                            Text("smart_combinator_all_groups_and").tag(SmartPlaylistCombinator.and)
                            Text("smart_combinator_any_group_or").tag(SmartPlaylistCombinator.or)
                        }
                    }
                }

                ForEach($ruleGroups) { $group in
                    SmartPlaylistRuleGroupEditor(
                        group: $group,
                        canDelete: ruleGroups.count > 1,
                        onDelete: { removeGroup(id: group.id) }
                    )
                }

                Section {
                    Button {
                        ruleGroups.append(Self.defaultGroup())
                    } label: {
                        Label("smart_rule_group_add", systemImage: "plus.rectangle.on.rectangle")
                    }
                } footer: {
                    Text("smart_rule_group_footer")
                }

                Section {
                    Picker("smart_sort_field", selection: $sortField) {
                        ForEach(SmartPlaylistSortField.allCases, id: \.self) { f in
                            Text(sortFieldLabel(f)).tag(f)
                        }
                    }
                    if sortField != .random {
                        Picker("smart_sort_direction", selection: $sortDirection) {
                            Text("smart_sort_ascending").tag(SmartPlaylistSortDirection.ascending)
                            Text("smart_sort_descending").tag(SmartPlaylistSortDirection.descending)
                        }
                    }
                    HStack {
                        Text("smart_limit")
                        Spacer()
                        TextField("smart_limit_placeholder", text: $limitText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                    }
                } header: {
                    Text("smart_sort_section")
                } footer: {
                    Text("smart_limit_footer")
                }

                if isEditing {
                    Section {
                        Button(role: .destructive) {
                            showDeleteConfirm = true
                        } label: {
                            HStack {
                                Spacer()
                                Text("delete")
                                Spacer()
                            }
                        }
                    }
                }
            }
            .floatingInputPanelClearance()
            .navigationTitle(isEditing ? "rule_smart_playlist_edit" : "rule_smart_playlist_new")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("save") { save() }
                        .disabled(!canSave)
                }
            }
            .alert("smart_playlist_delete_confirm", isPresented: $showDeleteConfirm) {
                Button("cancel", role: .cancel) {}
                Button("delete", role: .destructive) {
                    if let existing {
                        library.deleteSmartPlaylist(id: existing.id)
                    }
                    dismiss()
                }
            }
        }
    }

    #if os(macOS)
    private var macBody: some View {
        VStack(spacing: 0) {
            macHeader
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    macSmartTopRow
                    macRulesCard
                    macSortInlineCard
                    macLivePreviewCard
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
            }
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
            HStack(spacing: 10) {
                Spacer()
                Button("cancel") { dismiss() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PMColor.text)
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .background(PMColor.glassBtn, in: .rect(cornerRadius: 7))

                Button(String(localized: "smart_mac_save")) { save() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(height: 32)
                    .background(canSave ? PMColor.brand : PMColor.textFaint, in: .rect(cornerRadius: 7))
                    .disabled(!canSave)
            }
            .frame(height: 64)
            .padding(.horizontal, 20)
            .background(PMColor.bg)
        }
        .frame(width: 820, height: 620)
        .background(PMColor.bg)
        .task(id: macPreviewKey) {
            if hasLoadedMacPreview {
                guard (try? await Task.sleep(for: .milliseconds(180))) != nil else { return }
            }
            guard !Task.isCancelled else { return }
            let summary = await SmartPlaylistEngine.preview(
                for: macDraftSmartPlaylist, in: library, history: PlayHistoryStore.shared
            )
            guard !Task.isCancelled else { return }
            macPreview = summary
            hasLoadedMacPreview = true
        }
    }

    private var macHeader: some View {
        HStack(spacing: 12) {
            Text(String(format: String(localized: "smart_mac_header_format"),
                        name.isEmpty ? String(localized: "smart_mac_header_new") : name))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PMColor.text)
            Spacer()
        }
        .frame(height: 44)
        .padding(.horizontal, 16)
        .background(PMColor.bg)
    }

    private var macSmartTopRow: some View {
        HStack(spacing: 12) {
            TextField("smart_playlist_name", text: $name)
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PMColor.text)
                .padding(.horizontal, 12)
                .frame(height: 34)
                .background(PMColor.bgElev, in: .rect(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(PMColor.dividerStrong, lineWidth: 0.5) }

            Text(String(localized: "smart_mac_match")).font(.system(size: 12)).foregroundStyle(PMColor.textMuted)

            Menu {
                Button(String(localized: "smart_combinator_all_and")) { if !ruleGroups.isEmpty { ruleGroups[0].combinator = .and } }
                Button(String(localized: "smart_combinator_any_or")) { if !ruleGroups.isEmpty { ruleGroups[0].combinator = .or } }
            } label: {
                macStaticSelect(macRootCombinatorTitle, width: 120)
            }
            .buttonStyle(.plain)
            .disabled(ruleGroups.isEmpty)

            Text(String(localized: "smart_mac_following_rules")).font(.system(size: 12)).foregroundStyle(PMColor.textMuted)
        }
        .padding(.bottom, 18)
    }

    private var macRootCombinatorTitle: String {
        guard let first = ruleGroups.first else { return String(localized: "smart_combinator_all_and") }
        return String(localized: first.combinator == .and ? "smart_combinator_all_and" : "smart_combinator_any_or")
    }

    private var macRulesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !ruleGroups.isEmpty {
                MacSmartRuleGroupCard(group: $ruleGroups[0], canDelete: false, depth: 0, onDelete: {})
                if ruleGroups.count > 1 { macGroupCombinatorRow }
                ForEach($ruleGroups.dropFirst()) { $group in
                    MacSmartRuleGroupCard(group: $group, canDelete: true, depth: 1, onDelete: { removeGroup(id: group.id) })
                }
            }
        }
    }

    private var macGroupCombinatorRow: some View {
        HStack(spacing: 8) {
            Text(String(localized: "smart_mac_between_groups")).font(.system(size: 11)).foregroundStyle(PMColor.textMuted)
            Menu {
                Button(String(localized: "smart_combinator_all_groups_match")) { groupCombinator = .and }
                Button(String(localized: "smart_combinator_any_group_match")) { groupCombinator = .or }
            } label: {
                macStaticSelect(
                    String(localized: groupCombinator == .and ? "smart_combinator_all_groups_and" : "smart_combinator_any_group_or"),
                    width: 150
                )
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .padding(.top, 2)
    }

    private var macSortInlineCard: some View {
        HStack(spacing: 10) {
            Text(String(localized: "smart_mac_limit_to")).font(.system(size: 12)).foregroundStyle(PMColor.textMuted)
            TextField("smart_limit_placeholder", text: $limitText)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .padding(.horizontal, 10)
                .frame(width: 70, height: 28)
                .background(PMColor.bgElev, in: .rect(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(PMColor.dividerStrong, lineWidth: 0.5) }

            Text(String(localized: "smart_mac_songs_by")).font(.system(size: 12)).foregroundStyle(PMColor.textMuted)

            Menu {
                ForEach(SmartPlaylistSortField.allCases, id: \.self) { field in
                    Button(sortFieldLabel(field)) { sortField = field }
                }
            } label: {
                macStaticSelect(sortFieldLabel(sortField), width: 110)
            }
            .buttonStyle(.plain)

            if sortField != .random {
                Menu {
                    Button("smart_sort_ascending") { sortDirection = .ascending }
                    Button("smart_sort_descending") { sortDirection = .descending }
                } label: {
                    macStaticSelect(sortDirectionLabel(sortDirection), width: 80)
                }
                .buttonStyle(.plain)
            }

            Spacer()

            HStack(spacing: 7) {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 14, height: 14)
                    .background(PMColor.brand, in: .rect(cornerRadius: 3))
                Text(String(localized: "smart_mac_live_update")).font(.system(size: 12)).foregroundStyle(PMColor.textMuted)
            }
        }
        .padding(.top, 20)
    }

    private var macLivePreviewCard: some View {
        let previewCovers = macPreview.previewCovers
        let durationText = macPreview.totalDuration.formattedShort
        let sourceCount = macPreview.sourceCount
        return HStack(spacing: 12) {
            Image(systemName: "sparkles").font(.system(size: 16, weight: .semibold)).foregroundStyle(PMColor.brand)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 3) {
                    Text(String(localized: "smart_mac_current_match")).foregroundStyle(PMColor.text)
                    Text(verbatim: "\(macPreview.count)")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(PMColor.brand)
                    Text(String(localized: "smart_mac_songs_unit")).foregroundStyle(PMColor.text)
                }
                .font(.system(size: 13, weight: .semibold))

                Text(String(format: String(localized: "smart_mac_preview_meta_format"), durationText, sourceCount))
                    .font(.system(size: 11.5))
                    .foregroundStyle(PMColor.textMuted)
            }
            Spacer()
            HStack(spacing: -8) {
                ForEach(Array(previewCovers.enumerated()), id: \.element.id) { index, song in
                    CachedArtworkView(
                        coverRef: song.coverArtFileName, songID: song.id, size: 28, cornerRadius: 5,
                        sourceID: song.sourceID, filePath: song.filePath, fileFormat: song.fileFormat
                    )
                    .overlay { RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(PMColor.bgElev, lineWidth: 2) }
                    .zIndex(Double(previewCovers.count - index))
                }
            }
        }
        .padding(14)
        .background(PMColor.bgElev.opacity(0.84), in: .rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(PMColor.cardBorder, lineWidth: 0.5) }
        .padding(.top, 20)
    }

    private struct MacPreviewKey: Equatable {
        let ruleGroups: [SmartPlaylistRuleGroup]
        let groupCombinator: SmartPlaylistCombinator
        let sortField: SmartPlaylistSortField
        let sortDirection: SmartPlaylistSortDirection
        let limit: Int?
        let collectionRevision: Int
        let replacementToken: UUID
        let librarySongs: UInt64
        let playlists: MusicLibrary.PlaylistContentVersion?
        let historyVersion: UInt64?
        let artistNameConfiguration: ArtistNameConfiguration
        let includesAppleMusicLibrary: Bool
    }

    private var macPreviewKey: MacPreviewKey {
        let cleaned = macCleanedGroups
        let rules = cleaned.flatMap { $0.flattenedRules() }
        let usesPlaylists = rules.contains { $0.field == .isInPlaylist || $0.field == .isFavorite }
        let usesPlayStats = rules.contains { $0.field == .playCount || $0.field == .lastPlayedAt }
            || sortField == .playCount || sortField == .lastPlayedAt
        return MacPreviewKey(
            ruleGroups: cleaned,
            groupCombinator: groupCombinator,
            sortField: sortField,
            sortDirection: sortDirection,
            limit: Int(limitText.trimmingCharacters(in: .whitespaces)),
            collectionRevision: library.visibleSongCollectionRevision,
            replacementToken: library.songReplacementToken,
            librarySongs: SmartPlaylistPreviewRevision.librarySongs(library),
            playlists: usesPlaylists ? library.playlistContentVersion : nil,
            historyVersion: usesPlayStats ? PlayHistoryStore.shared.playCountsVersion : nil,
            artistNameConfiguration: library.artistNameConfiguration,
            includesAppleMusicLibrary: AppleMusicFeatureSettings.autoAddToSmartPlaylistsEnabled
        )
    }

    private var macDraftSmartPlaylist: SmartPlaylist {
        let fallbackName = String(localized: "smart_mac_default_name")
        var smart = existing ?? SmartPlaylist(id: "draft-preview", name: fallbackName)
        smart.name = name.trimmingCharacters(in: .whitespaces).isEmpty ? fallbackName : name
        smart.ruleGroups = macCleanedGroups
        smart.rules = macCleanedGroups.first?.rules ?? []
        smart.combinator = macCleanedGroups.first?.combinator ?? .and
        smart.groupCombinator = groupCombinator
        smart.sortField = sortField
        smart.sortDirection = sortDirection
        smart.limit = Int(limitText.trimmingCharacters(in: .whitespaces))
        smart.kind = .rules
        smart.aiConfiguration = nil
        return smart
    }

    private var macCleanedGroups: [SmartPlaylistRuleGroup] {
        ruleGroups.compactMap { $0.sanitizedForSave() }
    }

    private func macStaticSelect(_ title: String, width: CGFloat) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: title).font(.system(size: 12)).foregroundStyle(PMColor.text)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(PMColor.textFaint)
        }
        .padding(.horizontal, 10)
        .frame(width: width, height: 28)
        .background(PMColor.bgElev, in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(PMColor.dividerStrong, lineWidth: 0.5) }
    }
    #endif

    private func save() {
        var smart = existing ?? SmartPlaylist(name: "")
        smart.name = name.trimmingCharacters(in: .whitespaces)
        let cleanedGroups = ruleGroups.compactMap { $0.sanitizedForSave() }
        smart.ruleGroups = cleanedGroups.isEmpty ? nil : cleanedGroups
        if let firstIncluded = cleanedGroups.first(where: { !$0.isExcluded }) {
            smart.rules = firstIncluded.rules
            smart.combinator = firstIncluded.combinator
        } else {
            smart.rules = []
            smart.combinator = .and
        }
        smart.groupCombinator = groupCombinator
        smart.sortField = sortField
        smart.sortDirection = sortDirection
        smart.limit = Int(limitText.trimmingCharacters(in: .whitespaces))
        smart.kind = .rules
        smart.aiConfiguration = nil
        library.saveSmartPlaylist(smart)
        dismiss()
    }

    private func removeGroup(id: String) {
        ruleGroups.removeAll { $0.id == id }
        if ruleGroups.isEmpty { ruleGroups = [Self.defaultGroup()] }
    }

    static func defaultGroup(combinator: SmartPlaylistCombinator = .and) -> SmartPlaylistRuleGroup {
        SmartPlaylistRuleGroup(rules: [SmartPlaylistRule(field: .title, op: .contains, value: "")], combinator: combinator)
    }

    private func sortFieldLabel(_ f: SmartPlaylistSortField) -> String {
        String(localized: LocalizedStringResource(stringLiteral: "smart_sort_field_\(f.rawValue)"))
    }

    private func sortDirectionLabel(_ direction: SmartPlaylistSortDirection) -> String {
        String(localized: direction == .ascending ? "smart_sort_ascending" : "smart_sort_descending")
    }
}
