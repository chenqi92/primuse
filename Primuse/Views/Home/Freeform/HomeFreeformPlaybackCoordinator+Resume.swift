#if os(iOS) || os(macOS)
import Foundation
import PrimuseKit

extension HomeFreeformPlaybackCoordinator {
    static func blockResumeID(_ blockID: String) -> String {
        "\(PlaylistResumeTracking.freeformContainerPrefix)block:\(blockID)"
    }

    static func sliceResumeID(_ destination: HomeFreeformSliceDestination) -> String {
        "\(PlaylistResumeTracking.freeformContainerPrefix)slice:\(destination.id)"
    }

    static func itemResumeID(_ item: HomeFreeformCardItem) -> String? {
        switch item.payload {
        case .playlist(let playlist, _):
            return playlist.id
        case .smartPlaylist(let smart, _):
            return smart.id
        case .album(let album):
            return "\(PlaylistResumeTracking.freeformContainerPrefix)album:\(album.id)"
        case .artist(let artist):
            return "\(PlaylistResumeTracking.freeformContainerPrefix)artist:\(artist.id)"
        case .slice(let destination, _):
            return sliceResumeID(destination)
        case .song, .listeningIntent, .radio, .audiobook, .podcastShow, .libraryPodcastShow:
            return nil
        }
    }

    static func resumeOffer(
        containerID: String,
        songIDs: [String],
        player: AudioPlayerService,
        ledger: PlaylistResumeLedger = .shared
    ) -> PlaylistResumePolicy.Offer? {
        guard !songIDs.isEmpty else { return nil }
        return PlaylistResumePolicy.offer(
            point: ledger.point(for: containerID),
            songIDs: songIDs,
            currentSongID: player.currentSong?.id
        )
    }

    static func hasSavedResumePoint(
        for item: HomeFreeformCardItem,
        ledger: PlaylistResumeLedger = .shared
    ) -> Bool {
        guard let containerID = itemResumeID(item) else { return false }
        return ledger.point(for: containerID) != nil
    }

    static func playTrackableSongIDs(
        _ ids: [String],
        containerID: String,
        startingWith chosenSong: Song? = nil,
        shuffled: Bool = false,
        player: AudioPlayerService
    ) {
        guard !ids.isEmpty else { return }
        let recentItem: RecentPlaybackItem?
        if containerID.hasPrefix(PlaylistResumeTracking.freeformContainerPrefix) {
            player.beginFreeformResumeContainer(containerID)
            recentItem = nil
        } else {
            player.beginFreeformResumeContainer(nil)
            recentItem = RecentPlaybackItem(kind: .playlist, entityID: containerID)
        }
        if let chosenSong, !shuffled, let index = ids.firstIndex(of: chosenSong.id) {
            player.shuffleEnabled = false
            SiriMediaInteractionDonor.donate(song: chosenSong)
            Task {
                await player.play(
                    queueIDs: ids,
                    startingAt: index,
                    order: .rotatedToStart,
                    playableOnly: false,
                    recentItem: recentItem
                )
            }
            return
        }
        player.shuffleEnabled = shuffled
        if let chosenSong {
            SiriMediaInteractionDonor.donate(song: chosenSong)
        }
        Task {
            await player.play(
                queueIDs: ids,
                order: shuffled ? .shuffled : .asGiven,
                recentItem: recentItem
            )
        }
    }

    static func resumeTrackableSongIDs(
        _ ids: [String],
        containerID: String,
        offer: PlaylistResumePolicy.Offer,
        player: AudioPlayerService
    ) {
        guard ids.indices.contains(offer.index) else { return }
        PlaylistResumeRecorder.shared.arm(
            playlistID: containerID,
            songID: offer.songID,
            position: offer.position
        )
        let recentItem: RecentPlaybackItem?
        if containerID.hasPrefix(PlaylistResumeTracking.freeformContainerPrefix) {
            player.beginFreeformResumeContainer(containerID)
            recentItem = nil
        } else {
            player.beginFreeformResumeContainer(nil)
            recentItem = RecentPlaybackItem(kind: .playlist, entityID: containerID)
        }
        player.shuffleEnabled = false
        Task {
            await player.play(
                queueIDs: ids,
                startingAt: offer.index,
                order: .asGiven,
                playableOnly: false,
                startsAtChosenSong: true,
                recentItem: recentItem
            )
        }
    }

    static func resumeItem(
        _ item: HomeFreeformCardItem,
        within blockPlayableIDs: [String],
        library: MusicLibrary,
        player: AudioPlayerService,
        radioStore: RadioStationsStore
    ) {
        guard let containerID = itemResumeID(item) else {
            playItem(item, within: blockPlayableIDs, shuffled: false, library: library, player: player, radioStore: radioStore)
            return
        }
        func startOrResume(_ ids: [String]) {
            guard !ids.isEmpty else { return }
            if let offer = resumeOffer(containerID: containerID, songIDs: ids, player: player) {
                resumeTrackableSongIDs(ids, containerID: containerID, offer: offer, player: player)
            } else {
                playTrackableSongIDs(ids, containerID: containerID, shuffled: false, player: player)
            }
        }
        switch item.payload {
        case .slice(_, let songIDs):
            startOrResume(songIDs)
        case .playlist(let playlist, _):
            let removed = library.locallyRemovedMirrorSongs(in: playlist.id)
            let ids = library.songIDs(forPlaylist: playlist.id).filter { !removed.contains($0) }
            startOrResume(ids)
        case .smartPlaylist(let smart, _):
            Task {
                let ids = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: PlayHistoryStore.shared)
                startOrResume(ids)
            }
        case .album(let album):
            Task {
                guard let reader = PlaybackCatalogAccess.reader(for: library),
                      let ids = try? await reader.read({ catalog -> [String] in
                          let rows = try catalog.albumSongRowList(albumID: album.id).rowids
                          return try catalog.songs(rowids: rows).map(\.id)
                      }), !ids.isEmpty else { return }
                startOrResume(ids)
            }
        case .artist(let artist):
            Task {
                guard let reader = PlaybackCatalogAccess.reader(for: library),
                      let ids = try? await reader.read({ catalog -> [String] in
                          let rows = try catalog.artistSongRowList(artistID: artist.id).rowids
                          return try catalog.songs(rowids: Array(rows.prefix(300))).map(\.id)
                      }), !ids.isEmpty else { return }
                startOrResume(ids)
            }
        default:
            playItem(item, within: blockPlayableIDs, shuffled: false, library: library, player: player, radioStore: radioStore)
        }
    }
}
#endif
