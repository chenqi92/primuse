import Foundation
import PrimuseKit

extension TVSourceScanner {
    func scanTingReader(
        source: MusicSource,
        credential: SourceCredential?,
        onSong: (Song) async throws -> Void
    ) async throws {
        let client = TingReaderServiceClient(source: source, credential: credential)
        let excluded = Set(source.excludedServerLibraryIDs)
        let libraries = try await client.libraries().filter { !excluded.contains($0.id) }
        let librariesByID = Dictionary(libraries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let books = try await client.books().filter { librariesByID[$0.libraryID] != nil }
        SpokenWordServerIntroOutroCache.replace(
            sourceID: source.id,
            with: Dictionary(books.map { ($0.id, $0.skip) }, uniquingKeysWith: { first, _ in first })
        )
        var emittedCount = 0
        for book in books {
            try Task.checkCancellation()
            guard let library = librariesByID[book.libraryID] else { continue }
            let song = book.catalogBookEntrySong(
                sourceID: source.id,
                isPodcast: library.libraryType == TingReaderAPIProtocol.rssLibraryType
            )
            emittedCount += 1
            try await onSong(song)
            indexed = emittedCount
            currentFile = song.title
        }
        if let recent = try? await client.recentProgress(), !recent.isEmpty {
            var progress: [SpokenWordStore.ServerProgress] = []
            for rec in recent {
                let p = rec.progress
                let chID = TVScanPipelinePolicy.canonicalSongID(
                    TingReaderCatalogBook.songID(sourceID: source.id, chapterID: rec.chapterID)
                )
                progress.append((chID, p.position, p.duration, p.isFinished, p.updatedAt))
                if !p.isFinished {
                    let bookID = TVScanPipelinePolicy.canonicalSongID(
                        TingReaderAPIProtocol.catalogEntrySongID(sourceID: source.id, bookID: rec.bookID)
                    )
                    progress.append((bookID, max(1, p.position), max(p.duration * 2, 1), false, p.updatedAt))
                }
            }
            await Self.adoptListeningProgress(progress, service: "Ting Reader")
        }
    }
}
