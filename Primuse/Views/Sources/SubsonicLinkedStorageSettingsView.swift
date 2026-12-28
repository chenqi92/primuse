import SwiftUI
import PrimuseKit

/// Sheet for associating a Navidrome / Subsonic source with an SMB or WebDAV storage source
/// and configuring server-to-storage path prefix mapping for direct embedded tag writeback.
struct SubsonicLinkedStorageSettingsView: View {
    let subsonicSource: MusicSource

    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedStorageID: String = ""
    @State private var serverPrefix: String = "/music"
    @State private var storagePrefix: String = ""
    @State private var suppressCompanionScan: Bool = true
    @State private var sampleServerPath: String = "/music/Artist/Album/01 - Track.flac"

    private var eligibleStorageSources: [MusicSource] {
        sourcesStore.sources.filter {
            !$0.isDeleted && LinkedStoragePathMapper.supportedStorageTypes.contains($0.type)
        }
    }

    private var mappedPreview: String? {
        guard !selectedStorageID.isEmpty else { return nil }
        return LinkedStoragePathMapper.map(
            serverPath: sampleServerPath,
            serverPrefix: serverPrefix,
            storagePrefix: storagePrefix
        )
    }

    var body: some View {
        #if os(macOS)
        macBody
        #else
        iosBody
        #endif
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
                    Section("subsonic_linked_storage_mapping") {
                        TextField("subsonic_linked_storage_server_prefix", text: $serverPrefix)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("subsonic_linked_storage_target_prefix", text: $storagePrefix)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Toggle("subsonic_linked_storage_companion_only", isOn: $suppressCompanionScan)
                    }

                    Section("subsonic_linked_storage_preview") {
                        TextField("subsonic_linked_storage_sample_path", text: $sampleServerPath)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                        if let mappedPreview {
                            Text(verbatim: mappedPreview)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        } else {
                            Text("subsonic_linked_storage_preview_invalid")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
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
            .onAppear { loadInitial() }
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
                    TextField("subsonic_linked_storage_server_prefix", text: $serverPrefix)
                    TextField("subsonic_linked_storage_target_prefix", text: $storagePrefix)
                    Toggle("subsonic_linked_storage_companion_only", isOn: $suppressCompanionScan)
                    TextField("subsonic_linked_storage_sample_path", text: $sampleServerPath)
                        .font(.caption.monospaced())
                    if let mappedPreview {
                        Text(verbatim: mappedPreview)
                            .font(.caption.monospaced())
                            .foregroundStyle(PMColor.textMuted)
                    } else {
                        Text("subsonic_linked_storage_preview_invalid")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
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
        .frame(minWidth: 480, idealWidth: 540, minHeight: 340)
        .onAppear { loadInitial() }
    }
    #endif
}
