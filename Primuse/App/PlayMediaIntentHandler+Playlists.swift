#if os(iOS)
@preconcurrency import Intents
import PrimuseKit

extension PlayMediaIntentHandler {
    /// 点名的歌单按成员 id 放:不把歌单取成歌曲数组(歌单可以有几万首)。「接着放」「稍后放」按 id 插队列,
    /// 其余立即开始;筛可播、打乱、取第一窗都在后台(`play(queueIDs:)`)。
    @MainActor
    static func playMemberIDs(
        _ ids: [String], of playlistID: String, shouldShuffle: Bool, intent: INPlayMediaIntent, player: AudioPlayerService
    ) {
        switch intent.playbackQueueLocation {
        case .next where player.currentSong != nil:
            Task { @MainActor in _ = await player.insertNextInQueue(queueIDs: ids) }
        case .later where player.currentSong != nil:
            Task { @MainActor in await player.appendToQueue(queueIDs: ids) }
        default:
            player.shuffleEnabled = shouldShuffle
            Task { @MainActor in
                await player.play(
                    queueIDs: ids, order: shouldShuffle ? .shuffled : .asGiven, from: .playlist(playlistID), caller: "SiriKit"
                )
            }
        }
    }

    @MainActor
    static func playWholeLibrary(
        shouldShuffle: Bool, player: AudioPlayerService,
        completion: UncheckedBox<(INPlayMediaIntentResponse) -> Void>, startedAt: Date
    ) async {
        // 「播放音乐」:可播放的音乐(不含不喜欢的)在目录上拼成 id 列表、在主线程外打乱,
        // 只物化第一窗,同资料库「随机播放全部」。队列装上之前就答复 Siri(开始放远端
        // 的歌可能要几十秒,见 `handle` 里 `.songs` 的说明);一首能放的都没有时答复没找到。
        let library = AppServices.shared.musicLibrary
        let request = CatalogLibraryQueueRequest(
            order: shouldShuffle ? .shuffled : .asGiven,
            kinds: [.music],
            excludedIDs: library.dislikedSongIDs
        )
        let outcome = await player.queueLibraryFromCatalog(request, caller: "SiriKit") {
            player.shuffleEnabled = shouldShuffle
            respond(.success, completion: completion, startedAt: startedAt, detail: "library-queue")
        }
        switch outcome {
        case .installed:
            return
        case .superseded:
            // 准备的这一会儿又点了别的歌:那一个接着放,这次请求也算接下了。
            respond(.success, completion: completion, startedAt: startedAt, detail: "library-queue-superseded")
        case .nothingToPlay:
            respond(.failureUnknownMediaType, completion: completion, startedAt: startedAt, detail: "empty-queue")
        case .unavailable:
            respond(.failureUnknownMediaType, completion: completion, startedAt: startedAt, detail: "unresolved")
        }
    }
}
#endif
