import Foundation
import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

enum LocalSourceOverlapPolicy {
    /// 选的文件夹已经全在某个开着的本地音乐源的扫描范围里:不用再加一份重复的,返回那个源。
    /// 只重合一部分、选了更上一层的文件夹,或者那个源已经打不开了(要靠重新添加恢复),都照常添加。
    static func sourceAlreadyScanning(_ selection: LocalFileSelection, in sources: [MusicSource]) -> MusicSource? {
        #if os(iOS) || os(macOS)
        guard !selection.items.isEmpty, selection.items.allSatisfy(\.isDirectory) else { return nil }
        return sources.first { source in
            guard source.type == .local, source.isEnabled, !source.isDeleted,
                  !LocalImportService.isManagedSource(source),
                  let references = LocalBookmarkStore.resolveReferences(sourceID: source.id, refreshStaleBookmarks: false)
            else { return false }
            let scanned = source.scannedDirectories.isEmpty ? ["/"] : source.scannedDirectories
            return selection.items.allSatisfy { item in
                references.contains { reference in
                    guard reference.isDirectory, let path = reference.sourcePath(for: item.url) else { return false }
                    return scanned.contains { SourceDirectorySelectionPolicy.covers($0, path, for: .local) }
                }
            }
        }
        #else
        return nil
        #endif
    }
}

#if os(iOS) || os(macOS)
/// Shared coordinator helpers for "Copy to Primuse" (`EXT-P1-8`) across iOS & macOS.
enum LocalSourceImportSupport {
    struct ImportAlert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let dismissAfterOK: Bool
    }

    @MainActor
    @discardableResult
    static func ensureManagedImportSourceAndScan(services: AppServices = .shared) throws -> MusicSource {
        let id = LocalImportService.sourceID
        let store = services.sourcesStore
        let targetPath = LocalImportService.ensureMusicDirectory().path
        let source: MusicSource
        if let existing = store.source(id: id), !existing.isDeleted {
            guard LocalImportService.isManagedSource(existing) else {
                throw SourceError.connectionFailed(String(localized: "source_unavailable"))
            }
            // 停用着的导入源:刚拷进来的歌要看得到,把它重新打开。
            if existing.basePath != targetPath || !existing.isEnabled {
                try store.updateDurably(id) { $0.basePath = targetPath; $0.isEnabled = true }
            }
            source = store.source(id: id) ?? existing
        } else {
            let created = LocalImportService.makeSource(name: String(localized: "local_import_source_name"))
            try store.addDurably(created)
            source = store.source(id: id) ?? created
        }
        services.scanService.scanSource(
            source,
            sourceManager: services.sourceManager,
            library: services.musicLibrary,
            sourceStore: store,
            scraperService: services.scraperService
        )
        return source
    }

    static func alert(for outcome: LocalImportService.CopyResult, dismissOnSuccess: Bool) -> ImportAlert? {
        guard !outcome.cancelled else { return nil }
        if outcome.copied == 0 && outcome.duplicateSkipped > 0 && outcome.failed == 0 {
            return ImportAlert(
                title: String(localized: "local_import_done_title"),
                message: String(localized: "local_import_already_added"),
                dismissAfterOK: dismissOnSuccess
            )
        }
        if outcome.copied == 0 {
            return ImportAlert(
                title: failureTitle(outcome),
                message: failureMessage(outcome),
                dismissAfterOK: false
            )
        }
        if outcome.skipped > 0 {
            return ImportAlert(
                title: String(localized: "local_import_partial_title"),
                message: completionMessage(outcome),
                dismissAfterOK: dismissOnSuccess
            )
        }
        return nil
    }

    /// 添加页开着时结果由它弹出来。关掉之后导入照常拷完:iPhone 的音乐源页会接着报;Mac 上没有别的页面,用提示条说。
    @MainActor
    static func addPage(isOpen: Bool) {
        #if os(macOS)
        let coordinator = ExistingLocalImportCoordinator.shared
        if isOpen {
            coordinator.announceWithoutPage = nil
        } else {
            coordinator.announceWithoutPage = { outcome in announceInToast(outcome) }
        }
        #endif
    }

    @MainActor
    private static func announceInToast(_ outcome: LocalImportService.CopyResult) {
        guard let alert = alert(for: outcome, dismissOnSuccess: false) else { return }
        PMToastPresenter.shared.show(PMToastItem(
            key: "localImportOutcome",
            message: alert.message,
            systemImage: outcome.copied == 0 && outcome.failed > 0 ? "exclamationmark.circle" : "square.and.arrow.down",
            tone: outcome.copied == 0 && outcome.failed > 0 ? .error : .standard
        ))
    }

    static func progressMessage(_ progress: LocalImportService.CopyProgress) -> String {
        switch progress.phase {
        case .discovering: return String(localized: "local_import_progress_discovering")
        case .indexing: return String(localized: "local_import_progress_indexing")
        case .copying:
            guard progress.total > 0 else { return String(localized: "local_import_progress_preparing") }
            let base = String(
                format: String(localized: "local_import_progress_copying_format"),
                progress.processed, progress.total, progress.copied, progress.duplicateSkipped
            )
            return base + " · " + String(format: String(localized: "local_import_progress_failed_format"), progress.failed)
        case .validating: return String(localized: "local_import_progress_validating")
        case .committing: return String(localized: "local_import_progress_committing")
        case .cancelling: return String(localized: "local_import_progress_cancelling")
        case .finished: return String(localized: "local_import_progress_finishing")
        case .cancelled: return String(localized: "local_import_cancelled")
        }
    }

    static func completionMessage(_ result: LocalImportService.CopyResult) -> String {
        var message = String(format: String(localized: "local_import_done_message_format"), result.copied, result.duplicateSkipped)
        message += "\n" + String(format: String(localized: "local_import_failed_count_format"), result.failed)
        if let firstFailure = result.failures.first {
            message += "\n" + String(format: String(localized: "local_import_failure_reason_format"), failureDescription(firstFailure))
            if needsProviderHint(firstFailure.reason) {
                message += "\n" + String(localized: "local_import_provider_hint")
            }
        }
        return message
    }

    static func failureMessage(_ result: LocalImportService.CopyResult) -> String {
        let attempted = max(result.discovered, result.skipped)
        // 网盘把后端错误响应当文件内容交出来(而非占位): 用更精准的文案直接引导内置云盘源。
        if result.copied == 0, let errFailure = result.failures.first(where: { $0.reason == .providerReturnedError }) {
            return String(
                format: String(localized: "local_import_provider_error_message_format"),
                attempted, result.skipped, failureDescription(errFailure)
            )
        }
        if let firstFailure = result.failures.first, isProviderOnlyFailure(result) {
            return String(
                format: String(localized: "local_import_provider_failure_message_format"),
                attempted, result.skipped, failureDescription(firstFailure)
            )
        }
        var message = String(format: String(localized: "local_import_none_added_message_format"), attempted, result.skipped)
        guard let firstFailure = result.failures.first else { return message }
        message += "\n" + String(format: String(localized: "local_import_failure_reason_format"), failureDescription(firstFailure))
        if needsProviderHint(firstFailure.reason) {
            message += "\n" + String(localized: "local_import_provider_hint")
        }
        return message
    }

    static func failureTitle(_ result: LocalImportService.CopyResult) -> String {
        if result.copied == 0, result.failures.contains(where: { $0.reason == .providerReturnedError }) {
            return String(localized: "local_import_provider_error_title")
        }
        if isProviderOnlyFailure(result) { return String(localized: "local_import_provider_title") }
        return String(localized: "local_import_err_title")
    }

    private static func isProviderOnlyFailure(_ result: LocalImportService.CopyResult) -> Bool {
        result.copied == 0 && result.failures.contains { needsProviderHint($0.reason) }
    }

    private static func failureDescription(_ failure: LocalImportService.CopyFailure) -> String {
        var reason = reasonText(failure.reason)
        if (failure.reason == .invalidAudioFile || failure.reason == .providerReturnedError),
           let detail = failure.detail, !detail.isEmpty {
            reason += " (\(detail))"
        }
        return String(format: String(localized: "local_import_failure_item_format"), failure.fileName, reason)
    }

    private static func reasonText(_ reason: LocalImportService.FailureReason) -> String {
        switch reason {
        case .unsupportedFormat: return String(localized: "local_import_reason_unsupported")
        case .notFound: return String(localized: "local_import_reason_not_found")
        case .permissionDenied: return String(localized: "local_import_reason_permission")
        case .notEnoughSpace: return String(localized: "local_import_reason_space")
        case .coordinatedReadFailed: return String(localized: "local_import_reason_provider")
        case .invalidAudioFile: return String(localized: "local_import_reason_invalid_audio")
        case .providerReturnedError: return String(localized: "local_import_reason_provider_error")
        case .databaseFailed: return String(localized: "local_import_reason_database")
        case .copyFailed: return String(localized: "local_import_reason_copy")
        }
    }

    private static func needsProviderHint(_ reason: LocalImportService.FailureReason) -> Bool {
        switch reason {
        case .coordinatedReadFailed, .invalidAudioFile, .providerReturnedError: return true
        case .unsupportedFormat, .notFound, .permissionDenied, .notEnoughSpace, .databaseFailed, .copyFailed: return false
        }
    }
}
#endif

#if os(macOS)
struct MacLocalSourceEditDraft: Equatable {
    var pickedURLs: [URL] = []
    var replacingRootIndex: Int?
}

struct MacLocalSourceEditSection: View {
    let editingSourceID: String?
    @Binding var basePath: String
    @Binding var name: String
    @Binding var draft: MacLocalSourceEditDraft
    @State private var storedRoots: [(path: String, isDirectory: Bool)] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if storedRoots.count > 1 {
                ForEach(Array(storedRoots.enumerated()), id: \.offset) { index, root in
                    HStack(spacing: 12) {
                        Image(systemName: root.isDirectory ? "folder" : "music.note")
                            .font(.system(size: 11.5))
                            .foregroundStyle(PMColor.textMuted)
                        Text(verbatim: root.path)
                            .font(.system(size: 12.5))
                            .foregroundStyle(PMColor.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("choose_folder") {
                            presentAsyncOpenPanel(replacingIndex: index, picksFile: !root.isDirectory)
                        }
                        .font(.system(size: 12))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
            HStack(spacing: 12) {
                // 几个文件夹并成的源上面已经逐个列出来了,这一行只管再加一个。
                if storedRoots.count <= 1 {
                    Text(basePath.isEmpty ? String(localized: "no_folder_selected") : basePath)
                        .font(.system(size: 12.5))
                        .foregroundStyle(basePath.isEmpty ? PMColor.textFaint : PMColor.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button(storedRoots.count > 1 ? LocalizedStringKey("carplay_add_folder") : LocalizedStringKey("choose_folder")) {
                    presentAsyncOpenPanel(replacingIndex: nil, picksFile: false)
                }
                .font(.system(size: 12))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .task(id: editingSourceID) {
            guard let sourceID = editingSourceID else { return }
            storedRoots = await Task.detached(priority: .utility) {
                MacLocalSourceEditHelper.describeStoredRoots(sourceID: sourceID)
            }.value
        }
    }

    private func presentAsyncOpenPanel(replacingIndex: Int?, picksFile: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = !picksFile
        panel.canChooseFiles = picksFile
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "choose_folder")
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            draft = MacLocalSourceEditDraft(pickedURLs: panel.urls, replacingRootIndex: replacingIndex)
            if let index = replacingIndex, storedRoots.indices.contains(index) {
                storedRoots[index].path = panel.urls[0].path
            } else if storedRoots.count > 1 {
                storedRoots.append((path: panel.urls[0].path, isDirectory: true))
            }
            if storedRoots.count <= 1 || replacingIndex == 0 { basePath = panel.urls[0].path }
            if name.isEmpty { name = panel.urls[0].lastPathComponent }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }
}

enum MacLocalSourceEditHelper {
    nonisolated static func describeStoredRoots(sourceID: String) -> [(path: String, isDirectory: Bool)] {
        let key = LocalBookmarkStore.referencesKey(for: sourceID)
        guard let encoded = UserDefaults.standard.data(forKey: key),
              let stored = try? JSONDecoder().decode([LocalBookmarkStore.StoredReference].self, from: encoded) else {
            return []
        }
        return stored.map { ref in
            let path = LocalBookmarkStore.storedFileComparablePath(ref) ?? ref.fileName ?? ""
            return (path, ref.isDirectory)
        }
    }

    nonisolated static func persistBookmarksOffMain(
        sourceID: String,
        draft: MacLocalSourceEditDraft
    ) async throws -> String? {
        let basePath = try await Task.detached(priority: .userInitiated) {
            let scoped = draft.pickedURLs.map { $0.startAccessingSecurityScopedResource() }
            defer {
                for (url, started) in zip(draft.pickedURLs, scoped) where started {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            return try LocalBookmarkStore.persistEditedSourceSelection(
                sourceID: sourceID,
                pickedURLs: draft.pickedURLs,
                replacingRootIndex: draft.replacingRootIndex
            )
        }.value
        // 只加了一个文件夹时源的其他字段都没变,正在用的连接器不会自己换新的授权。
        await AppServices.shared.sourceManager.refreshConnector(for: sourceID, force: true)
        return basePath
    }
}
#endif
