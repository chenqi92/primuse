import PrimuseKit
import SwiftUI

/// 曲库读不出来时页面该说的话:不是「什么都没有」,而是读取失败、可以重试。
/// 用已有的文案(「获取失败」、「Primuse 还在载入资料库,请稍后再试」、「重试」),不新增字符串。
struct LibraryReadFailedView: View {
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("similar_failed", systemImage: "exclamationmark.triangle")
        } description: {
            Text("Primuse is still loading your library. Try again in a moment.")
        } actions: {
            Button("retry", action: retry)
        }
    }
}

/// 用户点了一个要先读曲库的动作(全部播放、加入歌单、下载……),读失败时告诉他,而不是什么都不发生。
@MainActor
enum LibraryReadFailureNotice {
    static let toastKey = "library.readFailed"

    static var message: String {
        String(localized: "Primuse is still loading your library. Try again in a moment.")
    }

    static func show() {
        PMToastPresenter.shared.show(PMToastItem(
            key: toastKey, message: message, systemImage: "exclamationmark.triangle", tone: .error
        ))
    }

    /// `ids` 是一次读的结果:nil 表示没读成(提示用户),空表示确实没有歌(没什么可做),其余交给 `body`。
    static func deliver(
        _ ids: [String]?,
        notify: @MainActor () -> Void = { show() },
        _ body: @MainActor ([String]) -> Void
    ) {
        guard let ids else {
            notify()
            return
        }
        guard !ids.isEmpty else { return }
        body(ids)
    }
}

/// 手动改专辑的发行类别:登记按专辑和按歌各记一份,要靠专辑里的歌 id 写。歌读不出来(nil)时不写,
/// 否则会写进一条没有歌 id 的记录(按歌记的那些选择不更新、「恢复自动」也清不掉),并告诉用户。
@MainActor
enum AlbumReleaseCategoryWriter {
    @discardableResult
    static func set(
        _ category: AlbumReleaseCategory, selected: Bool, album: Album, songs: [Song]?,
        store: AlbumReleaseCategoryStore, notify: @MainActor () -> Void = { LibraryReadFailureNotice.show() }
    ) -> Bool {
        guard let songs else {
            notify()
            return false
        }
        var updated = store.categories(album: album, songs: songs)
        if selected { updated.insert(category) } else { updated.remove(category) }
        if updated.isEmpty { updated = [category] }
        store.set(updated, albumID: album.id, songIDs: songs.map(\.id))
        return true
    }

    @discardableResult
    static func setAutomatic(
        album: Album, songs: [Song]?, store: AlbumReleaseCategoryStore,
        notify: @MainActor () -> Void = { LibraryReadFailureNotice.show() }
    ) -> Bool {
        guard let songs else {
            notify()
            return false
        }
        store.set(nil, albumID: album.id, songIDs: songs.map(\.id))
        return true
    }
}
