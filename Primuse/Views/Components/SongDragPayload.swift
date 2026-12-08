import Foundation
import PrimuseKit
import SwiftUI

/// 从歌曲列表拖出去的歌(拖到侧栏的歌单、在歌单里拖动调先后)。剪贴板上是一行文字:前缀加歌曲 id 的 JSON 数组,
/// 别的 App 收到的只是这行文字。一次最多拖物化上限那么多首,再多就不让拖。
enum SongDragPayload {
    static let prefix = "primuse-songs:"
    static let maxSongs = LibraryScale.maxMaterializedRows

    static func encode(_ songIDs: [String]) -> String? {
        guard !songIDs.isEmpty, songIDs.count <= maxSongs,
              let data = try? JSONEncoder().encode(songIDs),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return prefix + json
    }

    static func decode(_ text: String) -> [String]? {
        guard text.hasPrefix(prefix),
              let data = text.dropFirst(prefix.count).data(using: .utf8),
              let ids = try? JSONDecoder().decode([String].self, from: data),
              !ids.isEmpty, ids.count <= maxSongs else { return nil }
        return ids
    }

    /// 放下来的几段文字里第一段认得出的。
    static func decode(_ texts: [String]) -> [String]? {
        texts.lazy.compactMap { decode($0) }.first
    }

    /// 拖哪几首:拖的是选中的那几首之一、又选了不止一首时拖全部选中的(按列表先后;列表还没给全时照选中的);
    /// 否则只拖这一首。
    @MainActor
    static func songIDs(dragging songID: String, selection: SongSelectionModel, orderedIDs: () -> [String]) -> [String] {
        guard selection.count > 1, selection.contains(songID) else { return [songID] }
        let ordered = selection.orderedSelectedIDs(in: orderedIDs())
        return ordered.count == selection.count ? ordered : Array(selection.selectedIDs)
    }
}

/// 拖动时跟着指针的那一小块。拖动预览在独立的宿主里画,读不到注入的曲库、音乐源,所以只画传进来的字。
struct SongDragPreview: View {
    let count: Int

    var body: some View {
        Label {
            Text(verbatim: String(format: String(localized: "carplay_playlist_song_count_format"), count))
        } icon: {
            Image(systemName: count > 1 ? "music.note.list" : "music.note")
        }
        .font(.system(size: 12, weight: .semibold))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
    }
}

#if os(macOS)
/// Mac 上歌曲行可以拖出去(`songSelectable` 给每一行挂上)。拖的内容在按下拖动那一刻才算,建行时不读选择。
struct MacSongRowDragSource: ViewModifier {
    let songID: String
    let selection: SongSelectionModel
    let orderedIDs: () -> [String]

    func body(content: Content) -> some View {
        content.draggable(
            SongDragPayload.encode(SongDragPayload.songIDs(dragging: songID, selection: selection, orderedIDs: orderedIDs)) ?? ""
        ) {
            SongDragSelectionPreview(songID: songID, selection: selection)
        }
    }
}

/// 拖动预览里的首数:拖的是选中的几首之一时是选中的首数,否则一首。只读传进来的选择模型,不读环境。
private struct SongDragSelectionPreview: View {
    let songID: String
    let selection: SongSelectionModel

    var body: some View {
        SongDragPreview(count: selection.count > 1 && selection.contains(songID) ? selection.count : 1)
    }
}
#endif
