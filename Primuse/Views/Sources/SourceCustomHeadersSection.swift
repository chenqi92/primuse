import SwiftUI
import PrimuseKit

/// 添加 / 编辑表单里「自定义请求头」一节的草稿。源在保存之前还没有 id,所以草稿只放在内存里,
/// 保存时才按新 id 写进钥匙串(`SourceCustomHeaderCredentialStore`);值永远不进日志、
/// 不进表单草稿存档。
@MainActor
@Observable
final class SourceCustomHeadersDraft {
    var rows: [Row] = []
    /// 钥匙串里读不出来(暂时不可用 / 失败):既不能显示,也不能当成"没有"去覆盖它。
    private(set) var isUnreadable = false
    private(set) var stored: [SourceCustomHeader] = []
    private var didLoad = false
}

extension SourceCustomHeadersDraft {
    struct Row: Identifiable, Equatable {
        let id = UUID()
        var name = ""
        var value = ""
    }

    /// 其他服务自行管理凭据时，只复用行编辑和校验。
    convenience init(headers: [SourceCustomHeader]) {
        self.init()
        didLoad = true
        stored = headers
        rows = headers.map { Row(name: $0.name, value: $0.value) }
    }

    /// 编辑已有的源时读出已存的头;新建的源从空开始。只读一次。
    func load(sourceID: String?) {
        guard !didLoad else { return }
        didLoad = true
        guard let sourceID else { return }
        let result = SourceCustomHeaderCredentialStore.headers(sourceID: sourceID)
        guard result.readable else {
            isUnreadable = true
            return
        }
        stored = result.headers
        rows = result.headers.map { Row(name: $0.name, value: $0.value) }
    }

    /// 完全空白的行是还没填的占位,不算一条头。
    private var filledRows: [Row] {
        rows.filter { !$0.name.isEmpty || !$0.value.isEmpty }
    }

    var headers: [SourceCustomHeader] {
        SourceCustomHeaders.normalized(filledRows.map { SourceCustomHeader(name: $0.name, value: $0.value) })
    }

    private var violationsByRow: [UUID: SourceCustomHeaders.Violation] {
        let filled = filledRows
        let found = SourceCustomHeaders.violations(
            for: filled.map { SourceCustomHeader(name: $0.name, value: $0.value) }
        )
        return Dictionary(uniqueKeysWithValues: found.map { (filled[$0.key].id, $0.value) })
    }

    func violation(for rowID: UUID) -> SourceCustomHeaders.Violation? {
        violationsByRow[rowID]
    }

    var isValid: Bool { violationsByRow.isEmpty }

    var canAddRow: Bool { !isUnreadable && rows.count < SourceCustomHeaders.maximumCount }

    /// 没读到的草稿不写;其余只在名字或值真的变了时才算凭据变更。
    var hasChanges: Bool {
        !isUnreadable && headers != stored
    }

    func addRow() {
        guard canAddRow else { return }
        rows.append(Row())
    }

    func removeRow(_ id: UUID) {
        rows.removeAll { $0.id == id }
    }

    /// 写钥匙串并登记进进程内注册表。调用方已经走过 `credentialsWillChange`。
    func persist(for source: MusicSource) -> Bool {
        let list = headers
        guard SourceCustomHeaderCredentialStore.save(list, sourceID: source.id) else { return false }
        SourceCustomHeaders.register(source: source, headers: list)
        stored = list
        return true
    }
}

/// iOS:表单里的一节。名字一行、值一行(值像密码一样隐藏,有显示按钮)。
struct SourceCustomHeadersSection: View {
    @Bindable var draft: SourceCustomHeadersDraft
    let editingSourceID: String?
    let isEnabled: Bool

    var body: some View {
        Group {
            if isEnabled {
                Section {
                    if draft.isUnreadable {
                        Text("custom_headers_unreadable")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach($draft.rows) { $row in
                            SourceCustomHeaderRowEditor(draft: draft, row: $row)
                        }
                        if draft.canAddRow {
                            Button {
                                draft.addRow()
                            } label: {
                                Label("custom_headers_add", systemImage: "plus.circle")
                            }
                        }
                    }
                } header: {
                    SettingsInfoHeader("custom_headers_title") {
                        Text("custom_headers_footer")
                    }
                }
            }
        }
        .task(id: isEnabled) {
            if isEnabled { draft.load(sourceID: editingSourceID) }
        }
    }
}

#if os(macOS)
/// macOS:和表单里其他分组同一种卡片外观。
struct SourceCustomHeadersMacSection: View {
    @Bindable var draft: SourceCustomHeadersDraft
    let editingSourceID: String?
    let isEnabled: Bool

    var body: some View {
        Group {
            if isEnabled {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Text("custom_headers_title")
                            .font(.system(size: 11, weight: .semibold))
                            .tracking(0.8)
                            .textCase(.uppercase)
                            .foregroundStyle(PMColor.textFaint)
                        SettingsInfoButton {
                            Text("custom_headers_footer")
                        }
                    }
                    .padding(.horizontal, 4)
                    VStack(alignment: .leading, spacing: 0) {
                        if draft.isUnreadable {
                            Text("custom_headers_unreadable")
                                .font(.system(size: 11.5))
                                .foregroundStyle(PMColor.textFaint)
                                .padding(14)
                        } else {
                            ForEach($draft.rows) { $row in
                                SourceCustomHeaderRowEditor(draft: draft, row: $row)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                            }
                            if draft.canAddRow {
                                Button {
                                    draft.addRow()
                                } label: {
                                    Label("custom_headers_add", systemImage: "plus.circle")
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(PMColor.text)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .pmCard(cornerRadius: 10, overOpaqueBackground: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: isEnabled) {
            if isEnabled { draft.load(sourceID: editingSourceID) }
        }
    }
}

#endif

private struct SourceCustomHeaderRowEditor: View {
    let draft: SourceCustomHeadersDraft
    @Binding var row: SourceCustomHeadersDraft.Row

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                TextField("custom_header_name_placeholder", text: $row.name)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.asciiCapable)
                    #endif
                    .autocorrectionDisabled()
                Button {
                    draft.removeRow(row.id)
                } label: {
                    Image(systemName: "minus.circle")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("delete"))
            }
            #if os(iOS)
            RevealableSecureField(title: "custom_header_value_placeholder", text: $row.value, textContentType: nil)
            #else
            RevealableSecureField(title: "custom_header_value_placeholder", text: $row.value)
            #endif
            if let violation = draft.violation(for: row.id) {
                Text(LocalizedStringKey(violation.localizationKey))
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }
}
