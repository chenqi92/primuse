import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 平台无关的 Form / Card 系背景色 ── iOS 用 systemBackground (跟 List 卡同色),
/// macOS 用 windowBackgroundColor。
private extension Color {
    static var primuseFormCardBackground: Color {
        #if os(iOS)
        return Color(UIColor.systemBackground)
        #else
        return Color(NSColor.windowBackgroundColor)
        #endif
    }
}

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

    fileprivate static func defaultGroup(combinator: SmartPlaylistCombinator = .and) -> SmartPlaylistRuleGroup {
        SmartPlaylistRuleGroup(rules: [SmartPlaylistRule(field: .title, op: .contains, value: "")], combinator: combinator)
    }

    private func sortFieldLabel(_ f: SmartPlaylistSortField) -> String {
        String(localized: LocalizedStringResource(stringLiteral: "smart_sort_field_\(f.rawValue)"))
    }

    private func sortDirectionLabel(_ direction: SmartPlaylistSortDirection) -> String {
        String(localized: direction == .ascending ? "smart_sort_ascending" : "smart_sort_descending")
    }
}

// MARK: - Rule editor row

private struct SmartPlaylistRuleGroupEditor: View {
    @Binding var group: SmartPlaylistRuleGroup
    let canDelete: Bool
    let onDelete: () -> Void

    var body: some View {
        Section {
            Toggle("smart_rule_group_exclude", isOn: $group.isExcluded)

            Picker("smart_combinator", selection: $group.combinator) {
                Text("smart_combinator_and").tag(SmartPlaylistCombinator.and)
                Text("smart_combinator_or").tag(SmartPlaylistCombinator.or)
            }
            .pickerStyle(.segmented)

            ForEach($group.rules) { $rule in
                SmartPlaylistRuleEditorRow(rule: $rule)
            }
            .onDelete { offsets in group.rules.remove(atOffsets: offsets) }

            ForEach($group.subgroups) { $subgroup in
                AnyView(SmartPlaylistSubgroupCard(
                    group: $subgroup,
                    depth: 1,
                    onDelete: { group.subgroups.removeAll { $0.id == subgroup.id } }
                ))
            }

            Button {
                group.rules.append(SmartPlaylistRule(field: .title, op: .contains, value: ""))
            } label: {
                Label("smart_rule_add", systemImage: "plus.circle")
            }

            Button {
                group.subgroups.append(SmartPlaylistEditorView.defaultGroup())
            } label: {
                Label("smart_rule_subgroup_add", systemImage: "plus.square.on.square")
            }

            if canDelete {
                Button(role: .destructive, action: onDelete) {
                    Label("smart_rule_group_delete", systemImage: "trash")
                }
            }
        } header: {
            Label(
                group.isExcluded ? "smart_rule_group_excluded" : "smart_rule_group",
                systemImage: group.isExcluded ? "minus.circle" : "line.3.horizontal.decrease.circle"
            )
        } footer: {
            if group.rules.count + group.subgroups.count >= 2 {
                Text(group.combinator == .and ? "smart_combinator_and_desc" : "smart_combinator_or_desc")
            }
        }
    }
}

private struct SmartPlaylistSubgroupCard: View {
    @Binding var group: SmartPlaylistRuleGroup
    let depth: Int
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("smart_rule_subgroup", systemImage: group.isExcluded ? "minus.circle" : "square.stack.3d.up")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(group.isExcluded ? Color.red : Color.primary)
                Spacer(minLength: 4)
                Button {
                    group.isExcluded.toggle()
                } label: {
                    Image(systemName: group.isExcluded ? "minus.circle.fill" : "minus.circle")
                        .foregroundStyle(group.isExcluded ? Color.red : Color.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("smart_rule_group_exclude"))

                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash").foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("smart_rule_subgroup_delete"))
            }

            Picker("smart_combinator", selection: $group.combinator) {
                Text("smart_combinator_and").tag(SmartPlaylistCombinator.and)
                Text("smart_combinator_or").tag(SmartPlaylistCombinator.or)
            }
            .pickerStyle(.segmented)

            ForEach($group.rules) { $rule in
                HStack(alignment: .top, spacing: 6) {
                    SmartPlaylistRuleEditorRow(rule: $rule)
                    if group.rules.count > 1 || !group.subgroups.isEmpty {
                        Button(role: .destructive) {
                            group.rules.removeAll { $0.id == rule.id }
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(.secondary)
                                .padding(.top, 10)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if depth < SmartPlaylistRuleGroup.maxDepth {
                ForEach($group.subgroups) { $sub in
                    AnyView(SmartPlaylistSubgroupCard(
                        group: $sub,
                        depth: depth + 1,
                        onDelete: { group.subgroups.removeAll { $0.id == sub.id } }
                    ))
                }
            }

            HStack(spacing: 16) {
                Button {
                    group.rules.append(SmartPlaylistRule(field: .title, op: .contains, value: ""))
                } label: {
                    Label("smart_rule_add", systemImage: "plus.circle").font(.subheadline)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)

                if depth < SmartPlaylistRuleGroup.maxDepth {
                    Button {
                        group.subgroups.append(SmartPlaylistEditorView.defaultGroup())
                    } label: {
                        Label("smart_rule_subgroup_add", systemImage: "plus.square.on.square").font(.subheadline)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.secondary.opacity(0.06))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.secondary.opacity(0.2), lineWidth: 1))
        )
        .padding(.leading, 8)
        .padding(.vertical, 4)
    }
}

#if os(macOS)
private struct MacSmartRuleGroupCard: View {
    @Binding var group: SmartPlaylistRuleGroup
    let canDelete: Bool
    var depth: Int = 0
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if depth > 0 {
                HStack(spacing: 8) {
                    Text(String(localized: "smart_mac_match_satisfy"))
                        .font(.system(size: 11)).foregroundStyle(PMColor.textMuted)

                    Menu {
                        Button(String(localized: "smart_combinator_all_and")) { group.combinator = .and }
                        Button(String(localized: "smart_combinator_any_or")) { group.combinator = .or }
                    } label: {
                        MacSmartSelectControl(title: combinatorTitle, width: 110)
                    }
                    .buttonStyle(.plain)

                    Text(String(localized: "smart_mac_subrules"))
                        .font(.system(size: 11)).foregroundStyle(PMColor.textMuted)

                    Button {
                        group.isExcluded.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: group.isExcluded ? "minus.circle.fill" : "minus.circle")
                            Text("smart_rule_group_exclude")
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(group.isExcluded ? Color.red : PMColor.textMuted)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(PMColor.glassBtn, in: .rect(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)

                    if canDelete {
                        Button(action: onDelete) {
                            Image(systemName: "trash")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(PMColor.textMuted)
                                .frame(width: 24, height: 24)
                                .background(PMColor.glassBtn, in: .rect(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            ForEach($group.rules) { $rule in
                MacSmartRuleRow(
                    rule: $rule,
                    canDelete: group.rules.count > 1 || !group.subgroups.isEmpty || canDelete,
                    onDelete: { deleteRule(id: rule.id) },
                    onAdd: { insertRule(after: rule.id) }
                )
            }

            if depth < SmartPlaylistRuleGroup.maxDepth {
                ForEach($group.subgroups) { $sub in
                    AnyView(
                        MacSmartRuleGroupCard(
                            group: $sub,
                            canDelete: true,
                            depth: depth + 1,
                            onDelete: { group.subgroups.removeAll { $0.id == sub.id } }
                        )
                        .padding(.leading, 14)
                    )
                }
            }

            HStack(spacing: 10) {
                if group.rules.isEmpty {
                    Button {
                        group.rules.append(Self.blankRule())
                    } label: {
                        Label("smart_rule_add", systemImage: "plus.circle")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(PMColor.brand)
                    }
                    .buttonStyle(.plain)
                }
                if depth < SmartPlaylistRuleGroup.maxDepth {
                    Button {
                        group.subgroups.append(SmartPlaylistEditorView.defaultGroup())
                    } label: {
                        Label("smart_rule_subgroup_add", systemImage: "plus.square.on.square")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(PMColor.brand)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, depth > 0 ? 12 : 0)
        .padding(.vertical, depth > 0 ? 10 : 0)
        .background {
            if depth > 0 {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PMColor.bgElev.opacity(0.42))
            }
        }
        .overlay {
            if depth > 0 {
                RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(PMColor.divider, lineWidth: 0.5)
            }
        }
        .padding(.top, depth > 0 ? 6 : 0)
    }

    private var combinatorTitle: String {
        String(localized: group.combinator == .and ? "smart_combinator_all_and" : "smart_combinator_any_or")
    }

    private func insertRule(after id: String) {
        guard let index = group.rules.firstIndex(where: { $0.id == id }) else { return }
        group.rules.insert(Self.blankRule(), at: min(group.rules.count, index + 1))
    }

    private func deleteRule(id: String) {
        guard let index = group.rules.firstIndex(where: { $0.id == id }) else { return }
        if group.rules.count > 1 || !group.subgroups.isEmpty {
            group.rules.remove(at: index)
        } else if canDelete {
            onDelete()
        } else {
            group.rules[index] = Self.blankRule()
        }
    }

    private static func blankRule() -> SmartPlaylistRule {
        SmartPlaylistRule(field: .title, op: .contains, value: "")
    }
}

private struct MacSmartRuleRow: View {
    @Binding var rule: SmartPlaylistRule
    let canDelete: Bool
    let onDelete: () -> Void
    let onAdd: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(SmartPlaylistField.allCases, id: \.self) { field in
                    Button {
                        rule.applyFieldSelection(field)
                    } label: {
                        Label(field.editorDisplayLabel, systemImage: field.editorIconName)
                    }
                }
            } label: {
                MacSmartSelectControl(title: rule.field.editorDisplayLabel, width: 120)
            }
            .buttonStyle(.plain)

            Menu {
                ForEach(rule.field.editorSupportedOperators, id: \.self) { op in
                    Button(opLabel(op)) { rule.op = op }
                }
            } label: {
                MacSmartSelectControl(title: opLabel(rule.op), width: 70)
            }
            .buttonStyle(.plain)

            macValueControl

            Button(action: onDelete) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PMColor.textMuted)
                    .frame(width: 28, height: 28)
                    .background(PMColor.glassBtn, in: .rect(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .disabled(!canDelete)
            .opacity(canDelete ? 1 : 0.45)

            Button(action: onAdd) {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(PMColor.brand)
                    .frame(width: 28, height: 28)
                    .background(PMColor.glassBtn, in: .rect(cornerRadius: 6))
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var macValueControl: some View {
        if rule.field == .isFavorite {
            Menu {
                Button { rule.value = "true" } label: { Label("smart_value_favorite_yes", systemImage: LikeSymbolStyle.current.filled) }
                Button { rule.value = "false" } label: { Label("smart_value_favorite_no", systemImage: LikeSymbolStyle.current.slash) }
            } label: {
                let isFalse = rule.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "false"
                MacSmartSelectControl(
                    title: String(localized: isFalse ? "smart_value_favorite_no" : "smart_value_favorite_yes"),
                    width: 140
                )
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onAppear {
                if rule.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { rule.value = "true" }
            }
        } else {
            TextField(String(localized: "smart_value_placeholder"), text: $rule.value)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(PMColor.text)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .frame(maxWidth: .infinity)
                .background(PMColor.bgElev, in: .rect(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(PMColor.dividerStrong, lineWidth: 0.5) }
        }
    }

    private func opLabel(_ op: SmartPlaylistOperator) -> String {
        switch op {
        case .greaterThan: return ">"
        case .lessThan: return "<"
        default: return String(localized: LocalizedStringResource(stringLiteral: "smart_op_\(op.rawValue)"))
        }
    }
}

private struct MacSmartSelectControl: View {
    let title: String
    let width: CGFloat

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: title)
                .font(.system(size: 12))
                .foregroundStyle(PMColor.text)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(PMColor.textFaint)
        }
        .padding(.horizontal, 10)
        .frame(width: width, height: 28)
        .background(PMColor.bgElev, in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(PMColor.dividerStrong, lineWidth: 0.5) }
    }
}
#endif

/// 单条规则编辑行 ── 卡片式视觉。
///
/// 上半: 字段 (带类型图标) + 操作符, 都做成 capsule menu。
/// 下半: 值输入区, 用统一圆角容器, 形态根据字段 valueKind 切换。
///
/// 字段切换时操作符会自动 reset 成该字段类型的第一个支持选项, 避免 type-
/// incompatible 残留 (如 text 切到 integer 后还留着 contains)。
private struct SmartPlaylistRuleEditorRow: View {
    @Binding var rule: SmartPlaylistRule

    private var supportedOps: [SmartPlaylistOperator] {
        Self.supportedOps(for: rule.field)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 上行: 字段 + 操作符 capsule
            HStack(spacing: 8) {
                fieldMenu
                opMenu
                Spacer(minLength: 0)
            }

            // 下行: 值输入。统一圆角容器, 内部按字段类型变形。
            valueInput
        }
        .padding(.vertical, 6)
    }

    // MARK: 字段 menu (capsule + 类型图标 + 文字 + 三角)

    private var fieldMenu: some View {
        Menu {
            ForEach(SmartPlaylistField.allCases, id: \.self) { f in
                Button {
                    rule.applyFieldSelection(f)
                } label: {
                    Label(f.editorDisplayLabel, systemImage: f.editorIconName)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: rule.field.editorIconName).font(.caption)
                Text(rule.field.editorDisplayLabel).font(.subheadline).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
            .foregroundStyle(Color.accentColor)
        }
    }

    // MARK: 操作符 menu (capsule, 浅灰, 跟字段视觉层级区分)

    private var opMenu: some View {
        Menu {
            ForEach(supportedOps, id: \.self) { o in
                Button { rule.op = o } label: { Text(opLabel(o)) }
            }
        } label: {
            HStack(spacing: 4) {
                Text(opLabel(rule.op)).font(.subheadline).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.secondary.opacity(0.15)))
            .foregroundStyle(.primary)
        }
    }

    // MARK: 值输入

    @ViewBuilder
    private var valueInput: some View {
        Group {
            switch rule.field.valueKind {
            case .text:
                if rule.field == .isInPlaylist {
                    SmartPlaylistPicker(value: $rule.value)
                } else if rule.field == .fileFormat {
                    SmartFormatPicker(value: $rule.value)
                } else if rule.field == .sourceID {
                    SmartSourcePicker(value: $rule.value)
                } else {
                    TextField(String(localized: "smart_value_placeholder"), text: $rule.value)
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(primuseRuleBoxBackground())
                }
            case .integer, .double:
                if rule.op == .between {
                    BetweenInput(value: $rule.value)
                } else {
                    TextField(String(localized: "smart_value_placeholder"), text: $rule.value)
                        .keyboardType(.decimalPad)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(primuseRuleBoxBackground())
                }
            case .date:
                DateValueEditor(value: $rule.value)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(primuseRuleBoxBackground())
            case .boolean:
                SmartFavoritePicker(value: $rule.value)
            }
        }
    }

    private func opLabel(_ o: SmartPlaylistOperator) -> String {
        String(localized: LocalizedStringResource(stringLiteral: "smart_op_\(o.rawValue)"))
    }

    private static func supportedOps(for field: SmartPlaylistField) -> [SmartPlaylistOperator] { field.editorSupportedOperators }
}

private extension SmartPlaylistRule {
    mutating func applyFieldSelection(_ newField: SmartPlaylistField) {
        let oldField = field
        field = newField
        if !newField.editorSupportedOperators.contains(op) {
            op = newField.editorDefaultOperator
        }
        if newField == .isFavorite {
            let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized != "true" && normalized != "false" { value = "true" }
        } else if oldField == .isFavorite {
            value = ""
        }
    }
}

private extension SmartPlaylistField {
    var editorIconName: String {
        switch self {
        case .title: "music.note"
        case .artistName: "person.fill"
        case .albumTitle: "square.stack.fill"
        case .albumArtist: "person.2.fill"
        case .composer: "music.quarternote.3"
        case .genre: "guitars"
        case .mood: "face.smiling"
        case .language: "globe"
        case .comment: "text.bubble"
        case .year: "calendar"
        case .discNumber: "opticaldisc"
        case .bpm: "metronome"
        case .fileFormat: "waveform"
        case .directory: "folder"
        case .dateAdded: "calendar.badge.plus"
        case .durationSec: "clock"
        case .fileSize: "doc"
        case .bitRate: "gauge"
        case .sampleRate: "waveform.path.ecg"
        case .sourceID: "externaldrive"
        case .playCount: "play.circle"
        case .lastPlayedAt: "clock.arrow.circlepath"
        case .isFavorite: LikeSymbolStyle.current.filled
        case .isInPlaylist: "music.note.list"
        }
    }

    var editorDisplayLabel: String {
        let key = "smart_field_\(rawValue)"
        let resolved = String(localized: LocalizedStringResource(stringLiteral: key))
        if resolved == key, self == .directory {
            return String(localized: "library_browse_folder")
        }
        return resolved
    }

    var editorSupportedOperators: [SmartPlaylistOperator] {
        if self == .isInPlaylist || self == .isFavorite { return [.equals, .notEquals] }
        if valueKind == .date { return [.equals, .notEquals, .greaterThan, .lessThan] }
        return SmartPlaylistOperator.allCases.filter { $0.supports(valueKind) }
    }

    var editorDefaultOperator: SmartPlaylistOperator {
        valueKind == .text ? (self == .isInPlaylist ? .equals : .contains) : .equals
    }
}

private struct SmartFavoritePicker: View {
    @Binding var value: String

    private var isLikedSelected: Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "false"
    }

    var body: some View {
        Picker(selection: Binding(
            get: { isLikedSelected ? "true" : "false" },
            set: { value = $0 }
        )) {
            Label("smart_value_favorite_yes", systemImage: LikeSymbolStyle.current.filled).tag("true")
            Label("smart_value_favorite_no", systemImage: LikeSymbolStyle.current.slash).tag("false")
        } label: {
            EmptyView()
        }
        .pickerStyle(.segmented)
        .onAppear {
            if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { value = "true" }
        }
    }
}

// MARK: - Date value editor

/// 把日期 rule.value 编辑成 "最近 N 天" 形式。存为 "days:N", 引擎解析成 now-N。
private struct DateValueEditor: View {
    @Binding var value: String

    private var days: Int {
        if value.hasPrefix("days:"), let n = Int(value.dropFirst("days:".count)) { return n }
        return 7
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "calendar").foregroundStyle(.secondary)
            Text("smart_date_recent_days").font(.subheadline)
            Spacer()
            Stepper(value: Binding(get: { days }, set: { value = "days:\($0)" }), in: 1...3650) {
                HStack(spacing: 4) {
                    Text("\(days)").monospacedDigit().fontWeight(.medium)
                    Text("smart_date_days_unit_short").foregroundStyle(.secondary)
                }
            }
        }
        .onAppear {
            if !value.hasPrefix("days:") { value = "days:7" }
        }
    }
}

// MARK: - Between input

/// integer / double 字段的 between 操作符: "min|max" 编码成两个独立输入框。
private struct BetweenInput: View {
    @Binding var value: String

    private var parts: (String, String) {
        let split = value.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        return (split.first.map(String.init) ?? "", split.count > 1 ? String(split[1]) : "")
    }

    var body: some View {
        let (lo, hi) = parts
        HStack(spacing: 8) {
            TextField("min", text: Binding(get: { lo }, set: { value = "\($0)|\(hi)" }))
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(primuseRuleBoxBackground())

            Text(verbatim: "─").foregroundStyle(.secondary)

            TextField("max", text: Binding(get: { hi }, set: { value = "\(lo)|\($0)" }))
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(primuseRuleBoxBackground())
        }
    }
}

// MARK: - Playlist picker for isInPlaylist rule

private struct SmartPlaylistPicker: View {
    @Binding var value: String
    @Environment(MusicLibrary.self) private var library

    private var selectedName: String {
        guard !value.isEmpty else { return String(localized: "smart_value_playlist_none") }
        return library.playlists.first(where: { $0.id == value })?.name ?? String(localized: "smart_value_playlist_none")
    }

    var body: some View {
        Menu {
            Button { value = "" } label: {
                Label(String(localized: "smart_value_playlist_none"), systemImage: "circle.dashed")
            }
            if !library.playlists.isEmpty {
                Divider()
                ForEach(library.playlists) { p in
                    Button { value = p.id } label: { Label(p.name, systemImage: "music.note.list") }
                }
            }
        } label: {
            pickerLabel(systemImage: "music.note.list", text: selectedName)
        }
    }
}

// MARK: - File format / Source picker

private struct SmartFormatPicker: View {
    @Binding var value: String

    private var selectedLabel: String {
        value.isEmpty ? String(localized: "smart_value_format_none") : (AudioFormat(rawValue: value)?.displayName ?? value)
    }

    var body: some View {
        Menu {
            Button { value = "" } label: {
                Label(String(localized: "smart_value_format_none"), systemImage: "circle.dashed")
            }
            Divider()
            ForEach(AudioFormat.allCases, id: \.self) { format in
                Button { value = format.rawValue } label: {
                    Label(format.displayName, systemImage: format.isLossless ? "waveform.badge.checkmark" : "waveform")
                }
            }
        } label: {
            pickerLabel(systemImage: "waveform", text: selectedLabel)
        }
    }
}

private struct SmartSourcePicker: View {
    @Binding var value: String
    @Environment(SourcesStore.self) private var sources

    private var selectedLabel: String {
        guard !value.isEmpty else { return String(localized: "smart_value_source_none") }
        return sources.source(id: value)?.name ?? String(localized: "smart_value_source_none")
    }

    var body: some View {
        Menu {
            Button { value = "" } label: {
                Label(String(localized: "smart_value_source_none"), systemImage: "circle.dashed")
            }
            if !sources.sources.isEmpty {
                Divider()
                ForEach(sources.sources) { src in
                    Button { value = src.id } label: { Label(src.name, systemImage: src.type.iconName) }
                }
            }
        } label: {
            pickerLabel(systemImage: "externaldrive", text: selectedLabel)
        }
    }
}

private func primuseRuleBoxBackground() -> some View {
    RoundedRectangle(cornerRadius: 10)
        .fill(Color.primuseFormCardBackground)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.2), lineWidth: 1))
}

@MainActor
private func pickerLabel(systemImage: String, text: String) -> some View {
    HStack(spacing: 6) {
        Image(systemName: systemImage).foregroundStyle(.secondary)
        Text(text).font(.subheadline).foregroundStyle(.primary).lineLimit(1)
        Spacer(minLength: 0)
        Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(primuseRuleBoxBackground())
}
