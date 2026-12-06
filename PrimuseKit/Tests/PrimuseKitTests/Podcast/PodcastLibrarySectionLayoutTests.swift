import Foundation
import Testing
@testable import PrimuseKit

@Suite("Podcast page section order and visibility")
struct PodcastLibrarySectionLayoutTests {
    @Test("Nothing stored shows every section in the default order and stores nothing")
    func emptyStorageIsDefault() {
        let layout = PodcastLibrarySectionLayout.decode("")
        #expect(layout.visibleSections == [
            .rememberedQueue, .myShows, .continueListening, .smartPlaylists,
            .latestEpisodes, .likedEpisodes, .localShows, .listeningStats,
        ])
        #expect(layout.isDefault)
        #expect(layout.encoded.isEmpty)
    }

    @Test("A library with only file or server podcasts opens its shows, remembered queue, continue listening, liked episodes and stats")
    func libraryShowsWithoutSubscriptions() {
        let layout = PodcastLibrarySectionLayout()
        #expect(layout.visibleSections(hasSubscriptions: false, hasLibraryEpisodes: true) == [
            .rememberedQueue, .myShows, .continueListening, .likedEpisodes, .listeningStats,
        ])
        #expect(!layout.visibleSections(hasSubscriptions: false, hasLibraryEpisodes: true).contains(.smartPlaylists))
        #expect(layout.visibleSections(hasSubscriptions: false, hasLibraryEpisodes: false).isEmpty)
        #expect(layout.visibleSections(hasSubscriptions: true, hasLibraryEpisodes: true) == layout.visibleSections)
    }

    @Test("Remembered queue and listening stats sections can be hidden, reordered, and upgraded from older archives")
    func rememberedQueueAndListeningStatsCanHideAndReorder() {
        var layout = PodcastLibrarySectionLayout()
        #expect(PodcastLibrarySection.rememberedQueue.canHide)
        #expect(PodcastLibrarySection.listeningStats.canHide)
        #expect(layout.isVisible(.rememberedQueue))
        #expect(layout.isVisible(.listeningStats))

        layout.setVisible(false, for: .rememberedQueue)
        layout.setVisible(false, for: .listeningStats)
        #expect(!layout.isVisible(.rememberedQueue))
        #expect(!layout.isVisible(.listeningStats))
        #expect(!layout.visibleSections(hasSubscriptions: true, hasLibraryEpisodes: false).contains(.rememberedQueue))
        #expect(!layout.visibleSections(hasSubscriptions: true, hasLibraryEpisodes: false).contains(.listeningStats))
        #expect(!layout.visibleSections(hasSubscriptions: false, hasLibraryEpisodes: true).contains(.rememberedQueue))
        #expect(!layout.visibleSections(hasSubscriptions: false, hasLibraryEpisodes: true).contains(.listeningStats))

        let decoded = PodcastLibrarySectionLayout.decode(layout.encoded)
        #expect(decoded == layout)
        #expect(!decoded.isVisible(.rememberedQueue))
        #expect(!decoded.isVisible(.listeningStats))

        let legacy = PodcastLibrarySectionLayout.decode(
            #"{"hidden":[],"order":["myShows","continueListening","latestEpisodes","likedEpisodes","localShows"]}"#
        )
        #expect(legacy.order == [
            .rememberedQueue, .myShows, .continueListening, .smartPlaylists,
            .latestEpisodes, .likedEpisodes, .localShows, .listeningStats,
        ])
        #expect(legacy.isVisible(.rememberedQueue))
        #expect(legacy.isVisible(.listeningStats))
    }

    @Test("Smart playlists section can be hidden and reordered via section layout")
    func smartPlaylistsCanHideAndReorder() {
        var layout = PodcastLibrarySectionLayout()
        #expect(PodcastLibrarySection.smartPlaylists.canHide)
        #expect(layout.isVisible(.smartPlaylists))
        layout.setVisible(false, for: .smartPlaylists)
        #expect(!layout.isVisible(.smartPlaylists))
        #expect(!layout.visibleSections(hasSubscriptions: true, hasLibraryEpisodes: false).contains(.smartPlaylists))

        let decoded = PodcastLibrarySectionLayout.decode(layout.encoded)
        #expect(decoded == layout)
        #expect(!decoded.isVisible(.smartPlaylists))

        // Older archives restore the missing sections at their default neighbours.
        let legacy = PodcastLibrarySectionLayout.decode(
            #"{"hidden":[],"order":["myShows","continueListening","latestEpisodes","likedEpisodes","localShows"]}"#
        )
        #expect(legacy.order == [
            .rememberedQueue, .myShows, .continueListening, .smartPlaylists,
            .latestEpisodes, .likedEpisodes, .localShows, .listeningStats,
        ])
        #expect(legacy.isVisible(.smartPlaylists))
    }

    @Test("Hiding library shows in a mixed library preserves the only show entry after the last unsubscribe")
    func lastSubscriptionRemoved() {
        var layout = PodcastLibrarySectionLayout(
            order: [.likedEpisodes, .myShows],
            hidden: [.localShows, .rememberedQueue, .listeningStats]
        )
        #expect(!layout.visibleSections(hasSubscriptions: true, hasLibraryEpisodes: true).contains(.localShows))
        #expect(layout.visibleSections(hasSubscriptions: false, hasLibraryEpisodes: true) == [
            .likedEpisodes, .myShows, .continueListening,
        ])
        layout.setVisible(false, for: .likedEpisodes)
        #expect(layout.visibleSections(hasSubscriptions: false, hasLibraryEpisodes: true) == [.myShows, .continueListening])
    }

    @Test("Moving liked episodes above latest episodes round-trips through storage")
    func moveRoundTrips() {
        var layout = PodcastLibrarySectionLayout()
        // List onMove: drag index 5 (liked) to before index 4 (latest).
        layout.move(fromOffsets: IndexSet(integer: 5), toOffset: 4)
        #expect(layout.order == [
            .rememberedQueue, .myShows, .continueListening, .smartPlaylists,
            .likedEpisodes, .latestEpisodes, .localShows, .listeningStats,
        ])
        let restored = PodcastLibrarySectionLayout.decode(layout.encoded)
        #expect(restored == layout)
    }

    @Test("Moving down uses the onMove destination convention")
    func moveDown() {
        var layout = PodcastLibrarySectionLayout()
        // Drag the first row below the third: destination is the index after it.
        layout.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        #expect(layout.order == [
            .myShows, .continueListening, .rememberedQueue, .smartPlaylists,
            .latestEpisodes, .likedEpisodes, .localShows, .listeningStats,
        ])
    }

    @Test("My shows cannot be hidden; other sections can")
    func myShowsStaysVisible() {
        var layout = PodcastLibrarySectionLayout()
        layout.setVisible(false, for: .myShows)
        layout.setVisible(false, for: .localShows)
        #expect(layout.isVisible(.myShows))
        #expect(!layout.isVisible(.localShows))
        #expect(!layout.visibleSections.contains(.localShows))

        // A hand-edited or older archive hiding my shows is ignored.
        let decoded = PodcastLibrarySectionLayout.decode(#"{"hidden":["myShows","likedEpisodes"],"order":[]}"#)
        #expect(decoded.isVisible(.myShows))
        #expect(!decoded.isVisible(.likedEpisodes))
    }

    @Test("Unknown and duplicate names are dropped, missing sections come back next to their neighbour")
    func archiveIsNormalised() {
        let decoded = PodcastLibrarySectionLayout.decode(
            #"{"hidden":["retired"],"order":["likedEpisodes","likedEpisodes","retired","myShows","latestEpisodes"]}"#
        )
        // Missing sections are restored beside their default neighbours.
        #expect(decoded.order == [
            .rememberedQueue, .likedEpisodes, .localShows, .listeningStats,
            .myShows, .continueListening, .smartPlaylists, .latestEpisodes,
        ])
        #expect(decoded.hidden.isEmpty)
    }

    @Test("A corrupt archive falls back to the default")
    func corruptArchive() {
        #expect(PodcastLibrarySectionLayout.decode("not json").isDefault)
    }
}
