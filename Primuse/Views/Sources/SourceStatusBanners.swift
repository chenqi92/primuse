import SwiftUI
import PrimuseKit

// MARK: - 状态横幅

/// 详情页顶上那几条:连不上、扫描出错、要确认的移除、扫描进度、扫描停在半路、读取标签。
/// 只订阅这个源自己的扫描状态,不让整页跟着进度重画。
struct SourceStatusBanners: View {
    let source: MusicSource
    let onDiagnose: () -> Void
    let onScan: () -> Void
    let onOpenMetadata: () -> Void
    var onReauthorize: (() -> Void)? = nil

    @Environment(SourceManager.self) private var sourceManager

    /// 每条各占列表里的一行;没有要说的就一行都不占。
    var body: some View {
        if sourceManager.isSourceManuallyOffline(source) {
            SourceOfflineModeNotice(source: source)
        } else if sourceManager.unreachablePlaybackSourceIDs.contains(source.id) {
            SourceUnreachableNotice(source: source)
        }
        if source.type == .googleDrive,
           GoogleDrivePickerPolicy.showsLegacyAccessReminder(
               storedMode: source.googleDriveAccessMode,
               configuredRoots: source.scannedDirectories
           ) {
            GoogleDriveAccessChangeNotice()
        }
        SourceRereadBanner(sourceID: source.id)
        SourceScanStateReader(sourceID: source.id) { scanning in
            SourceScanBanner(
                scanning: scanning,
                sourceID: source.id,
                onDiagnose: onDiagnose,
                onScan: onScan,
                onOpenMetadata: onOpenMetadata,
                onReauthorize: onReauthorize
            )
        }
    }
}

/// Google Drive 已选文件:有歌不在所选文件里时的「从资料库移除」与「保留」。移除要再完整扫一遍,
/// 只移除仍然不在列表里的那些;保留后不再提示。
struct PickedFilesRemovalActions: View {
    let sourceID: String

    @Environment(ScanService.self) private var scanService
    @Environment(SourceManager.self) private var sourceManager
    @Environment(MusicLibrary.self) private var library
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(MusicScraperService.self) private var scraperService

    var body: some View {
        HStack(spacing: 16) {
            Button("batch_remove_from_library", role: .destructive) {
                Task {
                    await scanService.confirmPickedFilesRemoval(
                        sourceID: sourceID,
                        sourceManager: sourceManager,
                        library: library,
                        sourceStore: sourcesStore,
                        scraperService: scraperService
                    )
                }
            }
            Button("gdrive_removal_keep") {
                Task { await scanService.keepPickedFilesRemoval(sourceID: sourceID) }
            }
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.borderless)
    }
}

/// 用户点的「重新读取文件标签」读到哪里,暂停、继续、取消都在这一条上。
private struct SourceRereadBanner: View {
    let sourceID: String

    @Environment(MetadataBackfillService.self) private var backfill

    var body: some View {
        if backfill.userTagReread(forSource: sourceID)?.isActive == true {
            SourceBannerBox(tint: .accentColor) { TagRereadProgressRow(sourceID: sourceID) }
        }
    }
}

/// 来源卡片上的一两句状态：图标加文字。
struct SourceCardNote: View {
    let text: String
    let symbol: String
    let tint: Color
    var maximumLines = 2

    var body: some View {
        Label {
            Text(text).lineLimit(maximumLines)
        } icon: {
            Image(systemName: symbol)
        }
        .font(.caption)
        .foregroundStyle(tint)
    }
}

/// 来源卡片上扫描停着的说明。多半要人去看一眼的，下面接着写该查什么，再给「体检」；卡片底部那颗按钮这时是「继续扫描」，
/// 和下载、自动刷新挤在一行里放不下第四颗。
struct SourceCardPauseNote: View {
    let message: String
    let advice: String?
    let onDiagnose: () -> Void

    var body: some View {
        if let advice {
            VStack(alignment: .leading, spacing: 6) {
                SourceCardNote(text: message, symbol: "pause.circle", tint: .secondary, maximumLines: 4)
                Text(advice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                Button(action: onDiagnose) {
                    Label("source_diagnostics_short", systemImage: "stethoscope")
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderless)
            }
        } else {
            SourceCardNote(text: message, symbol: "pause.circle", tint: .secondary, maximumLines: 3)
        }
    }
}

private struct SourceScanBanner: View {
    let scanning: ScanService.ScanState?
    let sourceID: String
    let onDiagnose: () -> Void
    let onScan: () -> Void
    let onOpenMetadata: () -> Void
    var onReauthorize: (() -> Void)? = nil

    var body: some View {
        if let failure = scanning?.failureMessage, !failure.isEmpty {
            SourceBannerBox(tint: .red) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label("notify_scan_failed_title", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                    Spacer(minLength: 8)
                    if onReauthorize == nil {
                        Button("source_diagnostics", action: onDiagnose)
                            .font(.subheadline.weight(.semibold))
                            .buttonStyle(.borderless)
                    }
                }
                Text(failure)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let onReauthorize {
                    HStack(spacing: 16) {
                        Button("audio_station_sign_in", action: onReauthorize)
                        Button("source_diagnostics", action: onDiagnose)
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderless)
                }
            }
        } else if let message = scanning?.reconciliationMessage, !message.isEmpty {
            SourceBannerBox(tint: .orange) {
                Label(message, systemImage: "checkmark.shield.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if scanning?.pickedFilesRemovalCount != nil {
                    PickedFilesRemovalActions(sourceID: sourceID)
                } else {
                    Button("source_incremental_scan", action: onScan)
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.borderless)
                }
            }
        } else if let scan = scanning, scan.isScanning {
            SourceBannerBox(tint: .accentColor) {
                if scan.totalCount > 0 {
                    ProgressView(value: min(scan.progress, 1.0))
                }
                HStack(spacing: 8) {
                    if scan.totalCount == 0 {
                        ProgressView().controlSize(.small)
                    }
                    Text(scan.currentFile.isEmpty ? String(localized: "scanning") : scan.currentFile)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Group {
                        if scan.totalCount > 0 {
                            Text(verbatim: "\(scan.scannedCount)/\(scan.totalCount)")
                        } else if scan.addedCount > 0 || scan.scannedCount == 0 {
                            Text(String(format: String(localized: "new_songs_added"), scan.addedCount))
                        } else {
                            Text(verbatim: scan.scannedCount.formatted())
                        }
                    }
                    .monospacedDigit()
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        } else {
            if let pause = scanning?.pauseMessage {
                SourceBannerBox(tint: .secondary) {
                    Label(pause, systemImage: "pause.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let advice = scanning?.pauseAdvice {
                        Text(advice)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 16) {
                        Button("resume_scan", action: onScan)
                        if scanning?.pauseAdvice != nil {
                            Button("source_diagnostics_short", action: onDiagnose)
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderless)
                }
            }
            SourceMetadataStatusCard(sourceID: sourceID, showsReread: false, openDetails: onOpenMetadata) {
                EmptyView()
            }
        }
    }
}

struct SourceBannerBox<Content: View>: View {
    let tint: Color
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
