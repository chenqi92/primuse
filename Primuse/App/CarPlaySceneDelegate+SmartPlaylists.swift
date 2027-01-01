#if os(iOS)
@preconcurrency import CarPlay
import PrimuseKit
import UIKit

/// 车机「歌单」里的智能歌单:点开照普通歌单那样列出命中的歌,「全部播放」「随机播放」与普通歌单一致;
/// 设成点集合直接播时按命中的 id 排队,不取整张歌单的歌曲行。
extension CarPlaySceneDelegate {
    /// 「歌单」标签页与「资料库 › 歌单」:普通歌单在前(最近改过的在前),智能歌单另起一组接在后面;
    /// 两组合计不超过车机的条数上限(`CarPlayPlaylistListPolicy`)。歌单页里藏起来的不列(#589)。
    func playlistsSections(browseOnly: Bool = false) -> [CPListSection] {
        let library = AppServices.shared.musicLibrary
        let hidden = PlaylistHiddenState.shared
        // 「不喜欢的歌」和「我喜欢」一样混在歌单里按最近改过的排;有歌、没在设置里藏起来时才列。
        let disliked = library.listedDislikedPlaylist(
            showsInPlaylistList: DislikedSongsPlaylistPolicy.showsInPlaylistList(in: .standard)
        )
        let list = CarPlayPlaylistListPolicy.arrange(
            playlists: hidden.visible(library.playlists) + (disliked.map { [$0] } ?? []),
            smartPlaylists: hidden.visible(library.smartPlaylists),
            limit: CPListTemplate.maximumItemCount
        )
        let playlists = list.playlists.map { playlistEntry($0, browseOnly: browseOnly) }
        let smart = list.smartPlaylists.map { smartPlaylistEntry($0, browseOnly: browseOnly) }
        let titled = !playlists.isEmpty && !smart.isEmpty
        return collectionSections(playlists, title: titled ? String(localized: "playlists_section") : nil)
            + collectionSections(smart, title: String(localized: "smart_playlists_section"))
    }

    /// 行上的副标题与手机歌单页一样(规则几条 / AI 选了几首),不为了一个数在车机上把每张智能歌单都匹配一遍。
    func smartPlaylistEntry(_ smart: SmartPlaylist, browseOnly: Bool = false) -> CollectionEntry {
        let isAI = smart.effectiveKind == .ai
        let subtitle = isAI
            ? songCountText(smart.aiConfiguration?.selections.count ?? 0)
            : LibraryCountText.rules(smart.ruleCount)
        return CollectionEntry(title: smart.name, subtitle: subtitle,
                               symbol: isAI ? "sparkles" : "slider.horizontal.3") { [weak self] in
            guard let self else { return }
            guard let current = AppServices.shared.musicLibrary.smartPlaylists.first(where: { $0.id == smart.id }) else {
                self.presentPlayFailureAlert(songTitle: smart.name)
                return
            }
            if !browseOnly && self.layout.playsCollectionsDirectly {
                self.playSmartPlaylist(current.id, title: current.name)
            } else {
                self.pushSmartPlaylistDetail(current)
            }
        }
    }

    func pushSmartPlaylistDetail(_ smart: SmartPlaylist) {
        let template = CPListTemplate(title: smart.name, sections: smartPlaylistDetailSections(smartID: smart.id))
        template.userInfo = DetailContext.smartPlaylist(smart.id)
        template.emptyViewTitleVariants = [String(localized: "smart_playlist_no_matches")]
        safePush(template, label: "SmartPlaylistDetail")
    }

    /// 命中的歌照智能歌单自己的排序列(主线程外在目录上匹配,歌只取前 5,000 首);还没算好时摆「正在准备」。
    func smartPlaylistDetailSections(smartID: String) -> [CPListSection] {
        let library = AppServices.shared.musicLibrary
        guard let songs = CarPlayCatalogLists.shared.smartPlaylistSongs(smartID, in: library) else {
            return CarPlayArtistLists.preparingSections
        }
        guard !songs.isEmpty else { return [] }
        let items = songs.prefix(max(0, CPListTemplate.maximumItemCount - 2)).enumerated().map { idx, song in
            songItem(song, ordinal: idx + 1, queueProvider: { (songs, idx) }, loadsArtwork: CarPlayArtworkLoadPolicy.shouldLoad(index: idx), from: .playlist(smartID))
        }
        return [CPListSection(items: collectionPlaybackItems(songs, donating: .playlist(id: smartID)) + items)]
    }

    /// 点智能歌单直接播:按命中的 id 排队(同 Siri 点智能歌单),一首能放的都没有、或目录此刻答不了时提示放不了。
    func playSmartPlaylist(_ smartID: String, title: String) {
        let library = AppServices.shared.musicLibrary
        performGuardedPlaybackLookup(
            lookup: {
                await library.playbackMemberIDs(ofPlaylistOrSmart: smartID)
            },
            onResult: { delegate, ids in
                guard let ids else { return delegate.presentPlayFailureAlert(songTitle: title) }
                delegate.playSmartPlaylistIDs(ids, smartID: smartID, title: title, shuffled: false)
            }
        )
    }

    /// 智能歌单命中的歌比列表读出来的多(读满了一批)时,「全部播放」「随机播放」按命中的全部 id 排队,
    /// 不只放列出来的这一批(同普通歌单的 `playsLargePlaylistByIDs`)。
    func playsLargeSmartPlaylistByIDs(_ smartID: String, title: String, shuffled: Bool) -> Bool {
        let library = AppServices.shared.musicLibrary
        guard library.smartPlaylists.contains(where: { $0.id == smartID }) else { return false }
        performGuardedPlaybackLookup(
            lookup: {
                await library.playbackMemberIDs(ofPlaylistOrSmart: smartID)
            },
            onResult: { delegate, ids in
                guard let ids else { return delegate.presentPlayFailureAlert(songTitle: title) }
                delegate.playSmartPlaylistIDs(ids, smartID: smartID, title: title, shuffled: shuffled)
            }
        )
        return true
    }

    private func playSmartPlaylistIDs(_ ids: [String], smartID: String, title: String, shuffled: Bool) {
        SiriMediaInteractionDonor.donate(.playlist(id: smartID), shuffled: shuffled)
        AppServices.shared.playerService.shuffleEnabled = shuffled
        presentPlayback(failureTitle: title) { player in
            await player.play(queueIDs: ids, order: shuffled ? .shuffled : .asGiven, from: .playlist(smartID), caller: "CarPlay")
        }
    }
}
#endif
