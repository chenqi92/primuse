import Foundation
import PrimuseKit
import SwiftUI

/// List rows already carry catalog-materialized `Song` values; re-querying
/// `library.song(id:)` per row would register every row on
/// `visibleSongCollectionRevision` and hit SQLite on row-cache misses.
@MainActor
enum SongRowLatest {
    static func song(_ song: Song, library: MusicLibrary) -> Song {
        song
    }
}

/// Defers song row menu construction until the user opens a context menu or
/// trailing action menu, preventing per-row SQLite neighbor queries and
/// service subscriptions during scrolling.
struct SongRowDeferredMenuContent<Content: View>: View {
    private let build: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.build = content
    }

    var body: some View {
        build()
    }
}
