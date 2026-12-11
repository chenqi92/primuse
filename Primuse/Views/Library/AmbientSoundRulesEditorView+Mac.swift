import PrimuseKit
import SwiftUI

#if os(macOS)
/// Mac 上的「自动归为环境音」编辑器:排版照智能歌单的 Mac 编辑器(顶上「符合以下全部 / 任一规则」、规则卡、
/// 组间组合方式、实时预览卡、底部取消 / 保存),没有名称、排序与上限。
extension AmbientSoundRulesEditorView {
    var macBody: some View {
        VStack(spacing: 0) {
            HStack {
                Text("ambient_rules_title")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                Spacer()
            }
            .frame(height: 44)
            .padding(.horizontal, 16)
            .background(PMColor.bg)
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    if !SpokenWordStore.shared.separatesAmbient { macOffNotice }
                    Text("ambient_rules_description")
                        .font(.system(size: 12))
                        .foregroundStyle(PMColor.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 16)
                    macTopRow
                    macRulesCard
                    if !draft.hasIncludedGroup {
                        Text("ambient_rules_needs_included_group")
                            .font(.system(size: 11.5))
                            .foregroundStyle(PMColor.warn)
                            .padding(.top, 10)
                    }
                    macPreviewCard
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
            }
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
            macFooter
        }
        .frame(width: 820, height: 620)
        .background(PMColor.bg)
        .alert("ambient_rules_clear", isPresented: $showsClearConfirm) {
            Button("cancel", role: .cancel) {}
            Button("delete", role: .destructive) { clearRules() }
        } message: {
            Text("ambient_rules_clear_confirm")
        }
    }

    private var macOffNotice: some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle").foregroundStyle(PMColor.warn)
            Text("ambient_rules_off_notice")
                .font(.system(size: 12))
                .foregroundStyle(PMColor.text)
            Spacer(minLength: 8)
            MacSTButton(title: String(localized: "ambient_rules_turn_on"), prominent: true) {
                SpokenWordStore.shared.setSeparatesAmbient(true)
            }
        }
        .padding(12)
        .background(PMColor.bgElev.opacity(0.84), in: .rect(cornerRadius: 10))
        .padding(.bottom, 16)
    }

    private var macTopRow: some View {
        HStack(spacing: 12) {
            Text(String(localized: "smart_mac_match")).font(.system(size: 12)).foregroundStyle(PMColor.textMuted)
            Menu {
                Button(String(localized: "smart_combinator_all_and")) { if !groups.isEmpty { groups[0].combinator = .and } }
                Button(String(localized: "smart_combinator_any_or")) { if !groups.isEmpty { groups[0].combinator = .or } }
            } label: {
                macSelect(groups.first?.combinator == .or ? "smart_combinator_any_or" : "smart_combinator_all_and", width: 120)
            }
            .buttonStyle(.plain)
            .disabled(groups.isEmpty)
            Text(String(localized: "smart_mac_following_rules")).font(.system(size: 12)).foregroundStyle(PMColor.textMuted)
            Spacer()
        }
        .padding(.bottom, 18)
    }

    private var macRulesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !groups.isEmpty {
                MacSmartRuleGroupCard(group: $groups[0], canDelete: false, depth: 0, onDelete: {})
                if groups.count > 1 {
                    HStack(spacing: 8) {
                        Text(String(localized: "smart_mac_between_groups")).font(.system(size: 11)).foregroundStyle(PMColor.textMuted)
                        Menu {
                            Button(String(localized: "smart_combinator_all_groups_match")) { groupCombinator = .and }
                            Button(String(localized: "smart_combinator_any_group_match")) { groupCombinator = .or }
                        } label: {
                            macSelect(groupCombinator == .and ? "smart_combinator_all_groups_and" : "smart_combinator_any_group_or", width: 150)
                        }
                        .buttonStyle(.plain)
                        Spacer()
                    }
                    .padding(.top, 2)
                }
                ForEach($groups.dropFirst()) { $group in
                    MacSmartRuleGroupCard(group: $group, canDelete: true, depth: 1, onDelete: { removeGroup(id: group.id) })
                }
            }
        }
    }

    private var macPreviewCard: some View {
        HStack(spacing: 12) {
            Image(systemName: ListeningSpace.ambient.systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(PMColor.brand)
            VStack(alignment: .leading, spacing: 3) {
                switch preview {
                case .loading:
                    Text("ambient_rules_preview_loading")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(PMColor.textMuted)
                case .ready(let result):
                    Text(String(format: String(localized: "ambient_rules_preview_format"), result.preview.matchingCount))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                    if result.preview.heldCount > 0 {
                        Text(String(format: String(localized: "ambient_rules_preview_held_format"), result.preview.heldCount))
                            .font(.system(size: 11.5))
                            .foregroundStyle(PMColor.textMuted)
                    }
                    if result.preview.matchingCount > Self.largeMatchCount {
                        Text("ambient_rules_preview_large")
                            .font(.system(size: 11.5))
                            .foregroundStyle(PMColor.warn)
                    }
                }
            }
            Spacer()
            if case .ready(let result) = preview {
                HStack(spacing: -8) {
                    ForEach(Array(result.samples.enumerated()), id: \.element.id) { index, song in
                        CachedArtworkView(
                            coverRef: song.coverArtFileName, songID: song.id, size: 28, cornerRadius: 5,
                            sourceID: song.sourceID, filePath: song.filePath, fileFormat: song.fileFormat
                        )
                        .overlay { RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(PMColor.bgElev, lineWidth: 2) }
                        .zIndex(Double(result.samples.count - index))
                    }
                }
            }
        }
        .padding(14)
        .background(PMColor.bgElev.opacity(0.84), in: .rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(PMColor.cardBorder, lineWidth: 0.5) }
        .padding(.top, 20)
    }

    private var macFooter: some View {
        HStack(spacing: 10) {
            if hasSavedRules {
                MacSTButton(title: String(localized: "ambient_rules_clear"), destructive: true) { showsClearConfirm = true }
            }
            Spacer()
            Button("cancel") { dismiss() }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(PMColor.text)
                .padding(.horizontal, 14)
                .frame(height: 32)
                .background(PMColor.glassBtn, in: .rect(cornerRadius: 7))
            Button("save") { save() }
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

    private func macSelect(_ key: String, width: CGFloat) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: String(localized: String.LocalizationValue(key))).font(.system(size: 12)).foregroundStyle(PMColor.text)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(PMColor.textFaint)
        }
        .padding(.horizontal, 10)
        .frame(width: width, height: 28)
        .background(PMColor.bgElev, in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(PMColor.dividerStrong, lineWidth: 0.5) }
    }
}
#endif
