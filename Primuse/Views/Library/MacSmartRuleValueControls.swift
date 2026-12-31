import PrimuseKit
import SwiftUI

#if os(macOS)
// macOS 智能歌单与环境音规则编辑器专用的字段值控件、排除开关与顶层规则组编排组件。

struct MacSmartSelectControl: View {
    let title: String
    var width: CGFloat? = nil
    var systemImage: String? = nil
    var isPlaceholder: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isPlaceholder ? PMColor.textFaint : PMColor.textMuted)
            }
            Text(verbatim: title)
                .font(.system(size: 12))
                .foregroundStyle(isPlaceholder ? PMColor.textFaint : PMColor.text)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(PMColor.textFaint)
        }
        .padding(.horizontal, 10)
        .frame(width: width, height: MacSheetMetrics.controlHeight)
        .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
        .background(PMColor.bgElev, in: .rect(cornerRadius: MacSheetMetrics.controlRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: MacSheetMetrics.controlRadius, style: .continuous)
                .strokeBorder(PMColor.dividerStrong, lineWidth: 0.5)
        }
    }
}

struct MacSmartExcludeToggleButton: View {
    @Binding var isExcluded: Bool

    var body: some View {
        Button {
            isExcluded.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isExcluded ? "minus.circle.fill" : "minus.circle")
                Text("smart_rule_group_exclude")
                    .lineLimit(1)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(isExcluded ? Color.red : PMColor.textMuted)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                isExcluded ? Color.red.opacity(0.12) : PMColor.glassBtn,
                in: .rect(cornerRadius: 5, style: .continuous)
            )
            .overlay {
                if isExcluded {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(Color.red.opacity(0.35), lineWidth: 0.5)
                }
            }
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityAddTraits(isExcluded ? .isSelected : [])
        .accessibilityIdentifier("macSmartRule.excludeToggle")
    }
}

/// 根据 `(rule.field, rule.op)` 展示与 iOS 对等的 macOS 字段值控件。
struct MacSmartRuleValueControl: View {
    @Binding var rule: SmartPlaylistRule

    var body: some View {
        switch SmartPlaylistRuleEditorPolicy.valueControlKind(for: rule.field, op: rule.op) {
        case .favorite:
            MacSmartFavoritePicker(value: $rule.value)
        case .rating, .ratingRange:
            SmartRatingValueControl(value: $rule.value, op: rule.op) { MacSmartSelectControl(title: $0, systemImage: "star") }
                .frame(maxWidth: .infinity, alignment: .leading)
        case .playlist:
            MacSmartPlaylistPicker(value: $rule.value)
        case .fileFormat:
            MacSmartFormatPicker(value: $rule.value)
        case .source:
            MacSmartSourcePicker(value: $rule.value)
        case .date:
            MacSmartDateValueControl(value: $rule.value, fieldLabel: rule.field.editorDisplayLabel)
        case .between:
            MacSmartBetweenInput(value: $rule.value)
        case .numeric, .text:
            MacSmartTextValueField(value: $rule.value)
        }
    }
}

private struct MacSmartTextValueField: View {
    @Binding var value: String
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(
            "",
            text: $value,
            prompt: Text("smart_value_placeholder").foregroundStyle(PMColor.textFaint)
        )
        .focused($isFocused)
        .macSheetField(isFocused: isFocused)
        .frame(maxWidth: .infinity)
    }
}

private struct MacSmartFavoritePicker: View {
    @Binding var value: String

    private var isLiked: Bool {
        SmartPlaylistRuleEditorPolicy.isFavoriteTrue(value)
    }

    var body: some View {
        Menu {
            Button {
                value = SmartPlaylistRuleEditorPolicy.encodeFavorite(true)
            } label: {
                Label("smart_value_favorite_yes", systemImage: LikeSymbolStyle.current.filled)
            }
            Button {
                value = SmartPlaylistRuleEditorPolicy.encodeFavorite(false)
            } label: {
                Label("smart_value_favorite_no", systemImage: LikeSymbolStyle.current.slash)
            }
        } label: {
            MacSmartSelectControl(
                title: String(localized: isLiked ? "smart_value_favorite_yes" : "smart_value_favorite_no"),
                systemImage: isLiked ? LikeSymbolStyle.current.filled : LikeSymbolStyle.current.slash
            )
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                value = SmartPlaylistRuleEditorPolicy.encodeFavorite(true)
            }
        }
    }
}

private struct MacSmartPlaylistPicker: View {
    @Binding var value: String
    @Environment(MusicLibrary.self) private var library: MusicLibrary?

    private var playlists: [Playlist] { library?.playlists ?? [] }

    private var selectedPlaylist: Playlist? {
        SmartPlaylistRuleEditorPolicy.matchingPlaylist(for: value, in: playlists)
    }

    private var selectedTitle: String {
        SmartPlaylistRuleEditorPolicy.playlistDisplayName(
            for: value,
            playlists: playlists,
            noneLabel: String(localized: "smart_value_playlist_none")
        )
    }

    var body: some View {
        Menu {
            Button { value = "" } label: {
                Label(String(localized: "smart_value_playlist_none"), systemImage: "circle.dashed")
            }
            if !playlists.isEmpty {
                Divider()
                ForEach(playlists) { playlist in
                    Button { value = playlist.id } label: {
                        Label(playlist.name, systemImage: "music.note.list")
                    }
                }
            }
        } label: {
            MacSmartSelectControl(
                title: selectedTitle,
                systemImage: "music.note.list",
                isPlaceholder: selectedPlaylist == nil
            )
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MacSmartFormatPicker: View {
    @Binding var value: String

    private var selectedTitle: String {
        SmartPlaylistRuleEditorPolicy.formatDisplayName(
            for: value,
            noneLabel: String(localized: "smart_value_format_none")
        )
    }

    var body: some View {
        Menu {
            Button { value = "" } label: {
                Label(String(localized: "smart_value_format_none"), systemImage: "circle.dashed")
            }
            Divider()
            ForEach(AudioFormat.allCases, id: \.self) { format in
                Button { value = format.rawValue } label: {
                    Label(
                        format.displayName,
                        systemImage: format.isLossless ? "waveform.badge.checkmark" : "waveform"
                    )
                }
            }
        } label: {
            MacSmartSelectControl(
                title: selectedTitle,
                systemImage: "waveform",
                isPlaceholder: value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MacSmartSourcePicker: View {
    @Binding var value: String
    @Environment(SourcesStore.self) private var sources: SourcesStore?

    private var availableSources: [MusicSource] { sources?.sources ?? [] }

    private var selectedSource: MusicSource? {
        SmartPlaylistRuleEditorPolicy.matchingSource(for: value, in: availableSources)
    }

    private var selectedTitle: String {
        SmartPlaylistRuleEditorPolicy.sourceDisplayName(
            for: value,
            sources: availableSources,
            noneLabel: String(localized: "smart_value_source_none")
        )
    }

    var body: some View {
        Menu {
            Button { value = "" } label: {
                Label(String(localized: "smart_value_source_none"), systemImage: "circle.dashed")
            }
            if !availableSources.isEmpty {
                Divider()
                ForEach(availableSources) { source in
                    Button { value = source.id } label: {
                        Label(source.name, systemImage: source.type.iconName)
                    }
                }
            }
        } label: {
            MacSmartSelectControl(
                title: selectedTitle,
                systemImage: selectedSource?.type.iconName ?? "externaldrive",
                isPlaceholder: selectedSource == nil
            )
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MacSmartBetweenInput: View {
    @Binding var value: String
    @FocusState private var focusedBound: Bound?

    private enum Bound { case lower, upper }

    var body: some View {
        let bounds = SmartPlaylistRuleEditorPolicy.betweenBounds(value)
        HStack(spacing: 6) {
            TextField(
                "",
                text: Binding(
                    get: { bounds.lower },
                    set: { value = SmartPlaylistRuleEditorPolicy.encodeBetween(lower: $0, upper: bounds.upper) }
                ),
                prompt: Text("min").foregroundStyle(PMColor.textFaint)
            )
            .focused($focusedBound, equals: .lower)
            .macSheetField(isFocused: focusedBound == .lower)
            .frame(maxWidth: .infinity)

            Text(verbatim: "─")
                .font(.system(size: 11))
                .foregroundStyle(PMColor.textFaint)

            TextField(
                "",
                text: Binding(
                    get: { bounds.upper },
                    set: { value = SmartPlaylistRuleEditorPolicy.encodeBetween(lower: bounds.lower, upper: $0) }
                ),
                prompt: Text("max").foregroundStyle(PMColor.textFaint)
            )
            .focused($focusedBound, equals: .upper)
            .macSheetField(isFocused: focusedBound == .upper)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct MacSmartDateValueControl: View {
    @Binding var value: String
    let fieldLabel: String

    @State private var daysDraft = ""
    @State private var lastRecentDays = SmartPlaylistRuleEditorPolicy.defaultRecentDays
    @State private var lastExactDate = Date()
    @FocusState private var isDaysFocused: Bool

    private var parsedDateValue: SmartPlaylistRuleEditorPolicy.DateValue {
        SmartPlaylistRuleEditorPolicy.parseDateValue(value)
            ?? .recentDays(SmartPlaylistRuleEditorPolicy.defaultRecentDays)
    }

    var body: some View {
        HStack(spacing: 6) {
            switch parsedDateValue {
            case .recentDays(let days):
                modeToggleButton(isExactDate: false)
                recentDaysControl(days: SmartPlaylistRuleEditorPolicy.clampedRecentDays(days))
            case .exactDate(let date):
                modeToggleButton(isExactDate: true)
                exactDateControl(date: date)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            syncFromValue(initializeIfInvalid: true)
        }
        .onChange(of: value) { _, _ in
            syncFromValue(initializeIfInvalid: false)
        }
        .onChange(of: isDaysFocused) { _, focused in
            if !focused {
                daysDraft = String(lastRecentDays)
            }
        }
    }

    private func modeToggleButton(isExactDate: Bool) -> some View {
        Button {
            if isExactDate {
                value = SmartPlaylistRuleEditorPolicy.encodeRecentDays(lastRecentDays)
            } else {
                value = SmartPlaylistRuleEditorPolicy.encodeExactDate(lastExactDate)
            }
        } label: {
            Image(systemName: isExactDate ? "clock.arrow.circlepath" : "calendar")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(PMColor.textMuted)
                .frame(width: MacSheetMetrics.controlHeight, height: MacSheetMetrics.controlHeight)
                .background(PMColor.glassBtn, in: .rect(cornerRadius: MacSheetMetrics.controlRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: MacSheetMetrics.controlRadius, style: .continuous)
                        .strokeBorder(PMColor.dividerStrong, lineWidth: 0.5)
                }
        }
        .buttonStyle(.plain)
        .help(isExactDate ? Text("smart_date_recent_days") : Text(verbatim: fieldLabel))
        .accessibilityLabel(isExactDate ? Text("smart_date_recent_days") : Text(verbatim: fieldLabel))
        .accessibilityIdentifier("macSmartRule.dateModeToggle")
    }

    private func recentDaysControl(days: Int) -> some View {
        HStack(spacing: 6) {
            Text("smart_date_recent_days")
                .font(.system(size: 11.5))
                .foregroundStyle(PMColor.textMuted)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            TextField("", text: Binding(
                get: { isDaysFocused ? daysDraft : String(days) },
                set: { newValue in
                    let digitsOnly = newValue.compactMap(\.wholeNumberValue).map(String.init).joined()
                    daysDraft = digitsOnly
                    if let parsed = Int(digitsOnly), parsed >= SmartPlaylistRuleEditorPolicy.recentDaysRange.lowerBound {
                        let clamped = SmartPlaylistRuleEditorPolicy.clampedRecentDays(parsed)
                        lastRecentDays = clamped
                        value = SmartPlaylistRuleEditorPolicy.encodeRecentDays(clamped)
                    }
                }
            ))
            .textFieldStyle(.plain)
            .font(.system(size: 12, weight: .medium).monospacedDigit())
            .foregroundStyle(PMColor.text)
            .multilineTextAlignment(.trailing)
            .focused($isDaysFocused)
            .onSubmit { daysDraft = String(lastRecentDays) }
            .frame(width: 44, height: 20)
            .padding(.horizontal, 5)
            .background(PMColor.bg, in: .rect(cornerRadius: 4, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(
                        isDaysFocused ? PMColor.brand.opacity(0.75) : PMColor.divider,
                        lineWidth: isDaysFocused ? 1 : 0.5
                    )
            }

            Text("smart_date_days_unit_short")
                .font(.system(size: 11.5))
                .foregroundStyle(PMColor.textMuted)
                .fixedSize()

            Stepper(
                "",
                value: Binding(
                    snapshot: days,
                    set: { newDays in
                        let clamped = SmartPlaylistRuleEditorPolicy.clampedRecentDays(newDays)
                        lastRecentDays = clamped
                        daysDraft = String(clamped)
                        value = SmartPlaylistRuleEditorPolicy.encodeRecentDays(clamped)
                    }
                ),
                in: SmartPlaylistRuleEditorPolicy.recentDaysRange
            )
            .labelsHidden()
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .frame(height: MacSheetMetrics.controlHeight)
        .frame(maxWidth: .infinity)
        .background(PMColor.bgElev, in: .rect(cornerRadius: MacSheetMetrics.controlRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: MacSheetMetrics.controlRadius, style: .continuous)
                .strokeBorder(PMColor.dividerStrong, lineWidth: 0.5)
        }
    }

    private func exactDateControl(date: Date) -> some View {
        HStack(spacing: 6) {
            DatePicker(
                "",
                selection: Binding(
                    snapshot: date,
                    set: { picked in
                        lastExactDate = picked
                        value = SmartPlaylistRuleEditorPolicy.encodeExactDate(picked)
                    }
                ),
                displayedComponents: .date
            )
            .labelsHidden()
            .datePickerStyle(.compact)
            .controlSize(.small)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(height: MacSheetMetrics.controlHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PMColor.bgElev, in: .rect(cornerRadius: MacSheetMetrics.controlRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: MacSheetMetrics.controlRadius, style: .continuous)
                .strokeBorder(PMColor.dividerStrong, lineWidth: 0.5)
        }
    }

    private func syncFromValue(initializeIfInvalid: Bool) {
        switch SmartPlaylistRuleEditorPolicy.parseDateValue(value) {
        case .recentDays(let days):
            let clamped = SmartPlaylistRuleEditorPolicy.clampedRecentDays(days)
            lastRecentDays = clamped
            if !isDaysFocused {
                daysDraft = String(clamped)
            }
        case .exactDate(let date):
            lastExactDate = date
        case nil:
            if initializeIfInvalid {
                lastRecentDays = SmartPlaylistRuleEditorPolicy.defaultRecentDays
                daysDraft = String(SmartPlaylistRuleEditorPolicy.defaultRecentDays)
                value = SmartPlaylistRuleEditorPolicy.encodeRecentDays(SmartPlaylistRuleEditorPolicy.defaultRecentDays)
            }
        }
    }
}

/// macOS 顶层规则组区域：统一承载单组/多组组合切换、顶层排除开关、顶层规则组增删与规则编辑卡。
struct MacSmartRuleGroupsEditor: View {
    @Binding var groups: [SmartPlaylistRuleGroup]
    @Binding var groupCombinator: SmartPlaylistCombinator
    var footerHint: LocalizedStringKey? = nil
    let onAddGroup: () -> Void
    let onRemoveGroup: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            topControlRow
            groupsBody
            addGroupRow
        }
    }

    @ViewBuilder
    private var topControlRow: some View {
        if groups.count > 1 {
            HStack(spacing: 8) {
                Text(String(localized: "smart_mac_between_groups"))
                    .font(.system(size: 12))
                    .foregroundStyle(PMColor.textMuted)
                Menu {
                    Button(String(localized: "smart_combinator_all_groups_match")) { groupCombinator = .and }
                    Button(String(localized: "smart_combinator_any_group_match")) { groupCombinator = .or }
                } label: {
                    MacSmartSelectControl(
                        title: String(localized: groupCombinator == .and
                            ? "smart_combinator_all_groups_and"
                            : "smart_combinator_any_group_or"),
                        width: 164
                    )
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
            }
            .padding(.bottom, 2)
        } else if !groups.isEmpty {
            HStack(spacing: 10) {
                Text(String(localized: "smart_mac_match"))
                    .font(.system(size: 12))
                    .foregroundStyle(PMColor.textMuted)
                    .fixedSize()

                Menu {
                    Button(String(localized: "smart_combinator_all_and")) { groups[0].combinator = .and }
                    Button(String(localized: "smart_combinator_any_or")) { groups[0].combinator = .or }
                } label: {
                    MacSmartSelectControl(
                        title: String(localized: groups[0].combinator == .and
                            ? "smart_combinator_all_and"
                            : "smart_combinator_any_or"),
                        width: 128
                    )
                }
                .buttonStyle(.plain)

                Text(String(localized: "smart_mac_following_rules"))
                    .font(.system(size: 12))
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(1)

                Spacer(minLength: 8)

                MacSmartExcludeToggleButton(isExcluded: $groups[0].isExcluded)
            }
            .padding(.bottom, 2)
        }
    }

    @ViewBuilder
    private var groupsBody: some View {
        if groups.count == 1 {
            MacSmartRuleGroupCard(
                group: $groups[0],
                canDelete: false,
                depth: 0,
                showsCardChrome: false,
                onDelete: {}
            )
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach($groups) { $group in
                    MacSmartRuleGroupCard(
                        group: $group,
                        canDelete: groups.count > 1,
                        depth: 0,
                        showsCardChrome: true,
                        onDelete: { onRemoveGroup(group.id) }
                    )
                }
            }
        }
    }

    private var addGroupRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button(action: onAddGroup) {
                    Label("smart_rule_group_add", systemImage: "plus.rectangle.on.rectangle")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(PMColor.brand)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("macSmartRule.addGroup")
                Spacer(minLength: 0)
            }

            if let footerHint, groups.count > 1 || groups.contains(where: \.isExcluded) {
                Text(footerHint)
                    .font(.system(size: 11))
                    .foregroundStyle(PMColor.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 2)
    }
}
#endif
