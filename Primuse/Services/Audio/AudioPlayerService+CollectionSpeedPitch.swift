import Foundation
import PrimuseKit

/// 整张歌单、专辑的速度与升降调(#743)在播放器里的用法。
///
/// 从那张歌单、专辑点播时,队列里属于它的歌按它的那一份放。先看这首歌自己的(「只用于这首歌」),再看歌单、专辑的,
/// 都没有才是通用值。「下一首播放」插进来的别处的歌不算;换到别处点播就不再用。
///
/// 正在放的那首按它开始放时的来处算(`SongSpeedPitchState.playingCollection`):点了别的歌单、新的一首还没接上之前,
/// 还听得见的这首不跟着变。
extension AudioPlayerService {
    private static let collectionKey = "primuse.speedPitch.playingCollection.v1"
    private static let collectionDefaults = PlaybackProgressDefaults.migrating([collectionKey])

    /// 上次退出时队列是从哪里放的;重启后接着放恢复出来的队列时还用得上。
    static func restoredSpeedPitchCollection() -> SpeedPitchCollection? {
        collectionDefaults.string(forKey: collectionKey).flatMap(SpeedPitchCollection.init(key:))
    }

    // MARK: - 队列换了

    /// 队列整个换了(`installQueue`):从哪里放的先当作不知道,点播的那条路随后在同一拍里补上。中间不该让引擎
    /// 来回跳一下,等这一拍走完再看。
    func speedPitchQueueReplaced() {
        setSpeedPitchCollection(nil)
        Task { @MainActor [weak self] in self?.settleSpeedPitchCollection() }
    }

    /// 点播装好了队列(`songloftQueueInstalled` 之后)。没说从哪里放的、整队又都是同一张专辑的(Siri、小组件、
    /// 首页卡片放一张专辑),就算从那张专辑放的。
    func speedPitchQueueInstalled(from collection: SpeedPitchCollection?) {
        setSpeedPitchCollection(collection ?? soleAlbumOfQueue)
        settleSpeedPitchCollection()
    }

    private var soleAlbumOfQueue: SpeedPitchCollection? {
        guard queueEntries.count > 1, queueContinuation == nil,
              let albumID = queueEntries.first?.song.albumID,
              queueEntries.allSatisfy({ $0.song.albumID == albumID }) else { return nil }
        return .album(albumID)
    }

    private func setSpeedPitchCollection(_ collection: SpeedPitchCollection?) {
        let state = transitionBoundary.songSpeedPitch
        guard state.queueCollection != collection else { return }
        state.queueCollection = collection
        if let collection {
            Self.collectionDefaults.set(collection.key, forKey: Self.collectionKey)
        } else {
            Self.collectionDefaults.removeObject(forKey: Self.collectionKey)
        }
    }

    /// 换了队列、放着的还是同一首(点的正是它):来处变了,速度可能也跟着变。换成别的歌时由换歌那一步来定。
    private func settleSpeedPitchCollection() {
        let state = transitionBoundary.songSpeedPitch
        guard state.playingCollection != state.queueCollection,
              let song = currentSong, queueEntries.indices.contains(currentIndex),
              queueEntries[currentIndex].song.id == song.id else { return }
        state.playingCollection = state.queueCollection
        guard !songSpeedPitchStore.isEmpty else { return }
        // 上一首还没淡完时改不得,等它淡完(同 `settle`)。
        if committedCrossfade == nil { speedPitchSourceDidChange() } else { state.settlesAfterCrossfade = true }
    }

    // MARK: - 用哪一份

    /// `song` 此刻属于哪张整个设过的歌单、专辑,和它的值。自己单独设过的歌也照给,由调用方先看自己的。
    func collectionSpeedPitch(for song: Song?) -> (collection: SpeedPitchCollection, value: MusicSpeedPitch)? {
        guard let song, !songSpeedPitchStore.collections.isEmpty else { return nil }
        let state = transitionBoundary.songSpeedPitch
        let isPlaying = song.id == (state.playing ?? currentSong)?.id
        guard let collection = isPlaying ? state.playingCollection : state.queueCollection,
              let value = songSpeedPitchStore.value(for: collection),
              SongSpeedPitchAvailability.supports(song), belongs(song, to: collection) else { return nil }
        return (collection, value)
    }

    /// 智能歌单没有便宜的成员表,从它点播的这一段都算(同歌单记住听到哪)。
    private func belongs(_ song: Song, to collection: SpeedPitchCollection) -> Bool {
        switch collection.kind {
        case .album: return song.albumID == collection.id
        case .playlist:
            guard let library else { return false }
            return library.contains(songID: song.id, inPlaylist: collection.id)
                || library.allSmartPlaylists.contains { $0.id == collection.id && !$0.isDeleted }
        }
    }

    /// 这首歌不看自己那份时该用的值,和改它时写到哪里。
    var baseSpeedPitch: MusicSpeedPitch {
        get { collectionSpeedPitch(for: currentSong)?.value ?? playbackSettings.musicSpeedPitch }
        set {
            if let collection = collectionSpeedPitch(for: currentSong)?.collection {
                songSpeedPitchStore.set(newValue, for: collection)
            } else {
                playbackSettings.musicSpeedPitch = newValue
            }
        }
    }
}

#if os(iOS)
extension SpeedPitchCollection {
    /// 车机、Siri 整张播放时记下的那张歌单、专辑。
    init?(_ donation: SiriMediaDonationContainer?) {
        switch donation {
        case .playlist(let id): self = .playlist(id)
        case .album(let id): self = .album(id)
        case nil: return nil
        }
    }
}
#endif
