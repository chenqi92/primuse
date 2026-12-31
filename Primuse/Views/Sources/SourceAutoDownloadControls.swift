import PrimuseKit
import SwiftUI

extension SourceNewSongAutoDownloadCoordinator {
    func canOfferAutoDownload(_ source: MusicSource) -> Bool {
        supportsAutoDownload(source) && (!isRemoteTargetOfEnabledSource(source.id) || isEnabled(for: source.id))
    }

    func showsDestinations(for source: MusicSource) -> Bool {
        isEnabled(for: source.id) && (states[source.id]?.destinationSourceID != nil || !availableDestinations(for: source).isEmpty)
    }

    func enabledBinding(for sourceID: String) -> Binding<Bool> {
        Binding(snapshot: isEnabled(for: sourceID)) { self.setEnabled($0, for: sourceID) }
    }

    func destinationBinding(for source: MusicSource) -> Binding<DestinationSelection> {
        Binding(snapshot: destinationSelection(for: source)) {
            self.setDestination($0, for: source.id)
        }
    }
}

// MARK: - 服务器自动刷新

/// 「自动刷新」一个选项列表:关,或者隔多久刷一次。卡片上的胶囊和文件页「更多」里共用。
struct SourceAutoRefreshPicker: View {
    let sourceID: String

    var body: some View {
        let refresh = AppServices.shared.serverCatalogAutoRefresh
        Picker(selection: Binding<SourceAutomaticRefreshInterval?>(
            snapshot: refresh.isEnabled(for: sourceID) ? refresh.refreshInterval(for: sourceID) : nil,
            set: { interval in
                guard let interval else {
                    refresh.setEnabled(false, for: sourceID)
                    return
                }
                if refresh.isEnabled(for: sourceID) {
                    refresh.setRefreshInterval(interval, for: sourceID)
                } else {
                    // 先换间隔再打开,只按新间隔检查一次。
                    refresh.setRefreshInterval(interval, for: sourceID)
                    refresh.setEnabled(true, for: sourceID)
                }
            }
        )) {
            Text("source_card_metric_off").tag(nil as SourceAutomaticRefreshInterval?)
            ForEach(SourceAutomaticRefreshInterval.allCases, id: \.self) { interval in
                Group {
                    if interval.isOnAppOpen {
                        Text("source_auto_refresh_on_app_open")
                    } else {
                        Text(Duration.seconds(interval.timeInterval), format: .units(allowed: [.hours], width: .wide))
                    }
                }
                .tag(Optional(interval))
            }
        } label: {
            Label("server_auto_refresh", systemImage: "clock.arrow.circlepath")
        }
    }
}

// MARK: - 自动下载新歌

@MainActor
private enum SourceAutoDownloadDestinationOptions {
    struct Folder: Identifiable {
        let id: SourceNewSongAutoDownloadCoordinator.DestinationSelection
        let label: String
    }

    @ViewBuilder
    static func content(
        for source: MusicSource,
        autoDownload: SourceNewSongAutoDownloadCoordinator
    ) -> some View {
        let folders = autoDownload.availableDestinations(for: source).flatMap { target in
            SourceDownloadExport.directories(for: target).map { path in
                Folder(id: .remote(target.id, directory: path),
                       label: path == "/" ? target.name : "\(target.name) · \(path)")
            }
        }
        Text("source_auto_download_destination_this_device")
            .tag(SourceNewSongAutoDownloadCoordinator.DestinationSelection.thisDevice)
        ForEach(folders) { folder in
            Text(verbatim: folder.label).tag(folder.id)
        }
        if case .unavailable(let id) = autoDownload.destinationSelection(for: source) {
            Text("source_auto_download_destination_unavailable")
                .tag(SourceNewSongAutoDownloadCoordinator.DestinationSelection.unavailable(id))
        }
    }
}

/// Low-profile rows placed under automatic refresh in source overview / detail pages (iOS, iPadOS & macOS).
struct SourceAutoDownloadControlRows: View {
    let source: MusicSource
    var autoDownload = AppServices.shared.sourceNewSongAutoDownload

    var body: some View {
        if autoDownload.canOfferAutoDownload(source), autoDownload.isAutomaticRefreshEnabled(source.id) {
            Toggle("source_auto_download_new_songs", isOn: autoDownload.enabledBinding(for: source.id))
                .accessibilityIdentifier("source.autoDownload.toggle.\(source.id)")
            if autoDownload.showsDestinations(for: source) {
                Picker("source_auto_download_destination", selection: autoDownload.destinationBinding(for: source)) {
                    SourceAutoDownloadDestinationOptions.content(for: source, autoDownload: autoDownload)
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("source.autoDownload.destination.\(source.id)")
            }
        }
    }
}

/// Secondary menu items placed inside the auto-refresh capsule and file-page "More" menu.
struct SourceAutoDownloadMenuControls: View {
    let source: MusicSource

    var body: some View {
        let refresh = AppServices.shared.serverCatalogAutoRefresh
        let autoDownload = AppServices.shared.sourceNewSongAutoDownload
        if autoDownload.canOfferAutoDownload(source), refresh.isEnabled(for: source.id) {
            Divider()
            Toggle(isOn: autoDownload.enabledBinding(for: source.id)) {
                Label("source_auto_download_new_songs", systemImage: "arrow.down.circle")
            }
            if autoDownload.showsDestinations(for: source) {
                Picker(selection: autoDownload.destinationBinding(for: source)) {
                    SourceAutoDownloadDestinationOptions.content(for: source, autoDownload: autoDownload)
                } label: {
                    Label("source_auto_download_destination", systemImage: "externaldrive")
                }
                .pickerStyle(.menu)
            }
        }
    }
}

/// Combined auto-refresh + auto-download menu items for file-source detail menus.
struct SourceAutoRefreshMenuItems: View {
    let source: MusicSource

    var body: some View {
        SourceAutoRefreshPicker(sourceID: source.id)
            .pickerStyle(.menu)
        SourceAutoDownloadMenuControls(source: source)
    }
}

#if os(macOS)
/// Compact macOS source card rows placed inside `MacSourceAutoRefreshControl`.
struct MacSourceAutoDownloadControl: View {
    let source: MusicSource

    var body: some View {
        let autoDownload = AppServices.shared.sourceNewSongAutoDownload
        if autoDownload.canOfferAutoDownload(source) {
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
            HStack(alignment: .center, spacing: 12) {
                Text("source_auto_download_new_songs")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                Spacer(minLength: 10)
                Toggle("source_auto_download_new_songs", isOn: autoDownload.enabledBinding(for: source.id))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityLabel(Text("source_auto_download_new_songs"))
            }
            if autoDownload.showsDestinations(for: source) {
                Rectangle().fill(PMColor.divider).frame(height: 0.5)
                HStack(spacing: 12) {
                    Text("source_auto_download_destination")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                    Spacer(minLength: 10)
                    Picker("source_auto_download_destination", selection: autoDownload.destinationBinding(for: source)) {
                        SourceAutoDownloadDestinationOptions.content(for: source, autoDownload: autoDownload)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .controlSize(.small)
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
            }
        }
    }
}
#endif
