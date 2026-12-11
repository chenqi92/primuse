#if os(iOS)
import CoreGraphics
import Foundation
import ImageIO
import PrimuseKit
import UniformTypeIdentifiers

/// 播放记录(`SiriMediaInteractionDonor`)带的封面。控制中心、锁屏在没放歌时列出的「接着听」推荐卡片,
/// 画的就是这一张;不带时卡片上只有 App 图标,或者一团模糊的色块。
///
/// 只读本机已经存下的封面,不为此联网。挑哪一张照列表和车机的口径,推荐卡和播放页、列表上看到的是同一张。
/// 读图和编码都不在主线程上,整个过程有上限;超时或读不到,记录照样交,只是不带封面。
enum SiriMediaArtwork {
    /// 推荐卡上的封面最大也就一两百点宽,长边 300 像素够用。
    static let maximumPixelSize = 300
    /// 单张上限:这张图跟着播放记录存进系统,不能太大。
    static let byteLimit = 100 * 1_024
    /// 等封面最多等这么久,到点就不带封面交记录。
    static let loadTimeout: Duration = .seconds(1)
    /// 原图超过这个就不读(和锁屏、车机封面同一条线)。
    private static let maximumSourceBytes = 16 * 1_024 * 1_024
    /// 超过字节上限时依次试的质量;都不行再缩小一档。
    private static let qualities: [CGFloat] = [0.8, 0.6, 0.4]
    /// 缩小到这个边长以下就不再试,直接不带封面。
    private static let minimumPixelSize = 64

    /// 原图缩成长边不超过 `maximumPixelSize` 的 JPEG,不超过 `byteLimit`:超了先降质量、再缩小,
    /// 都不行给 nil。小图不放大。矢量台标走 `SVGArtworkRasterizer`。
    static func thumbnailJPEG(
        from data: Data,
        maximumPixelSize: Int = SiriMediaArtwork.maximumPixelSize,
        byteLimit: Int = SiriMediaArtwork.byteLimit
    ) -> Data? {
        guard !data.isEmpty, data.count <= maximumSourceBytes, maximumPixelSize > 0 else { return nil }
        let image = autoreleasepool { () -> CGImage? in
            if SVGImageSupport.looksLikeSVG(data) {
                return SVGArtworkRasterizer.makeCGImage(from: data, maximumPixelSize: maximumPixelSize)
            }
            return downsampled(data, maximumPixelSize: maximumPixelSize)
        }
        guard let image else { return nil }
        return jpeg(from: image, maximumPixelSize: maximumPixelSize, byteLimit: byteLimit)
    }

    static func jpeg(
        from image: CGImage,
        maximumPixelSize: Int = SiriMediaArtwork.maximumPixelSize,
        byteLimit: Int = SiriMediaArtwork.byteLimit
    ) -> Data? {
        let longEdge = max(image.width, image.height)
        guard longEdge > 0, maximumPixelSize > 0, byteLimit > 0 else { return nil }
        // JPEG 没有透明通道,透明处会变成黑底。照电台列表那样垫一块由图自己定色的底。
        let backdrop = hasAlpha(image) ? RadioLogoBackdropSampler.backdrop(for: image) : nil
        let first = min(longEdge, maximumPixelSize)
        var edges = [first]
        for edge in [first * 3 / 4, first / 2] where edge >= minimumPixelSize && edge < edges[edges.count - 1] {
            edges.append(edge)
        }
        for edge in edges {
            let attempt = autoreleasepool {
                encode(image, longEdge: edge, isOriginalSize: edge == longEdge, backdrop: backdrop, byteLimit: byteLimit)
            }
            switch attempt {
            case .fits(let data): return data
            case .tooLarge: continue
            // 画不出、编不出就别再试小一档的了;只是超了字节上限才缩小再来。
            case .failed: return nil
            }
        }
        return nil
    }

    /// 本机已经存下的封面原图,只读磁盘、不去音乐源取。和 `CachedArtworkView.resolveCachedImage`
    /// (列表先画出来的那张)同一口径:泛用文件夹里的 cover.jpg 不认;Apple Music 的歌只认在本机选的图,
    /// 其余用官方封面,这里取不到;服务器封面先找按音乐源存的那份,再找这首歌自己的镜像。
    static func localCoverData(
        reference: String?,
        songID: String?,
        sourceID: String?,
        filePath: String?
    ) -> Data? {
        guard !SourceArtworkPolicy.shouldIgnoreGenericFolderCover(ref: reference, filePath: filePath),
              sourceID != AppleMusicLibraryIdentity.sourceID
                || StoredArtworkOrigin.preservesLocalChoice(reference) else { return nil }
        let store = MetadataAssetStore.shared
        return store.cachedSourceCover(sourceID: sourceID, reference: reference, maximumPixels: 480, allowsStale: true)
            ?? store.displayCoverData(songID: songID, reference: reference, allowsStale: true)
    }

    /// 等 `load` 最多 `timeout`。到点给 nil,不再等它:读到一半的盘读完就丢掉。
    static func artwork(
        within timeout: Duration,
        _ load: @escaping @Sendable () async -> Data?
    ) async -> Data? {
        let race = CancellableResultRace<Data?>()
        let loader = Task.detached(priority: .utility) {
            _ = race.resolve(.success(await load()))
        }
        let timer = Task.detached(priority: .utility) {
            do { try await Task.sleep(for: timeout) } catch { return }
            if race.resolve(.success(nil)) { loader.cancel() }
        }
        defer { timer.cancel() }
        return try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, any Error>) in
            race.install(continuation)
        }
    }

    private static func downsampled(_ data: Data, maximumPixelSize: Int) -> CGImage? {
        guard ArtworkImageCompatibility.isCompleteImage(data),
              !ArtworkImageCompatibility.hasRedundantJPEGSampling(data),
              let source = CGImageSourceCreateWithData(data as CFData, [
                kCGImageSourceShouldCache: false,
              ] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
        ] as CFDictionary)
    }

    private enum EncodeAttempt {
        case fits(Data)
        case tooLarge
        case failed
    }

    /// 按长边 `longEdge` 画一张、依次按 `qualities` 编码,取第一份不超过 `byteLimit` 的。
    private static func encode(
        _ image: CGImage,
        longEdge: Int,
        isOriginalSize: Bool,
        backdrop: RadioLogoBackdrop?,
        byteLimit: Int
    ) -> EncodeAttempt {
        let flattened = backdrop == nil && isOriginalSize ? image : render(image, longEdge: longEdge, backdrop: backdrop)
        guard let flattened else { return .failed }
        for quality in qualities {
            guard let data = encodeJPEG(flattened, quality: quality) else { return .failed }
            if data.count <= byteLimit { return .fits(data) }
        }
        return .tooLarge
    }

    private static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: false
        default: true
        }
    }

    /// 按长边 `longEdge` 等比画进一张不透明的 sRGB 位图;有 `backdrop` 时先铺底色。
    private static func render(_ image: CGImage, longEdge: Int, backdrop: RadioLogoBackdrop?) -> CGImage? {
        let scale = Double(longEdge) / Double(max(image.width, image.height))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        if let backdrop {
            context.setFillColor(red: backdrop.red, green: backdrop.green, blue: backdrop.blue, alpha: 1)
            context.fill(rect)
        }
        context.interpolationQuality = .high
        context.draw(image, in: rect)
        return context.makeImage()
    }

    private static func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: quality,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

/// 每种播放记录各带哪张封面。选法照车机(`CarPlayHomeContent.artwork`),只是一律只读本机缓存。
enum SiriMediaArtworkLoader {
    /// 一首歌:歌和它所在专辑的那一项都用这首歌的封面。
    @concurrent
    static func song(_ song: Song) async -> Data? {
        SiriMediaArtwork.localCoverData(
            reference: song.coverArtFileName, songID: song.id, sourceID: song.sourceID, filePath: song.filePath
        ).flatMap { SiriMediaArtwork.thumbnailJPEG(from: $0) }
    }

    /// 整张专辑:用户给专辑定的封面;没定就用专辑里挑来当封面的那首歌的封面,
    /// 那首歌本机没有封面时用刮削存下的专辑封面(专辑卡片在列表上也是这个顺序)。
    @MainActor
    static func album(id: String) async -> Data? {
        let library = AppServices.shared.musicLibrary
        let owner = LibraryArtworkOwner(kind: .album, id: id)
        if case .chosen(let data) = await userChoice(for: owner, library: library, isEligible: { $0.albumID == id }) {
            return data
        }
        if let song = await CarPlayHomeContent.resolvePreferredAlbumArtworkSong(albumID: id, in: library),
           let data = await self.song(song) {
            return data
        }
        return await scrapedAlbumCover(albumID: id)
    }

    /// 整个歌单:用户给歌单定的封面;没定就照歌单封面的挑法(歌单自带的封面在前,再按固定的伪随机次序
    /// 试成员的封面),取第一张本机有的。只看前 12 首能放的歌,和车机一样,不为交记录把整个歌单读出来。
    @MainActor
    static func playlist(_ playlist: Playlist) async -> Data? {
        let library = AppServices.shared.musicLibrary
        let owner = LibraryArtworkOwner(kind: .playlist, id: playlist.id)
        let choice = await userChoice(for: owner, library: library) {
            library.rawSongIDs(forPlaylist: playlist.id).contains($0.id)
        }
        if case .chosen(let data) = choice { return data }
        let songs = await CarPlayPlaylistArtworkMemberCache.resolveVisibleSongs(
            forPlaylistID: playlist.id, limit: 12, in: library
        )
        let dedicatedSourceID = MirrorPlaylistSuppressionPolicy.key(forPlaylistID: playlist.id)?.sourceID
        return await firstPlaylistCover(playlist, songs: songs, dedicatedSourceID: dedicatedSourceID)
    }

    /// 电台:台标的挑法和电台列表一样(手选的台标、音乐源给的台标、自动找到的网上台标),取第一张本机有的。
    @concurrent
    static func station(_ station: RadioStation) async -> Data? {
        for candidate in RadioStationArtworkResolutionPolicy.makePlan(for: station).candidates {
            if Task.isCancelled { return nil }
            let data: Data?
            switch candidate {
            case .inline(let inline):
                data = inline
            case .cachedOrSource(let request):
                data = SiriMediaArtwork.localCoverData(
                    reference: request.coverReference, songID: request.songID,
                    sourceID: request.sourceID, filePath: request.filePath
                )
            }
            if let data, let jpeg = SiriMediaArtwork.thumbnailJPEG(from: data) { return jpeg }
        }
        return nil
    }

    private enum UserChoice {
        case automatic
        case chosen(Data?)
    }

    /// 用户给专辑或歌单定的封面(上传的图,或指定用其中一首歌的封面)。和车机一样,定了就只用它,
    /// 读不到也不换成自动挑的那张;指定的那首歌找不到或已不在其中时按没定处理。
    @MainActor
    private static func userChoice(
        for owner: LibraryArtworkOwner,
        library: MusicLibrary,
        isEligible: (Song) -> Bool
    ) async -> UserChoice {
        guard let override = library.artworkOverride(for: owner) else { return .automatic }
        switch override.mode {
        case .uploaded:
            guard let contentID = override.uploadedContentID,
                  LibraryArtworkContentIDPolicy.isValid(contentID) else { return .automatic }
            return .chosen(await uploadedArtwork(contentID: contentID))
        case .selectedSong:
            guard let songID = override.selectedSongIdentity?.songID,
                  let song = await CarPlayHomeContent.resolveVisibleSong(id: songID, in: library),
                  isEligible(song) else { return .automatic }
            return .chosen(await self.song(song))
        case .automatic:
            return .automatic
        }
    }

    @concurrent
    private static func uploadedArtwork(contentID: String) async -> Data? {
        MetadataAssetStore.shared.customArtworkData(contentID: contentID)
            .flatMap { SiriMediaArtwork.thumbnailJPEG(from: $0) }
    }

    @concurrent
    private static func scrapedAlbumCover(albumID: String) async -> Data? {
        guard let data = await MetadataAssetStore.shared.cachedAlbumCover(forAlbumID: albumID) else { return nil }
        return SiriMediaArtwork.thumbnailJPEG(from: data)
    }

    @concurrent
    private static func firstPlaylistCover(
        _ playlist: Playlist,
        songs: [Song],
        dedicatedSourceID: String?
    ) async -> Data? {
        let plan = PlaylistArtworkResolutionPolicy.makePlan(playlist: playlist, songs: songs)
        let songsByID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for candidate in plan.candidates {
            if Task.isCancelled { return nil }
            let song = candidate.songID.flatMap { songsByID[$0] }
            guard candidate.kind == .dedicated || song != nil else { continue }
            let data = SiriMediaArtwork.localCoverData(
                reference: candidate.artworkReference,
                songID: song?.id,
                sourceID: candidate.kind == .dedicated ? dedicatedSourceID : song?.sourceID,
                filePath: song?.filePath
            )
            if let data, let jpeg = SiriMediaArtwork.thumbnailJPEG(from: data) { return jpeg }
        }
        return nil
    }
}

/// 播放记录按点播的先后交出去:每条一进队就在主线程外取封面(各自最多等 `SiriMediaArtwork.loadTimeout`),
/// 交的时候等前一条交完。取不到、超时都照样交,只是不带封面。
@MainActor
enum SiriMediaDonationQueue {
    private static var tail: Task<Void, Never>?

    /// - Parameters:
    ///   - artwork: 取封面(JPEG),在主线程外跑。
    ///   - donate: 拿到的封面(或 nil)交给它,在主线程上建记录、交出去。
    @discardableResult
    static func enqueue(
        timeout: Duration = SiriMediaArtwork.loadTimeout,
        artwork: @escaping @Sendable () async -> Data?,
        donate: @escaping @MainActor @Sendable (Data?) -> Void
    ) -> Task<Void, Never> {
        let previous = tail
        let task = Task { @MainActor in
            let data = await SiriMediaArtwork.artwork(within: timeout, artwork)
            await previous?.value
            donate(data)
        }
        tail = task
        return task
    }
}
#endif
