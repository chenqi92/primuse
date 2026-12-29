#if os(tvOS)
import CoreImage.CIFilterBuiltins
import ImageIO
import SwiftUI
import PrimuseKit

extension TVArtworkLoader {
    static func decodeThumbnail(_ data: Data, maximumPixelSize: Int, homeMainCover: Bool = false) async -> CGImage? {
        let decode = Task.detached(priority: .utility) { () -> CGImage? in
            guard !Task.isCancelled,
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  !Task.isCancelled else { return nil }
            guard homeMainCover else { return image }
            return TVHomeCoverRenderer.render(image, type: CGImageSourceGetType(source) as String?, limit: maximumPixelSize)
        }
        return await withTaskCancellationHandler {
            await decode.value
        } onCancel: {
            decode.cancel()
        }
    }
}

/// 只处理首页主图解码出来的静帧。处理结果沿用解码缓存的内存预算，不写回原图、调色板或磁盘。
private enum TVHomeCoverRenderer {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func render(_ image: CGImage, type: String?, limit: Int) -> CGImage {
        let side = max(image.width, image.height)
        guard side > 0, side < min(1_024, limit), !Task.isCancelled else { return image }
        let scale = min(2, CGFloat(limit) / CGFloat(side))
        let source = CIImage(cgImage: image)
        var input = source.clampedToExtent()
        if type == "public.jpeg" || type == "public.heic" || type == "org.webmproject.webp" {
            // 放大前只柔化低对比度的噪点和色块边界，避免给印刷网点和轮廓再加锐化。
            let filter = CIFilter.noiseReduction()
            filter.inputImage = input
            filter.noiseLevel = 0.015
            filter.sharpness = 0
            input = filter.outputImage ?? input
        }
        // 三次插值的负瓣会在深浅相接处产生亮边。C 取零，B 只保留少量平滑。
        let resize = CIFilter.bicubicScaleTransform()
        resize.inputImage = input
        resize.scale = Float(scale)
        resize.aspectRatio = 1
        resize.parameterB = 0.10
        resize.parameterC = 0
        let bounds = CGRect(x: 0, y: 0, width: (source.extent.width * scale).rounded(),
                            height: (source.extent.height * scale).rounded())
        guard let result = resize.outputImage, !Task.isCancelled else { return image }
        let color = image.colorSpace?.model == .rgb ? image.colorSpace : CGColorSpace(name: CGColorSpace.sRGB)
        return context.createCGImage(result, from: bounds, format: .RGBA8, colorSpace: color) ?? image
    }
}

extension Notification.Name {
    /// 解好的图刚全放掉（退到后台、内存告警）。自己还留着一张的视图，没人看着时跟着放手。
    static let primuseTVDecodedArtworkDidClear = Notification.Name("primuse.tv.decodedArtworkDidClear")
}

@MainActor
final class TVDecodedArtworkCache {
    static let shared = TVDecodedArtworkCache()
    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 128 * 1024 * 1024
        c.countLimit = 1_200
        return c
    }()
    private var globalRevision: UInt64 = 0
    private var playlistRevision: UInt64 = 0
    private var artistRevisions: [String: UInt64] = [:]
    private var entityRevisions: [String: UInt64] = [:]
    nonisolated(unsafe) private var cacheObserver: NSObjectProtocol?
    nonisolated(unsafe) private var invalidateObserver: NSObjectProtocol?

    init() {
        let center = NotificationCenter.default
        cacheObserver = center.addObserver(forName: .primuseArtworkDidCache, object: nil, queue: .main) { [weak self] note in
            nonisolated(unsafe) let notification = note
            MainActor.assumeIsolated { self?.handleArtworkNotification(notification) }
        }
        invalidateObserver = center.addObserver(forName: .primuseArtworkDidInvalidate, object: nil, queue: .main) { [weak self] note in
            nonisolated(unsafe) let notification = note
            MainActor.assumeIsolated { self?.handleArtworkNotification(notification) }
        }
    }

    deinit {
        if let cacheObserver { NotificationCenter.default.removeObserver(cacheObserver) }
        if let invalidateObserver { NotificationCenter.default.removeObserver(invalidateObserver) }
    }

    func handleArtworkNotification(_ note: Notification) {
        if note.userInfo?["all"] as? Bool == true || (note.userInfo?["sourceID"] as? String) != nil {
            resetAllRevisions()
            return
        }
        if let batch = ArtworkInvalidationBatch.from(note) {
            if batch.songIDs.isEmpty && batch.references.isEmpty {
                resetAllRevisions()
            } else {
                for id in batch.songIDs { entityRevisions[id, default: 0] &+= 1 }
                for ref in batch.references { entityRevisions[ref, default: 0] &+= 1 }
                playlistRevision &+= 1
                trimRevisionTablesIfNeeded()
            }
            return
        }
        let targetArtistID = note.userInfo?["artistID"] as? String
        let tokens = note.userInfo?["tokens"] as? [String] ?? []
        var songIDs: [String] = []
        if let objectID = note.object as? String { songIDs.append(objectID) }
        if let singleID = note.userInfo?["songID"] as? String { songIDs.append(singleID) }
        if let manyIDs = note.userInfo?["songIDs"] as? [String] { songIDs.append(contentsOf: manyIDs) }
        if songIDs.isEmpty && targetArtistID == nil && tokens.isEmpty {
            resetAllRevisions()
            return
        }
        if let targetArtistID { artistRevisions[targetArtistID, default: 0] &+= 1 }
        if !songIDs.isEmpty {
            for id in songIDs { entityRevisions[id, default: 0] &+= 1 }
            playlistRevision &+= 1
        }
        if !tokens.isEmpty {
            for token in tokens { entityRevisions[token, default: 0] &+= 1 }
            playlistRevision &+= 1
        }
        trimRevisionTablesIfNeeded()
    }

    func versionTag(
        artistID: String,
        metadataRecordID: String? = nil,
        songIDs: [String] = [],
        tokens: [String] = []
    ) -> String {
        var parts = ["\(globalRevision)", "\(artistRevisions[artistID] ?? 0)"]
        if let metadataRecordID, !metadataRecordID.isEmpty {
            parts.append("\(artistRevisions[metadataRecordID] ?? 0)")
        }
        for id in songIDs { parts.append("\(entityRevisions[id] ?? 0)") }
        for token in tokens { parts.append("\(entityRevisions[token] ?? 0)") }
        return parts.joined(separator: ":")
    }

    func songVersionTag(
        songID: String?,
        coverRef: String?,
        coverKey: String? = nil,
        overrideSongID: String? = nil,
        uploadedContentID: String? = nil
    ) -> String {
        let sRev = songID.flatMap { entityRevisions[$0] } ?? 0
        let cRev = coverRef.flatMap { entityRevisions[$0] } ?? 0
        let kRev = coverKey.flatMap { entityRevisions[$0] } ?? 0
        let oRev = overrideSongID.flatMap { entityRevisions[$0] } ?? 0
        let uRev = uploadedContentID.flatMap { entityRevisions[$0] } ?? 0
        return "\(globalRevision):\(sRev):\(cRev):\(kRev):\(oRev):\(uRev)"
    }

    func songDecodedKey(
        identity: String,
        songID: String?,
        coverRef: String?,
        coverKey: String?,
        override: LibraryArtworkOverrideResolution?,
        maxPixels: Int
    ) -> String {
        let overrideSongID: String? = if case .selectedSong(let id) = override { id } else { nil }
        let uploadedID: String? = if case .uploaded(let id) = override { id } else { nil }
        let normalizedCoverKey = coverKey?.isEmpty == false ? coverKey : nil
        let tag = songVersionTag(
            songID: songID,
            coverRef: coverRef,
            coverKey: normalizedCoverKey,
            overrideSongID: overrideSongID,
            uploadedContentID: uploadedID
        )
        return "\(identity)#v\(tag)@\(maxPixels)"
    }

    func playlistVersionTag() -> String {
        "\(globalRevision):\(playlistRevision)"
    }

    func image(forKey key: String) -> UIImage? {
        guard !key.isEmpty else { return nil }
        return cache.object(forKey: key as NSString)
    }

    func store(_ image: UIImage, forKey key: String) {
        guard !key.isEmpty else { return }
        let cost = Int(image.size.width * image.scale * image.size.height * image.scale * 4)
        cache.setObject(image, forKey: key as NSString, cost: max(1, cost))
    }

    func applyBudget(_ bytes: Int, purge: Bool) {
        if purge { clear() }
        cache.totalCostLimit = max(4 * 1024 * 1024, bytes)
    }

    func clear() {
        resetAllRevisions()
        NotificationCenter.default.post(name: .primuseTVDecodedArtworkDidClear, object: self)
    }

    private func resetAllRevisions() {
        cache.removeAllObjects()
        globalRevision &+= 1
        playlistRevision &+= 1
        artistRevisions.removeAll(keepingCapacity: false)
        entityRevisions.removeAll(keepingCapacity: false)
    }

    private func trimRevisionTablesIfNeeded() {
        if artistRevisions.count > 2_000 || entityRevisions.count > 4_000 {
            resetAllRevisions()
        }
    }
}

struct TVDeferredMenuContent<Content: View>: View {
    private let build: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.build = content
    }

    var body: some View {
        build()
    }
}

/// 卡片只观察自己的封面令牌。换卡片、换源或目录恢复可读时重新加载。
struct TVArtworkOwner {
    let id: String
    let artist: PrimuseKit.Artist?
    let song: Song?

    struct Request: Equatable {
        let key: MusicLibrary.ArtworkLookupKey
        let revision: Int
        let readable: Bool
    }
}

extension View {
    @MainActor
    func tvArtworkOwner(
        _ key: MusicLibrary.ArtworkLookupKey?, in library: MusicLibrary, into result: Binding<TVArtworkOwner?>
    ) -> some View {
        let request = key.map {
            TVArtworkOwner.Request(key: $0, revision: library.artworkLookupToken(for: $0).revision,
                                   readable: library.artworkCatalogIsReadable)
        }
        return task(id: request) {
            guard let request else { return }
            let id: String
            let artist: PrimuseKit.Artist?
            switch request.key {
            case .album(let albumID):
                guard !albumID.isEmpty else { return }
                id = albumID
                artist = nil
            case .artist(let artistID):
                id = artistID
                artist = await library.visibleArtistOffTheMain(artistID)
            }
            guard !Task.isCancelled else { return }
            let resolution = await ArtworkSongResolutionMemo.shared.resolveWithRetries(
                for: request.key,
                revision: request.revision,
                library: library
            )
            guard !Task.isCancelled, request.revision == library.artworkLookupToken(for: request.key).revision else { return }
            switch resolution {
            case .resolved(let song):
                result.wrappedValue = TVArtworkOwner(id: id, artist: artist, song: song)
            case .unavailable:
                if case .artist = request.key, artist != nil {
                    result.wrappedValue = TVArtworkOwner(id: id, artist: artist, song: nil)
                }
            }
        }
    }
}

struct TVArtistArtworkView: View {
    @Environment(TVStore.self) private var store
    let artist: TVArtist
    let size: CGFloat
    var presentationRole: ArtworkPresentationRole = .staticFirstFrame
    @State private var image: UIImage?
    @State private var cacheRevision = 0
    @State private var loaded: TVArtworkOwner?

    /// 只随这个艺人自己的封面字段失效, 扫描入库时别的艺人变化不牵动这一格。
    private var reference: String? {
        let current = (loaded?.id == artist.id ? loaded?.artist : nil)
            ?? PrimuseKit.Artist(id: artist.id, name: artist.name)
        return SubsonicArtistArtworkRequest.contextualReference(artist: current, song: fallbackSong)
    }
    private var resolution: LibraryArtworkOverrideResolution {
        store.library.artworkPresentation(for: .init(kind: .artist, id: artist.id)).resolution
    }
    /// 没有专属头像、或头像读不到时用这首歌的封面,与 iPhone、Mac 的艺人卡片一致。
    /// 只当专辑艺人出现的艺人(群星这类)也由它兜底。
    private var fallbackSong: Song? { loaded?.id == artist.id ? loaded?.song : nil }
    private var metadataRecordID: String {
        ArtistMetadataStore.shared.recordID(forArtistName: artist.name)
    }
    private var maxPixelSize: Int { max(256, Int((size * 2).rounded(.up))) }
    private var cacheVersionTag: String {
        var songIDs: [String] = []
        var tokens: [String] = []
        if let fallbackID = fallbackSong?.id { songIDs.append(fallbackID) }
        switch resolution {
        case .selectedSong(let songID): songIDs.append(songID)
        case .uploaded(let contentID): tokens.append(contentID)
        case .automatic: break
        }
        return TVDecodedArtworkCache.shared.versionTag(
            artistID: artist.id,
            metadataRecordID: metadataRecordID,
            songIDs: songIDs,
            tokens: tokens
        )
    }
    private var decodedCacheKey: String {
        let fallback = fallbackSong.map { "\($0.id)|\($0.coverArtFileName ?? "")" } ?? ""
        return "artist:\(artist.id)#\(reference ?? "")#\(fallback)#\(resolution)#\(store.library.artworkOverrideRevision)"
            + "#v\(cacheVersionTag)#\(SubsonicArtistArtworkRequest.refreshToken(reference: reference))@\(maxPixelSize)"
    }
    private var taskIdentity: String { "\(decodedCacheKey)#\(cacheRevision)#\(loaded?.id == artist.id)" }

    var body: some View {
        let displayed = image ?? TVDecodedArtworkCache.shared.image(forKey: decodedCacheKey)
        ZStack {
            TVCoverArt(tint: artist.tint, tint2: artist.tint2, glyph: artist.glyph, size: size, radius: size / 2)
            if let displayed {
                UploadedArtworkAnimation(
                    contentID: store.library.artworkPresentation(for: .init(kind: .artist, id: artist.id)).uploadedContentID,
                    presentationRole: presentationRole
                ) {
                    Image(uiImage: displayed).resizable().scaledToFill()
                }
                    .frame(width: size, height: size)
            }
        }
        .frame(width: size, height: size).clipShape(Circle())
        .tvArtworkOwner(.artist(artist.id), in: store.library, into: $loaded)
        .task(id: taskIdentity) {
            guard loaded?.id == artist.id else { image = nil; return }
            let requestIdentity = taskIdentity
            let cacheKey = decodedCacheKey
            if let cached = TVDecodedArtworkCache.shared.image(forKey: cacheKey) {
                image = cached
                return
            }
            image = nil
            let data = await artworkData()
            guard !Task.isCancelled, taskIdentity == requestIdentity, let data else { return }
            let targetPixels = maxPixelSize
            let decoded = await Task.detached(priority: .utility) {
                Self.decodeThumbnail(data, maxPixelSize: targetPixels)
            }.value
            guard !Task.isCancelled, taskIdentity == requestIdentity else { return }
            if let decoded { TVDecodedArtworkCache.shared.store(decoded, forKey: cacheKey) }
            image = decoded
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidCache)) { note in
            if Self.matchesArtworkNotification(
                note, artistID: artist.id, reference: reference,
                fallbackSongID: fallbackSong?.id, resolution: resolution,
                metadataRecordID: metadataRecordID
            ) {
                cacheRevision &+= 1
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidInvalidate)) { note in
            if Self.matchesArtworkNotification(
                note, artistID: artist.id, reference: reference,
                fallbackSongID: fallbackSong?.id, resolution: resolution,
                metadataRecordID: metadataRecordID
            ) {
                cacheRevision &+= 1
            }
        }
    }

    static func matchesArtworkNotification(
        _ note: Notification,
        artistID: String,
        reference: String?,
        fallbackSongID: String?,
        resolution: LibraryArtworkOverrideResolution,
        metadataRecordID: String? = nil
    ) -> Bool {
        if note.userInfo?["all"] as? Bool == true || (note.userInfo?["sourceID"] as? String) != nil {
            return true
        }
        var localSongIDs: Set<String> = []
        var localTokens: Set<String> = [artistID]
        if let metadataRecordID, !metadataRecordID.isEmpty { localTokens.insert(metadataRecordID) }
        if let fallbackSongID { localSongIDs.insert(fallbackSongID) }
        if let reference, !reference.isEmpty { localTokens.insert(reference) }
        switch resolution {
        case .selectedSong(let songID): localSongIDs.insert(songID)
        case .uploaded(let contentID): localTokens.insert(contentID)
        case .automatic: break
        }
        if let batch = ArtworkInvalidationBatch.from(note) {
            if batch.songIDs.isEmpty && batch.references.isEmpty { return true }
            return batch.songIDs.contains { localSongIDs.contains($0) }
                || batch.references.contains { localTokens.contains($0) }
        }
        let targetArtistID = note.userInfo?["artistID"] as? String
        let tokens = note.userInfo?["tokens"] as? [String] ?? []
        var songIDs: [String] = []
        if let objectID = note.object as? String { songIDs.append(objectID) }
        if let singleID = note.userInfo?["songID"] as? String { songIDs.append(singleID) }
        if let manyIDs = note.userInfo?["songIDs"] as? [String] { songIDs.append(contentsOf: manyIDs) }
        if targetArtistID == nil && songIDs.isEmpty && tokens.isEmpty { return true }
        if targetArtistID == artistID { return true }
        if let metadataRecordID, !metadataRecordID.isEmpty, targetArtistID == metadataRecordID { return true }
        if songIDs.contains(where: { localSongIDs.contains($0) }) { return true }
        return tokens.contains(where: { localTokens.contains($0) })
    }

    private func artworkData() async -> Data? {
        if let data = await artistImageData() { return data }
        guard let song = fallbackSong else { return nil }
        return await store.songArtworkData(songID: song.id, coverRef: song.coverArtFileName, maximumPixels: maxPixelSize)
    }

    @MainActor
    static func resolveArtistImageData(
        overrideData: @MainActor () async -> Data?,
        sourceData: @MainActor () async -> Data?,
        appleData: @MainActor () async -> Data?,
        cachedPortraitData: @MainActor () async -> Data?,
        cachedArtistData: @MainActor () async -> Data?,
        isServerArtist: Bool
    ) async -> Data? {
        if let data = await overrideData() { return data }
        if let data = await sourceData() { return data }
        if let data = await appleData() { return data }
        if let data = await cachedPortraitData() { return data }
        let cached = await cachedArtistData()
        if isServerArtist, let cached,
           SourceArtworkDataValidator.isDefaultArtistPlaceholder(cached) { return nil }
        return cached
    }

    private func artistImageData() async -> Data? {
        await Self.resolveArtistImageData(
            overrideData: {
                switch resolution {
                case .uploaded(let contentID):
                    return await MetadataAssetStore.tvCustomArtworkData(contentID: contentID)
                case .selectedSong(let songID):
                    guard let song = store.library.song(id: songID) else { return nil }
                    return await store.songArtworkData(
                        songID: song.id, coverRef: song.coverArtFileName, maximumPixels: maxPixelSize
                    )
                case .automatic:
                    return nil
                }
            },
            sourceData: {
                guard let reference, !reference.isEmpty else { return nil }
                let cacheID = SubsonicArtistArtworkRequest.cacheID(artistID: artist.id, reference: reference)
                let owned = SourceOwnedArtworkReference.resolve(reference)
                let source = owned.flatMap { store.source(id: $0.sourceID) }
                // 源停用或删了就不再读它给的头像,往下用缓存肖像和歌曲封面。
                guard owned == nil || (source?.isEnabled == true && source?.isDeleted != true) else { return nil }
                return await sourceImageData(reference: reference, cacheID: cacheID, owned: owned, source: source)
            },
            appleData: {
                // Apple 目录里的照片只给有 Apple Music 歌曲的歌手，现取、不存盘。
                guard await store.library.artistHasAppleMusicSongsOffTheMain(artist.id) else { return nil }
                return await ArtworkFetchService.shared.fetchArtistImage(
                    artistName: artist.name, artistID: artist.id, isAppleMusicArtist: true
                )
            },
            cachedPortraitData: {
                await ArtistFanartAssetLoader.shared.cachedPortraitData(forArtistKey: artist.name)
            },
            cachedArtistData: {
                await Self.cachedArtistImage(id: artist.id)
            },
            isServerArtist: SubsonicArtistArtworkRequest.isServerArtist(reference)
        )
    }

    @concurrent
    nonisolated private static func cachedArtistImage(id: String, maximumAge: TimeInterval? = nil) async -> Data? {
        guard !Task.isCancelled else { return nil }
        return MetadataAssetStore.shared.cachedArtistImage(forArtistID: id, maximumAge: maximumAge)
    }

    private func sourceImageData(
        reference: String,
        cacheID: String,
        owned: SourceOwnedArtworkReference.Resolved?,
        source: MusicSource?
    ) async -> Data? {
        if let data = await Self.cachedArtistImage(
            id: cacheID,
            maximumAge: SubsonicArtistArtworkRequest.isServerArtist(reference)
                ? SubsonicArtistArtworkRequest.refreshInterval : nil
        ) { return data }
        let credential = source.flatMap { TVCredentialStore.credential(for: $0, bundle: store.credentialBundle) }
        if let source, source.type == .fnMusic,
           let client = store.fnMusicClient(for: source.id),
           let data = try? await client.coverData(reference: owned?.reference ?? reference, size: 480, maximumBytes: 8 * 1024 * 1024),
           !Task.isCancelled, store.source(id: source.id) == source {
            _ = await MetadataAssetStore.shared.storeArtistImage(data, forArtistID: cacheID)
            return data
        }
        if let data = await TVArtistArtworkReader.read(reference: owned?.reference ?? reference, source: source, credential: credential),
           !Task.isCancelled,
           source.map({ store.source(id: $0.id) == $0 }) ?? true {
            _ = await MetadataAssetStore.shared.storeArtistImage(data, forArtistID: cacheID)
            return data
        }
        if let cached = await Self.cachedArtistImage(id: cacheID),
           !SourceArtworkDataValidator.isDefaultArtistPlaceholder(cached) { return cached }
        return nil
    }

    private nonisolated static func decodeThumbnail(_ data: Data, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ), let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

enum TVArtistArtworkReader {
    private static let maximumBytes = 8 * 1024 * 1024
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    static func read(reference: String, source: MusicSource?, credential: SourceCredential?) async -> Data? {
        if let source, TVSourceAssetReader.supports(source.type) {
            guard let data = await TVSourceAssetReader.shared.artworkData(
                reference: reference, source: source, credential: credential, maximumBytes: maximumBytes
            ), !Task.isCancelled else { return nil }
            return TVSourceAssetReader.supportsFileArtwork(source.type)
                ? await Task.detached(priority: .utility) { LibraryArtworkImageProcessor.process(data) }.value
                : data
        }
        do {
            try Task.checkCancellation()
            let data: Data
            if let source, let reader = TVPlaybackCoordinator.makeDirectReader(source: source, filePath: reference, credential: credential) {
                do {
                    let count = try await reader.contentLength()
                    guard count > 0, count <= Int64(maximumBytes) else { await reader.close(); return nil }
                    data = try await reader.read(offset: 0, length: count)
                    await reader.close()
                } catch {
                    await reader.close()
                    throw error
                }
            } else {
                let request: URLRequest
                if let source {
                    guard [.webdav, .infiniCloud, .openList, .oneDrive, .dropbox, .pcloud].contains(source.type) else { return nil }
                    let file = Song(id: "artist-artwork", title: "", fileFormat: .mp3, filePath: reference, sourceID: source.id)
                    let resolved = try await StreamResolverRegistry.shared.resolve(for: file, source: source, credential: credential)
                    var value = URLRequest(url: resolved.url)
                    for (key, header) in resolved.headers { value.setValue(header, forHTTPHeaderField: key) }
                    request = value
                } else {
                    guard let url = URL(string: reference), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
                    request = URLRequest(url: url)
                }
                let response: URLResponse
                (data, response) = try await StreamResolverHTTPTransport.data(for: request, session: Self.session, maximumBytes: maximumBytes)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            }
            try Task.checkCancellation()
            return await Task.detached(priority: .utility) { LibraryArtworkImageProcessor.process(data) }.value
        } catch { return nil }
    }
}

/// 播放页按歌手名打开的那几位艺人。
struct TVArtistLinkPresentation: Identifiable {
    let id = UUID()
    let artists: [TVArtist]
}

/// 一位就直接是艺人页;几位(合唱、feat.)先列出来选一位。
struct TVArtistLinkView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let artists: [TVArtist]
    @State private var chosen: TVArtist?

    var body: some View {
        if let artist = chosen ?? (artists.count == 1 ? artists.first : nil) {
            // 这一页盖在播放页上:在这里开播就关掉自己,回到播放页听刚点的那首。
            TVArtistDetailView(artist: artist, openPlayer: { dismiss() })
        } else {
            ZStack {
                TVModalDimScrim()
                VStack(alignment: .leading, spacing: 26) {
                    Text(String(localized: "tab_artists"))
                        .tvFont(.pageTitle)
                        .foregroundStyle(TVColor.text)
                    HStack(spacing: 36) {
                        ForEach(artists) { artist in
                            TVArtistCard(artist: artist, size: 200, action: { chosen = artist })
                                .frame(width: 240)
                        }
                    }
                    .focusSection()
                }
                .padding(.horizontal, 60).padding(.vertical, 46)
                .tvPanel(radius: 26)
                .tvModalCardEntrance()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
            .onExitCommand { dismiss() }
        }
    }
}
#endif
