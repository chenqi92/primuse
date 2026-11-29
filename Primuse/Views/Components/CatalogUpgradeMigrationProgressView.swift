import SwiftUI
import PrimuseKit

struct CatalogUpgradeMigrationProgressView: View {
    let state: CatalogUpgradeMigrationState
    var inlineCard: Bool = false

    var body: some View {
        if case .migrating(let imported, let total, _) = state, state.showsProgressUI {
            let safeTotal = max(1, total)
            let clampedImported = min(max(0, imported), safeTotal)
            let card = VStack(spacing: 10) {
                Text(String(localized: "library_preparing"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                ProgressView(value: Double(clampedImported), total: Double(safeTotal))
                    .progressViewStyle(.linear)
                    .frame(maxWidth: 260)
                Text("(\(clampedImported.formatted()) / \(total.formatted()))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .accessibilityIdentifier("library.upgradeMigrationProgress")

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
        guard SourceManager.sidecarDeletionSongIDs(deleting: [song], retaining: []).contains(song.id) else {
            return false
        }
        library.catalogHost?.flushAuthoritativeWritesSync()
        guard let reader = P2cCatalogAccess.reader(for: library) else { return false }
        let targetID = song.id
        let targetSourceID = song.sourceID
        let targetFilePath = song.filePath
        do {
            return try await reader.read { catalog in
                var sharedByAnotherSong = false
                try catalog.forEachSong(.everything) { _, retained in
                    guard retained.sourceID == targetSourceID, retained.id != targetID else { return true }
                    if excludingSameFilePath, retained.filePath == targetFilePath { return true }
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
