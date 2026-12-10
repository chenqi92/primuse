#if os(tvOS)
import SwiftUI

/// 歌曲行尾那枚「不喜欢」标记（喜欢那颗心的位置），歌名同时压暗：整张专辑、整个歌单播放时会跳过它（#584）。
/// 和长按菜单里「不喜欢」用同一个符号。
struct TVSongDislikedMark: View {
    var body: some View {
        Image(systemName: "hand.thumbsdown.fill")
            .font(.system(size: 22))
            .foregroundStyle(TVColor.textFaint)
            .accessibilityLabel(Text("song_disliked_badge"))
    }
}
#endif
