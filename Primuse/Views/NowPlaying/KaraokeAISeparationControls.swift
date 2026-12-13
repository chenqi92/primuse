import PrimuseKit
import SwiftUI

/// Stage AI separation row and overflow menu controls (iOS & macOS),
/// including automatic cloud asset-pack update detection and one-tap manual model update.
struct KaraokeAISeparationRow: View {
    @Bindable var session: KaraokeSession

    var body: some View {
        if session.separation.modelState != .unsupportedSystem {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("karaoke_ai_title", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .labelStyle(.titleAndIcon)
                    if session.aiSeparationEnabled {
                        status
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.75))
                    } else if session.separation.modelState == .notDownloaded
                                || session.separation.modelState == .failed {
                        Text(String(
                            format: String(localized: "karaoke_ai_download_on_enable_format"),
                            ByteCountFormatter.string(fromByteCount: KaraokeVocalModel.approximateDownloadBytes, countStyle: .file)
                        ))
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.6))
                    }
                    if showsCPUFallbackNote {
                        Text("karaoke_ai_cpu_fallback")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.6))
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                if session.separation.modelState == .ready && session.separation.hasModelUpdate {
                    Button("karaoke_ai_update_model") {
                        session.separation.updateModel()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else if let retry = retryAction {
                    Button("karaoke_ai_retry", action: retry)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                Toggle("karaoke_ai_title", isOn: $session.aiSeparationEnabled)
                    .labelsHidden()
            }
            .foregroundStyle(.white)
            .task {
                _ = await session.separation.checkForModelUpdate()
            }
        }
    }

    private var showsCPUFallbackNote: Bool {
        guard session.separation.runsModelOnCPU else { return false }
        guard session.aiSeparationEnabled else { return true }
        guard session.separation.modelState == .ready else { return false }
        switch session.currentSeparationState {
        case .preparing, .separating, .idle, nil: return true
        case .ready, .unsupported, .failed: return false
        }
    }

    private var retryAction: (() -> Void)? {
        guard session.aiSeparationEnabled else { return nil }
        switch session.separation.modelState {
        case .failed:
            return { session.separation.downloadModel() }
        case .ready where session.currentSeparationState == .failed:
            return session.retrySeparation
        default:
            return nil
        }
    }

    @ViewBuilder
    private var status: some View {
        switch session.separation.modelState {
        case .unsupportedSystem:
            EmptyView()
        case .notDownloaded:
            Text("karaoke_ai_preparing")
        case .downloading(let fraction):
            progress(String(localized: "karaoke_ai_downloading"), fraction)
        case .failed:
            reasonText(session.separation.modelFailureReason
                ?? String(localized: "karaoke_ai_model_failed"))
        case .ready:
            songStatus
        }
    }

    @ViewBuilder
    private var songStatus: some View {
        switch session.currentSeparationState {
        case .separating(let fraction):
            progress(separatingTitle, fraction)
        case .ready where session.isStemLocked:
            Label("karaoke_ai_active", systemImage: "checkmark.circle.fill")
        case .ready:
            Text("karaoke_ai_aligning")
        case .unsupported:
            reasonText(String(localized: "karaoke_ai_unsupported_song"))
        case .failed:
            reasonText(session.currentSeparationFailureReason.map {
                String(format: String(localized: "karaoke_ai_failed_format"), $0)
            } ?? String(localized: "karaoke_ai_failed"))
        case .preparing:
            HStack(spacing: 6) {
                ProgressView().tint(.white)
                Text(isCooling ? "karaoke_ai_cooling" : "karaoke_ai_preparing")
            }
        case .idle, nil:
            Text("karaoke_ai_preparing")
        }
    }

    private func reasonText(_ text: String) -> some View {
        Text(text)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var isCooling: Bool {
        session.songID.map { session.separation.coolingSongIDs.contains($0) } ?? false
    }

    private var separatingTitle: String {
        if isCooling { return String(localized: "karaoke_ai_cooling") }
        return session.separation.runsModelOnCPU
            ? String(localized: "karaoke_ai_separating_slow")
            : String(localized: "karaoke_ai_separating")
    }

    private func progress(_ title: String, _ fraction: Double) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .lineLimit(1)
            ProgressView(value: fraction)
                .frame(width: 90)
                .tint(.white)
            Text(fraction, format: .percent.precision(.fractionLength(0)))
                .monospacedDigit()
        }
    }
}

/// Stage options, and housekeeping for the AI model and its cache.
struct KaraokeStageMenu: View {
    @Bindable var session: KaraokeSession
    let onHandOffToSingAlong: () -> Void
    let onExportStem: (KaraokeStemExportPolicy.Part, KaraokeStemExportPolicy.Format) -> Void
    @State private var cacheSize: Int64 = 0

    private var offersSingAlongHandoff: Bool {
        KaraokeSingAlongPolicy.offersStageHandoff(
            availability: KaraokeSingAlong.availability(of: session.player),
            model: KaraokeSingAlong.shared.modelStatus,
            isPlayingInstrumental: session.isPlayingInstrumental
        )
    }

    var body: some View {
        Menu {
            if offersSingAlongHandoff {
                Button(action: onHandOffToSingAlong) {
                    Label {
                        Text("karaoke_sing_along_handoff")
                        Text("karaoke_sing_along_handoff_detail")
                    } icon: {
                        Image(systemName: KaraokeSingAlongText.symbol)
                    }
                }
                .accessibilityLabel(Text("karaoke_sing_along_handoff"))
                .accessibilityHint(Text("karaoke_sing_along_handoff_detail"))
                Divider()
            }
            Toggle(isOn: $session.vocalAssistEnabled) {
                Text("karaoke_vocal_assist")
                Text("karaoke_vocal_assist_detail")
            }
            stemExport
            if session.separation.modelState != .unsupportedSystem {
                Divider()
                aiHousekeeping
            }
        } label: {
            ImmersiveGlassActionLabel(symbol: "ellipsis", diameter: 40)
        }
        #if os(macOS)
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        #endif
        .accessibilityLabel(Text("more"))
        .onAppear { cacheSize = session.separation.cacheSizeBytes() }
    }

    @ViewBuilder
    private var stemExport: some View {
        switch session.currentSeparationState {
        case .ready:
            Divider()
            Menu {
                ForEach(KaraokeStemExportPolicy.Part.allCases) { part in
                    ForEach(KaraokeStemExportPolicy.Format.allCases) { format in
                        Button {
                            onExportStem(part, format)
                        } label: {
                            Text(verbatim: "\(KaraokeStemExporter.label(for: part)) · \(KaraokeStemExporter.title(for: format))")
                        }
                    }
                }
            } label: {
                Label("karaoke_export_menu", systemImage: "square.and.arrow.up")
            }
        case .preparing, .separating:
            Divider()
            Button {} label: {
                Label("karaoke_export_waiting", systemImage: "square.and.arrow.up")
            }
            .disabled(true)
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var aiHousekeeping: some View {
        if session.separation.modelState == .ready {
            if session.separation.hasModelUpdate {
                Button {
                    session.separation.updateModel()
                } label: {
                    Label("karaoke_ai_update_model", systemImage: "arrow.triangle.2.circlepath")
                }
            } else {
                Button {
                    session.separation.checkAndApplyModelUpdate()
                } label: {
                    Label("karaoke_ai_check_update", systemImage: "arrow.clockwise")
                }
                .disabled(session.separation.isCheckingModelUpdate)
            }
        }
        Button(role: .destructive) {
            session.separation.clearCache()
            cacheSize = 0
        } label: {
            Label(
                String(
                    format: String(localized: "karaoke_ai_clear_cache_format"),
                    ByteCountFormatter.string(fromByteCount: cacheSize, countStyle: .file)
                ),
                systemImage: "trash"
            )
        }
        if session.separation.modelState == .ready {
            Button(role: .destructive) {
                Task {
                    await session.separation.removeModel()
                    session.aiSeparationEnabled = false
                }
            } label: {
                Label("karaoke_ai_remove_model", systemImage: "xmark.bin")
            }
        }
    }
}
