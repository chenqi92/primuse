import SwiftUI
import UniformTypeIdentifiers
import PrimuseKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 批量添加电台 —— 把「粘贴一串 URL」「导入 m3u/pls」「清单链接」三条路
/// 收进一个页面，状态、防抖解析与后台解码复用 `RadioBatchImportModel`。
struct RadioBatchAddView: View {
    var initialText = ""
    @State private var didReadInitialText = false
    @State private var showFileImporter = false
    @State private var model = RadioBatchImportModel()
    @Environment(RadioStationsStore.self) private var store
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.dismiss) private var dismiss

    /// iOS 上这一页是弹出页，迷你条盖不到，只留基线间距；macOS 沿用原值。
    private var bottomChromeClearance: CGFloat {
        #if os(iOS)
        16
        #else
        120
        #endif
    }

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            VStack(spacing: 0) {
                entryPicker
                Divider()

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch model.entry {
                        case .paste: pasteInput
                        case .file: fileInput
                        case .url: urlInput
                        }

                        if !model.candidates.isEmpty {
                            if model.showsSubscriptionCard {
                                subscriptionCard
                            }
                            resultHeader
                            candidateList
                        }
                    }
                    .padding(16)
                    .padding(.bottom, bottomChromeClearance)
                }
            }
            .safeAreaInset(edge: .bottom) { addBar }
            .navigationTitle("radio_batch_add_title")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { dismiss() }
                        .disabled(model.isAdding)
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: RadioBatchImportModel.allowedFileContentTypes
            ) { result in
                handlePickedFile(result)
            }
            .alert(
                String(localized: "radio_batch_error_title"),
                isPresented: Binding(
                    get: { model.errorMessage != nil },
                    set: { if !$0 { model.errorMessage = nil } }
                )
            ) {
                Button("ok", role: .cancel) {}
            } message: {
                Text(model.errorMessage ?? "")
            }
            .sheet(isPresented: $model.showsPlaylistImport) {
                PlaylistImportView(initialText: model.routedText)
            }
            .sheet(isPresented: $model.showsPodcastImport) {
                NavigationStack { PodcastAddFeedView(initialText: model.routedText) }
            }
            .onDisappear { model.cancelTasks() }
            .task {
                guard !didReadInitialText, !initialText.isEmpty else { return }
                didReadInitialText = true
                model.pastedText = initialText
                model.loadImportText(initialText, existing: store.stations)
            }
            .sheet(isPresented: $model.showingManagedSubscription) {
                if let id = model.existingSubscription?.id {
                    RadioSubscriptionDetailSheet(subscriptionID: id)
                }
            }
            .onChange(of: model.subscribesToList) { _, isOn in
                model.syncSelectionForSubscriptionToggle(isOn)
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 620)
        #endif
    }

    // MARK: - 入口切换

    private var entryPicker: some View {
        HStack(spacing: 8) {
            ForEach(RadioBatchImportEntry.allCases) { item in
                Button {
                    model.selectEntry(item)
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: item.icon)
                            .font(.system(size: 19))
                        Text(String(localized: item.titleKey))
                            .font(.caption2.weight(model.entry == item ? .semibold : .regular))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .foregroundStyle(model.entry == item ? Color.accentColor : .secondary)
                    .background {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(model.entry == item ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08))
                            .overlay {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(
                                        model.entry == item ? Color.accentColor.opacity(0.5) : .clear,
                                        lineWidth: 1
                                    )
                            }
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - 粘贴

    private var pasteInput: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 10) {
            Text("radio_batch_paste_hint")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextEditor(text: $model.pastedText)
                .font(.system(size: 12, design: .monospaced))
                .frame(minHeight: 140)
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                .overlay(alignment: .topLeading) {
                    if model.pastedText.isEmpty {
                        Text(verbatim: "https://ice5.somafm.com/groovesalad-128")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 16)
                            .allowsHitTesting(false)
                    }
                }
                .onChange(of: model.pastedText) { _, newValue in
                    model.schedulePastedTextParse(newValue, existing: store.stations)
                }

            HStack(spacing: 12) {
                Button {
                    pasteFromClipboard()
                } label: {
                    Label("radio_batch_paste_from_clipboard", systemImage: "doc.on.clipboard")
                        .font(.subheadline)
                }
                .buttonStyle(.bordered)

                if !model.pastedText.isEmpty {
                    Button(role: .destructive) {
                        model.clearPastedText()
                    } label: {
                        Label("radio_batch_clear", systemImage: "xmark.circle")
                            .font(.subheadline)
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    // MARK: - 文件

    private var fileInput: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("radio_batch_file_hint")
                .font(.caption)
                .foregroundStyle(.secondary)

            Button {
                showFileImporter = true
            } label: {
                Label("radio_batch_pick_file", systemImage: "folder")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.bordered)
        }
    }

    private func handlePickedFile(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            model.errorMessage = error.localizedDescription
        case .success(let url):
            model.startLoadingFile(at: url, existing: store.stations)
        }
    }

    // MARK: - 清单链接

    private var urlInput: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 10) {
            Text("radio_batch_url_hint")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                TextField(
                    text: $model.playlistURLString,
                    prompt: Text(verbatim: "https://example.com/radio.m3u")
                ) {
                    Text("radio_batch_entry_url")
                }
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .submitLabel(.go)
                #endif
                .onSubmit { model.fetchPlaylist(existing: store.stations) }

                Button {
                    model.fetchPlaylist(existing: store.stations)
                } label: {
                    if model.isFetchingPlaylist {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("radio_batch_url_fetch")
                            .font(.subheadline.weight(.semibold))
                    }
                }
                .buttonStyle(.bordered)
                .disabled(model.isFetchingPlaylist || model.playlistURLString.trimmingCharacters(
                    in: .whitespacesAndNewlines
                ).isEmpty)
            }
        }
        .alert("insecure_http_warning_title", isPresented: Binding(
            get: { model.insecurePlaylistHost != nil },
            set: { if !$0 { model.insecurePlaylistHost = nil } }
        )) {
            Button("cancel", role: .cancel) { model.insecurePlaylistHost = nil }
            Button("insecure_http_continue", role: .destructive) {
                guard let host = model.insecurePlaylistHost else { return }
                SSLTrustStore.shared.allowInsecureHTTP(domain: host)
                model.insecurePlaylistHost = nil
                model.fetchPlaylist(existing: store.stations)
            }
        } message: {
            Text(String(
                format: String(localized: "insecure_http_warning_message %@"),
                model.insecurePlaylistHost ?? ""
            ))
        }
    }

    // MARK: - 订阅卡片

    private var subscriptionCard: some View {
        @Bindable var model = model
        return RadioSubscriptionOfferCard(
            existingSubscription: model.existingSubscription,
            entryCount: model.uniqueValidEntryCount,
            isOn: $model.subscribesToList,
            onManage: { model.showingManagedSubscription = true }
        )
        .padding(12)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(model.isSubscribing ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.07))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(
                            model.isSubscribing ? Color.accentColor.opacity(0.45) : Color.secondary.opacity(0.12),
                            lineWidth: 0.8
                        )
                }
        }
    }

    // MARK: - 结果表

    private var resultHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    statusPill(count: model.playableCount, key: "radio_batch_status_playable", tint: .green)
                    if model.duplicateCount > 0 {
                        statusPill(count: model.duplicateCount, key: "radio_batch_status_duplicate", tint: .orange)
                    }
                    if model.invalidCount > 0 {
                        statusPill(count: model.invalidCount, key: "radio_batch_status_invalid", tint: .red)
                    }
                }

                Spacer(minLength: 8)

                Button {
                    model.selectAllPlayable()
                } label: {
                    Text("radio_batch_select_playable")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .disabled(model.playableCount == 0)
            }

            importFolderPicker
        }
    }

    private var importFolderPicker: some View {
        @Bindable var model = model
        return HStack(spacing: 6) {
            Text("radio_batch_import_into")
                .font(.caption)
                .foregroundStyle(.secondary)

            Menu {
                let groups = model.manifestGroups
                if !groups.isEmpty {
                    Button {
                        model.destination = .manifestGroups
                    } label: {
                        Label(
                            String(
                                format: String(localized: "radio_batch_import_by_group_count %lld"),
                                groups.count
                            ),
                            systemImage: "square.grid.3x1.folder.badge.plus"
                        )
                    }
                    Divider()
                }
                Button("radio_folder_ungrouped", systemImage: "tray") {
                    model.destination = .ungrouped
                }
                if !store.folders.isEmpty {
                    Divider()
                    ForEach(store.folders) { folder in
                        Button(folder.name, systemImage: "folder") {
                            model.destination = .folder(folder.name)
                        }
                    }
                }
                Divider()
                Button("radio_folder_new", systemImage: "folder.badge.plus") {
                    model.folderNameDraft = ""
                    model.showFolderNamePrompt = true
                }
            } label: {
                Label(
                    model.destinationLabel(ungroupedLocalizationKey: "radio_folder_ungrouped"),
                    systemImage: model.destinationIcon
                )
                .font(.caption.weight(.semibold))
            }

            Spacer(minLength: 0)
        }
        .alert("radio_folder_new", isPresented: $model.showFolderNamePrompt) {
            TextField("radio_folder_name", text: $model.folderNameDraft)
            Button("cancel", role: .cancel) {}
            Button("save") {
                guard let name = store.createFolder(model.folderNameDraft) else { return }
                model.destination = .folder(name)
            }
        }
    }

    private func statusPill(count: Int, key: String.LocalizationValue, tint: Color) -> some View {
        Text("\(count) \(String(localized: key))")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private var candidateList: some View {
        let libraryKeys = model.isSubscribing
            ? Set(store.stations.compactMap { RadioImportParser.streamIdentityKey($0.streamURL) })
            : []
        return LazyVStack(spacing: 8) {
            ForEach(model.candidates) { candidate in
                candidateRow(candidate, libraryKeys: libraryKeys)
            }
        }
    }

    private func candidateRow(_ candidate: RadioImportCandidate, libraryKeys: Set<String>) -> some View {
        let isSelected = model.selection.contains(candidate.id)
        let selectable = model.isSelectable(candidate)
        let inLibrary = model.isSubscribing
            && candidate.status == .duplicate
            && RadioImportParser.streamIdentityKey(candidate.urlString).map { libraryKeys.contains($0) } == true

        return Button {
            model.toggle(candidate)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))

                RadioCandidateLogoView(urlString: candidate.logoURLString, size: 38)

                VStack(alignment: .leading, spacing: 3) {
                    Text(candidate.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(candidate.urlString)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let group = candidate.groupTitle {
                        Label(group, systemImage: "folder")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if let duplicateOfName = candidate.duplicateOfName {
                        Text(String(
                            format: String(localized: "radio_batch_duplicate_of %@"),
                            duplicateOfName
                        ))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)

                Text(inLibrary
                     ? String(localized: "radio_subscription_in_library")
                     : statusLabel(candidate.status))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(statusTint(candidate.status))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(statusTint(candidate.status).opacity(0.14), in: Capsule())
            }
            .padding(12)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.07))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(
                                isSelected ? Color.accentColor.opacity(0.45) : Color.secondary.opacity(0.12),
                                lineWidth: 0.8
                            )
                    }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!selectable)
        .opacity(selectable ? 1 : 0.55)
    }

    private func statusLabel(_ status: RadioImportCandidate.Status) -> String {
        switch status {
        case .playable: String(localized: "radio_batch_status_playable")
        case .duplicate: String(localized: "radio_batch_status_duplicate")
        case .invalid: String(localized: "radio_batch_status_invalid")
        }
    }

    private func statusTint(_ status: RadioImportCandidate.Status) -> Color {
        switch status {
        case .playable: .green
        case .duplicate: .orange
        case .invalid: .red
        }
    }

    // MARK: - 底部添加

    private var addBar: some View {
        VStack(spacing: 8) {
            Button {
                if model.isSubscribing {
                    subscribeSelected()
                } else {
                    addSelected()
                }
            } label: {
                Group {
                    if model.isAdding {
                        ProgressView()
                    } else {
                        Label(
                            model.addButtonTitle,
                            systemImage: model.isSubscribing ? "arrow.triangle.2.circlepath" : "plus.circle"
                        )
                        .font(.subheadline.weight(.semibold))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
            }
            .buttonStyle(.borderedProminent)
            .prominentLabelOnAccent()
            .clipShape(Capsule())
            .disabled(!model.canAdd || model.isAdding)

            Text("radio_batch_add_footer")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .background(.bar)
    }

    // MARK: - 动作

    private func pasteFromClipboard() {
        #if os(iOS)
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            model.errorMessage = String(localized: "radio_batch_clipboard_empty")
            return
        }
        #elseif os(macOS)
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            model.errorMessage = String(localized: "radio_batch_clipboard_empty")
            return
        }
        #else
        let text = ""
        #endif
        model.applyPastedClipboardText(text, existing: store.stations)
    }

    private func addSelected() {
        guard let added = model.commitSelection(store: store) else { return }
        dismiss()
        Task { await player.probeImportedRadioStations(added) }
        RadioLogoDiscoveryService.shared.discoverIfNeeded(for: added)
    }

    private func subscribeSelected() {
        guard let added = model.commitSubscription(store: store) else { return }
        dismiss()
        Task { await player.probeImportedRadioStations(added) }
    }
}
