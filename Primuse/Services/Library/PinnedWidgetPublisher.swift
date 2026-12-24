#if os(iOS)
import CoreGraphics
import Foundation
import ImageIO
import PrimuseKit
import UIKit
import WidgetKit

/// 「收藏」小组件的内容：资料库「收藏」里排在前面的几项，按收藏顺序写进 App Group。
///
/// 收藏、喜欢、歌单、封面覆盖和曲库目录变了以后停一下再发；画出来一样时不重写、不刷新小组件。
/// 哪几项在、叫什么与资料库「收藏」货架同一份答案（`LibraryHubPins.exists`）：目录此刻答不了时
/// 不发，留着上一份。收藏的目录要整份目录索引才认得出，小组件不为它去建，跳过。
/// 封面按「这一项此刻用哪张图」记着，同一次启动里不重复解码；没取到的隔一段时间再试。
@MainActor
final class PinnedWidgetPublisher {
    static let shared = PinnedWidgetPublisher()

    private static let debounce: Duration = .seconds(2)
    /// 大号小组件里一格封面最大约 100pt，三倍屏。
    private static let coverPixelSize = 300
    private static let coverRetryInterval: TimeInterval = 30 * 60

    private weak var library: MusicLibrary?
    private var observers: [NSObjectProtocol] = []
    private var pending: Task<Void, Never>?
    private var lastSignature: String?
    /// 收藏顺序与小组件设置；`UserDefaults` 每改一个键都发一次通知，只有这几样变了才重发。
    private var lastInputs: String?
    /// 封面文件名 → 写它时那一项的封面标识。
    private var writtenCovers: [String: String] = [:]
    /// 没取到封面的项上次去取的时间。
    private var coverAttempts: [String: Date] = [:]

    private struct Resolved {
        var item: PinnedWidgetSnapshot.Item
        var cover: CoverSource?
        /// 这张封面换了就不一样：封面覆盖的版本、歌单的修改时间。
        var coverIdentity: String
    }

    private enum CoverSource {
        case album(Album)
        case playlist(Playlist)
        case artist(Artist)
        case book(Song)
    }

    private init() {}

    func start(library: MusicLibrary) {
        guard self.library == nil else { return }
        self.library = library
        lastInputs = currentInputs()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .primuseLibraryFavoritesDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedule() }
        })
        // 在写偏好的那条线程上同步送达：不挂主队列，免得后台写偏好时等主线程。
        observers.append(center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in self?.inputsMayHaveChanged() }
        })
        // 后台时再对一遍：这次启动里刚缓存下来的封面补上。
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedule() }
        })
        observeLibrary()
        schedule()
    }

    private func currentInputs() -> String {
        [
            UserDefaults.standard.string(forKey: LibraryPinStorage.defaultsKey) ?? "",
            String(WidgetSettings.syncEnabled()),
            WidgetSettings.sharedDataScope().rawValue,
        ].joined(separator: "\u{1F}")
    }

    private func inputsMayHaveChanged() {
        let inputs = currentInputs()
        guard inputs != lastInputs else { return }
        lastInputs = inputs
        schedule()
    }

    private func observeLibrary() {
        guard let library else { return }
        withObservationTracking {
            _ = library.isReady
            _ = library.playlistCollectionRevision
            _ = library.artworkOverrideRevision
            if let revisions = library.catalogHost?.revisions {
                _ = revisions.isReadable
                _ = revisions.albums
                _ = revisions.artists
                _ = revisions.books
                _ = revisions.everything
            }
            _ = FavoriteCollectionStore.shared.catalogLikes.answer
            // 收藏的书第一次从目录问到时。
            _ = FavoriteBookCatalog.shared.books
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.schedule()
                self?.observeLibrary()
            }
        }
    }

    private func schedule() {
        pending?.cancel()
        pending = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled else { return }
            await self?.publish()
        }
    }

    private func publish() async {
        guard let library else { return }
        guard WidgetSettings.syncEnabled() else {
            clear()
            return
        }
        guard library.isUsable else { return }
        guard let playlists = await library.playlistsOffTheMain(),
              await FavoriteCollectionStore.shared.answersMembershipForReordering(library: library),
              !Task.isCancelled, library.isUsable,
              let resolved = resolvedItems(library: library, playlists: playlists) else { return }
        let scope = WidgetSettings.sharedDataScope()
        var items: [PinnedWidgetSnapshot.Item] = []
        var keptCovers: Set<String> = []
        var signature = ""
        for entry in resolved {
            var item = entry.item
            if scope.includesCover, let source = entry.cover {
                let fileName = PinnedWidgetPolicy.coverFileName(forPinID: item.id)
                if await writeCoverIfNeeded(source, fileName: fileName, identity: entry.coverIdentity, library: library) {
                    item.coverImageName = fileName
                    keptCovers.insert(fileName)
                }
                guard !Task.isCancelled else { return }
            }
            items.append(item)
            signature += [item.id, item.title, item.coverImageName ?? "", entry.coverIdentity].joined(separator: "\u{1F}") + "\u{1E}"
        }
        guard WidgetSettings.syncEnabled() else { return }
        Self.removeCovers(keeping: keptCovers)
        writtenCovers = writtenCovers.filter { keptCovers.contains($0.key) }
        guard signature != lastSignature else { return }
        lastSignature = signature
        PinnedWidgetSnapshot(items: items).save()
        WidgetCenter.shared.reloadTimelines(ofKind: PinnedWidgetPolicy.widgetKind)
    }

    private func clear() {
        guard lastSignature != nil || PinnedWidgetSnapshot.load() != nil else { return }
        PinnedWidgetSnapshot.clear()
        Self.removeCovers(keeping: [])
        writtenCovers = [:]
        lastSignature = nil
        WidgetCenter.shared.reloadTimelines(ofKind: PinnedWidgetPolicy.widgetKind)
    }

    /// 收藏顺序里此刻在资料库里的前几项；目录此刻答不了时为 nil。
    private func resolvedItems(library: MusicLibrary, playlists: [Playlist]) -> [Resolved]? {
        let store = FavoriteCollectionStore.shared
        let references = store.references(library: library)
        let membership = store.membership(library: library)
        guard membership.isComplete else { return nil }
        var resolved: [Resolved] = []
        for pin in references where pin.kind != .folder {
            guard let present = LibraryHubPins.exists(
                pin, library: library, playlists: playlists, folderIndex: nil, membership: membership
            ) else {
                return nil
            }
            guard present, let entry = resolve(pin, library: library, playlists: playlists, membership: membership) else { continue }
            resolved.append(entry)
            if resolved.count == PinnedWidgetPolicy.itemLimit { break }
        }
        return resolved
    }

    private func resolve(
        _ pin: QuickAccessPinReference, library: MusicLibrary, playlists: [Playlist],
        membership: FavoriteCollectionStore.Membership
    ) -> Resolved? {
        let overrides = String(library.artworkOverrideRevision)
        func item(_ kind: PinnedWidgetSnapshot.Kind, _ title: String) -> PinnedWidgetSnapshot.Item {
            PinnedWidgetSnapshot.Item(id: pin.id, kind: kind, itemID: pin.itemID, title: title)
        }
        switch pin.kind {
        case .album:
            guard let album = membership.albums[pin.itemID] else { return nil }
            return Resolved(item: item(.album, album.title), cover: .album(album), coverIdentity: overrides)
        case .artist:
            guard let artist = membership.artists[pin.itemID] else { return nil }
            return Resolved(item: item(.artist, artist.name), cover: .artist(artist), coverIdentity: overrides)
        case .playlist:
            if pin.itemID == MusicLibrary.likedSongsPlaylistID {
                return Resolved(item: item(.likedSongs, String(localized: "sidebar_liked_songs")), cover: nil, coverIdentity: "")
            }
            guard let playlist = playlists.first(where: { $0.id == pin.itemID }) else { return nil }
            return Resolved(
                item: item(.playlist, playlist.name),
                cover: .playlist(playlist),
                coverIdentity: overrides + "#" + String(playlist.updatedAt.timeIntervalSinceReferenceDate)
            )
        case .book:
            guard let favorite = FavoriteCollectionResolver.book(id: pin.itemID, library: library) else { return nil }
            let cover = favorite.songs.first.map(CoverSource.book)
            return Resolved(item: item(.book, SpokenWordBookSupport.title(of: favorite.book)), cover: cover, coverIdentity: cover == nil ? "" : "book")
        case .folder:
            return nil
        }
    }

    // MARK: - Covers

    /// 这一项的封面文件此刻能用：已经按同一个标识写过，或者这次写成了。
    private func writeCoverIfNeeded(_ source: CoverSource, fileName: String, identity: String, library: MusicLibrary) async -> Bool {
        if writtenCovers[fileName] == identity { return true }
        let attemptKey = fileName + "\u{1F}" + identity
        if let attempted = coverAttempts[attemptKey], Date().timeIntervalSince(attempted) < Self.coverRetryInterval {
            return false
        }
        coverAttempts[attemptKey] = Date()
        guard let image = await coverImage(source, library: library) else { return false }
        let keepsWholeCover: Bool
        if case .book = source { keepsWholeCover = true } else { keepsWholeCover = false }
        let pixelSize = Self.coverPixelSize
        let written = await Task.detached(priority: .utility) {
            guard let square = WidgetBookCoverRenderer.squareImage(image, pixelSize: pixelSize, keepsWholeCover: keepsWholeCover),
                  let jpeg = PlayerBackdropImaging.jpegData(square, quality: 0.82),
                  let containerURL = FileManager.default.containerURL(
                      forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
                  ) else { return false }
            return (try? jpeg.write(to: containerURL.appendingPathComponent(fileName), options: .atomic)) != nil
        }.value
        guard written else { return false }
        writtenCovers[fileName] = identity
        coverAttempts[attemptKey] = nil
        return true
    }

    /// 和资料库卡片同一条路取封面：上传的封面、选定的那首歌，否则自动（专辑与歌单同 CarPlay 首页的取法）。
    private func coverImage(_ source: CoverSource, library: MusicLibrary) async -> CGImage? {
        let pixelSize = Self.coverPixelSize
        switch source {
        case .album(let album):
            return await CarPlayHomeContent.artwork(.album(album), pixelSize: pixelSize)?.cgImage
        case .playlist(let playlist):
            return await CarPlayHomeContent.artwork(.playlist(playlist), pixelSize: pixelSize)?.cgImage
        case .book(let song):
            return await CarPlayHomeContent.songArtwork(song, pixelSize: pixelSize)?.cgImage
        case .artist(let artist):
            let presentation = library.artworkPresentation(for: LibraryArtworkOwner(kind: .artist, id: artist.id))
            switch presentation.resolution {
            case .uploaded(let contentID):
                return await Self.uploadedArtwork(contentID: contentID, pixelSize: pixelSize)
            case .selectedSong:
                guard let song = presentation.selectedSong else { return nil }
                return await CarPlayHomeContent.songArtwork(song, pixelSize: pixelSize)?.cgImage
            case .automatic:
                let song = await ArtworkSongCatalogMemo.shared.preferredSong(for: .artist(artist.id), library: library)
                    ?? library.scopedPreferredArtworkSong(forArtistID: artist.id)
                // 艺人自己的头像只读本机缓存：资料库里看过这个艺人就有；没有时借那首歌的封面，同艺人卡片。
                if let image = await CachedArtworkView.resolveCachedImage(
                    coverRef: SubsonicArtistArtworkRequest.contextualReference(artist: artist, song: song),
                    songID: nil,
                    size: CGFloat(pixelSize),
                    sourceID: nil,
                    artistID: artist.id
                )?.platformCGImage {
                    return image
                }
                guard let song else { return nil }
                return await CarPlayHomeContent.songArtwork(song, pixelSize: pixelSize)?.cgImage
            }
        }
    }

    private nonisolated static func uploadedArtwork(contentID: String, pixelSize: Int) async -> CGImage? {
        await Task.detached(priority: .utility) {
            guard let data = MetadataAssetStore.shared.customArtworkData(contentID: contentID),
                  data.count <= 16 * 1_024 * 1_024,
                  let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
            else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: pixelSize,
            ] as CFDictionary)
        }.value
    }

    /// 删掉不再用的收藏封面。
    private static func removeCovers(keeping kept: Set<String>) {
        let fileManager = FileManager.default
        guard let containerURL = fileManager.containerURL(
            forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
        ), let existing = try? fileManager.contentsOfDirectory(at: containerURL, includingPropertiesForKeys: nil) else { return }
        for url in existing
        where url.lastPathComponent.hasPrefix(PinnedWidgetPolicy.coverFilePrefix) && !kept.contains(url.lastPathComponent) {
            try? fileManager.removeItem(at: url)
        }
    }
}
#endif
