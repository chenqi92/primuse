import SwiftUI
import PrimuseKit

extension PlaylistRenameButton {
    static func title(for playlist: Playlist, sourcesStore: SourcesStore) -> String? {
        if MusicLibrary.allowsRename(playlist) { return String(localized: "playlist_rename") }
        return SongloftPlaylistTarget.find(playlist.id, in: sourcesStore) == nil ? nil : String(localized: "edit")
    }
}

extension View {
    func songloftPlaylistEditor(_ selected: Binding<Playlist?>) -> some View {
        sheet(item: Binding<Playlist?>(
            get: { selected.wrappedValue.flatMap { ServerPlaylistIdentity.isMirrorPlaylist($0.id) ? $0 : nil } },
            set: { selected.wrappedValue = $0 }
        )) { playlist in
            SongloftPlaylistEditor(playlist: playlist)
        }
    }
}

private struct SongloftPlaylistEditor: View {
    let playlist: Playlist
    @Environment(\.dismiss) private var dismiss
    @Environment(MusicLibrary.self) private var library
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(SourceManager.self) private var sourceManager
    @Environment(ScanService.self) private var scanService: ScanService?
    @State private var target: SongloftPlaylistTarget?
    @State private var editing: SongloftPlaylistEdit?
    @State private var name = ""
    @State private var audiobook = false
    @State private var saving = false
    @State private var failure: String?

    var body: some View {
        #if os(macOS)
        fields
            .padding(MacSheetMetrics.horizontalPadding)
            .macFormSheet(title: Text("edit"), subtitle: Text(verbatim: playlist.name), systemImage: "pencil") {
                Button("cancel") { dismiss() }
                    .buttonStyle(.macSheet)
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button("save", action: save).buttonStyle(.macSheetPrimary).disabled(!canSave)
            }
            .interactiveDismissDisabled(saving)
            .frame(width: 460, height: 284)
        #else
        NavigationStack {
            Form { fields }
                .navigationTitle("edit")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("cancel") { dismiss() }.disabled(saving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("save", action: save).disabled(!canSave)
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(saving)
        #endif
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let editing {
                TextField("playlist_name", text: $name)
                    .accessibilityLabel(Text("playlist_name"))
                    .accessibilityIdentifier("songloft.playlist.name")
                if editing.canMarkAudiobook {
                    Toggle("home_section_audiobooks", isOn: $audiobook)
                        .accessibilityIdentifier("songloft.playlist.audiobook")
                }
            } else if failure == nil {
                ProgressView()
            }
            if let failure { Text(verbatim: failure).font(.callout).foregroundStyle(.red) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(saving)
        .task(id: playlist.id) { await load() }
    }

    private var canSave: Bool {
        guard let editing, !saving else { return false }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !title.isEmpty && (title != editing.playlist.name || audiobook != editing.playlist.isAudiobook)
    }

    private func load() async {
        guard editing == nil else { return }
        do {
            guard let target = SongloftPlaylistTarget.find(playlist.id, in: sourcesStore) else {
                throw ServerPlaylistAppendError.readOnly
            }
            let connector = try await target.connector(in: sourceManager)
            let value = try await connector.editableSongloftPlaylist(id: target.id)
            try await target.check(in: sourceManager)
            self.target = target
            editing = value
            name = value.playlist.name
            audiobook = value.playlist.isAudiobook
        } catch {
            failure = SourceErrorPresentation.userFacingDescription(error)
        }
    }

    private func save() {
        guard canSave, let target, let editing else { return }
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do {
                let connector = try await target.connector(in: sourceManager)
                let updated = try await connector.updateSongloftPlaylist(editing: editing, name: name, audiobook: audiobook)
                try await target.check(in: sourceManager)
                ServerPlaylistMirror.applyAppended(updated, source: target.source, library: library)
                if audiobook || editing.playlist.isAudiobook {
                    scanService?.scanSource(
                        target.source, sourceManager: sourceManager, library: library,
                        sourceStore: sourcesStore, requestsContinuedProcessing: false
                    )
                }
                dismiss()
            } catch {
                failure = SourceErrorPresentation.userFacingDescription(error)
            }
        }
    }
}

@MainActor
private extension SongloftPlaylistTarget {
    func check(in manager: SourceManager) async throws {
        try Task.checkCancellation()
        guard await manager.sourceScopeIsCurrent(sourceID: source.id, expectedScope: scope) else { throw CancellationError() }
    }

    func connector(in manager: SourceManager) async throws -> any SongloftPlaylistEditingConnector {
        try await check(in: manager)
        guard let connector = manager.connector(for: source) as? any SongloftPlaylistEditingConnector else {
            throw ServerPlaylistAppendError.readOnly
        }
        return connector
    }
}
