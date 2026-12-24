import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// 规则组、子组与单条规则的编辑组件。智能歌单编辑器用它们,别的规则编辑器也复用。

extension EnvironmentValues {
    /// 规则行的字段菜单列哪些字段。智能歌单是全部;「自动归为环境音」只列能用来归类的(`AmbientSoundRules.editableFields`)。
    @Entry var smartRuleFieldChoices: [SmartPlaylistField] = SmartPlaylistField.allCases
}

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

// MARK: - Rule editor row

struct SmartPlaylistRuleGroupEditor: View {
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
struct MacSmartRuleGroupCard: View {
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
    @Environment(\.smartRuleFieldChoices) private var fieldChoices

    var body: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(fieldChoices, id: \.self) { field in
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
            if rule.field == .mood { CustomTagRuleMenu(value: $rule.value) }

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
    @Environment(\.smartRuleFieldChoices) private var fieldChoices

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
            if rule.field == .mood {
                HStack {
                    valueInput
                    CustomTagRuleMenu(value: $rule.value)
                }
            } else {
                valueInput
            }
        }
        .padding(.vertical, 6)
    }

    // MARK: 字段 menu (capsule + 类型图标 + 文字 + 三角)

    private var fieldMenu: some View {
        Menu {
            ForEach(fieldChoices, id: \.self) { f in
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
        case .mood: "tag"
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
            snapshot: isLikedSelected ? "true" : "false",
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
            Stepper(value: Binding(snapshot: days, set: { value = "days:\($0)" }), in: 1...3650) {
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

private struct CustomTagRuleMenu: View {
    @Binding var value: String
    @Environment(MusicLibrary.self) private var library: MusicLibrary?
    @State private var tags: [String] = []

    var body: some View {
        HStack(spacing: 0) {
            if !tags.isEmpty {
                Menu {
                    ForEach(tags, id: \.self) { tag in
                        Button { value = tag } label: { Text(verbatim: tag) }
                    }
                } label: {
                    Label("smart_field_mood", systemImage: "tag")
                        .labelStyle(.iconOnly)
                        #if os(iOS)
                        .frame(minWidth: 44, minHeight: 44)
                        #endif
                }
                .fixedSize()
            }
        }
        .task {
            guard let reader = await library?.catalogReaderCaughtUp(),
                  let candidates = try? await reader.read({ try $0.customTagSuggestions() }),
                  !Task.isCancelled else { return }
            tags = MoodTagEdit.suggestions(in: candidates.lazy.flatMap {
                MoodTagValues.browseNames(in: $0)
            }.map { Optional($0) })
        }
    }
}
