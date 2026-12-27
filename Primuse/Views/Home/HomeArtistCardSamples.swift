import MusicKit
import PrimuseKit
import SwiftUI

/// 一张人像卡片是什么样：颜色从哪来、图是什么形状。
struct HomeArtistCardSample: Equatable, Sendable {
    let source: HomeArtistCardTone.Source
    /// 图的宽除以高。一张图都没有时是 nil，卡片上写首字。
    let aspectRatio: Double?

    var hasPicture: Bool { aspectRatio != nil }
}

extension ArtworkImagePreference {
    /// 宽除以高。MusicKit 自己画的封面总是铺成方的；没有宽高的坏图等于没有图。
    var aspectRatio: Double? {
        guard let size = image?.size else { return 1 }
        return size.width > 0 && size.height > 0 ? Double(size.width / size.height) : nil
    }
}

/// 每位艺术家的人像卡片上次是什么样，在卡片外面记一份：滑出去的卡片、换过筛选的首页会整个重建，第一帧就照这一份画。
/// 没有图的也记，不然每次重建都先空一下再露出首字。
///
/// 取色和别处的封面色是同一套（`ThemeService.extractDominantColor`），量的就是卡片正在显示的那张图，不为它另外读盘、
/// 下载；在后台算，同一张图不重复算。最多记 64 位，首页最多摆 20 位。
@MainActor
final class HomeArtistCardSamples {
    static let shared = HomeArtistCardSamples()

    private struct Entry {
        var sample: HomeArtistCardSample?
        /// `sample` 是从哪张图量来的。只用来认是不是同一张图，不把照片留在内存里。
        weak var picture: PlatformImage?
        /// 最后报上来的是第几号，见 `beginReport`。
        var report = 0
    }

    private let capacity: Int
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var reports = 0

    init(capacity: Int = 64) {
        self.capacity = max(1, capacity)
    }

    func sample(for artistID: String) -> HomeArtistCardSample? {
        entries[artistID]?.sample
    }

    /// 这位的卡片上刚摆出一张图：量它的颜色和形状，记下来。
    func sample(for artistID: String, picture: ArtworkImagePreference) async -> HomeArtistCardSample {
        let report = beginReport(for: artistID)
        if let image = picture.image, let entry = entries[artistID], entry.picture === image, let sample = entry.sample {
            return sample
        }
        let pixels = picture.image?.platformCGImage
        let artwork = picture.musicKit?.artwork
        let source = await Task.detached(priority: .utility) { () -> HomeArtistCardTone.Source in
            if let pixels { return Self.source(ofPixels: pixels) }
            return Self.source(ofMusicKit: artwork)
        }.value
        let sample = HomeArtistCardSample(source: source, aspectRatio: picture.aspectRatio)
        // 借来的封面先到、照片后到，先开始量的不一定先量完：记下的只能是最后报上来的那张。
        if entries[artistID]?.report == report {
            entries[artistID] = Entry(sample: sample, picture: picture.image, report: report)
        }
        return sample
    }

    /// 这位一张图都没有：颜色按名字定。还在量的那张已经不在了，量完也不记。
    func sampleWithoutPicture(for artistID: String, name: String) -> HomeArtistCardSample {
        let report = beginReport(for: artistID)
        let sample = HomeArtistCardSample(source: .name(name), aspectRatio: nil)
        entries[artistID] = Entry(sample: sample, report: report)
        return sample
    }

    /// 每报上来一次编一个号，后来的号大。记满了先扔最早的一位。
    private func beginReport(for artistID: String) -> Int {
        if entries[artistID] == nil {
            if order.count >= capacity { entries[order.removeFirst()] = nil }
            order.append(artistID)
        }
        reports &+= 1
        entries[artistID, default: Entry()].report = reports
        return reports
    }

    private nonisolated static func source(ofPixels pixels: CGImage) -> HomeArtistCardTone.Source {
        guard let result = ThemeService.extractDominantColor(from: PlatformImage.fromCGImage(pixels)),
              let color = ThemeService.liquidColor(from: result.accent) else { return .colorless }
        return .picture(color)
    }

    /// MusicKit 自己画的封面读不出像素，但随封面给了几种颜色，不用另外去要。背景色占得最多，排在最前；
    /// 资料库里的条目可能一种都没给，那就不上颜色。
    private nonisolated static func source(ofMusicKit artwork: MusicKit.Artwork?) -> HomeArtistCardTone.Source {
        let colors: [CGColor?] = [
            artwork?.backgroundColor, artwork?.primaryTextColor, artwork?.secondaryTextColor,
            artwork?.tertiaryTextColor, artwork?.quaternaryTextColor,
        ]
        return HomeArtistCardTone.Source(artworkColors: colors.compactMap { color -> LiquidBackdropColor? in
            guard let color else { return nil }
            return ThemeService.liquidColor(from: Color(cgColor: color))
        })
    }
}

/// 人像卡片顶栏里叠放的一张微缩专辑封面。
enum HomeArtistDiscographyCover: Equatable {
    case image(PlatformImage)
    case musicKit(id: String, artwork: MusicKit.Artwork)

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.image(let a), .image(let b)): return a === b
        case (.musicKit(let a, _), .musicKit(let b, _)): return a == b
        default: return false
        }
    }
}

/// 人像卡片顶栏代表专辑微缩叠片的有界缓存：
/// - `LazyHStack` / `LazyHGrid` 往返滚动重建卡片时，首帧同步命中已解好的至多 3 张微缩封面；
/// - 曲库歌曲抽样与磁盘探针均在主线程外执行；
/// - 下方没有独立歌手照而借用某张专辑封面时，自动排除该专辑，不在同一张卡上下重复画同一张封面。
@MainActor
final class HomeArtistDiscographyMemo {
    static let shared = HomeArtistDiscographyMemo()

    struct Watch: Sendable {
        static let empty = Watch(songIDs: [], references: [], sourceIDs: [])

        // crash-pattern: allow song-id-collection-property 单张艺人卡片叠片盯防的至多 16 首候选歌曲 ID
        let songIDs: Set<String>
        let references: Set<String>
        let sourceIDs: Set<String>

        func matches(_ notification: Notification) -> Bool {
            if notification.userInfo?["all"] as? Bool == true { return true }
            if let sourceID = notification.userInfo?["sourceID"] as? String, sourceIDs.contains(sourceID) {
                return true
            }
            if let batch = ArtworkInvalidationBatch.from(notification) {
                return !songIDs.isDisjoint(with: batch.songIDs) || !references.isDisjoint(with: batch.references)
            }
            if let token = notification.object as? String,
               songIDs.contains(token) || references.contains(token) {
                return true
            }
            if let songID = notification.userInfo?["songID"] as? String, songIDs.contains(songID) {
                return true
            }
            if let changedSongIDs = notification.userInfo?["songIDs"] as? [String],
               changedSongIDs.contains(where: songIDs.contains) {
                return true
            }
            if let tokens = notification.userInfo?["tokens"] as? [String],
               tokens.contains(where: { songIDs.contains($0) || references.contains($0) }) {
                return true
            }
            return false
        }
    }

    struct Entry {
        let revision: String
        let covers: [HomeArtistDiscographyCover]
        let watch: Watch
        let needsRetry: Bool
    }

    private let capacity: Int
    private var generation: Int?
    private var libraryIdentity: ObjectIdentifier?
    private var entries: [String: Entry] = [:]
    private var insertionOrder: [String] = []
    private var inFlight: [String: Task<Entry?, Never>] = [:]

    init(capacity: Int = 64) {
        self.capacity = max(1, capacity)
    }

    static func cacheKey(artistID: String, tileSide: CGFloat) -> String {
        "\(artistID)#\(QuickAccessCollageMemo.sizeTag(for: tileSide))"
    }

    func seededCovers(artistID: String, tileSide: CGFloat, library: MusicLibrary) -> [HomeArtistDiscographyCover] {
        guard generation == library.songModelGenerationForArtworkMemo,
              libraryIdentity == ObjectIdentifier(library) else { return [] }
        return entries[Self.cacheKey(artistID: artistID, tileSide: tileSide)]?.covers ?? []
    }

    func exactEntry(artistID: String, tileSide: CGFloat, revision: String, library: MusicLibrary) -> Entry? {
        guard generation == library.songModelGenerationForArtworkMemo,
              libraryIdentity == ObjectIdentifier(library),
              let entry = entries[Self.cacheKey(artistID: artistID, tileSide: tileSide)],
              entry.revision == revision else { return nil }
        return entry
    }

    func retryAfterArtworkCachedIfNeeded(
        artistID: String,
        tileSide: CGFloat,
        notification: Notification,
        library: MusicLibrary
    ) -> Bool {
        let key = Self.cacheKey(artistID: artistID, tileSide: tileSide)
        guard generation == library.songModelGenerationForArtworkMemo,
              libraryIdentity == ObjectIdentifier(library),
              let entry = entries[key] else { return false }
        let artistMatched = (notification.object as? String == artistID)
            || ((notification.userInfo?["tokens"] as? [String])?.contains(artistID) == true)
        guard artistMatched || (entry.needsRetry && entry.watch.matches(notification)) else { return false }
        removeEntry(forKey: key)
        return true
    }

    func invalidateIfAffected(
        artistID: String,
        tileSide: CGFloat,
        notification: Notification,
        library: MusicLibrary
    ) -> Bool {
        let key = Self.cacheKey(artistID: artistID, tileSide: tileSide)
        guard generation == library.songModelGenerationForArtworkMemo,
              libraryIdentity == ObjectIdentifier(library),
              let entry = entries[key] else { return false }
        let artistMatched = (notification.object as? String == artistID)
            || ((notification.userInfo?["tokens"] as? [String])?.contains(artistID) == true)
        guard artistMatched || entry.watch.matches(notification) else { return false }
        removeEntry(forKey: key)
        return true
    }

    func resolve(
        artist: PrimuseKit.Artist,
        tileSide: CGFloat,
        pictureSide: CGFloat,
        borrowedMusicKitItemID: String?,
        revision: String,
        invalidationDiscriminator: String,
        library: MusicLibrary,
        sourceManager: SourceManager?
    ) async -> Entry? {
        let currentGen = resetIfNeeded(library)
        let identity = ObjectIdentifier(library)
        let key = Self.cacheKey(artistID: artist.id, tileSide: tileSide)
        if invalidationDiscriminator.isEmpty, let existing = entries[key], existing.revision == revision {
            return existing
        }
        let flightKey = "\(key)@\(revision)#\(invalidationDiscriminator)"
        let task: Task<Entry?, Never>
        if let running = inFlight[flightKey] {
            task = running
        } else {
            task = Task<Entry?, Never> {
                await Self.computeEntry(
                    artist: artist,
                    tileSide: tileSide,
                    pictureSide: pictureSide,
                    borrowedMusicKitItemID: borrowedMusicKitItemID,
                    revision: revision,
                    invalidationDiscriminator: invalidationDiscriminator,
                    library: library,
                    sourceManager: sourceManager
                )
            }
            inFlight[flightKey] = task
        }
        let result = await task.value
        inFlight[flightKey] = nil
        guard let result else { return nil }
        if generation == currentGen, libraryIdentity == identity {
            store(result, forKey: key)
        }
        return result
    }

    private func resetIfNeeded(_ library: MusicLibrary) -> Int {
        let current = library.songModelGenerationForArtworkMemo
        let identity = ObjectIdentifier(library)
        if generation != current || libraryIdentity != identity {
            generation = current
            libraryIdentity = identity
            entries.removeAll(keepingCapacity: true)
            insertionOrder.removeAll(keepingCapacity: true)
            inFlight.removeAll()
        }
        return current
    }

    private func store(_ entry: Entry, forKey key: String) {
        if entries[key] == nil {
            if entries.count >= capacity, let oldest = insertionOrder.first {
                insertionOrder.removeFirst()
                entries.removeValue(forKey: oldest)
            }
            insertionOrder.append(key)
        }
        entries[key] = entry
    }

    private func removeEntry(forKey key: String) {
        if entries.removeValue(forKey: key) != nil {
            insertionOrder.removeAll { $0 == key }
        }
    }

    private static func computeEntry(
        artist: PrimuseKit.Artist,
        tileSide: CGFloat,
        pictureSide: CGFloat,
        borrowedMusicKitItemID: String?,
        revision: String,
        invalidationDiscriminator: String,
        library: MusicLibrary,
        sourceManager: SourceManager?
    ) async -> Entry? {
        guard let sampledSongs = await candidateSongs(for: artist.id, library: library) else {
            return nil
        }
        let musicCandidates = sampledSongs.filter { library.isVisibleMusicArtworkCandidate($0) }
        guard !musicCandidates.isEmpty else {
            return Entry(revision: revision, covers: [], watch: .empty, needsRetry: false)
        }

        let updatedArtist = await library.visibleArtistOffTheMain(artist.id) ?? artist
        let preferredSong = await ArtworkSongCatalogMemo.shared.preferredSong(for: .artist(artist.id), library: library)
            ?? MusicLibrary.preferredArtworkSong(among: musicCandidates)
        let borrowedSong = await borrowedFallbackSong(
            artist: updatedArtist,
            preferredSong: preferredSong,
            pictureSide: pictureSide,
            library: library
        )

        let candidates = HomeArtistDiscographyPolicy.candidates(
            artistID: artist.id,
            songs: musicCandidates,
            borrowedSong: borrowedSong,
            borrowedMusicKitItemID: borrowedMusicKitItemID
        )
        guard !candidates.isEmpty else {
            return Entry(revision: revision, covers: [], watch: .empty, needsRetry: false)
        }

        let inspected = Array(candidates.prefix(8))
        let watch = makeWatch(for: inspected)
        let maximumCovers = HomeArtistCardLayout.maximumDiscographyCovers
        let uploadPixels = UploadedArtworkLoader.maximumPixels(forSide: tileSide, displayScale: 3)

        var covers: [HomeArtistDiscographyCover] = []
        covers.reserveCapacity(min(maximumCovers, inspected.count))

        for candidate in inspected {
            guard !Task.isCancelled, covers.count < maximumCovers else { break }
            if let cover = await resolveCandidateCover(
                candidate,
                artistID: artist.id,
                tileSide: tileSide,
                uploadPixels: uploadPixels,
                invalidationDiscriminator: invalidationDiscriminator,
                library: library,
                sourceManager: sourceManager
            ) {
                covers.append(cover)
            }
        }
        guard !Task.isCancelled else { return nil }
        let targetCount = min(maximumCovers, inspected.count)
        return Entry(
            revision: revision,
            covers: covers,
            watch: watch,
            needsRetry: covers.count < targetCount
        )
    }

    private static func candidateSongs(for artistID: String, library: MusicLibrary) async -> [PrimuseKit.Song]? {
        let cap = 128
        if library.catalogHost != nil {
            return await library.collageCandidateSongsOffTheMain(forArtist: artistID, limit: cap)
        }
        guard let all = await library.artworkOwnerSongs(.artist(artistID)) else { return nil }
        let indices = QuickAccessArtworkPolicy.sampledIndices(count: all.count, limit: cap)
        return indices.map { all[$0] }
    }

    private static func borrowedFallbackSong(
        artist: PrimuseKit.Artist,
        preferredSong: PrimuseKit.Song?,
        pictureSide: CGFloat,
        library: MusicLibrary
    ) async -> PrimuseKit.Song? {
        let presentation = library.artworkPresentation(for: LibraryArtworkOwner(kind: .artist, id: artist.id))
        if presentation.uploadedContentID != nil { return nil }
        if let selected = presentation.selectedSong { return selected }
        if await ArtworkFetchService.shared.hasCachedArtistImage(forArtistID: artist.id) {
            return nil
        }
        let artistID = artist.id
        let effectiveRef = SubsonicArtistArtworkRequest.contextualReference(artist: artist, song: preferredSong)
        let maximumPixels = UploadedArtworkLoader.maximumPixels(forSide: pictureSide, displayScale: 3)
        let hasDiskPortrait = await Task.detached(priority: .utility) { () -> Bool in
            let owned = SourceOwnedArtworkReference.resolve(effectiveRef)
            let baseID = owned.map { _ in
                SubsonicArtistArtworkRequest.cacheID(artistID: artistID, reference: effectiveRef ?? "")
            } ?? artistID
            let pixels = ArtistArtworkResolutionPolicy.requestedPixels(for: maximumPixels)
            let requestedID = ArtistArtworkResolutionPolicy.cacheID(baseID: baseID, maximumPixels: pixels)
            let isServer = SubsonicArtistArtworkRequest.isServerArtist(effectiveRef)
            let store = MetadataAssetStore.shared
            for key in [requestedID, baseID, artistID] {
                if let data = store.cachedArtistImage(forArtistID: key),
                   !isServer || !SourceArtworkDataValidator.isDefaultArtistPlaceholder(data) {
                    return true
                }
            }
            return false
        }.value
        return hasDiskPortrait ? nil : preferredSong
    }

    private static func resolveCandidateCover(
        _ candidate: HomeArtistDiscographyPolicy.Candidate,
        artistID: String,
        tileSide: CGFloat,
        uploadPixels: Int,
        invalidationDiscriminator: String,
        library: MusicLibrary,
        sourceManager: SourceManager?
    ) async -> HomeArtistDiscographyCover? {
        var song = candidate.song
        if let albumID = candidate.albumID {
            let presentation = library.artworkPresentation(for: LibraryArtworkOwner(kind: .album, id: albumID))
            if let contentID = presentation.uploadedContentID {
                var uploaded: PlatformImage?
                await UploadedArtworkLoader.load(contentID: contentID, maximumPixels: uploadPixels) {
                    uploaded = $0
                }
                if let uploaded { return .image(uploaded) }
            }
            if let selected = presentation.selectedSong {
                song = selected
            }
        }

        if invalidationDiscriminator.isEmpty {
            if let memory = CachedArtworkView.memoryCachedSongArtwork(
                coverRef: song.coverArtFileName, songID: song.id, size: tileSide,
                sourceID: song.sourceID, filePath: song.filePath, fileFormat: song.fileFormat
            ) {
                return .image(memory)
            }
            if song.sourceID != AppleMusicLibraryIdentity.sourceID
                || StoredArtworkOrigin.preservesLocalChoice(song.coverArtFileName),
               let disk = await CachedArtworkView.resolveCachedImage(
                coverRef: song.coverArtFileName, songID: song.id, size: tileSide,
                sourceID: song.sourceID, filePath: song.filePath
               ) {
                CachedArtworkView.cacheMemorySongArtwork(
                    disk, coverRef: song.coverArtFileName, songID: song.id, size: tileSide,
                    sourceID: song.sourceID, filePath: song.filePath, fileFormat: song.fileFormat
                )
                return .image(disk)
            }
        }

        guard let sourceManager else { return nil }
        let singleCandidate = PlaylistArtworkCandidate(
            kind: .song,
            id: song.id,
            songID: song.id,
            artworkReference: song.coverArtFileName
        )
        guard let resolved = await PlaylistArtworkResourceResolver.resolve(
            playlist: PrimuseKit.Playlist(id: "artist-discography:" + artistID, name: ""),
            plan: PlaylistArtworkResolutionPlan(signature: song.id, candidates: [singleCandidate]),
            songs: [song],
            size: tileSide,
            sourceManager: sourceManager,
            cacheDiscriminator: invalidationDiscriminator
        )?.value else { return nil }

        switch resolved {
        case .image(let image):
            return .image(image)
        case .musicKit(let artwork):
            return .musicKit(id: song.filePath, artwork: artwork)
        }
    }

    private static func makeWatch(for candidates: [HomeArtistDiscographyPolicy.Candidate]) -> Watch {
        var songIDs = Set<String>()
        var references = Set<String>()
        var sourceIDs = Set<String>()
        for candidate in candidates.prefix(16) {
            songIDs.insert(candidate.song.id)
            sourceIDs.insert(candidate.song.sourceID)
            if let ref = candidate.song.coverArtFileName, !ref.isEmpty {
                references.insert(ref)
            }
            if let albumID = candidate.albumID {
                references.insert(albumID)
            }
        }
        return Watch(songIDs: songIDs, references: references, sourceIDs: sourceIDs)
    }
}
