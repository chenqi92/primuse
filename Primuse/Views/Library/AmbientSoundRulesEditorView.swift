import os
import PrimuseKit
import SwiftUI

/// 「自动归为环境音」的规则编辑器(#586)。设置里「单独归类环境音」下面那一行、环境音页的链接都打开它。
///
/// 规则组、子组、规则行与智能歌单编辑器是同一套组件(`SmartPlaylistRuleEditors.swift`),字段只列能用来归类的
/// (`AmbientSoundRules.editableFields`)。用「取消 / 保存」:每保存一次曲库都要整库重分一次,不能改一个字就存。
/// 下面实时预览现在有多少首符合(在主线程外流式扫目录,见 `LibraryCatalog.ambientRulePreview`)。
/// iPhone / iPad 是表单;Mac 是和智能歌单 Mac 编辑器一样的卡片排版(`+Mac.swift`)。
struct AmbientSoundRulesEditorView: View {
    @Environment(MusicLibrary.self) var library
    @Environment(\.dismiss) var dismiss

    @State var groups: [SmartPlaylistRuleGroup]
    @State var groupCombinator: SmartPlaylistCombinator
    @State var preview: AmbientSoundRulesPreviewState = .loading
    @State var showsClearConfirm = false

    /// 预览里超过这么多首时提醒一句(不拦保存)。
    static let largeMatchCount = 2_000

    init() {
        let current = SpokenWordStore.shared.ambientRules
        _groups = State(initialValue: current.groups.isEmpty ? [SmartPlaylistEditorView.defaultGroup()] : current.groups)
        _groupCombinator = State(initialValue: current.groupCombinator)
    }

    var body: some View {
        #if os(macOS)
        macBody
            .environment(\.smartRuleFieldChoices, AmbientSoundRules.editableFields)
            .task(id: previewKey) { await refreshPreview() }
        #else
        iosBody
            .environment(\.smartRuleFieldChoices, AmbientSoundRules.editableFields)
            .task(id: previewKey) { await refreshPreview() }
        #endif
    }

    #if os(iOS)
    private var iosBody: some View {
        NavigationStack {
            Form {
                if !SpokenWordStore.shared.separatesAmbient {
                    Section {
                        Text("ambient_rules_off_notice")
                            .font(.subheadline)
                        Button("ambient_rules_turn_on") { SpokenWordStore.shared.setSeparatesAmbient(true) }
                    }
                }

                Section {
                    Text("ambient_rules_description")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                if groups.count >= 2 {
                    Section {
                        Picker("smart_combinator", selection: $groupCombinator) {
                            Text("smart_combinator_all_groups_and").tag(SmartPlaylistCombinator.and)
                            Text("smart_combinator_any_group_or").tag(SmartPlaylistCombinator.or)
                        }
                    }
                }

                ForEach($groups) { $group in
                    SmartPlaylistRuleGroupEditor(
                        group: $group,
                        canDelete: groups.count > 1,
                        onDelete: { removeGroup(id: group.id) }
                    )
                }

                Section {
                    Button {
                        groups.append(SmartPlaylistEditorView.defaultGroup())
                    } label: {
                        Label("smart_rule_group_add", systemImage: "plus.rectangle.on.rectangle")
                    }
                } footer: {
                    if !draft.hasIncludedGroup {
                        Text("ambient_rules_needs_included_group")
                    }
                }

                Section {
                    previewRows
                }

                if hasSavedRules {
                    Section {
                        Button(role: .destructive) {
                            showsClearConfirm = true
                        } label: {
                            Text("ambient_rules_clear")
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .floatingInputPanelClearance()
            .navigationTitle("ambient_rules_title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("save") { save() }
                        .disabled(!canSave)
                }
            }
            .alert("ambient_rules_clear", isPresented: $showsClearConfirm) {
                Button("cancel", role: .cancel) {}
                Button("delete", role: .destructive) { clearRules() }
            } message: {
                Text("ambient_rules_clear_confirm")
            }
        }
    }

    @ViewBuilder
    private var previewRows: some View {
        switch preview {
        case .loading:
            HStack(spacing: 8) {
                ProgressView()
                Text("ambient_rules_preview_loading").foregroundStyle(.secondary)
            }
        case .ready(let result):
            Text(String(format: String(localized: "ambient_rules_preview_format"), result.preview.matchingCount))
                .font(.subheadline.weight(.semibold))
            if result.preview.heldCount > 0 {
                Text(String(format: String(localized: "ambient_rules_preview_held_format"), result.preview.heldCount))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if result.preview.matchingCount > Self.largeMatchCount {
                Label("ambient_rules_preview_large", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }
    }
    #endif
}

// MARK: - Draft, save and preview

extension AmbientSoundRulesEditorView {
    /// 编辑器里的草稿,保存时的样子(去掉没填值的行和空组)。
    var draft: AmbientSoundRules {
        AmbientSoundRules(groups: groups, groupCombinator: groupCombinator).sanitizedForSave()
    }

    /// 至少一组不是「排除」组、且有能用来归类的规则。
    var canSave: Bool { draft.hasIncludedGroup && !draft.isEmpty }

    var hasSavedRules: Bool { !SpokenWordStore.shared.ambientRules.groups.isEmpty }

    func save() {
        SpokenWordStore.shared.setAmbientRules(draft)
        dismiss()
    }

    func clearRules() {
        SpokenWordStore.shared.setAmbientRules(.empty)
        dismiss()
    }

    func removeGroup(id: String) {
        groups.removeAll { $0.id == id }
        if groups.isEmpty { groups = [SmartPlaylistEditorView.defaultGroup()] }
    }

    struct PreviewKey: Equatable {
        let rules: AmbientSoundRules
        let readable: Bool
        let songs: UInt64
        let separatesAmbient: Bool
    }

    var previewKey: PreviewKey {
        let revisions = library.catalogHost?.revisions
        return PreviewKey(
            rules: draft,
            readable: revisions?.isReadable == true,
            songs: revisions?.songs ?? 0,
            separatesAmbient: SpokenWordStore.shared.separatesAmbient
        )
    }

    /// 规则改了等一小会儿再算(连着打字不每个字都扫一遍目录);读不了目录时留在「正在计算」,能读了再来。
    func refreshPreview() async {
        let rules = previewKey.rules
        guard (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
        guard let result = await AmbientSoundRulesPreviewLoader.load(rules, in: library) else {
            if !Task.isCancelled { preview = .loading }
            return
        }
        guard !Task.isCancelled else { return }
        preview = .ready(result)
    }
}

enum AmbientSoundRulesPreviewState: Equatable {
    case loading
    case ready(AmbientSoundRulesPreviewLoader.Summary)
}

/// 在主线程外按草稿扫一遍目录。分类输入用本机当前的(单曲更正、目录标签、开关),只把规则换成草稿。
enum AmbientSoundRulesPreviewLoader {
    struct Summary: Equatable, Sendable {
        var preview: AmbientSoundRulePreview
        /// 符合规则的前几首(Mac 预览卡上的小封面),至多 4 首。
        // crash-pattern: allow library-array-property 至多 4 首,规则编辑器预览卡的封面
        var samples: [Song]
    }

    @MainActor
    static func load(_ rules: AmbientSoundRules, in library: MusicLibrary) async -> Summary? {
        guard !rules.isEmpty else { return Summary(preview: AmbientSoundRulePreview(), samples: []) }
        guard let host = library.catalogHost, host.revisions.isReadable,
              let catalog = host.mirror.readableCatalog else { return nil }
        var draftInputs = SpokenWordStore.shared.classificationSnapshot
        draftInputs.ambientRules = rules
        let inputs = draftInputs
        let cancellation = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) { () -> Summary? in
                guard let preview = try? catalog.ambientRulePreview(
                    inputs, isCancelled: { cancellation.withLock { $0 } }
                ) else { return nil }
                #if os(macOS)
                let samples = (try? catalog.songs(ids: preview.sampleSongIDs, scope: .visible)) ?? []
                #else
                let samples: [Song] = []
                #endif
                return Summary(preview: preview, samples: samples)
            }.value
        } onCancel: {
            cancellation.withLock { $0 = true }
        }
    }
}
