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
    /// 新建的存好以后交出去,由打开编辑页的那一页接着打开它。
    private let onCreate: ((SmartPlaylist) -> Void)?

    @Environment(MusicLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var descriptionText: String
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

    init(existing: SmartPlaylist?, onCreate: ((SmartPlaylist) -> Void)? = nil) {
        self.existing = existing
        _descriptionText = State(initialValue: existing?.displayDescription ?? "")
        self.onCreate = onCreate
        if let existing {
            let initialGroups = existing.effectiveRuleGroups
            _name = State(initialValue: existing.name)
            _ruleGroups = State(initialValue: initialGroups.isEmpty ? [Self.defaultGroup()] : initialGroups)
            _groupCombinator = State(initialValue: existing.effectiveGroupCombinator)
            _sortField = State(initialValue: existing.sortField)
            _sortDirection = State(initialValue: existing.sortDirection)
            _limitText = State(initialValue: existing.limit.flatMap { $0 > 0 ? String($0) : nil } ?? "")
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
                    TextField("playlist_description_optional", text: $descriptionText, axis: .vertical).lineLimit(1...4)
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
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    macSmartTopRow
                    TextField("playlist_description_optional", text: $descriptionText, axis: .vertical)
                        .lineLimit(1...4).macSheetField().padding(.bottom, 12)
                    macRulesCard
                    macSortInlineCard
                    macLivePreviewCard
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
            }
            MacSheetFooter {
                Button("cancel") { dismiss() }
                    .buttonStyle(.macSheet)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("smartPlaylist.cancel")

                Button(String(localized: "smart_mac_save")) { save() }
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!canSave)
                    .accessibilityIdentifier("smartPlaylist.save")
            }
        }
        .frame(width: 820, height: 620)
        .background(PMColor.bg)
        .tint(PMColor.brand)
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
        MacSheetHeader(
            Text(verbatim: String(
                format: String(localized: "smart_mac_header_format"),
                name.isEmpty ? String(localized: "smart_mac_header_new") : name
            )),
            systemImage: "sparkles"
        ) {
            MacSheetCloseButton(handlesEscape: false) { dismiss() }
                .accessibilityIdentifier("smartPlaylist.close")
        }
    }

    private var macSmartTopRow: some View {
        TextField("smart_playlist_name", text: $name)
            .textFieldStyle(.plain)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(PMColor.text)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(PMColor.bgElev, in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(PMColor.dividerStrong, lineWidth: 0.5) }
            .padding(.bottom, 14)
    }

    private var macRulesCard: some View {
        MacSmartRuleGroupsEditor(
            groups: $ruleGroups,
            groupCombinator: $groupCombinator,
            footerHint: "smart_rule_group_footer",
            onAddGroup: { SmartPlaylistRuleEditorPolicy.appendTopLevelGroup(to: &ruleGroups) },
            onRemoveGroup: { removeGroup(id: $0) }
        )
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

            Label(String(localized: "smart_mac_live_update"), systemImage: "arrow.triangle.2.circlepath")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(PMColor.textMuted)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(PMColor.bgElev.opacity(0.84), in: Capsule())
                .overlay { Capsule().strokeBorder(PMColor.cardBorder, lineWidth: 0.5) }
                .accessibilityIdentifier("smartPlaylist.liveUpdateBadge")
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
        let ratings: Int?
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
            limit: Self.parsedPositiveLimit(from: limitText),
            collectionRevision: library.visibleSongCollectionRevision,
            replacementToken: library.songReplacementToken,
            librarySongs: SmartPlaylistPreviewRevision.librarySongs(library),
            playlists: usesPlaylists ? library.playlistContentVersion : nil,
            ratings: rules.contains { $0.field == .rating } ? library.libraryReviewRevision : nil,
            historyVersion: usesPlayStats ? PlayHistoryStore.shared.playCountsVersion : nil,
            artistNameConfiguration: library.artistNameConfiguration,
            includesAppleMusicLibrary: AppleMusicFeatureSettings.autoAddToSmartPlaylistsEnabled
        )
    }

    private var macDraftSmartPlaylist: SmartPlaylist {
        let fallbackName = String(localized: "smart_mac_default_name")
        var smart = existing ?? SmartPlaylist(id: "draft-preview", name: fallbackName)
        smart.name = name.trimmingCharacters(in: .whitespaces).isEmpty ? fallbackName : name
        smart.ruleGroups = macCleanedGroups.isEmpty ? nil : macCleanedGroups
        if let firstIncluded = macCleanedGroups.first(where: { !$0.isExcluded }) {
            smart.rules = firstIncluded.rules
            smart.combinator = firstIncluded.combinator
        } else {
            smart.rules = []
            smart.combinator = .and
        }
        smart.groupCombinator = groupCombinator
        smart.sortField = sortField
        smart.sortDirection = sortDirection
        smart.limit = Self.parsedPositiveLimit(from: limitText)
        smart.kind = .rules
        smart.descriptionText = PlaylistDescriptionPolicy.normalized(descriptionText)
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
        smart.limit = Self.parsedPositiveLimit(from: limitText)
        smart.kind = .rules
        smart.aiConfiguration = nil
        library.saveSmartPlaylist(smart)
        if !isEditing { onCreate?(smart) }
        dismiss()
    }

    /// Parses a user-entered limit strictly greater than 0. Empty, non-numeric, zero, or
    /// negative values resolve to `nil` (unlimited) so `<= 0` never silently yields 0 songs.
    static func parsedPositiveLimit(from text: String) -> Int? {
        guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              value > 0 else { return nil }
        return value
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
