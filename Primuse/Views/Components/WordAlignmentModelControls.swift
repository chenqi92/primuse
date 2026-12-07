import SwiftUI

/// Inline settings row for downloading or removing the Apple-hosted
/// `LyricsAlignmentModel` Background Assets pack (26.4+).
struct WordAlignmentModelSettingsRow: View {
    let isSimulationEnabled: Bool
    private var service: WordLyricsAlignmentService { .shared }
    @State private var showsRemovalConfirmation = false

    private var shouldShow: Bool {
        guard LyricsAlignmentModel.isSystemSupported else { return false }
        return isSimulationEnabled || service.modelState != .notDownloaded
    }

    var body: some View {
        if shouldShow {
            LabeledContent {
                control
            } label: {
                Text("word_alignment_model_title")
                // 下载失败时写明原因(开发构建、系统一直没开始下、长时间没进展……),旁边是重新下载。
                if service.modelState == .failed, let reason = service.modelFailureReason {
                    Text(verbatim: reason)
                }
            }
            .accessibilityIdentifier("wordAlignmentModelRow")
            .task { await service.refreshAvailability() }
            .confirmationDialog(
                "word_alignment_model_remove_confirm",
                isPresented: $showsRemovalConfirmation,
                titleVisibility: .visible
            ) {
                Button("lyrics_translation_local_remove", role: .destructive) {
                    Task { await service.removeModel() }
                }
                Button("cancel", role: .cancel) {}
            }
        }
    }

    @ViewBuilder
    private var control: some View {
        switch service.modelState {
        case .notDownloaded:
            Button {
                service.downloadModel()
            } label: {
                Text(String(
                    format: String(localized: "lyrics_translation_local_download_size_format"),
                    LyricsAlignmentModel.formattedDownloadSize
                ))
            }
            .buttonStyle(.borderless)
        case .downloading(let fraction):
            HStack(spacing: 8) {
                // 系统还没报进度时转圈,不画一条一直空着的进度条。
                if fraction > 0 {
                    ProgressView(value: fraction)
                        .frame(maxWidth: 110)
                } else {
                    ProgressView()
                }
                Button {
                    service.cancelDownload()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("cancel"))
            }
        case .failed:
            Button("lyrics_translation_local_retry") {
                service.downloadModel()
            }
            .buttonStyle(.borderless)
        case .ready:
            HStack(spacing: 10) {
                Text("lyrics_translation_local_ready")
                    .foregroundStyle(.secondary)
                Button("lyrics_translation_local_remove", role: .destructive) {
                    showsRemovalConfirmation = true
                }
                .buttonStyle(.borderless)
            }
        case .unsupportedSystem:
            EmptyView()
        }
    }
}
