import Foundation
import PrimuseKit

extension AudioPlayerService {
    /// 起播、拖动后重建时打开输出（`AVAudioEngine.start`，底下是 kAUStartIO）。输出起不来跟正在放的这首无关：
    /// 耳机路由卡住、被通话或别的 App 占着时换哪首都一样起不来。按音频会话失败抛出，调用方停在这首、不往下跳 ——
    /// PM-T723VH 里有线耳机的输出一直报 'nope'，一首接一首失败、四分钟跳过九十首，看着像网盘连缓存好的歌都放不了。
    /// 停下时会话一并放掉，下次点播放重新激活。DoP 起不来照旧抛原错误：调用方改成 PCM 再试一次。
    func startOutputEngine(dsdMode: DSDPlaybackMode) throws {
        do {
            try audioEngine.start()
        } catch {
            guard dsdMode != .dop else { throw error }
            throw PlaybackAudioSessionFailure(error)
        }
    }

    /// 停在这首之后说一声为什么：不是这首歌坏了，是声音出不去。
    func showAudioOutputUnavailable() {
        showPlaybackError(String(localized: "playback_error_audio_output"))
    }
}
