import Foundation
import PrimuseKit

enum IncomingDocument {
    /// 窗口收到系统交来的一个文件。
    @MainActor
    static func receive(_ url: URL, listeningShare: ListeningShareCoordinator) {
        #if os(macOS)
        collectMacFiles([url], listeningShare: listeningShare)
        #else
        Task {
            if url.pathExtension.lowercased() == ListeningSharePackage.fileExtension {
                await listeningShare.open(url)
            } else {
                await importAudio(url)
            }
        }
        #endif
    }
}

#if os(iOS)
extension IncomingDocument {
    private static let toastKey = "incomingAudio"
    @MainActor private static var pendingScan: Task<Void, Never>?

    /// 系统交过来的是单个文件。目录即使取了音频后缀也不能走本地导入的递归扫描。
    static func acceptsAudio(_ url: URL) -> Bool {
        guard url.isFileURL, !url.hasDirectoryPath,
              PrimuseConstants.supportedAudioExtensions.contains(url.pathExtension.lowercased()),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    @MainActor
    private static func importAudio(_ url: URL) async {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let valid = await Task.detached(priority: .userInitiated) { acceptsAudio(url) }.value
        guard valid else {
            showFailure(.unsupportedFormat)
            return
        }
        let services = AppServices.shared
        if let id = LocalImportService.existingSourceID,
           let existing = services.sourcesStore.source(id: id), !existing.isDeleted,
           !existing.isEnabled || !LocalImportService.isManagedSource(existing) {
            showError(String(localized: "source_unavailable"))
            return
        }

        PMToastPresenter.shared.show(PMToastItem(
            key: toastKey, message: String(localized: "local_import_progress_title"),
            showsProgress: true, duration: nil
        ))
        let result = await copyAudio(url)
        PMToastPresenter.shared.dismiss(key: toastKey)
        guard !result.cancelled else { return }
        guard result.copied > 0 || result.duplicateSkipped > 0 else {
            showFailure(result.failures.first?.reason ?? .copyFailed)
            return
        }
        do {
            let id = LocalImportService.sourceID
            let store = services.sourcesStore
            if let current = store.source(id: id), !current.isDeleted {
                guard current.isEnabled, LocalImportService.isManagedSource(current) else {
                    showError(String(localized: "source_unavailable"))
                    return
                }
                if current.basePath != LocalImportService.musicDirectory.path {
                    try store.updateDurably(id) { $0.basePath = LocalImportService.musicDirectory.path }
                }
            } else {
                try store.addDurably(LocalImportService.makeSource(name: String(localized: "local_import_source_name")))
            }
            scheduleScan(sourceID: id, services: services)
            PMToastPresenter.shared.show(PMToastItem(
                key: toastKey,
                message: result.copied > 0 ? String(localized: "local_import_done_title")
                    : String(localized: "local_import_already_added"),
                systemImage: "checkmark.circle"
            ))
        } catch {
            showError(error.localizedDescription)
        }
    }

    private static func copyAudio(_ url: URL) async -> LocalImportService.CopyResult {
        let session = LocalImportService.copySession([url])
        for await event in session.events {
            if case .finished(let result) = event { return result }
        }
        return .init(cancelled: true)
    }

    /// 冷启动等曲库可用，连续打开文件时等前一轮本地扫描落库，再合并处理余下的文件。
    @MainActor
    private static func scheduleScan(sourceID: String, services: AppServices) {
        guard pendingScan == nil, LocalImportService.hasPendingScan else { return }
        pendingScan = Task {
            defer { pendingScan = nil }
            await services.musicLibrary.whenUsable()
            if let prior = services.scanService.activeTasks[sourceID] { await prior.value }
            guard LocalImportService.hasPendingScan,
                  let source = services.sourcesStore.source(id: sourceID),
                  source.isEnabled, !source.isDeleted, LocalImportService.isManagedSource(source) else { return }
            services.scanService.scanSource(
                source, sourceManager: services.sourceManager, library: services.musicLibrary,
                sourceStore: services.sourcesStore, scraperService: services.scraperService,
                requestsContinuedProcessing: false
            )
        }
    }

    @MainActor
    private static func showFailure(_ reason: LocalImportService.FailureReason) {
        let message = switch reason {
        case .unsupportedFormat: String(localized: "local_import_reason_unsupported")
        case .notFound: String(localized: "local_import_reason_not_found")
        case .permissionDenied: String(localized: "local_import_reason_permission")
        case .notEnoughSpace: String(localized: "local_import_reason_space")
        case .coordinatedReadFailed: String(localized: "local_import_reason_provider")
        case .invalidAudioFile: String(localized: "local_import_reason_invalid_audio")
        case .providerReturnedError: String(localized: "local_import_reason_provider_error")
        case .databaseFailed: String(localized: "local_import_reason_database")
        case .copyFailed: String(localized: "local_import_reason_copy")
        }
        showError(message)
    }

    @MainActor
    private static func showError(_ message: String) {
        PMToastPresenter.shared.show(PMToastItem(
            key: toastKey, message: message, systemImage: "exclamationmark.circle", tone: .error
        ))
    }
}
#endif
