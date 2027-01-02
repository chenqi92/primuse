import SwiftUI
import PrimuseKit

struct CatalogUpgradeMigrationProgressView: View {
    let state: CatalogUpgradeMigrationState
    var replaceState: CatalogSnapshotReplaceState = .idle
    var inlineCard: Bool = false

    var body: some View {
        if case .migrating(let imported, let total, let phase) = state, state.showsProgressUI {
            progressCard(
                imported: imported,
                total: total,
                titleKey: phase == .rebuildingGroups ? "library_upgrade_rebuilding_groups" : "library_preparing",
                hintKey: "library_upgrade_keep_open_hint",
                identifier: "library.upgradeMigrationProgress"
            )
        } else if case .replacing(let imported, let total, let phase) = replaceState, replaceState.showsProgressUI {
            progressCard(
                imported: imported,
                total: total,
                titleKey: phase == .rebuildingGroups ? "library_upgrade_rebuilding_groups" : "library_snapshot_updating_title",
                hintKey: "library_snapshot_keep_open_hint",
                identifier: "library.snapshotReplaceProgress"
            )
        } else if case .failed(let detail) = state {
            // 升级没做成:曲库读不了。说明歌和歌单都还在,不留一页空白让人以为东西丢了。
            placed(
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title2)
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(String(localized: "library_upgrade_failed_title"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(String(localized: "library_upgrade_failed_message"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                    }
                }
                .frame(maxWidth: 320)
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("library.upgradeMigrationFailed")
            )
        }
    }

    @ViewBuilder
    private func progressCard(
        imported: Int,
        total: Int,
        titleKey: String.LocalizationValue,
        hintKey: String.LocalizationValue,
        identifier: String
    ) -> some View {
        let safeTotal = max(1, total)
        let clampedImported = min(max(0, imported), safeTotal)
        placed(
            VStack(spacing: 10) {
                Text(String(localized: titleKey))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                ProgressView(value: Double(clampedImported), total: Double(safeTotal))
                    .progressViewStyle(.linear)
                    .frame(maxWidth: 260)
                Text("(\(clampedImported.formatted()) / \(total.formatted()))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(String(localized: hintKey))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .accessibilityIdentifier(identifier)
        )
    }

    @ViewBuilder
    private func placed(_ card: some View) -> some View {
        if inlineCard {
            card
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
        } else {
            ZStack {
                Self.background.ignoresSafeArea()
                card
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private static var background: Color {
        #if os(macOS)
        PMColor.bg
        #else
        Color(.systemBackground)
        #endif
    }
}

enum CatalogSidecarDeletion {
    @MainActor
    static func shouldDeleteSidecars(
        for song: Song,
        in library: MusicLibrary,
        excludingSameFilePath: Bool = false
    ) async -> Bool {
        // 仅从本机移除的录音仍在服务器上，目录里已经查不到它。
        let hidden = library.deviceLocalExcludedSongsByID.values.filter {
            $0.sourceID == song.sourceID && $0.id != song.id && (!excludingSameFilePath || !$0.filePath.utf8.elementsEqual(song.filePath.utf8))
        }
        guard SourceManager.sidecarDeletionSongIDs(deleting: [song], retaining: hidden).contains(song.id) else {
            return false
        }
        // 刚扫进来的歌还没写进目录时看不出它们也在用这份歌词、封面:写完再问,等不到就留着文件。
        if let host = library.catalogHost, await !host.catchUpWithQueuedWrites() { return false }
        guard let reader = LibraryCatalogAccess.reader(for: library) else { return false }
        let targetID = song.id
        let targetSourceID = song.sourceID
        let targetFilePath = song.filePath
        do {
            return try await reader.read { catalog in
                var sharedByAnotherSong = false
                try catalog.forEachSong(.everything) { _, retained in
                    guard retained.sourceID == targetSourceID, retained.id != targetID else { return true }
                    if excludingSameFilePath, retained.filePath.utf8.elementsEqual(targetFilePath.utf8) { return true }
                    if !SourceManager.sidecarDeletionSongIDs(deleting: [song], retaining: [retained]).contains(targetID) {
                        sharedByAnotherSong = true
                        return false
                    }
                    return true
                }
                return !sharedByAnotherSong
            }
        } catch {
            return false
        }
    }
}
