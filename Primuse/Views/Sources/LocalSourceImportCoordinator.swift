import Foundation
import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Detects duplicate or parent/child overlapping `.local` folder selections
/// before creating redundant local sources (`EXT-P2-2`).
enum LocalSourceOverlapPolicy {
    enum OverlapKind: Sendable, Equatable {
        case exactDuplicate
        case coveredByExisting
        case coversExisting
    }

    struct Match: Sendable, Equatable {
        let existingSource: MusicSource
        let kind: OverlapKind
        let candidatePath: String
        let existingPath: String
    }

    static func detectOverlap(
        for selection: LocalFileSelection,
        in sources: [MusicSource],
        excludingSourceID: String? = nil
    ) -> Match? {
        #if os(iOS) || os(macOS)
        let candidateDirs = selection.items.filter(\.isDirectory).map {
            LocalBookmarkStore.comparablePath($0.url)
        }
        guard !candidateDirs.isEmpty else { return nil }
        let candidateSet = Set(candidateDirs)

        for source in sources where !source.isDeleted && source.type == .local {
            if source.id == excludingSourceID { continue }
            if LocalImportService.isManagedSource(source) { continue }
            let existingDirs = directoryPaths(for: source)
            guard !existingDirs.isEmpty else { continue }
            if Set(existingDirs) == candidateSet {
                return Match(
                    existingSource: source,
                    kind: .exactDuplicate,
                    candidatePath: candidateDirs[0],
                    existingPath: existingDirs[0]
                )
            }
            for cand in candidateDirs {
                for exist in existingDirs {
                    if cand == exist || isStrictDescendant(cand, of: exist) {
                        return Match(
                            existingSource: source,
                            kind: .coveredByExisting,
                            candidatePath: cand,
                            existingPath: exist
                        )
                    }
                    if isStrictDescendant(exist, of: cand) {
                        return Match(
                            existingSource: source,
                            kind: .coversExisting,
                            candidatePath: cand,
                            existingPath: exist
                        )
                    }
                }
            }
        }
        #endif
        return nil
    }

    #if os(iOS) || os(macOS)
    static func directoryPaths(for source: MusicSource) -> [String] {
        if let resolved = LocalBookmarkStore.resolveReferences(sourceID: source.id, refreshStaleBookmarks: false),
           !resolved.isEmpty {
            return resolved.filter(\.isDirectory).map { LocalBookmarkStore.comparablePath($0.url) }
        }
        let lastKnown = LocalBookmarkStore.lastKnownReferencePaths(sourceID: source.id)
        if !lastKnown.isEmpty {
            return lastKnown.map(LocalBookmarkStore.comparablePath(forPath:))
        }
        if let basePath = source.basePath, basePath.hasPrefix("/") {
            return [LocalBookmarkStore.comparablePath(forPath: basePath)]
        }
        return []
    }
    #endif

    private static func isStrictDescendant(_ child: String, of parent: String) -> Bool {
        if parent == "/" { return child != "/" && child.hasPrefix("/") }
        return child != parent && child.hasPrefix(parent + "/")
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
            guard existing.isEnabled, LocalImportService.isManagedSource(existing) else {
                throw SourceError.connectionFailed(String(localized: "source_unavailable"))
            }
            if existing.basePath != targetPath {
                try store.updateDurably(id) { $0.basePath = targetPath }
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
                            presentAsyncOpenPanel(replacingIndex: index, allowsFiles: !root.isDirectory, allowsMultiple: false)
                        }
                        .font(.system(size: 12))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
            HStack(spacing: 12) {
                Text(basePath.isEmpty ? String(localized: "no_folder_selected") : basePath)
                    .font(.system(size: 12.5))
                    .foregroundStyle(basePath.isEmpty ? PMColor.textFaint : PMColor.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("choose_folder") {
                    let hasFiles = storedRoots.contains(where: { !$0.isDirectory })
                    presentAsyncOpenPanel(replacingIndex: nil, allowsFiles: hasFiles, allowsMultiple: storedRoots.count > 1 || hasFiles)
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

    private func presentAsyncOpenPanel(replacingIndex: Int?, allowsFiles: Bool, allowsMultiple: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = allowsFiles
        panel.allowsMultipleSelection = allowsMultiple
        panel.prompt = String(localized: "choose_folder")
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            draft = MacLocalSourceEditDraft(pickedURLs: panel.urls, replacingRootIndex: replacingIndex)
            if let index = replacingIndex, storedRoots.indices.contains(index) {
                storedRoots[index].path = panel.urls[0].path
            }
            basePath = panel.urls[0].path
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
        try await Task.detached(priority: .userInitiated) {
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
    }
}
#endif
