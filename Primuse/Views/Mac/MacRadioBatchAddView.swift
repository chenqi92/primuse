#if os(macOS)
import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PrimuseKit

/// macOS 批量添加电台。跟 `MacRadioStationEditorView` 同一套弹框骨架，
/// 解析、防抖、后台文件解码与入库由 `RadioBatchImportModel` 统一驱动。
struct MacRadioBatchAddView: View {
    var initialText = ""
    @State private var didReadInitialText = false
    @State private var model = RadioBatchImportModel()
    @Environment(RadioStationsStore.self) private var store
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            titleBar
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
            entryPicker
            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            ScrollView {
                VStack(alignment: .leading, spacing: PMSpace.m14) {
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
                .padding(.horizontal, PMSpace.l24)
                .padding(.vertical, PMSpace.l)
            }

            Rectangle().fill(PMColor.divider).frame(height: 0.5)
            footer
        }
        .frame(width: 620, height: 620)
        .background(PMColor.bg)
        .foregroundStyle(PMColor.text)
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
                .frame(minWidth: 480, idealWidth: 520, minHeight: 360, idealHeight: 420)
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

    // MARK: - Chrome

    private var titleBar: some View {
        HStack(spacing: PMSpace.m) {
            Text("radio_batch_add_title")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PMColor.text)
            Spacer()
        }
        .padding(.horizontal, PMSpace.m16)
        .padding(.vertical, PMSpace.m14)
    }

    private var footer: some View {
        HStack(spacing: PMSpace.s10) {
            Text("radio_batch_add_footer")
                .font(PMFont.caption)
                .foregroundStyle(PMColor.textFaint)

            Spacer()

            Button {
                dismiss()
            } label: {
                Text("cancel")
                    .font(PMFont.bodyM)
                    .foregroundStyle(PMColor.text)
                    .frame(height: 26)
                    .padding(.horizontal, 14)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .disabled(model.isAdding)

            Button {
                if model.isSubscribing {
                    subscribeSelected()
                } else {
                    addSelected()
                }
            } label: {
                Group {
                    if model.isAdding {
                        ProgressView().controlSize(.small)
                            .pmAppearFade(.control)
                    } else {
                        Text(model.addButtonTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .pmAppearFade(.control)
                    }
                }
                .frame(height: 26)
                .padding(.horizontal, 16)
                .background(
                    model.canAdd ? PMColor.brand : PMColor.textFaint.opacity(0.45),
                    in: .rect(cornerRadius: PMRadius.s)
                )
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canAdd || model.isAdding)
        }
        .padding(.horizontal, PMSpace.l24)
        .padding(.vertical, PMSpace.m)
    }

    // MARK: - Entry picker

    private var entryPicker: some View {
        HStack(spacing: PMSpace.s) {
            ForEach(RadioBatchImportEntry.allCases) { item in
                Button {
                    model.selectEntry(item)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.icon)
                            .font(.system(size: 11, weight: .medium))
                        Text(String(localized: item.titleKey))
                            .font(PMFont.bodyM)
                    }
                    .foregroundStyle(model.entry == item ? .white : PMColor.text)
                    .frame(height: 26)
                    .padding(.horizontal, 12)
                    .background(
                        model.entry == item ? PMColor.brand : PMColor.glassBtn,
                        in: .rect(cornerRadius: PMRadius.s)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: PMRadius.s, style: .continuous)
                            .strokeBorder(model.entry == item ? .clear : PMColor.cardBorder, lineWidth: 0.5)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, PMSpace.l24)
        .padding(.vertical, PMSpace.s10)
    }

    // MARK: - Inputs

    private var pasteInput: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: PMSpace.s) {
            Text("radio_batch_paste_hint")
                .font(PMFont.caption)
                .foregroundStyle(PMColor.textMuted)

            TextEditor(text: $model.pastedText)
                .font(PMFont.mono)
                .foregroundStyle(PMColor.text)
                .scrollContentBackground(.hidden)
                .frame(height: 120)
                .padding(PMSpace.s8)
                .background(PMColor.bgElev, in: .rect(cornerRadius: PMRadius.s))
                .overlay {
                    RoundedRectangle(cornerRadius: PMRadius.s, style: .continuous)
                        .strokeBorder(PMColor.dividerStrong, lineWidth: 0.5)
                }
                .onChange(of: model.pastedText) { _, newValue in
                    model.schedulePastedTextParse(newValue, existing: store.stations)
                }

            HStack(spacing: PMSpace.s) {
                secondaryButton("radio_batch_paste_from_clipboard", icon: "doc.on.clipboard") {
                    pasteFromClipboard()
                }
                if !model.pastedText.isEmpty {
                    Button {
                        model.clearPastedText()
                    } label: {
                        Text("radio_batch_clear")
                            .font(PMFont.bodyM)
                            .foregroundStyle(PMColor.bad)
                            .frame(height: 24)
                            .padding(.horizontal, 10)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var fileInput: some View {
        VStack(alignment: .leading, spacing: PMSpace.s10) {
            Text("radio_batch_file_hint")
                .font(PMFont.caption)
                .foregroundStyle(PMColor.textMuted)

            secondaryButton("radio_batch_pick_file", icon: "folder") {
                pickFile()
            }
        }
    }

    private var urlInput: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: PMSpace.s10) {
            Text("radio_batch_url_hint")
                .font(PMFont.caption)
                .foregroundStyle(PMColor.textMuted)

            HStack(spacing: PMSpace.s) {
                TextField(
                    text: $model.playlistURLString,
                    prompt: Text(verbatim: "https://example.com/radio.m3u")
                ) {
                    Text("radio_batch_entry_url")
                }
                .textFieldStyle(.plain)
                .font(PMFont.mono)
                .foregroundStyle(PMColor.text)
                .padding(.horizontal, PMSpace.s10)
                .frame(height: 28)
                .background(PMColor.bgElev, in: .rect(cornerRadius: PMRadius.s))
                .overlay {
                    RoundedRectangle(cornerRadius: PMRadius.s, style: .continuous)
                        .strokeBorder(PMColor.dividerStrong, lineWidth: 0.5)
                }
                .onSubmit { model.fetchPlaylist(existing: store.stations) }

                Button {
                    model.fetchPlaylist(existing: store.stations)
                } label: {
                    Group {
                        if model.isFetchingPlaylist {
                            ProgressView().controlSize(.small)
                                .pmAppearFade(.control)
                        } else {
                            Text("radio_batch_url_fetch")
                                .font(PMFont.bodyM)
                                .foregroundStyle(PMColor.text)
                                .pmAppearFade(.control)
                        }
                    }
                    .frame(height: 28)
                    .padding(.horizontal, 12)
                    .background(PMColor.glassBtn, in: .rect(cornerRadius: PMRadius.s))
                    .overlay {
                        RoundedRectangle(cornerRadius: PMRadius.s, style: .continuous)
                            .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
                    }
                }
                .buttonStyle(.plain)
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

    private var subscriptionCard: some View {
        @Bindable var model = model
        return RadioSubscriptionOfferCard(
            existingSubscription: model.existingSubscription,
            entryCount: model.uniqueValidEntryCount,
            isOn: $model.subscribesToList,
            onManage: { model.showingManagedSubscription = true }
        )
        .toggleStyle(.switch)
        .padding(.horizontal, PMSpace.s10)
        .padding(.vertical, PMSpace.s10)
        .background(
            model.isSubscribing ? PMColor.brand.opacity(0.10) : PMColor.card,
            in: .rect(cornerRadius: PMRadius.m)
        )
        .overlay {
            RoundedRectangle(cornerRadius: PMRadius.m, style: .continuous)
                .strokeBorder(
                    model.isSubscribing ? PMColor.brand.opacity(0.45) : PMColor.cardBorder,
                    lineWidth: 0.5
                )
        }
    }

    private func secondaryButton(
        _ titleKey: String.LocalizationValue,
        icon: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 11, weight: .medium))
                Text(String(localized: titleKey)).font(PMFont.bodyM)
            }
            .foregroundStyle(PMColor.text)
            .frame(height: 26)
            .padding(.horizontal, 12)
            .background(PMColor.glassBtn, in: .rect(cornerRadius: PMRadius.s))
            .overlay {
                RoundedRectangle(cornerRadius: PMRadius.s, style: .continuous)
                    .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Results

    private var resultHeader: some View {
        HStack(spacing: PMSpace.s) {
            statusPill(model.playableCount, "radio_batch_status_playable", PMColor.ok)
            if model.duplicateCount > 0 {
                statusPill(model.duplicateCount, "radio_batch_status_duplicate", PMColor.warn)
            }
            if model.invalidCount > 0 {
                statusPill(model.invalidCount, "radio_batch_status_invalid", PMColor.bad)
            }

            Spacer()

            importFolderPicker

            Button {
                model.selectAllPlayable()
            } label: {
                Text("radio_batch_select_playable")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PMColor.brand)
            }
            .buttonStyle(.plain)
            .disabled(model.playableCount == 0)
        }
    }

    private var importFolderPicker: some View {
        @Bindable var model = model
        return Menu {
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
            Button("radio_folder_ungrouped", systemImage: "tray") { model.destination = .ungrouped }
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
            HStack(spacing: 5) {
                Image(systemName: model.destinationIcon)
                    .font(.system(size: 10.5))
                Text(model.destinationLabel(ungroupedLocalizationKey: "radio_batch_import_into"))
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(PMColor.text)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(PMColor.glassBtn, in: .rect(cornerRadius: PMRadius.s))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .alert("radio_folder_new", isPresented: $model.showFolderNamePrompt) {
            TextField("radio_folder_name", text: $model.folderNameDraft)
            Button("cancel", role: .cancel) {}
            Button("save") {
                guard let name = store.createFolder(model.folderNameDraft) else { return }
                model.destination = .folder(name)
            }
        }
    }

    private func statusPill(_ count: Int, _ key: String.LocalizationValue, _ tint: Color) -> some View {
        Text(verbatim: "\(count) \(String(localized: key))")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.16), in: .rect(cornerRadius: PMRadius.xs))
    }

    private var candidateList: some View {
        let libraryKeys = model.isSubscribing
            ? Set(store.stations.compactMap { RadioImportParser.streamIdentityKey($0.streamURL) })
            : []
        return LazyVStack(spacing: PMSpace.xs) {
            ForEach(model.candidates) { candidate in
                candidateRow(candidate, libraryKeys: libraryKeys)
            }
        }
    }

    private func candidateRow(_ candidate: RadioImportCandidate, libraryKeys: Set<String>) -> some View {
        let isSelected = model.selection.contains(candidate.id)
        let disabled = !model.isSelectable(candidate)
        let inLibrary = model.isSubscribing
            && candidate.status == .duplicate
            && RadioImportParser.streamIdentityKey(candidate.urlString).map { libraryKeys.contains($0) } == true

        return Button {
            model.toggle(candidate)
        } label: {
            HStack(spacing: PMSpace.s10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(isSelected ? PMColor.brand : PMColor.textFaint)

                RadioCandidateLogoView(urlString: candidate.logoURLString, size: 34)

                VStack(alignment: .leading, spacing: 2) {
                    Text(candidate.name)
                        .font(PMFont.bodyS)
                        .foregroundStyle(PMColor.text)
                        .lineLimit(1)
                    Text(candidate.urlString)
                        .font(PMFont.monoXS)
                        .foregroundStyle(PMColor.textFaint)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let group = candidate.groupTitle {
                        Label(group, systemImage: "folder")
                            .font(PMFont.captionS)
                            .foregroundStyle(PMColor.textMuted)
                            .lineLimit(1)
                    }
                    if let duplicateOfName = candidate.duplicateOfName {
                        Text(String(
                            format: String(localized: "radio_batch_duplicate_of %@"),
                            duplicateOfName
                        ))
                        .font(PMFont.captionS)
                        .foregroundStyle(PMColor.warn)
                        .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                Text(inLibrary
                     ? String(localized: "radio_subscription_in_library")
                     : String(localized: statusKey(candidate.status)))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(statusTint(candidate.status))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        statusTint(candidate.status).opacity(0.16),
                        in: .rect(cornerRadius: PMRadius.xs)
                    )
            }
            .padding(.horizontal, PMSpace.s10)
            .padding(.vertical, PMSpace.s8)
            .background(
                isSelected ? PMColor.brand.opacity(0.10) : PMColor.card,
                in: .rect(cornerRadius: PMRadius.m)
            )
            .overlay {
                RoundedRectangle(cornerRadius: PMRadius.m, style: .continuous)
                    .strokeBorder(
                        isSelected ? PMColor.brand.opacity(0.45) : PMColor.cardBorder,
                        lineWidth: 0.5
                    )
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
    }

    private func statusKey(_ status: RadioImportCandidate.Status) -> String.LocalizationValue {
        switch status {
        case .playable: "radio_batch_status_playable"
        case .duplicate: "radio_batch_status_duplicate"
        case .invalid: "radio_batch_status_invalid"
        }
    }

    private func statusTint(_ status: RadioImportCandidate.Status) -> Color {
        switch status {
        case .playable: PMColor.ok
        case .duplicate: PMColor.warn
        case .invalid: PMColor.bad
        }
    }

    // MARK: - Actions

    private func pasteFromClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            model.errorMessage = String(localized: "radio_batch_clipboard_empty")
            return
        }
        model.applyPastedClipboardText(text, existing: store.stations)
    }

    private func pickFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = RadioBatchImportModel.allowedFileContentTypes
        Task { @MainActor in
            let response: NSApplication.ModalResponse
            if let host = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: \.isVisible) {
                response = await panel.beginSheetModal(for: host)
            } else {
                response = await panel.begin()
            }
            guard response == .OK, let url = panel.url else { return }
            model.startLoadingFile(at: url, existing: store.stations)
        }
    }

    private func subscribeSelected() {
        guard let added = model.commitSubscription(store: store) else { return }
        dismiss()
        Task { await player.probeImportedRadioStations(added) }
    }

    private func addSelected() {
        guard let added = model.commitSelection(store: store) else { return }
        dismiss()
        RadioLogoDiscoveryService.shared.discoverIfNeeded(for: added)
        Task { await player.probeImportedRadioStations(added) }
    }
}
#endif
