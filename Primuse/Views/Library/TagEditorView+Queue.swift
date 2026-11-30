import SwiftUI
import PrimuseKit

struct TagEditorQueueSheet: View {
    @Environment(MusicLibrary.self) private var library

    let song: Song
    let anchor: Song
    let onNavigate: (Song) -> Void

    // crash-pattern: allow library-array-property bounded songs in the same directory for TagEditor navigation
    @State private var queue: [Song] = []

    var body: some View {
        TagEditorView(song: song, queue: queue, onNavigate: onNavigate)
            .task(id: [anchor.id, anchor.filePath, song.id]) {
                guard let answer = await SongTagEditorQueue.queue(for: anchor, library: library), !Task.isCancelled else { return }
                if queue != answer { queue = answer }
            }
    }
}

@MainActor
enum SongTagEditorQueue {
    static var catalogSongLimit = LibraryScale.maxMaterializedRows

    static func queue(for song: Song, library: MusicLibrary) async -> [Song]? {
        guard let prefix = directoryPrefix(of: song) else { return [] }
        guard let reader = library.readableCatalogReader else { return nil }
        let sourceID = song.sourceID
        let directory = AlbumArtistInferencePolicy.directory(ofPath: song.filePath)
        let limit = max(1, min(catalogSongLimit, LibraryScale.maxMaterializedRows))
        do {
            let rows = try await reader.read { catalog in
                try catalog.directorySongs(sourceID: sourceID, directory: directory, scope: .visible, limit: limit)
            }
            guard let rows else { return nil }
            return ordered(siblings(of: song, prefix: prefix, in: rows))
        } catch {
            plog("⚠️ Tag editor queue from the catalog failed: \(error)")
            return nil
        }
    }

    nonisolated static func directoryPrefix(of song: Song) -> String? {
        let directory = (song.filePath as NSString).deletingLastPathComponent
        guard !directory.isEmpty else { return nil }
        return directory.hasSuffix("/") ? directory : directory + "/"
    }

    nonisolated static func siblings(of song: Song, prefix: String, in candidates: [Song]) -> [Song] {
        candidates.filter { candidate in
            guard candidate.sourceID == song.sourceID,
                  candidate.filePath.hasPrefix(prefix) else { return false }
            return !candidate.filePath.dropFirst(prefix.count).contains("/")
        }
    }

    nonisolated static func ordered(_ siblings: [Song]) -> [Song] {
        guard siblings.count > 1 else { return [] }
        return siblings.sorted {
            ($0.filePath as NSString).lastPathComponent
                .localizedStandardCompare(($1.filePath as NSString).lastPathComponent)
                == .orderedAscending
        }
    }
}
