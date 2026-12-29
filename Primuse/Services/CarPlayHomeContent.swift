import Foundation
import struct MusicKit.MusicAuthorization
import struct MusicKit.MusicDataRequest
import PrimuseKit
#if os(iOS)
import CarPlay
import Combine
import ImageIO
import UIKit
#endif

actor CarPlayAppleMusicArtwork {
    enum Kind: String, Sendable { case songs, playlists }
    private struct Response: Decodable {
        struct Item: Decodable {
            struct Attributes: Decodable {
                struct Artwork: Decodable { let url: String? }
                let artwork: Artwork?
            }
            struct Relationships: Decodable {
                struct Catalog: Decodable { let data: [Item] }
                let catalog: Catalog?
            }
            let attributes: Attributes?
            let relationships: Relationships?
        }
        let data: [Item]
    }
    private struct Entry {
        let reference: String?
        let expires: Date
    }
    static let shared = CarPlayAppleMusicArtwork()
    private let fetch: @Sendable (URL) async throws -> Data
    private let isAuthorized: @Sendable () -> Bool
    private var cache: [String: Entry] = [:]
    private var requests: [String: Task<String?, Never>] = [:]
    private var activeRequests = 0

    init(fetch: @escaping @Sendable (URL) async throws -> Data = { url in
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        return try await MusicDataRequest(urlRequest: request).response().data
    }, isAuthorized: @escaping @Sendable () -> Bool = { MusicAuthorization.currentStatus == .authorized }) {
        self.fetch = fetch
        self.isAuthorized = isAuthorized
    }

    func reference(kind: Kind, id: String, pixelSize: Int) async -> String? {
        guard isAuthorized(), let url = Self.resourceURL(kind: kind, id: id) else { return nil }
        let key = "\(kind.rawValue)/\(id)"
        let reference: String?
        if let cached = cache[key], cached.expires > Date() {
            reference = cached.reference
        } else if let request = requests[key] {
            reference = await request.value
        } else {
            let request = Task { await self.fetchReference(url: url) }
            requests[key] = request
            reference = await request.value
            requests[key] = nil
            if cache.count >= 256, let oldest = cache.min(by: { $0.value.expires < $1.value.expires })?.key {
                cache[oldest] = nil
            }
            cache[key] = Entry(reference: reference, expires: Date().addingTimeInterval(reference == nil ? 30 : 3_600))
        }
        guard !Task.isCancelled, let reference else { return nil }
        let side = String(max(1, min(1_024, pixelSize)))
        let resolved = reference.replacingOccurrences(of: "{w}", with: side).replacingOccurrences(of: "{h}", with: side)
        guard let url = URL(string: resolved), url.scheme == "https", let host = url.host, !host.isEmpty else { return nil }
        return resolved
    }

    nonisolated static func resourceURL(kind: Kind, id: String) -> URL? {
        let prefix = kind == .songs ? "i." : "p."
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        guard id.hasPrefix(prefix), id.count > prefix.count,
              id.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return URL(string: "https://api.music.apple.com/v1/me/library/\(kind.rawValue)/\(id)?include=catalog")
    }

    private func fetchReference(url: URL) async -> String? {
        while activeRequests >= 4 {
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return nil }
        }
        guard !Task.isCancelled, isAuthorized() else { return nil }
        activeRequests += 1
        defer { activeRequests -= 1 }
        guard let data = try? await fetch(url), let response = try? JSONDecoder().decode(Response.self, from: data),
              let item = response.data.first else { return nil }
        // Library Artwork may use a MusicKit-only scheme. The REST resource exposes its public bitmap URL.
        return item.attributes?.artwork?.url ?? item.relationships?.catalog?.data.first?.attributes?.artwork?.url
    }
}

/// 为系统「正在播放」、CarPlay、手表和小组件解析 Apple Music 封面位图。
@MainActor
enum AppleMusicSongArtwork {
    /// 手表、小组件和系统「正在播放」传 `mirrorsIntoSongCache: false`: 按 songID 存进封面库会发
    /// 封面已缓存的通知, 播放页随即改按像素取色(播放中途变色), 它们只要这一张图。
    static func image(for song: Song, pixelSize: Int, mirrorsIntoSongCache: Bool = true) async -> PlatformImage? {
        if StoredArtworkOrigin.preservesLocalChoice(song.coverArtFileName),
           let image = await CachedArtworkView.resolveImage(
            coverRef: song.coverArtFileName, songID: song.id, size: CGFloat(pixelSize),
            sourceID: song.sourceID, filePath: song.filePath, fileFormat: song.fileFormat,
            sourceManager: AppServices.shared.sourceManager
           ) {
            return image
        }
        let songID = mirrorsIntoSongCache ? song.id : nil
        let reference = AppServices.shared.appleMusicLibrary.cachedMusicKitSong(amID: song.filePath)?.artwork?
            .url(width: pixelSize, height: pixelSize)?.absoluteString
        if let image = await bitmap(references: [reference, song.coverArtFileName], pixelSize: pixelSize, songID: songID) { return image }
        if let image = await importedImage(for: song, pixelSize: pixelSize) { return image }
        guard !Task.isCancelled else { return nil }
        let libraryReference = await CarPlayAppleMusicArtwork.shared.reference(kind: .songs, id: song.filePath, pixelSize: pixelSize)
        return await bitmap(references: [libraryReference], pixelSize: pixelSize, songID: songID)
    }

    @concurrent
    private static func importedImage(for song: Song, pixelSize: Int) async -> PlatformImage? {
        // ArtworkImage 能画 musicKit://，系统媒体控件需要解码后的位图。
        guard !Task.isCancelled,
              let data = await AppServices.shared.appleMusicLibrary.importedArtworkData(
                  songID: song.id, amID: song.filePath, skipIfMusicKitArtworkExists: false
              ), !Task.isCancelled,
              let image = PlayerBackdropImaging.decodedImage(data: data, maxPixel: pixelSize)
        else { return nil }
        return PlatformImage.fromCGImage(image)
    }

    static func bitmap(references: [String?], pixelSize: Int, songID: String? = nil) async -> PlatformImage? {
        for reference in references {
            guard let reference = httpReference(reference) else { continue }
            // MusicKit artwork URLs are public images, not requests to an audio source connector.
            if let image = await CachedArtworkView.resolveImage(coverRef: reference, songID: songID,
                size: CGFloat(pixelSize), sourceID: nil, filePath: nil, fileFormat: nil,
                sourceManager: AppServices.shared.sourceManager) { return image }
        }
        return nil
    }

    static func httpReference(_ reference: String?) -> String? {
        guard let reference, let url = URL(string: reference), let host = url.host, !host.isEmpty,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return reference
    }
}

#if os(iOS)
@MainActor
final class CarPlayArtworkUpdates {
    private final class Bindings {
        var entries: [(Set<String>, @MainActor () -> Void)] = []
    }
    private let owners = NSMapTable<AnyObject, Bindings>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private var subscriptions: [AnyCancellable] = []

    init(center: NotificationCenter = .default) {
        subscriptions = [
            center.publisher(for: .primuseArtworkDidCache).sink { [weak self] notification in
                let tokens = Self.cacheTokens(from: notification)
                guard !tokens.isEmpty else { return }
                Task { @MainActor [weak self] in self?.refresh(tokens: tokens) }
            },
            center.publisher(for: .primuseArtworkDidInvalidate).sink { [weak self] notification in
                if notification.userInfo?["all"] as? Bool == true || notification.userInfo?["sourceID"] != nil {
                    Task { @MainActor [weak self] in self?.refreshAll() }
                    return
                }
                if let batch = ArtworkInvalidationBatch.from(notification) {
                    Task { @MainActor [weak self] in self?.refresh(batch: batch) }
                    return
                }
                let tokens = Self.invalidationTokens(from: notification)
                guard !tokens.isEmpty else { return }
                Task { @MainActor [weak self] in self?.refresh(tokens: tokens) }
            },
        ]
    }

    func bind(owner: AnyObject, songIDs: Set<String>, refresh: @escaping @MainActor () -> Void) {
        guard !songIDs.isEmpty else { return }
        let bindings = owners.object(forKey: owner) ?? Bindings()
        bindings.entries.append((songIDs, refresh))
        owners.setObject(bindings, forKey: owner)
    }

    private func refresh(tokens: Set<String>) {
        guard let bindings = owners.objectEnumerator()?.allObjects as? [Bindings] else { return }
        for group in bindings {
            for (bound, refresh) in group.entries where !bound.isDisjoint(with: tokens) { refresh() }
        }
    }

    private func refresh(batch: ArtworkInvalidationBatch) {
        guard let bindings = owners.objectEnumerator()?.allObjects as? [Bindings] else { return }
        for group in bindings {
            for (bound, refresh) in group.entries where bound.contains(where: batch.contains) { refresh() }
        }
    }

    private func refreshAll() {
        guard let bindings = owners.objectEnumerator()?.allObjects as? [Bindings] else { return }
        for group in bindings {
            for (_, refresh) in group.entries { refresh() }
        }
    }

    nonisolated private static func cacheTokens(from note: Notification) -> Set<String> {
        var tokens: Set<String> = []
        if let id = note.object as? String, !id.isEmpty { tokens.insert(id) }
        if let id = note.userInfo?["songID"] as? String, !id.isEmpty { tokens.insert(id) }
        if let ids = note.userInfo?["songIDs"] as? [String] {
            for id in ids where !id.isEmpty { tokens.insert(id) }
        }
        return tokens
    }

    nonisolated private static func invalidationTokens(from note: Notification) -> Set<String> {
        var tokens = cacheTokens(from: note)
        for key in ["oldRef", "newRef", "albumID", "artistID"] {
            if let token = note.userInfo?[key] as? String, !token.isEmpty { tokens.insert(token) }
        }
        if let extra = note.userInfo?["tokens"] as? [String] {
            for token in extra where !token.isEmpty { tokens.insert(token) }
        }
        return tokens
    }

    func removeAll() { owners.removeAllObjects() }
}

@MainActor
enum CarPlayTemplateImages {
    static let listSide = min(CPListItem.maximumImageSize.width, CPListItem.maximumImageSize.height)
    private static let placeholders = NSCache<NSString, UIImage>()

    /// 车机没开、App 在后台时用不上:放掉(`DecodedImageCacheBudget.keepsCarPlayCaches`)。
    static func removeAllPlaceholders() {
        placeholders.removeAllObjects()
    }

    static func placeholder(_ symbol: String, side: CGFloat = listSide, scale: CGFloat = 2, artwork: Bool = true) -> UIImage {
        let key = "\(symbol):\(side):\(scale):\(artwork)" as NSString
        if let cached = placeholders.object(forKey: key) { return cached }
        let asset = UIImageAsset()
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.opaque = artwork
            let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
                if artwork {
                    UIColor.secondarySystemBackground.resolvedColor(with: traits).setFill()
                    context.fill(CGRect(x: 0, y: 0, width: side, height: side))
                }
                let glyph = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: side * 0.44, weight: .medium))?
                    .withTintColor(UIColor.label.resolvedColor(with: traits), renderingMode: .alwaysOriginal)
                if let glyph {
                    let ratio = min(side * 0.52 / glyph.size.width, side * 0.52 / glyph.size.height)
                    let size = CGSize(width: glyph.size.width * ratio, height: glyph.size.height * ratio)
                    glyph.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
                }
            }
            asset.register(image.withRenderingMode(.alwaysOriginal), with: traits)
        }
        let image = asset.image(with: .current)
        placeholders.setObject(image, forKey: key, cost: Int(side * scale * side * scale * 8))
        placeholders.totalCostLimit = 12 * 1_024 * 1_024
        return image
    }

    /// 分区标题右侧按钮的图标：透明底，深浅色各画一份系统符号，撑满按钮图的大部分。
    static func headerButtonGlyph(_ symbol: String, scale: CGFloat = 2) -> UIImage {
        let side = max(1, min(CPButtonMaximumImageSize.width, CPButtonMaximumImageSize.height))
        let key = "button:\(symbol):\(side):\(scale)" as NSString
        if let cached = placeholders.object(forKey: key) { return cached }
        let asset = UIImageAsset()
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.opaque = false
            let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
                let glyph = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: side * 0.6, weight: .semibold))?
                    .withTintColor(UIColor.label.resolvedColor(with: traits), renderingMode: .alwaysOriginal)
                guard let glyph else { return }
                let ratio = min(side * 0.72 / glyph.size.width, side * 0.72 / glyph.size.height)
                let size = CGSize(width: glyph.size.width * ratio, height: glyph.size.height * ratio)
                glyph.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
            }
            asset.register(image.withRenderingMode(.alwaysOriginal), with: traits)
        }
        let image = asset.image(with: .current)
        placeholders.setObject(image, forKey: key, cost: Int(side * scale * side * scale * 8))
        return image
    }

    static func square(_ image: UIImage, side: CGFloat = listSide, scale: CGFloat = 2) -> UIImage {
        guard image.size.width > 0, image.size.height > 0 else { return placeholder("music.note", side: side, scale: scale) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            let ratio = max(side / image.size.width, side / image.size.height)
            let size = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
            image.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
        }.withRenderingMode(.alwaysOriginal)
        return rendered
    }

    static func rowSide(for style: CarPlayBrowseStyle) -> CGFloat {
        let maximum: CGSize
        if #available(iOS 26.0, *) {
            switch style {
            case .cards: maximum = CPListImageRowItemCardElement.maximumImageSize
            case .capsules: maximum = CPListImageRowItemCondensedElement.maximumImageSize
            default: maximum = CPListImageRowItemRowElement.maximumImageSize
            }
        } else { maximum = CPListImageRowItem.maximumImageSize }
        return max(1, min(160, maximum.width, maximum.height))
    }
}

enum CarPlayContentArtwork: Sendable {
    case song(Song), album(Album), playlist(Playlist)
    case songReference(id: String, coverRef: String?)
    case radio(RadioStationArtworkResolutionPlan, modifiedAt: Date)

    static func stationLogo(_ station: RadioStation) -> Self? {
        let plan = RadioStationArtworkResolutionPolicy.makePlan(for: station)
        return plan.usesPlaceholderOnly ? nil : .radio(plan, modifiedAt: station.modifiedAt)
    }

    /// 同一张封面在多次列表重建之间的稳定标识。歌曲带上 coverRef，换了封面文件
    /// 就是另一张图；专辑与歌单只认 ID，它们的封面变化由覆盖版本号负责作废。
    var cacheIdentity: String {
        switch self {
        case .song(let song): "song:\(song.id):\(song.coverArtFileName ?? "")"
        case .songReference(let id, let coverRef): "song:\(id):\(coverRef ?? "")"
        case .radio(let plan, let date): "radio:\(plan.identity.stationID):\(date.timeIntervalSinceReferenceDate.bitPattern):\(plan.identity.hashValue)"
        case .album(let album): "album:\(album.id)"
        case .playlist(let playlist): "playlist:\(playlist.id)"
        }
    }
}

/// 已经取到并渲染好的 CarPlay 行内封面。
///
/// 只在主线程访问，容量按「一屏几十行 × 几个尺寸」取，超出由 NSCache 自行淘汰。
@MainActor
enum CarPlayRenderedArtwork {
    private static let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 256
        return cache
    }()
    private static var invalidationObserver: NSObjectProtocol?
    private(set) static var invalidationRevision: UInt64 = 0

    static var currentInvalidationRevision: UInt64 {
        ensureInvalidationObserver()
        return invalidationRevision
    }

    static func image(forKey key: String) -> UIImage? {
        ensureInvalidationObserver()
        return images.object(forKey: key as NSString)
    }

    static func store(_ image: UIImage, forKey key: String) {
        ensureInvalidationObserver()
        images.setObject(image, forKey: key as NSString)
    }

    static func handleArtworkInvalidation() {
        invalidationRevision &+= 1
        images.removeAllObjects()
    }

    static func removeAll() { images.removeAllObjects() }

    private static func ensureInvalidationObserver() {
        guard invalidationObserver == nil else { return }
        invalidationObserver = NotificationCenter.default.addObserver(
            forName: .primuseArtworkDidInvalidate,
            object: nil,
            queue: nil
        ) { _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { Self.handleArtworkInvalidation() }
            } else {
                Task { @MainActor in Self.handleArtworkInvalidation() }
            }
        }
    }
}

struct CarPlayHomeItem: Identifiable, Sendable {
    enum Target: Sendable {
        case nowPlaying
        case listeningSpace(ListeningSpace)
        case song(String, queue: [String])
        case playlist(String, directly: Bool)
        case album(String, directly: Bool)
        case folder(LibraryFolderNodeID, directly: Bool)
        case radio(String)
        /// 「开始听」的一张卡片:点了按它的规则抽一批歌起播。
        case listeningIntent(String)
        case unavailable
    }
    let id: String
    let title: String
    var subtitle: String? = nil
    var symbol = "music.note"
    var artwork: CarPlayContentArtwork? = nil
    var enabled = true
    var playing = false
    let target: Target
}

struct CarPlayHomeBlock: Identifiable {
    let configuration: CarPlayLayoutBlock
    var items: [CarPlayHomeItem]
    /// 首页没放完：这块按设置的个数之外还有，或被首页总行数截掉了。标题右侧给「查看全部」。
    var hasMore = false
    var id: String { configuration.id }
    var title: String {
        configuration.title.isEmpty ? NSLocalizedString(configuration.kind.titleKey, comment: "") : configuration.title
    }
}

/// Both the editor and the CarPlay templates resolve the same identities and
/// apply the same grouping budget; previewing never starts audio playback.
@MainActor
enum CarPlayHomeContent {
    static func resolve(_ configuration: CarPlayLayoutConfiguration) -> [CarPlayHomeBlock] {
        let configured = configuration.blocks
        // 每块多取一个，用来判断这块后面还有没有（见 CarPlayHomeMorePolicy）。
        let probes = configured.map { block -> CarPlayLayoutBlock in
            var probe = block
            probe.itemLimit = CarPlayHomeMorePolicy.probeLimit(for: block.itemLimit)
            return probe
        }
        let resolved = CarPlayEditorCatalog.shared.snapshot.blocks(probes, in: configuration,
            folders: CarPlayFolderLibrary.shared.index, nowPlaying: nowPlayingItem(),
            shortcuts: CarPlayListeningShortcuts.items(configuration))
        var remainingRows = max(1, CPListTemplate.maximumItemCount - 4)
        var remainingSections = max(1, CPListTemplate.maximumSectionCount - 1)
        return zip(configured, resolved)
            .filter { block, _ in block.isVisible && block.kind != .siri }
            .map { (block, source) -> CarPlayHomeBlock in
                let fetchedCount = source.items.count
                let columns = block.style == .list ? 1 : imageRowCapacity
                let available = remainingSections > 0 ? remainingRows * columns : 0
                let items = Array(source.items.prefix(min(block.itemLimit, available)))
                if !items.isEmpty {
                    remainingRows -= (items.count + columns - 1) / columns
                    remainingSections -= 1
                }
                return CarPlayHomeBlock(
                    configuration: block,
                    items: items,
                    hasMore: CarPlayHomeMorePolicy.hasMore(
                        fetchedCount: fetchedCount, itemLimit: block.itemLimit, shownCount: items.count
                    )
                )
            }
    }

    /// 「查看全部」：首页这一块的完整内容，取法同首页，只受车机列表上限。块已经不在布局里时是 nil。
    static func fullBlock(id: String, in configuration: CarPlayLayoutConfiguration) -> CarPlayHomeBlock? {
        guard var block = configuration.blocks.first(where: { $0.id == id }) else { return nil }
        block.itemLimit = max(block.itemLimit, CPListTemplate.maximumItemCount)
        return CarPlayEditorCatalog.shared.snapshot.blocks([block], in: configuration,
            folders: CarPlayFolderLibrary.shared.index, nowPlaying: nowPlayingItem(),
            shortcuts: CarPlayListeningShortcuts.items(configuration)).first
    }

    private static func nowPlayingItem() -> CarPlayHomeItem? {
        let player = AppServices.shared.playerService
        guard player.currentSong != nil || player.currentRadioStation != nil else { return nil }
        return CarPlayHomeItem(id: "nowPlaying", title: String(localized: "carplay_now_playing"),
            subtitle: player.spokenWordNames?.itemTitle ?? player.currentSong?.title ?? player.currentRadioStation?.name,
            symbol: "play.circle", artwork: player.currentSong.map(CarPlayContentArtwork.song), target: .nowPlaying)
    }

    /// 车机上封面的尺寸由系统决定，一行放几个只取决于车机屏幕宽度，
    /// 编辑器里的「列数」只管手机上的预览。iOS 26 起一个封面行可以自动折行，
    /// 整个模块尽量放进同一行交给系统排；24 能被 2/3/4/6/8/12 整除，
    /// 超出后另起一行时折行位置仍然对齐。更早的系统只认前几张图，按系统上限切。
    static var imageRowCapacity: Int {
        if #available(iOS 26.0, *) { return 24 }
        return max(1, Int(CPMaximumNumberOfGridImages))
    }

    static func resolve(_ item: CarPlayLayoutItem, directly: Bool) -> CarPlayHomeItem {
        let library = AppServices.shared.musicLibrary
        var resolved: CarPlayHomeItem?
        switch item.kind {
        case .nowPlaying:
            let player = AppServices.shared.playerService
            resolved = CarPlayHomeItem(id: item.id, title: String(localized: "carplay_now_playing"),
                                       subtitle: player.spokenWordNames?.itemTitle ?? player.currentSong?.title
                                           ?? player.currentRadioStation?.name,
                                       symbol: "play.circle", artwork: player.currentSong.map(CarPlayContentArtwork.song),
                                       target: .nowPlaying)
        case .playlist:
            resolved = library.playlists.first { $0.id == item.targetID }.map { playlist($0, directly: directly) }
        case .album:
            resolved = library.visibleAlbum(id: item.targetID).map { album($0, directly: directly) }
        case .song:
            resolved = library.unobservedVisibleSong(id: item.targetID).map { song($0, queue: [$0.id]) }
        case .folder:
            resolved = item.folderID.flatMap { CarPlayFolderLibrary.shared.index?.node(withID: $0) }.map { folder($0, directly: directly) }
        case .radio:
            resolved = AppServices.shared.radioStationsStore.station(id: item.targetID).map {
                CarPlayHomeItem(id: item.id, title: $0.name, subtitle: $0.playbackSubtitle, symbol: "radio", target: .radio($0.id))
            }
        }
        guard let resolved else {
            return CarPlayHomeItem(id: item.id, title: item.title, subtitle: String(localized: "carplay_content_unavailable"),
                                   symbol: "exclamationmark.circle", enabled: false, target: .unavailable)
        }
        return CarPlayHomeItem(id: item.id, title: resolved.title, subtitle: resolved.subtitle,
                               symbol: resolved.symbol, artwork: resolved.artwork, enabled: resolved.enabled, target: resolved.target)
    }

    static func songs(for target: CarPlayHomeItem.Target) -> [Song] {
        let library = AppServices.shared.musicLibrary
        switch target {
        case .song(_, let queue): return queue.compactMap { library.unobservedVisibleSong(id: $0) }
        case .playlist(let id, _): return library.playlistSongs(id)
        case .album(let id, _):
            return library.albumSongs(id)
        case .folder(let id, _): return CarPlayFolderLibrary.shared.songs(in: id)
        case .nowPlaying: return AppServices.shared.playerService.currentSong.map { [$0] } ?? []
        case .radio, .listeningIntent, .listeningSpace, .unavailable: return []
        }
    }

    static func artworkCacheKey(
        _ artwork: CarPlayContentArtwork,
        pixelSize: Int,
        library: MusicLibrary = AppServices.shared.musicLibrary
    ) -> String {
        let inv = CarPlayRenderedArtwork.currentInvalidationRevision
        let vis = library.visibleSongCollectionRevision
        let dis = library.disabledSourceIDsRequestGeneration
        let cat = library.catalogHost?.revisions.songs ?? 0
        let rep = library.songReplacementToken.uuidString
        let contentRevision: String
        switch artwork {
        case .song, .radio:
            contentRevision = "i:\(inv)"
        case .songReference:
            contentRevision = "i:\(inv):v:\(vis):d:\(dis):c:\(cat):r:\(rep)"
        case .album:
            contentRevision = "i:\(inv):a:\(library.albumArtworkLookupRevision):v:\(vis):d:\(dis):c:\(cat):r:\(rep)"
        case .playlist(let playlist):
            let updated = playlist.updatedAt.timeIntervalSinceReferenceDate.bitPattern
            let pins = library.pinnedSongIDs(forPlaylist: playlist.id).joined(separator: ",")
            contentRevision = "i:\(inv):m:\(library.playlistMembershipRevision):p:\(library.localPodcastContentRevision):u:\(updated):pin:\(pins):v:\(vis):d:\(dis):c:\(cat):r:\(rep)"
        }
        return CarPlayArtworkCacheKey.make(
            identity: artwork.cacheIdentity,
            pixelSize: pixelSize,
            overrideRevision: library.artworkOverrideRevision,
            contentRevision: contentRevision
        )
    }

    static func artworkObservationTokens(_ artwork: CarPlayContentArtwork, songIDs: Set<String>) -> Set<String> {
        var tokens = songIDs
        switch artwork {
        case .album(let album): tokens.insert(album.id)
        case .playlist(let playlist): tokens.insert(playlist.id)
        case .song(let song):
            if let ref = song.coverArtFileName, !ref.isEmpty { tokens.insert(ref) }
        case .songReference(_, let coverRef):
            if let ref = coverRef, !ref.isEmpty { tokens.insert(ref) }
        case .radio(let plan, _):
            for case .cachedOrSource(let request) in plan.candidates { tokens.insert(request.coverReference) }
        }
        return tokens
    }

    static func resolveVisibleSong(id: String, in library: MusicLibrary) async -> Song? {
        let lookup = library.authoritativeCatalogLookup ?? library.lookupOutsideTheModel
        let visibility = library.songVisibility
        if let host = library.catalogHost, host.revisions.isReadable {
            return try? await host.reader.read { catalog -> Song? in
                if let lookup {
                    do {
                        guard let song = try lookup.song(id: id) else { return nil }
                        return visibility.shows(song) ? song : nil
                    } catch {}
                }
                return try catalog.songs(ids: [id], scope: LibrarySongScope(includesDisabledSources: false)).first
            }
        }
        if let lookup {
            let outcome: Result<Song?, Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    guard let song = try lookup.song(id: id) else { return nil }
                    return visibility.shows(song) ? song : nil
                }
            }.value
            if case .success(let song) = outcome { return song }
        }
        return library.unobservedVisibleSong(id: id)
    }

    static func resolvePreferredAlbumArtworkSong(albumID: String, in library: MusicLibrary) async -> Song? {
        if PlaybackCatalogAccess.reader(for: library) != nil {
            guard let songID = await ArtworkSongCatalogMemo.shared.preferredSongID(for: .album(albumID), library: library) else {
                return nil
            }
            return await resolveVisibleSong(id: songID, in: library)
        }
        if let lookup = library.authoritativeCatalogLookup ?? library.lookupOutsideTheModel {
            let visibility = library.songVisibility
            let outcome: Result<Song?, Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    guard let songID = try lookup.catalog.preferredArtworkSongID(albumID: albumID),
                          let song = try lookup.song(id: songID) else { return nil }
                    return visibility.shows(song) ? song : nil
                }
            }.value
            if case .success(let song) = outcome { return song }
        }
        return library.preferredArtworkSong(forAlbumID: albumID)
    }

    static func artwork(_ artwork: CarPlayContentArtwork, pixelSize: Int) async -> UIImage? {
        await self.artwork(artwork, pixelSize: pixelSize, library: AppServices.shared.musicLibrary)
    }

    static func artwork(
        _ artwork: CarPlayContentArtwork,
        pixelSize: Int,
        library: MusicLibrary
    ) async -> UIImage? {
        let owner: LibraryArtworkOwner
        switch artwork {
        case .songReference(let id, let coverRef):
            if let song = await resolveVisibleSong(id: id, in: library) { return await songArtwork(song, pixelSize: pixelSize) }
            return await CarPlayArtworkDecoder.shared.thumbnail(forSongID: id, coverRef: coverRef, maximumPixelSize: pixelSize)
        case .song(let song):
            return await songArtwork(song, pixelSize: pixelSize)
        case .radio(let plan, _):
            return await RadioStationArtworkResourceResolver.resolve(
                plan: plan, maximumPixelSize: pixelSize, networkPathGeneration: NetworkMonitor.shared.pathGeneration,
                cacheRevision: CarPlayRenderedArtwork.currentInvalidationRevision, sourceManager: AppServices.shared.sourceManager
            )?.value
        case .album(let album):
            owner = LibraryArtworkOwner(kind: .album, id: album.id)
        case .playlist(let playlist):
            owner = LibraryArtworkOwner(kind: .playlist, id: playlist.id)
        }
        if let override = library.artworkOverride(for: owner) {
            if override.mode == .uploaded,
               let contentID = override.uploadedContentID,
               LibraryArtworkContentIDPolicy.isValid(contentID) {
                return await Task.detached(priority: .utility) {
                    guard let data = MetadataAssetStore.shared.customArtworkData(contentID: contentID),
                          data.count <= 16 * 1_024 * 1_024,
                          let source = CGImageSourceCreateWithData(data as CFData, [
                            kCGImageSourceShouldCache: false
                          ] as CFDictionary),
                          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                            kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceCreateThumbnailWithTransform: true,
                            kCGImageSourceShouldCacheImmediately: true,
                            kCGImageSourceThumbnailMaxPixelSize: pixelSize
                          ] as CFDictionary) else { return nil as UIImage? }
                    return UIImage(cgImage: image)
                }.value
            }
            if override.mode == .selectedSong, let identity = override.selectedSongIdentity {
                if let song = await resolveVisibleSong(id: identity.songID, in: library) {
                    let isEligible = owner.kind == .album
                        ? song.albumID == owner.id
                        : library.rawSongIDs(forPlaylist: owner.id).contains(song.id)
                    if isEligible { return await songArtwork(song, pixelSize: pixelSize) }
                } else if library.catalogHost?.revisions.isReadable != true,
                          library.authoritativeCatalogLookup == nil,
                          library.lookupOutsideTheModel == nil {
                    let presentation = library.artworkPresentation(for: owner)
                    if case .selectedSong = presentation.resolution, let song = presentation.selectedSong {
                        return await songArtwork(song, pixelSize: pixelSize)
                    }
                }
            }
        }
        if case .playlist(let playlist) = artwork {
            let songs = await CarPlayPlaylistArtworkMemberCache.resolveVisibleSongs(
                forPlaylistID: playlist.id,
                limit: 12,
                in: library
            )
            let plan = PlaylistArtworkResolutionPolicy.makePlan(playlist: playlist, songs: songs)
            let sourceID = MirrorPlaylistSuppressionPolicy.key(forPlaylistID: playlist.id)?.sourceID
            let songsByID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let result = await PlaylistArtworkResolver.resolve(plan: plan) { candidate -> UIImage? in
                if candidate.kind == .song {
                    guard let id = candidate.songID, let song = songsByID[id] else { return nil }
                    return await songArtwork(song, pixelSize: pixelSize)
                }
                if sourceID == AppleMusicLibraryIdentity.sourceID {
                    let reference = AppServices.shared.appleMusicLibrary.cachedMusicKitPlaylistArtwork(playlistID: playlist.id)?
                        .url(width: pixelSize, height: pixelSize)?.absoluteString
                    if let image = await AppleMusicSongArtwork.bitmap(references: [reference, candidate.artworkReference], pixelSize: pixelSize) { return image }
                    guard let id = MirrorPlaylistSuppressionPolicy.key(forPlaylistID: playlist.id)?.remotePlaylistID else { return nil }
                    let libraryReference = await CarPlayAppleMusicArtwork.shared.reference(kind: .playlists, id: id, pixelSize: pixelSize)
                    return await AppleMusicSongArtwork.bitmap(references: [libraryReference], pixelSize: pixelSize)
                }
                return await CachedArtworkView.resolveImage(coverRef: candidate.artworkReference, songID: nil,
                    size: CGFloat(pixelSize), sourceID: sourceID, filePath: nil, fileFormat: nil,
                    sourceManager: AppServices.shared.sourceManager,
                    cacheDiscriminator: "carplay:\(playlist.updatedAt.timeIntervalSinceReferenceDate)")
            }
            return result?.value
        }
        guard case .album(let album) = artwork else { return nil }
        guard let song = await resolvePreferredAlbumArtworkSong(albumID: album.id, in: library) else { return nil }
        return await songArtwork(song, pixelSize: pixelSize)
    }

    static func songArtwork(_ song: Song, pixelSize: Int, sourceManager: SourceManager = AppServices.shared.sourceManager) async -> UIImage? {
        if let image = await CarPlayArtworkDecoder.shared.thumbnail(forSongID: song.id,
            coverRef: song.coverArtFileName, sourceID: song.sourceID, maximumPixelSize: pixelSize) { return image }
        if song.sourceID == AppleMusicLibraryIdentity.sourceID {
            return await AppleMusicSongArtwork.image(for: song, pixelSize: pixelSize)
        }
        return await CachedArtworkView.resolveImage(coverRef: song.coverArtFileName, songID: song.id,
            size: CGFloat(pixelSize), sourceID: song.sourceID, filePath: song.filePath, fileFormat: song.fileFormat,
            sourceManager: sourceManager)
    }

    static func artworkSongIDs(
        _ artwork: CarPlayContentArtwork,
        library: MusicLibrary = AppServices.shared.musicLibrary
    ) -> Set<String> {
        let owner: LibraryArtworkOwner
        switch artwork {
        case .song(let song): return [song.id]
        case .songReference(let id, _): return [id]
        case .radio(let plan, _):
            var ids = Set<String>()
            for case .cachedOrSource(let request) in plan.candidates { ids.insert(request.songID) }
            return ids
        case .playlist(let playlist): owner = LibraryArtworkOwner(kind: .playlist, id: playlist.id)
        case .album(let album): owner = LibraryArtworkOwner(kind: .album, id: album.id)
        }
        if let override = library.artworkOverride(for: owner) {
            if override.mode == .uploaded,
               let contentID = override.uploadedContentID,
               LibraryArtworkContentIDPolicy.isValid(contentID) {
                return []
            }
            if override.mode == .selectedSong, let id = override.selectedSongIdentity?.songID, !id.isEmpty {
                return [id]
            }
        }
        switch artwork {
        case .playlist(let playlist):
            return CarPlayPlaylistArtworkMemberCache.cachedVisibleSongIDs(forPlaylistID: playlist.id, in: library) ?? []
        case .album(let album):
            if let cached = ArtworkSongCatalogMemo.shared.cachedSongID(for: .album(album.id), library: library) {
                return [cached]
            }
            guard library.catalogHost?.revisions.isReadable != true,
                  library.authoritativeCatalogLookup == nil,
                  library.lookupOutsideTheModel == nil,
                  library.isReady else { return [] }
            return Set(library.preferredArtworkSong(forAlbumID: album.id).map { [$0.id] } ?? [])
        default: return []
        }
    }

    static func resolveArtworkSongIDs(
        _ artwork: CarPlayContentArtwork,
        library: MusicLibrary = AppServices.shared.musicLibrary
    ) async -> Set<String> {
        let immediate = artworkSongIDs(artwork, library: library)
        if !immediate.isEmpty { return immediate }
        switch artwork {
        case .playlist(let playlist):
            let override = library.artworkOverride(for: LibraryArtworkOwner(kind: .playlist, id: playlist.id))
            if override?.mode == .uploaded, override?.uploadedContentID.map(LibraryArtworkContentIDPolicy.isValid) == true { return [] }
            return await CarPlayPlaylistArtworkMemberCache.resolveVisibleSongIDs(
                forPlaylistID: playlist.id,
                limit: 12,
                in: library
            )
        case .album(let album):
            let override = library.artworkOverride(for: LibraryArtworkOwner(kind: .album, id: album.id))
            if override?.mode == .uploaded, override?.uploadedContentID.map(LibraryArtworkContentIDPolicy.isValid) == true { return [] }
            guard let songID = await ArtworkSongCatalogMemo.shared.preferredSongID(for: .album(album.id), library: library) else {
                return []
            }
            return [songID]
        case .song, .songReference, .radio:
            return immediate
        }
    }

    private static func playlist(_ playlist: Playlist, directly: Bool) -> CarPlayHomeItem {
        let summary = AppServices.shared.musicLibrary.songSummary(forPlaylist: playlist.id)
        return CarPlayHomeItem(id: playlist.id, title: playlist.name, subtitle: count(summary.count),
                               symbol: playlist.id == MusicLibrary.likedSongsPlaylistID ? LikeSymbolStyle.current.filled : "music.note.list",
                               artwork: .playlist(playlist), enabled: !directly || AppServices.shared.musicLibrary.playableSongCount(forPlaylist: playlist.id) > 0,
                               target: .playlist(playlist.id, directly: directly))
    }

    private static func album(_ album: Album, directly: Bool) -> CarPlayHomeItem {
        CarPlayHomeItem(id: album.id, title: album.displayTitle, subtitle: album.artistName, symbol: "square.stack",
                        artwork: .album(album), target: .album(album.id, directly: directly))
    }

    private static func song(_ song: Song, queue: [String]) -> CarPlayHomeItem {
        CarPlayHomeItem(id: song.id, title: song.title, subtitle: AppServices.shared.musicLibrary.artistDisplayName(for: song),
                        artwork: .song(song), target: .song(song.id, queue: queue))
    }

    private static func folder(_ node: LibraryFolderNode, directly: Bool) -> CarPlayHomeItem {
        CarPlayHomeItem(id: HomeFolderPinStorage.encode([node.id]), title: HomeDiscoveryText.folderTitle(node),
                        subtitle: count(node.descendantSongCount), symbol: "folder.fill",
                        enabled: node.descendantSongCount > 0 || !directly, target: .folder(node.id, directly: directly))
    }

    private static func count(_ count: Int) -> String {
        String(format: String(localized: "carplay_playlist_song_count_format"), count)
    }
}

/// Serializes and spaces out CarPlay artwork work off the main actor.
actor CarPlayArtworkScheduler {
    static let shared = CarPlayArtworkScheduler()

    private let slot = AsyncSlotGate()
    private var nextStart = Date.distantPast
    private let minimumCooldown: TimeInterval
    private let maximumCooldown: TimeInterval
    private let dynamicCooldownMultiplier: Double

    init(
        minimumCooldown: TimeInterval = 0.075,
        maximumCooldown: TimeInterval = 0.75,
        dynamicCooldownMultiplier: Double = 1.5
    ) {
        self.minimumCooldown = max(0, minimumCooldown)
        self.maximumCooldown = max(self.minimumCooldown, maximumCooldown)
        self.dynamicCooldownMultiplier = max(0, dynamicCooldownMultiplier)
    }

    enum Outcome: Sendable {
        case image(UIImage?)
        case throttled
    }

    static let thermalRetryDelay: Duration = .seconds(20)

    func image(_ operation: @escaping @Sendable () async -> UIImage?) async -> UIImage? {
        if case .image(let image) = await attempt(operation) { return image }
        return nil
    }

    func attempt(_ operation: @escaping @Sendable () async -> UIImage?) async -> Outcome {
        let acquired = await slot.acquire()
        guard acquired, !Task.isCancelled else {
            if acquired { slot.release() }
            return .image(nil)
        }
        defer { slot.release() }

        let wait = nextStart.timeIntervalSinceNow
        if wait > 0 {
            do {
                try await Task.sleep(for: .milliseconds(Int64((wait * 1_000).rounded(.up))))
            } catch {
                return .image(nil)
            }
        }
        guard !Task.isCancelled else { return .image(nil) }
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical:
            return .throttled
        default:
            break
        }

        let started = Date()
        let image = await operation()
        let elapsed = Date().timeIntervalSince(started)
        var cooldown = max(minimumCooldown, elapsed * dynamicCooldownMultiplier)
        if ProcessInfo.processInfo.isLowPowerModeEnabled
            || ProcessInfo.processInfo.thermalState == .fair {
            cooldown *= 2
        }
        nextStart = Date().addingTimeInterval(min(maximumCooldown, cooldown))
        return .image(Task.isCancelled ? nil : image)
    }
}

/// Decodes and caches CarPlay artwork thumbnails off the main actor.
actor CarPlayArtworkDecoder {
    static let shared = CarPlayArtworkDecoder()

    private let thumbnails: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 512
        cache.totalCostLimit = 16 * 1_024 * 1_024
        return cache
    }()

    func removeAllThumbnails() {
        thumbnails.removeAllObjects()
    }

    func thumbnail(forSongID songID: String, coverRef: String?, sourceID: String? = nil, maximumPixelSize: Int = 88) async -> UIImage? {
        let content = MetadataAssetStore.shared.displayCoverIdentity(songID: songID, reference: coverRef, sourceID: sourceID) ?? ""
        let cacheKey = "\(songID):\(coverRef ?? ""):\(content):\(maximumPixelSize)" as NSString
        if let cached = thumbnails.object(forKey: cacheKey) {
            return cached
        }
        guard var data = MetadataAssetStore.shared.displayCoverData(songID: songID, reference: coverRef, sourceID: sourceID) else {
            return nil
        }
        if ArtworkImageCompatibility.hasRedundantJPEGSampling(data) {
            guard let repaired = await Self.fetchPNGVariant(from: coverRef) else { return nil }
            data = repaired
            await MetadataAssetStore.shared.cacheCover(repaired, forSongID: songID)
        }
        guard data.count <= 16 * 1_024 * 1_024,
              let source = CGImageSourceCreateWithData(data as CFData, [
                kCGImageSourceShouldCache: false
              ] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let thumbnail = UIImage(cgImage: cgImage)
        thumbnails.setObject(thumbnail, forKey: cacheKey, cost: cgImage.bytesPerRow * cgImage.height)
        return thumbnail
    }

    func thumbnail(forRadioID radioID: String, data: Data) -> UIImage? {
        let key = "radio:\(radioID)" as NSString
        if let cached = thumbnails.object(forKey: key) { return cached }
        guard data.count <= 16 * 1_024 * 1_024,
              let source = CGImageSourceCreateWithData(data as CFData, [
                kCGImageSourceShouldCache: false
              ] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 88
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let thumbnail = UIImage(cgImage: cgImage)
        thumbnails.setObject(thumbnail, forKey: key, cost: cgImage.bytesPerRow * cgImage.height)
        return thumbnail
    }

    private static func fetchPNGVariant(from coverRef: String?) async -> Data? {
        guard let coverRef,
              var components = URLComponents(string: coverRef),
              components.url?.path.localizedCaseInsensitiveContains("/Images/") == true else { return nil }
        var queryItems = components.queryItems ?? []
        queryItems.removeAll { $0.name.caseInsensitiveCompare("format") == .orderedSame }
        queryItems.append(URLQueryItem(name: "format", value: "png"))
        components.queryItems = queryItems
        guard let url = components.url,
              let (data, response) = try? await URLSession.shared.data(from: url),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return nil }
        return data
    }
}

#endif
