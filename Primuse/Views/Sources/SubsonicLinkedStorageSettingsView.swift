import SwiftUI
import PrimuseKit

/// Sheet for associating a Navidrome / Subsonic source with an SMB or WebDAV storage source
/// and matching the server's music folder to the same folder there, for direct embedded tag writeback.
///
/// 拿曲库里的一首真实歌曲举例,并到存储源上看换算出来的文件在不在:填反了、多写少写一层文件夹,在这一页就看得出来,
/// 不用等改了标签才发现只存在了 Primuse(#649)。
struct SubsonicLinkedStorageSettingsView: View {
    let subsonicSource: MusicSource

    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(SourceManager.self) private var sourceManager
    @Environment(MusicLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss

    @State private var selectedStorageID: String = ""
    @State private var serverPrefix: String = ""
    @State private var storagePrefix: String = ""
    @State private var suppressCompanionScan: Bool = true
    @State private var sampleServerPath: String = ""
    @State private var loadsSample = true
    @State private var fileCheck: LinkedStorageFileCheck?

    private var eligibleStorageSources: [MusicSource] {
        sourcesStore.sources.filter {
            !$0.isDeleted && LinkedStoragePathMapper.supportedStorageTypes.contains($0.type)
        }
    }

    private var mappedPreview: String? {
        guard !selectedStorageID.isEmpty, !sampleServerPath.isEmpty else { return nil }
        return LinkedStoragePathMapper.map(
            serverPath: sampleServerPath,
            serverPrefix: serverPrefix,
            storagePrefix: storagePrefix
        )
    }

    private var selectedStorage: MusicSource? {
        eligibleStorageSources.first { $0.id == selectedStorageID }
    }

    private struct CheckKey: Equatable {
        let storageID: String
        let path: String?
    }

    var body: some View {
        Group {
            #if os(macOS)
            macBody
            #else
            iosBody
            #endif
        }
        .onAppear { loadInitial() }
        .task { await loadSample() }
        .task(id: CheckKey(storageID: selectedStorageID, path: mappedPreview)) { await checkSampleFile() }
    }

    /// 没配过时先拿路径的第一段当服务器上的文件夹,多数人不用改;对不对由下面的核对说话。
    private func loadSample() async {
        let path = await sourceManager.linkedStorageSamplePath(for: subsonicSource, in: library)
        guard !Task.isCancelled else { return }
        loadsSample = false
        guard let path, sampleServerPath.isEmpty else { return }
        sampleServerPath = path
        let folders = path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").dropLast()
        guard SubsonicLinkedStorageStore.config(for: subsonicSource.id) == nil else { return }
        if serverPrefix.isEmpty, path.hasPrefix("/"), let first = folders.first { serverPrefix = "/" + first }
    }

    /// 停下输入再查,不为每个字母连一次。
    private func checkSampleFile() async {
        fileCheck = nil
        guard let path = mappedPreview, let storage = selectedStorage else { return }
        try? await Task.sleep(for: .milliseconds(600))
        guard !Task.isCancelled else { return }
        let result = await sourceManager.checkLinkedStorageFile(path, on: storage)
        guard !Task.isCancelled else { return }
        fileCheck = result
    }

    /// 换算出来的路径,和在不在那里。
    @ViewBuilder
    private var checkRows: some View {
        if sampleServerPath.isEmpty {
            if loadsSample {
                ProgressView().controlSize(.small)
            } else {
                notice("subsonic_linked_storage_no_real_path")
            }
        } else if let mappedPreview, let selectedStorage {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: String(
                    format: String(localized: "subsonic_linked_storage_result_path_format"), selectedStorage.name
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                Text(verbatim: mappedPreview)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
            switch fileCheck {
            case nil:
                ProgressView().controlSize(.small)
            case .found:
                Label("subsonic_linked_storage_check_found", systemImage: "checkmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(.green)
            case .missing:
                notice("subsonic_linked_storage_check_missing")
            case .unavailable(let reason):
                Label {
                    Text(verbatim: reason)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.footnote)
                .foregroundStyle(.orange)
            }
        } else {
            notice("subsonic_linked_storage_preview_invalid")
        }
    }

    private func notice(_ key: LocalizedStringKey) -> some View {
        Label(key, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func loadInitial() {
        if let existing = SubsonicLinkedStorageStore.config(for: subsonicSource.id) {
            selectedStorageID = existing.storageSourceID
            serverPrefix = existing.serverPrefix
            storagePrefix = existing.storagePrefix
            if let linked = sourcesStore.source(id: existing.storageSourceID) {
                suppressCompanionScan = !linked.isEnabled
            }
        }
    }

    private func save() {
        if selectedStorageID.isEmpty {
            SubsonicLinkedStorageStore.save(nil, for: subsonicSource.id)
        } else {
            let config = SubsonicLinkedStorageConfig(
                subsonicSourceID: subsonicSource.id,
                storageSourceID: selectedStorageID,
                serverPrefix: serverPrefix.trimmingCharacters(in: .whitespacesAndNewlines),
                storagePrefix: storagePrefix.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            SubsonicLinkedStorageStore.save(config, for: subsonicSource.id)
            SubsonicLinkedStorageStore.applyCompanionScanSuppression(
                storageSourceID: selectedStorageID,
                suppressScan: suppressCompanionScan,
                sourcesStore: sourcesStore
            )
        }
        dismiss()
    }

    #if !os(macOS)
    private var iosBody: some View {
        NavigationStack {
            Form {
                Section("subsonic_linked_storage_source") {
                    if eligibleStorageSources.isEmpty {
                        Text("subsonic_linked_storage_empty")
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("subsonic_linked_storage_source", selection: $selectedStorageID) {
                            Text("folder_pick_none").tag("")
                            ForEach(eligibleStorageSources) { source in
                                Text(verbatim: "\(source.name) (\(source.type.rawValue.uppercased()))")
                                    .tag(source.id)
                            }
                        }
                    }
                }

                if !selectedStorageID.isEmpty {
                    Section {
                        labeledField("subsonic_linked_storage_server_prefix", example: "/music", text: $serverPrefix)
                        labeledField("subsonic_linked_storage_target_prefix", example: "/Library", text: $storagePrefix)
                    } header: {
                        Text("subsonic_linked_storage_mapping")
                    } footer: {
                        Text("subsonic_linked_storage_mapping_help")
                    }

                    Section("subsonic_linked_storage_preview") {
                        labeledField(
                            "subsonic_linked_storage_sample_path", example: "/music/Album/01.flac", text: $sampleServerPath
                        )
                        .font(.caption.monospaced())
                        checkRows
                    }

                    Section {
                        Toggle("subsonic_linked_storage_companion_only", isOn: $suppressCompanionScan)
                    }
                }
            }
            .navigationTitle("subsonic_linked_storage_title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("save") { save() }
                }
            }
        }
    }

    /// 名字一直写在输入框上面:填了内容也看得出这一格是什么。
    private func labeledField(_ title: LocalizedStringKey, example: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(title, text: text, prompt: Text(verbatim: example), axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
        }
    }
    #endif

    #if os(macOS)
    private var macBody: some View {
        VStack(spacing: 0) {
            MacSheetHeader(
                Text("subsonic_linked_storage_title"),
                systemImage: "externaldrive.connected.to.line.below",
                onClose: { dismiss() }
            )
            Form {
                if eligibleStorageSources.isEmpty {
                    Text("subsonic_linked_storage_empty")
                        .foregroundStyle(PMColor.textMuted)
                } else {
                    Picker("subsonic_linked_storage_source", selection: $selectedStorageID) {
                        Text("folder_pick_none").tag("")
                        ForEach(eligibleStorageSources) { source in
                            Text(verbatim: "\(source.name) (\(source.type.rawValue.uppercased()))")
                                .tag(source.id)
                        }
                    }
                }
                if !selectedStorageID.isEmpty {
                    Section {
                        TextField("subsonic_linked_storage_server_prefix", text: $serverPrefix, prompt: Text(verbatim: "/music"))
                        TextField("subsonic_linked_storage_target_prefix", text: $storagePrefix, prompt: Text(verbatim: "/Library"))
                    } header: {
                        Text("subsonic_linked_storage_mapping")
                    } footer: {
                        Text("subsonic_linked_storage_mapping_help")
                    }
                    Section("subsonic_linked_storage_preview") {
                        TextField("subsonic_linked_storage_sample_path", text: $sampleServerPath, axis: .vertical)
                            .font(.caption.monospaced())
                        checkRows
                    }
                    Toggle("subsonic_linked_storage_companion_only", isOn: $suppressCompanionScan)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("cancel") { dismiss() }.buttonStyle(.macSheet)
                Button("save") { save() }.buttonStyle(.macSheetPrimary)
            }
            .padding(16)
        }
        .frame(minWidth: 480, idealWidth: 540, minHeight: 480)
    }
    #endif
}
