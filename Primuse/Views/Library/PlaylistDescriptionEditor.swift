import SwiftUI
import PrimuseKit

/// 歌单页「⋯」里编辑歌单简介的弹框:Mac 是表单弹框,iPhone / iPad 是带导航栏的页。
struct PlaylistDescriptionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    let playlist: Playlist
    @State private var text: String
    @State private var saving = false
    @State private var errorMessage: String?

    init(playlist: Playlist) {
        self.playlist = playlist
        _text = State(initialValue: playlist.descriptionText)
    }

    var body: some View {
        #if os(macOS)
        // Mac 弹框: 标题行写歌单名, 输入框是弹框那一种底, 取消 / 保存在底栏。
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $text)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
                .frame(maxHeight: .infinity)
                .background(PMColor.bgElev, in: .rect(cornerRadius: MacSheetMetrics.controlRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: MacSheetMetrics.controlRadius, style: .continuous)
                        .strokeBorder(PMColor.dividerStrong, lineWidth: 0.5)
                }
                .accessibilityLabel(Text("library_insight_editor_summary"))
            if let errorMessage {
                Text(errorMessage).foregroundStyle(PMColor.bad).font(.system(size: 11.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(MacSheetMetrics.horizontalPadding)
        .macFormSheet(
            title: Text("library_insight_editor_summary"),
            subtitle: Text(verbatim: playlist.name),
            systemImage: "text.alignleft"
        ) {
            Button("cancel") { dismiss() }
                .buttonStyle(.macSheet)
                .keyboardShortcut(.cancelAction)
                .disabled(saving)
            Button("save") { save() }
                .buttonStyle(.macSheetPrimary)
                .disabled(saving)
        }
        .interactiveDismissDisabled(saving)
        .frame(width: 520, height: 380)
        #else
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(playlist.name).font(.headline)
                TextEditor(text: $text)
                    .frame(minHeight: 180)
                    .accessibilityLabel(Text("library_insight_editor_summary"))
                if let errorMessage { Text(errorMessage).foregroundStyle(.red).font(.callout) }
            }
            .padding()
            .navigationTitle("library_insight_editor_summary")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("save") {
                        saving = true
                        errorMessage = nil
                        Task {
                            do {
                                try await PlaylistDescriptionService.save(text, playlist: playlist, library: library,
                                    sourcesStore: sourcesStore, sourceManager: sourceManager)
                                dismiss()
                            } catch {
                                errorMessage = SourceErrorPresentation.userFacingDescription(error)
                            }
                            saving = false
                        }
                    }.disabled(saving)
                }
            }
            .interactiveDismissDisabled(saving)
        }
        #endif
    }

    private func save() {
        saving = true
        errorMessage = nil
        Task {
            do {
                try await PlaylistDescriptionService.save(text, playlist: playlist, library: library,
                    sourcesStore: sourcesStore, sourceManager: sourceManager)
                dismiss()
            } catch {
                errorMessage = SourceErrorPresentation.userFacingDescription(error)
            }
            saving = false
        }
    }
}
