import SwiftUI
import MusicKit
import PrimuseKit
import ImageIO
#if os(iOS)
import PhotosUI
#endif
#if os(iOS) || os(macOS)
import UniformTypeIdentifiers
#endif

extension QuickAccessCoverStyle {
    var localizedTitle: String {
        switch self {
        case .automatic: return String(localized: "library_quick_access_cover_default")
        case .circle: return String(localized: "library_quick_access_cover_circle")
        case .square: return String(localized: "library_quick_access_cover_square")
        case .collage: return String(localized: "library_quick_access_cover_collage")
        }
    }
}

enum QuickAccessArtworkItem {
    case album(PrimuseKit.Album)
    case artist(PrimuseKit.Artist)
    case playlist(PrimuseKit.Playlist)

    var id: String {
        switch self {
        case .album(let album): return "album:" + album.id
        case .artist(let artist): return "artist:" + artist.id
        case .playlist(let playlist): return "playlist:" + playlist.id
        }
    }
}

struct QuickAccessArtworkView<AutomaticArtwork: View>: View {
    let item: QuickAccessArtworkItem
    let size: CGFloat
    let cornerRadius: CGFloat
    var usesZoomSource = false
    @ViewBuilder var automaticArtwork: () -> AutomaticArtwork

    @AppStorage(QuickAccessCoverStyle.storageKey) private var style = QuickAccessCoverStyle.automatic

    var body: some View {
        Group {
            if style == .automatic { automaticArtwork() }
            else { QuickAccessCustomArtworkView(item: item, style: style, size: size, cornerRadius: cornerRadius) }
        }
        .if(usesZoomSource) { $0.mediaZoomSource(item.zoomIdentity.kind, id: item.zoomIdentity.id, shape: item.zoomSourceShape(isCircle: style == .circle, isAutomatic: style == .automatic, cornerRadius: cornerRadius)) }
    }
}

private struct QuickAccessCustomArtworkView: View {
    let item: QuickAccessArtworkItem
    let style: QuickAccessCoverStyle
    let size: CGFloat
    let cornerRadius: CGFloat

    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @State private var resolvedTiles: [PlaylistArtworkResource]?
    @State private var resolvedCacheKey: String?
    @State private var reloadRevision = 0
    @State private var invalidationRevision = 0

    private var radius: CGFloat { style == .circle ? size / 2 : cornerRadius }
    private var tileSide: CGFloat { size / 2 }
    private var wantsCollage: Bool { item.wantsCollage(style: style, library: library) }

    var body: some View {
        let collageEnabled = wantsCollage
        let cacheKey = QuickAccessCollageMemo.cacheKey(for: item, tileSide: tileSide)
        let seeded = collageEnabled ? QuickAccessCollageMemo.shared.seededEntry(for: item, tileSide: tileSide, library: library) : nil
        let tiles = collageEnabled ? ((resolvedCacheKey == cacheKey ? resolvedTiles : nil) ?? seeded?.tiles ?? []) : []
        let showsCollage = QuickAccessArtworkPolicy.displaysCollage(tiles)
        let revision = collageEnabled ? item.collageRevision(library: library) : ""
        let taskKey = collageEnabled ? "\(cacheKey)#\(revision)#\(reloadRevision)" : "single:\(item.id)"

        ZStack {
            if !showsCollage { singleArtwork }
            if showsCollage {
                VStack(spacing: 0) {
                    ForEach(0..<2, id: \.self) { row in
                        HStack(spacing: 0) {
                            ForEach(0..<2, id: \.self) { column in
                                artwork(tiles[row * 2 + column], side: tileSide)
                            }
                        }
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .task(id: taskKey) {
            guard collageEnabled else { resolvedTiles = nil; resolvedCacheKey = nil; return }
            if invalidationRevision == 0,
               let exact = QuickAccessCollageMemo.shared.exactEntry(for: item, tileSide: tileSide, revision: revision, library: library) {
                resolvedCacheKey = cacheKey; resolvedTiles = exact.tiles; return
            }
            if seeded == nil { do { try await Task.sleep(for: .milliseconds(60)) } catch { return } }
            let discriminator = invalidationRevision > 0 ? String(invalidationRevision) : ""
            guard let entry = await QuickAccessCollageMemo.shared.resolve(
                item: item, tileSide: tileSide, revision: revision, invalidationDiscriminator: discriminator,
                library: library, sourceManager: sourceManager
            ), !Task.isCancelled else { return }
            resolvedCacheKey = cacheKey; resolvedTiles = entry.tiles
        }
        .onChange(of: library.songReplacementToken) { _, _ in
            if wantsCollage, QuickAccessCollageMemo.shared.invalidateIfAffected(
                item: item, tileSide: tileSide, songIDs: library.lastReplacedSongIDs, library: library) { reloadRevision &+= 1 }
        }
        .onChange(of: NetworkMonitor.shared.pathGeneration) { _, _ in
            if wantsCollage, QuickAccessCollageMemo.shared.retryAfterNetworkChangeIfNeeded(
                item: item, tileSide: tileSide, library: library) { reloadRevision &+= 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidCache)) { note in
            if wantsCollage, QuickAccessCollageMemo.shared.retryAfterArtworkCachedIfNeeded(
                item: item, tileSide: tileSide, notification: note, library: library) { reloadRevision &+= 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidInvalidate)) { note in
            if wantsCollage, QuickAccessCollageMemo.shared.invalidateIfAffected(
                item: item, tileSide: tileSide, notification: note, library: library) { invalidationRevision &+= 1; reloadRevision &+= 1 }
        }
    }

    @ViewBuilder
    private var singleArtwork: some View {
        switch item {
        case .album(let album):
            AlbumArtworkView(album: album, size: size, cornerRadius: 0)
        case .artist(let artist):
            ArtistArtworkView(artist: artist, size: size, cornerRadius: 0)
        case .playlist(let playlist):
            PlaylistArtworkView(
                playlist: playlist, size: size, cornerRadius: 0,
                placeholderIcon: playlist.id == MusicLibrary.likedSongsPlaylistID ? LikeSymbolStyle.current.filled : "music.note.list"
            )
        }
    }

    @ViewBuilder
    private func artwork(_ resource: PlaylistArtworkResource, side: CGFloat) -> some View {
        switch resource {
        case .image(let image):
            Image(platformImage: image)
                .resizable().aspectRatio(contentMode: .fill)
                .frame(width: side, height: side).clipped()
        case .musicKit(let artwork):
            ArtworkImage(artwork, width: side, height: side)
                .frame(width: side, height: side).clipped()
        }
    }
}

enum PlaylistArtworkResource {
    case image(PlatformImage)
    case musicKit(MusicKit.Artwork)
}

/// App-layer half of the shared playlist artwork resolver. PrimuseKit owns the
/// deterministic ordering; this adapter proves that each candidate can really
/// be displayed by the same cache/source/MusicKit chain used for song covers.
@MainActor
enum PlaylistArtworkResourceResolver {
    private nonisolated static func songIndex(_ songs: [PrimuseKit.Song]) -> [String: PrimuseKit.Song] {
        Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    static func cachedPreview(
        playlist: PrimuseKit.Playlist, plan: PlaylistArtworkResolutionPlan,
        songs: [PrimuseKit.Song], size: CGFloat
    ) async -> PlaylistArtworkResource? {
        let songsByID = songs.count > 512
            ? await Task.detached(priority: .userInitiated) { songIndex(songs) }.value
            : songIndex(songs)
        let dedicatedSourceID = MirrorPlaylistSuppressionPolicy.key(forPlaylistID: playlist.id)?.sourceID
        for candidate in plan.candidates.prefix(24) {
            guard !Task.isCancelled else { return nil }
            let song = candidate.songID.flatMap { songsByID[$0] }
            let sourceID = candidate.kind == .dedicated ? dedicatedSourceID : song?.sourceID
            guard sourceID != AppleMusicLibraryIdentity.sourceID else { continue }
            if let image = await CachedArtworkView.resolveCachedImage(coverRef: candidate.artworkReference,
                songID: song?.id, size: size, sourceID: sourceID, filePath: song?.filePath) {
                return .image(image)
            }
        }
        return nil
    }

    static func resolve(
        playlist: PrimuseKit.Playlist,
        plan: PlaylistArtworkResolutionPlan,
        songs: [PrimuseKit.Song],
        size: CGFloat,
        sourceManager: SourceManager,
        allowsMusicKitArtwork: Bool = true,
        cacheDiscriminator: String = "",
        appleMusicLibrary: AppleMusicLibraryService = AppServices.shared.appleMusicLibrary
    ) async -> PlaylistArtworkResolution<PlaylistArtworkResource>? {
        // 几万首的歌单在主线程上建这本字典要好一阵; 大歌单挪到后台建。
        let songsByID = songs.count > 512
            ? await Task.detached(priority: .userInitiated) { songIndex(songs) }.value
            : songIndex(songs)
        let dedicatedSourceID = MirrorPlaylistSuppressionPolicy
            .key(forPlaylistID: playlist.id)?
            .sourceID

        return await PlaylistArtworkResolver.resolve(plan: plan) { candidate in
            switch candidate.kind {
            case .dedicated:
                if allowsMusicKitArtwork,
                   dedicatedSourceID == AppleMusicLibraryIdentity.sourceID,
                   let artwork = appleMusicLibrary.cachedMusicKitPlaylistArtwork(
                    playlistID: playlist.id
                   ) {
                    return .musicKit(artwork)
                }
                return await CachedArtworkView.resolveImage(
                    coverRef: candidate.artworkReference,
                    songID: nil,
                    size: size,
                    sourceID: dedicatedSourceID,
                    filePath: nil,
                    fileFormat: nil,
                    sourceManager: sourceManager,
                    cacheDiscriminator: cacheDiscriminator
                ).map(PlaylistArtworkResource.image)

            case .song:
                guard let songID = candidate.songID,
                      let song = songsByID[songID] else { return nil }
                // 这里不在主线程上, 不直接读 `song.artwork` (会当场查系统媒体库),
                // 让音乐源服务排队读 (见 `AppleMusicMediaLibraryGate`)。
                if allowsMusicKitArtwork,
                   song.sourceID == AppleMusicLibraryIdentity.sourceID,
                   !song.filePath.isEmpty,
                   let artwork = await appleMusicLibrary.musicKitArtwork(amID: song.filePath) {
                    return .musicKit(artwork)
                }
                return await CachedArtworkView.resolveImage(
                    coverRef: candidate.artworkReference,
                    songID: song.id,
                    size: size,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat,
                    sourceManager: sourceManager,
                    cacheDiscriminator: cacheDiscriminator
                ).map(PlaylistArtworkResource.image)
            }
        }
    }
}

/// The single playlist artwork surface for iPhone, iPad, and macOS. It keeps a
/// non-transparent placeholder underneath the async result and reruns the full
/// fallback chain when membership, source artwork, the metadata cache, or the
/// active network route changes.
struct PlaylistArtworkView: View {
    let playlist: PrimuseKit.Playlist
    var size: CGFloat = 48
    var cornerRadius: CGFloat = 8
    var placeholderIcon: String = "music.note.list"
    var presentationRole: ArtworkPresentationRole = .staticFirstFrame

    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(\.displayScale) private var displayScale
    @State private var resource: PlaylistArtworkResource?
    @State private var frameworkFallbackResource: PlaylistArtworkResource?
    @State private var uploadedImage: PlatformImage?
    @State private var uploadIsOnScreen = true
    @State private var resolvedPlanSignature: String?
    @State private var resolvedCandidate: PlaylistArtworkCandidate?
    @State private var needsNetworkRetry = false
    @State private var reloadRevision = 0
    @State private var artworkWatch: PlaylistArtworkWatch?

    private var currentPlaylist: PrimuseKit.Playlist { library.playlist(id: playlist.id) ?? playlist }
    private var overrideOwner: LibraryArtworkOwner { LibraryArtworkOwner(kind: .playlist, id: playlist.id) }
    private var uploadPixels: Int { UploadedArtworkLoader.maximumPixels(forSide: size, displayScale: displayScale) }

    private var loadRevisionIdentity: String {
        [playlist.id, String(library.playlistCollectionRevision),
         String(library.artworkOverrideRevision), String(reloadRevision)].joined(separator: "#")
    }

    var body: some View {
        let presentation = library.artworkPresentation(for: overrideOwner)
        let uploadedContentID = presentation.uploadedContentID

        ZStack {
            placeholder
            resolvedArtwork
            manualArtwork(presentation)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: loadRevisionIdentity) {
            let identity = loadRevisionIdentity
            let playlistSnapshot = currentPlaylist
            guard let currentSongs = await library.playlistSongsOffTheMain(playlist.id, order: .playlist), !Task.isCancelled else { return }
            let memberIDs = library.rawSongIDs(forPlaylist: playlist.id)
            let (currentPlan, fullWatch) = await Task.detached(priority: .userInitiated) {
                let plan = PlaylistArtworkResolutionPolicy.makePlan(playlist: playlistSnapshot, songs: currentSongs)
                return (plan, PlaylistArtworkWatch(candidates: plan.candidates[...], memberIDs: Set(memberIDs)))
            }.value
            guard !Task.isCancelled, loadRevisionIdentity == identity else { return }
            artworkWatch = fullWatch
            let cacheDiscriminator = "\(playlistSnapshot.updatedAt.timeIntervalSinceReferenceDate)#\(reloadRevision)"
            if resolvedPlanSignature != currentPlan.signature {
                resource = nil
                frameworkFallbackResource = nil
                resolvedCandidate = nil
                needsNetworkRetry = false
            }
            if resource == nil,
               let preview = await PlaylistArtworkResourceResolver.cachedPreview(
                playlist: playlistSnapshot, plan: currentPlan, songs: currentSongs, size: size
               ) {
                guard !Task.isCancelled, loadRevisionIdentity == identity else { return }
                resource = preview
            }
            let resolved = await PlaylistArtworkResourceResolver.resolve(
                playlist: playlistSnapshot, plan: currentPlan, songs: currentSongs,
                size: size, sourceManager: sourceManager, cacheDiscriminator: cacheDiscriminator
            )
            let frameworkFallback: PlaylistArtworkResource?
            let decisiveCandidate: PlaylistArtworkCandidate?
            if let resolved,
               case .musicKit = resolved.value,
               let index = currentPlan.candidates.firstIndex(of: resolved.candidate),
               currentPlan.candidates.indices.contains(index + 1) {
                let fallbackPlan = PlaylistArtworkResolutionPlan(
                    signature: "\(currentPlan.signature)#framework-fallback",
                    candidates: Array(currentPlan.candidates[(index + 1)...])
                )
                let fallbackResolution = await PlaylistArtworkResourceResolver.resolve(
                    playlist: playlistSnapshot, plan: fallbackPlan, songs: currentSongs,
                    size: size, sourceManager: sourceManager, cacheDiscriminator: cacheDiscriminator
                )
                frameworkFallback = fallbackResolution?.value
                decisiveCandidate = fallbackResolution?.candidate
            } else {
                frameworkFallback = nil
                decisiveCandidate = resolved?.candidate
            }
            guard !Task.isCancelled, loadRevisionIdentity == identity else { return }
            resolvedCandidate = resolved?.candidate
            needsNetworkRetry = !currentPlan.candidates.isEmpty && resolved?.candidate != currentPlan.candidates.first
            if resolved != nil || resource == nil {
                withAnimation(PMMotion.contentAppear.animation) {
                    resource = resolved?.value
                    frameworkFallbackResource = frameworkFallback
                }
            }
            resolvedPlanSignature = currentPlan.signature
            if let decisiveCandidate,
               let decisiveIndex = currentPlan.candidates.firstIndex(of: decisiveCandidate) {
                artworkWatch = PlaylistArtworkWatch(
                    candidates: currentPlan.candidates[...decisiveIndex], memberIDs: fullWatch.memberIDs
                )
            }
        }
        .task(id: "\(uploadedContentID ?? "")#\(library.artworkOverrideRevision)#\(reloadRevision)#\(uploadPixels)#\(uploadIsOnScreen)") {
            guard uploadIsOnScreen else { return }
            await UploadedArtworkLoader.load(contentID: uploadedContentID, maximumPixels: uploadPixels) {
                uploadedImage = $0
            }
        }
        .uploadedArtworkVisibility(isTracked: uploadedContentID != nil) { visible in
            guard uploadedContentID != nil, visible != uploadIsOnScreen else { return }
            uploadIsOnScreen = visible
            if !visible { uploadedImage = nil }
        }
        .onChange(of: library.songReplacementToken) { _, _ in
            guard replacementAffectsPlaylist(library.lastReplacedSongIDs) else { return }
            reloadRevision &+= 1
        }
        .onChange(of: NetworkMonitor.shared.pathGeneration) { _, _ in
            if needsNetworkRetry { reloadRevision &+= 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidCache)) { note in
            if resource != nil, note.userInfo == nil, let songID = note.object as? String,
               songID == resolvedCandidate?.songID { return }
            guard notification(note, affects: currentPlaylist, uploadedContentID: uploadedContentID) else { return }
            reloadRevision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidInvalidate)) { note in
            guard notification(note, affects: currentPlaylist, uploadedContentID: uploadedContentID) else { return }
            resolvedPlanSignature = nil
            reloadRevision &+= 1
        }
    }

    private func replacementAffectsPlaylist(_ replacedIDs: Set<String>) -> Bool {
        guard !replacedIDs.isEmpty else { return false }
        let memberIDs = library.rawSongIDs(forPlaylist: playlist.id)
        guard !memberIDs.isEmpty else { return false }
        // 成员集合随封面方案在后台建好(换成员时方案本身会重来), 不必每批都建一遍。
        if let members = artworkWatch?.memberIDs, members.count == memberIDs.count {
            return PlaylistArtworkWatch.intersects(replacedIDs, members)
        }
        if memberIDs.count <= replacedIDs.count {
            return memberIDs.contains { replacedIDs.contains($0) }
        }
        let members = Set(memberIDs)
        return replacedIDs.contains { members.contains($0) }
    }

    @ViewBuilder
    private func manualArtwork(_ presentation: MusicLibrary.ArtworkPresentation) -> some View {
        let shownUpload = UploadedArtworkLoader.shown(
            uploadedImage, contentID: presentation.uploadedContentID,
            isOnScreen: uploadIsOnScreen, maximumPixels: uploadPixels
        )
        if let shownUpload, presentation.uploadedContentID != nil {
            UploadedArtworkAnimation(contentID: presentation.uploadedContentID, presentationRole: presentationRole) {
                Image(platformImage: shownUpload).resizable().aspectRatio(contentMode: .fill)
            }
                .frame(width: size, height: size)
                .clipped()
        } else if let song = presentation.selectedSong {
            CachedArtworkView(
                coverRef: song.coverArtFileName,
                songID: song.id,
                size: size,
                cornerRadius: 0,
                sourceID: song.sourceID,
                filePath: song.filePath,
                fileFormat: song.fileFormat,
                showsPlaceholder: false,
                revisionToken: library.artworkOverrideRevision
            )
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        #if os(macOS)
        if placeholderIcon == "music.note.list" {
            MacDefaultArtwork()
        } else {
            symbolicPlaceholder
        }
        #else
        symbolicPlaceholder
        #endif
    }

    private var symbolicPlaceholder: some View {
        OptionalAppIconArtwork(symbol: placeholderIcon) {
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.secondary.opacity(0.18), Color.secondary.opacity(0.32)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Image(systemName: placeholderIcon)
                    .font(.system(size: max(size * 0.25, 10), weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var resolvedArtwork: some View {
        ZStack {
            if let frameworkFallbackResource {
                artwork(frameworkFallbackResource)
                    .pmFadeTransition()
            }
            if let resource {
                artwork(resource)
                    .pmFadeTransition()
            }
        }
    }

    @ViewBuilder
    private func artwork(_ resource: PlaylistArtworkResource) -> some View {
        switch resource {
        case .image(let image):
            Image(platformImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                .clipped()
        case .musicKit(let artwork):
            ArtworkImage(artwork, width: size, height: size)
                .frame(width: size, height: size)
                .clipped()
        }
    }

    /// 后台每存一张封面就发一条通知。原来每条都把整张歌单(几万首)的歌曲 ID
    /// 与封面引用各建一遍集合, 屏上每个歌单封面各一遍; 现在只对照 `artworkWatch`。
    private func notification(
        _ notification: Notification,
        affects playlist: PrimuseKit.Playlist,
        uploadedContentID: String?
    ) -> Bool {
        if notification.userInfo?["all"] as? Bool == true { return true }
        let dedicatedReference = playlist.hasDedicatedCoverArt ? playlist.coverArtPath : nil
        if let batch = ArtworkInvalidationBatch.from(notification) {
            if let contentID = uploadedContentID, batch.references.contains(contentID) { return true }
            if let dedicatedReference, batch.references.contains(dedicatedReference) { return true }
            // 方案还没算出来时到的通知不用管: 它对应的封面已经存好, 紧接着的解析读得到。
            guard let watch = artworkWatch else { return false }
            return PlaylistArtworkWatch.intersects(watch.songIDs, batch.songIDs)
                || PlaylistArtworkWatch.intersects(watch.references, batch.references)
        }
        let tokens = notification.userInfo?["tokens"] as? [String] ?? []
        if let contentID = uploadedContentID,
           notification.object as? String == contentID || tokens.contains(contentID) {
            return true
        }
        if let dedicatedReference, tokens.contains(dedicatedReference) { return true }
        guard let watch = artworkWatch else { return false }
        if let songID = notification.object as? String, watch.songIDs.contains(songID) {
            return true
        }
        if let songID = notification.userInfo?["songID"] as? String,
           watch.songIDs.contains(songID) {
            return true
        }
        if let changedSongIDs = notification.userInfo?["songIDs"] as? [String],
           changedSongIDs.contains(where: watch.songIDs.contains) {
            return true
        }
        return tokens.contains(where: watch.references.contains)
    }
}

/// 歌单封面要盯的歌曲与封面引用, 外加整张歌单的成员。
private struct PlaylistArtworkWatch: Sendable {
    let songIDs: Set<String> // crash-pattern: allow song-id-collection-property bounded candidate song IDs watched for one playlist artwork
    let references: Set<String>
    let memberIDs: Set<String>

    init(candidates: ArraySlice<PlaylistArtworkCandidate>, memberIDs: Set<String>) {
        var songIDs = Set<String>(minimumCapacity: candidates.count)
        var references = Set<String>(minimumCapacity: candidates.count)
        for candidate in candidates {
            if let songID = candidate.songID { songIDs.insert(songID) }
            if let reference = candidate.artworkReference { references.insert(reference) }
        }
        self.songIDs = songIDs
        self.references = references
        self.memberIDs = memberIDs
    }

    /// 拿小的那个去查大的。
    static func intersects(_ lhs: Set<String>, _ rhs: Set<String>) -> Bool {
        lhs.count <= rhs.count ? lhs.contains(where: rhs.contains) : rhs.contains(where: lhs.contains)
    }
}

/// Album artwork follows the same user override policy as playlists. The
/// Known song artwork takes precedence over an automatically scraped album
/// image. User uploads and explicit song selections remain authoritative.
struct AlbumArtworkView: View {
    let album: PrimuseKit.Album
    var size: CGFloat? = nil
    var cornerRadius: CGFloat = 12
    var showsPlaceholder = true
    var musicOnlyFallback = false
    var presentationRole: ArtworkPresentationRole = .staticFirstFrame
    var animationRequiresPlayback = false
    var isPlaying = true
    var isAnimationVisible = true

    @Environment(MusicLibrary.self) private var library
    @Environment(\.displayScale) private var displayScale
    @State private var uploadedImage: PlatformImage?
    @State private var uploadIsOnScreen = true
    @State private var resolvedFallbackArtworkIdentity: String?
    @State private var reloadRevision = 0
    @State private var missingCachedAlbumIdentity: String?
    @State private var missingCachedAlbumMarkedAt: Date?
    @State private var failedFallbacks = ArtworkFallbackAttempts()
    @State private var catalogSongs = ArtworkTileSongs()

    private var staticAlbumIdentity: String {
        "\(album.id)#\(library.artworkOverrideRevision)#\(reloadRevision)"
    }

    private var owner: LibraryArtworkOwner {
        LibraryArtworkOwner(kind: .album, id: album.id)
    }

    private var uploadPixels: Int { UploadedArtworkLoader.maximumPixels(forSide: size, displayScale: displayScale) }

    /// 只随这张专辑自己的封面令牌变化; 首选那首在本机读不出封面时换专辑里另一首有封面的歌,
    /// 不让一首歌拖累整张专辑。两首都由 `.task` 异步问来, 这里不读曲库。
    private var fallbackSong: PrimuseKit.Song? {
        catalogSongs.song(for: .album(album.id), failures: failedFallbacks, library: library,
                          musicOnly: musicOnlyFallback, identity: fallbackArtworkIdentity(for:))
    }

    /// 这张卡片此刻要问的(读它即观察这张专辑自己的封面令牌)。
    private var songQuestion: ArtworkTileSongs.Question {
        catalogSongs.question(
            for: .album(album.id), failures: failedFallbacks, library: library, identity: fallbackArtworkIdentity(for:))
    }

    var body: some View {
        let presentation = library.artworkPresentation(for: owner)
        let uploadedContentID = presentation.uploadedContentID

        Group {
            if let size {
                artworkLayers(
                    side: max(0, size),
                    selectedSong: presentation.selectedSong,
                    uploadedContentID: uploadedContentID
                )
            } else {
                GeometryReader { proxy in
                    let side = max(0, min(proxy.size.width, proxy.size.height))
                    artworkLayers(
                        side: side,
                        selectedSong: presentation.selectedSong,
                        uploadedContentID: uploadedContentID
                    )
                }
                .aspectRatio(1, contentMode: .fit)
            }
        }
        // 专辑的视频动态封面（#411）在最上层统一放一份；下面借用歌曲封面的各层不再各找各的。
        .environment(\.motionCoverLookupEnabled, false)
        .overlay {
            if presentationRole == .animatedHero {
                MotionCoverHeroOverlay(
                    albumID: album.id,
                    isVisible: isAnimationVisible,
                    requiresPlayback: animationRequiresPlayback,
                    isPlaying: isPlaying
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .onAppear {
            // A parked lazy card may outlive a background scrape. Recheck on
            // return, but only once CachedArtworkView would retry the disk:
            // inside its miss window the album layer comes straight back
            // empty, so every scroll-in would rebuild both layers for nothing.
            if let markedAt = missingCachedAlbumMarkedAt,
               Date().timeIntervalSince(markedAt) < CachedArtworkView.failedLoadCacheTTL {
                return
            }
            missingCachedAlbumIdentity = nil
            missingCachedAlbumMarkedAt = nil
        }
        .task(id: songQuestion) {
            let question = songQuestion
            guard let songs = await ArtworkSongCatalogMemo.shared.tileSongs(
                answering: question, keeping: catalogSongs, library: library
            ) else { return }
            catalogSongs = songs
        }
        .task(id: "\(uploadedContentID ?? "")#\(library.artworkOverrideRevision)#\(reloadRevision)#\(uploadPixels)#\(uploadIsOnScreen)") {
            guard uploadIsOnScreen else { return }
            await UploadedArtworkLoader.load(contentID: uploadedContentID, maximumPixels: uploadPixels) {
                uploadedImage = $0
            }
        }
        .uploadedArtworkVisibility(isTracked: uploadedContentID != nil) { visible in
            guard uploadedContentID != nil, visible != uploadIsOnScreen else { return }
            uploadIsOnScreen = visible
            if !visible { uploadedImage = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidCache)) { note in
            if presentationRole == .staticFirstFrame, albumCacheChanged(note) {
                reloadRevision &+= 1
                return
            }
            guard let contentID = uploadedContentID else { return }
            let objectMatches = note.object as? String == contentID
            let tokensMatch = (note.userInfo?["tokens"] as? [String])?.contains(contentID) == true
            guard objectMatches || tokensMatch else { return }
            reloadRevision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidInvalidate)) { note in
            guard presentationRole == .staticFirstFrame, albumCacheChanged(note) else { return }
            reloadRevision &+= 1
        }
    }

    private func albumCacheChanged(_ note: Notification) -> Bool {
        if let batch = ArtworkInvalidationBatch.from(note) {
            return batch.references.contains(album.id)
        }
        return note.userInfo?["all"] as? Bool == true
            || note.object as? String == album.id
            || note.userInfo?["albumID"] as? String == album.id
            || (note.userInfo?["tokens"] as? [String])?.contains(album.id) == true
    }

    @ViewBuilder
    private func artworkLayers(
        side: CGFloat,
        selectedSong: PrimuseKit.Song?,
        uploadedContentID: String?
    ) -> some View {
        let overrideOwnsVisibleLayer = uploadedContentID != nil || selectedSong != nil
        let automaticAnimationVisible = isAnimationVisible && !overrideOwnsVisibleLayer
        let fallbackOwnsAutomaticLayer = fallbackSong.map { song in
            resolvedFallbackArtworkIdentity == fallbackArtworkIdentity(for: song)
        } ?? false

        Group {
            if presentationRole == .staticFirstFrame,
               uploadedContentID == nil, selectedSong == nil {
                let identity = staticAlbumIdentity
                if let song = fallbackSong,
                   song.coverArtFileName?.isEmpty == false,
                   !failedFallbacks.hasFailed(identity: fallbackArtworkIdentity(for: song)) {
                    sourceFallbackArtwork(side: side, isAnimationVisible: false,
                                          showsPlaceholder: showsPlaceholder)
                } else if missingCachedAlbumIdentity == identity, fallbackSong != nil {
                    sourceFallbackArtwork(side: side, isAnimationVisible: false,
                                          showsPlaceholder: showsPlaceholder)
                } else {
                    cachedAlbumArtwork(
                        side: side, isAnimationVisible: false,
                        showsPlaceholder: showsPlaceholder,
                        onResolutionChange: { resolved in
                            if !resolved {
                                missingCachedAlbumIdentity = identity
                                missingCachedAlbumMarkedAt = Date()
                            }
                        }
                    )
                    .id(identity)
                }
            } else {
                legacyArtworkLayers(side: side, selectedSong: selectedSong,
                                    uploadedContentID: uploadedContentID,
                                    automaticAnimationVisible: automaticAnimationVisible,
                                    fallbackOwnsAutomaticLayer: fallbackOwnsAutomaticLayer)
            }
        }
        .frame(width: side, height: side)
        .clipped()
    }

    private func legacyArtworkLayers(
        side: CGFloat, selectedSong: PrimuseKit.Song?, uploadedContentID: String?,
        automaticAnimationVisible: Bool, fallbackOwnsAutomaticLayer: Bool
    ) -> some View {
        let upload = UploadedArtworkLoader.shown(
            uploadedImage, contentID: uploadedContentID, isOnScreen: uploadIsOnScreen, maximumPixels: uploadPixels)
        return ZStack {
            if showsPlaceholder {
                CachedArtworkView(
                    coverRef: nil,
                    songID: nil,
                    size: side,
                    cornerRadius: cornerRadius,
                    placeholderIcon: "square.stack",
                    showsPlaceholder: true
                )
            }

            if presentationRole == .animatedHero {
                cachedAlbumArtwork(
                    side: side,
                    isAnimationVisible: automaticAnimationVisible
                        && !fallbackOwnsAutomaticLayer
                )
                sourceFallbackArtwork(
                    side: side,
                    isAnimationVisible: automaticAnimationVisible
                )
            } else if UploadedArtworkLoader.mountsAutomaticLayers(
                upload: upload, contentID: uploadedContentID, isOnScreen: uploadIsOnScreen, isStatic: true
            ) {
                sourceFallbackArtwork(side: side, isAnimationVisible: false)
                cachedAlbumArtwork(side: side, isAnimationVisible: false)
            }

            if let uploadedImage = upload {
                Group {
                    if ArtworkContentLayout.isRectangular(uploadedImage.size) {
                        UncroppedArtwork(image: uploadedImage) {
                            uploadedArtwork(uploadedImage, contentID: uploadedContentID)
                        }
                    } else {
                        uploadedArtwork(uploadedImage, contentID: uploadedContentID)
                    }
                }
                .frame(width: side, height: side)
                .clipped()
            } else if let song = selectedSong {
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: side,
                    cornerRadius: 0,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat,
                    showsPlaceholder: false,
                    presentationRole: presentationRole,
                    animationRequiresPlayback: animationRequiresPlayback,
                    isPlaying: isPlaying,
                    isAnimationVisible: isAnimationVisible,
                    revisionToken: library.artworkOverrideRevision
                )
            }
        }
        .frame(width: side, height: side)
        .clipped()
    }

    private func uploadedArtwork(_ image: PlatformImage, contentID: String?) -> some View {
        UploadedArtworkAnimation(
            contentID: contentID, presentationRole: presentationRole,
            isVisible: isAnimationVisible, requiresPlayback: animationRequiresPlayback, isPlaying: isPlaying
        ) {
            Image(platformImage: image).resizable().aspectRatio(contentMode: .fill)
        }
    }

    @ViewBuilder
    private func sourceFallbackArtwork(
        side: CGFloat,
        isAnimationVisible: Bool,
        showsPlaceholder: Bool = false
    ) -> some View {
        if let song = fallbackSong {
            let identity = fallbackArtworkIdentity(for: song)
            CachedArtworkView(
                coverRef: song.coverArtFileName,
                songID: song.id,
                size: side,
                cornerRadius: 0,
                sourceID: song.sourceID,
                filePath: song.filePath,
                fileFormat: song.fileFormat,
                showsPlaceholder: showsPlaceholder,
                presentationRole: presentationRole,
                animationRequiresPlayback: animationRequiresPlayback,
                isPlaying: isPlaying,
                isAnimationVisible: isAnimationVisible,
                revisionToken: library.artworkOverrideRevision,
                onResolutionChange: { isResolved in
                    if isResolved {
                        resolvedFallbackArtworkIdentity = identity
                        return
                    }
                    if resolvedFallbackArtworkIdentity == identity {
                        resolvedFallbackArtworkIdentity = nil
                    }
                    guard !failedFallbacks.hasFailed(identity: identity) else { return }
                    failedFallbacks.recordFailure(
                        songID: song.id,
                        reference: song.coverArtFileName,
                        identity: identity
                    )
                    pdiag(
                        "🖼️ album 「\(album.title)」 borrowed cover unavailable song=\(song.id.prefix(12))「\(song.title)」 "
                            + "ref=\(song.coverArtFileName ?? "nil") tried=\(failedFallbacks.identities.count)"
                    )
                }
            )
        }
    }

    private func fallbackArtworkIdentity(for song: PrimuseKit.Song) -> String {
        ArtworkSourceRequestIdentity.key(
            songID: song.id,
            artworkReference: song.coverArtFileName,
            sourceID: song.sourceID,
            filePath: song.filePath,
            fileFormat: song.fileFormat.rawValue,
            revision: "\(song.revision ?? "")#\(library.artworkOverrideRevision)"
        ) ?? song.id
    }

    private func cachedAlbumArtwork(
        side: CGFloat,
        isAnimationVisible: Bool,
        showsPlaceholder: Bool = false,
        onResolutionChange: @escaping (Bool) -> Void = { _ in }
    ) -> some View {
        CachedArtworkView(
            albumID: album.id,
            albumTitle: album.title,
            artistName: album.artistName,
            year: album.year,
            trackCount: album.songCount,
            size: side,
            cornerRadius: cornerRadius,
            showsPlaceholder: showsPlaceholder,
            presentationRole: presentationRole,
            animationRequiresPlayback: animationRequiresPlayback,
            isPlaying: isPlaying,
            isAnimationVisible: isAnimationVisible,
            revisionToken: reloadRevision,
            onResolutionChange: onResolutionChange
        )
    }
}

/// Artist artwork keeps the source/scraped automatic image underneath a
/// durable user override. The same view is used on tvOS so a choice synced
/// from iPhone, iPad, or Mac is displayed there without exposing editing UI.
struct ArtistArtworkView: View {
    let artist: PrimuseKit.Artist
    var size: CGFloat? = nil
    var cornerRadius: CGFloat = 12
    var showsPlaceholder = true
    var musicOnlyFallback = false
    /// A rectangular detail hero owns its frame; size only selects the decode resolution.
    var fillsProposedSize = false
    var onImageChange: ((PlatformImage?) -> Void)? = nil
    var presentationRole: ArtworkPresentationRole = .staticFirstFrame

    @Environment(MusicLibrary.self) private var library
    @Environment(\.displayScale) private var displayScale
    @State private var uploadedImage: PlatformImage?
    @State private var uploadIsOnScreen = true
    @State private var reloadRevision = 0
    @State private var automaticArtworkResolved: Bool?
    @State private var failedFallbacks = ArtworkFallbackAttempts()
    @State private var catalogSongs = ArtworkTileSongs()

    @State private var catalogArtist: PrimuseKit.Artist?
    private var currentArtist: PrimuseKit.Artist {
        if let catalogArtist, catalogArtist.id == artist.id { return catalogArtist }
        return artist
    }

    /// 没有专属头像时借的那首歌; 它的封面在本机读不出来就换这个艺人的另一首。
    /// 两首都由 `.task` 异步问来, 这里不读曲库。
    private var fallbackSong: PrimuseKit.Song? {
        catalogSongs.song(for: .artist(artist.id), failures: failedFallbacks, library: library,
                          musicOnly: musicOnlyFallback, identity: fallbackArtworkIdentity(for:))
    }

    /// 这张卡片此刻要问的(读它即观察这个艺人自己的封面令牌)。
    private var songQuestion: ArtworkTileSongs.Question {
        catalogSongs.question(
            for: .artist(artist.id), failures: failedFallbacks, library: library, identity: fallbackArtworkIdentity(for:))
    }

    private func fallbackArtworkIdentity(for song: PrimuseKit.Song) -> String {
        ArtworkSourceRequestIdentity.key(
            songID: song.id,
            artworkReference: song.coverArtFileName,
            sourceID: song.sourceID,
            filePath: song.filePath,
            fileFormat: song.fileFormat.rawValue,
            revision: "\(song.revision ?? "")#\(library.artworkOverrideRevision)"
        ) ?? song.id
    }

    private var owner: LibraryArtworkOwner {
        LibraryArtworkOwner(kind: .artist, id: artist.id)
    }

    private var uploadPixels: Int { UploadedArtworkLoader.maximumPixels(forSide: size, displayScale: displayScale) }

    var body: some View {
        let presentation = library.artworkPresentation(for: owner)
        let uploadedContentID = presentation.uploadedContentID

        Group {
            if let size {
                artworkLayers(
                    side: max(0, size),
                    presentation: presentation
                )
            } else {
                GeometryReader { proxy in
                    let side = max(0, min(proxy.size.width, proxy.size.height))
                    artworkLayers(side: side, presentation: presentation)
                }
                .aspectRatio(1, contentMode: .fit)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .if(onImageChange != nil) { view in
            view
                .environment(\.reportsArtworkImage, true)
                .onPreferenceChange(ArtworkImagePreferenceKey.self) { artwork in
                    onImageChange?(artwork?.image)
                }
        }
        .task(id: songQuestion) {
            let question = songQuestion
            let updated = await library.visibleArtistOffTheMain(artist.id)
            guard !Task.isCancelled else { return }
            catalogArtist = updated
            guard let songs = await ArtworkSongCatalogMemo.shared.tileSongs(
                answering: question, keeping: catalogSongs, library: library
            ) else { return }
            catalogSongs = songs
        }
        .task(id: "\(uploadedContentID ?? "")#\(library.artworkOverrideRevision)#\(reloadRevision)#\(uploadPixels)#\(uploadIsOnScreen)") {
            guard uploadIsOnScreen else { return }
            await UploadedArtworkLoader.load(contentID: uploadedContentID, maximumPixels: uploadPixels) {
                uploadedImage = $0
            }
        }
        .uploadedArtworkVisibility(isTracked: uploadedContentID != nil) { visible in
            guard uploadedContentID != nil, visible != uploadIsOnScreen else { return }
            uploadIsOnScreen = visible
            if !visible { uploadedImage = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidCache)) { note in
            guard let contentID = uploadedContentID else { return }
            let objectMatches = note.object as? String == contentID
            let tokensMatch = (note.userInfo?["tokens"] as? [String])?.contains(contentID) == true
            guard objectMatches || tokensMatch else { return }
            reloadRevision &+= 1
        }
    }

    private func artworkLayers(
        side: CGFloat,
        presentation: MusicLibrary.ArtworkPresentation
    ) -> some View {
        let upload = UploadedArtworkLoader.shown(
            uploadedImage, contentID: presentation.uploadedContentID, isOnScreen: uploadIsOnScreen, maximumPixels: uploadPixels)
        let mountsAutomatic = UploadedArtworkLoader.mountsAutomaticLayers(
            upload: upload, contentID: presentation.uploadedContentID, isOnScreen: uploadIsOnScreen,
            isStatic: presentationRole == .staticFirstFrame)
        return ZStack {
            if showsPlaceholder {
                CachedArtworkView(
                    coverRef: nil,
                    songID: nil,
                    size: side,
                    cornerRadius: 0,
                    placeholderIcon: "music.mic",
                    showsPlaceholder: true,
                    fillsProposedSize: fillsProposedSize
                )
            }

            if mountsAutomatic,
               currentArtist.thumbnailPath?.isEmpty != false
                || automaticArtworkResolved != true,
               let fallbackSong {
                let identity = fallbackArtworkIdentity(for: fallbackSong)
                CachedArtworkView(
                    coverRef: fallbackSong.coverArtFileName,
                    songID: fallbackSong.id,
                    size: side,
                    cornerRadius: 0,
                    sourceID: fallbackSong.sourceID,
                    filePath: fallbackSong.filePath,
                    fileFormat: fallbackSong.fileFormat,
                    showsPlaceholder: false,
                    fillsProposedSize: fillsProposedSize,
                    revisionToken: library.artworkOverrideRevision,
                    onResolutionChange: { isResolved in
                        guard !isResolved, !failedFallbacks.hasFailed(identity: identity) else { return }
                        failedFallbacks.recordFailure(
                            songID: fallbackSong.id,
                            reference: fallbackSong.coverArtFileName,
                            identity: identity
                        )
                        pdiag(
                            "🖼️ artist 「\(currentArtist.name)」 borrowed cover unavailable "
                                + "song=\(fallbackSong.id.prefix(12)) tried=\(failedFallbacks.identities.count)"
                        )
                    }
                )
            }

            if mountsAutomatic {
                CachedArtworkView(
                    artistID: currentArtist.id,
                    artistName: currentArtist.name,
                    artworkReference: SubsonicArtistArtworkRequest.contextualReference(
                        artist: currentArtist,
                        song: catalogSongs.preferred(for: .artist(artist.id), library: library)
                    ),
                    size: side,
                    cornerRadius: 0,
                    showsPlaceholder: false,
                    fillsProposedSize: fillsProposedSize,
                    onResolutionChange: { automaticArtworkResolved = $0 }
                )
            }

            if let uploadedImage = upload {
                UploadedArtworkAnimation(contentID: presentation.uploadedContentID, presentationRole: presentationRole) {
                    Image(platformImage: uploadedImage).resizable().aspectRatio(contentMode: .fill)
                }
                    .if(!fillsProposedSize) { $0.frame(width: side, height: side) }
                    .clipped()
                    .preference(key: ArtworkImagePreferenceKey.self, value: ArtworkImagePreference(image: uploadedImage))
            } else if let song = presentation.selectedSong {
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: side,
                    cornerRadius: 0,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat,
                    showsPlaceholder: false,
                    fillsProposedSize: fillsProposedSize,
                    revisionToken: library.artworkOverrideRevision
                )
            }
        }
        .if(!fillsProposedSize) { $0.frame(width: side, height: side) }
        .clipped()
    }
}

#if os(iOS) || os(macOS)
/// Shared editor used by album, artist, and playlist detail pages. Choices are
/// applied immediately and remain durable even when the underlying album is
/// rebuilt from song metadata.
struct LibraryArtworkEditorSheet: View {
    let owner: LibraryArtworkOwner
    let title: String
    let songs: [PrimuseKit.Song] // crash-pattern: allow library-array-property bounded songs of the single album, artist, or playlist in artwork editor

    @Environment(\.dismiss) private var dismiss
    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(AudioPlayerService.self) private var player
    @State private var artworkAvailability: [String: Bool] = [:]
    @State private var isProcessing = false
    @State private var appleMusicAuthorized = MusicAuthorization.currentStatus == .authorized
    @State private var appleMusicArtistID: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var errorMessage: String?
    @State private var isFileImporterPresented = false
    /// 「同时用作专辑内歌曲的封面」(#188)。每次打开都是关着的:写的是每首歌的文件,不该悄悄沿用上次的选择。
    @State private var appliesCoverToSongs = false
    @State private var songCoverProgress: (done: Int, total: Int)?
    /// 写给歌曲时有几首没写成;关掉提示框就收起编辑页(专辑封面本身已经换好)。
    @State private var songCoverFailure: String?
    /// 上面那条说的是「没写进文件、只存在 Primuse」,不是没换成。
    @State private var songCoverKeptLocal = false
    /// 专辑文件夹(分碟专辑连同各碟的子文件夹)里的图片,选一张存成这张专辑的封面。
    @State private var folderPictures: [AlbumFolderImages.Picture] = []
    #if os(iOS)
    @State private var selectedPhoto: PhotosPickerItem?
    #else
    @State private var macDraftChoice: MacArtworkChoice?
    @State private var macPendingUploadData: Data?
    @State private var macUploadedPreview: PlatformImage?
    /// 待保存的那张来自文件夹里的哪张图(勾选标记用)。
    @State private var chosenFolderPictureID: String?
    #endif

    private var resolution: LibraryArtworkOverrideResolution {
        library.artworkOverrideResolution(for: owner, eligibleSongs: songs)
    }

    var body: some View {
        Group {
            #if os(macOS)
            macEditor
            #else
            iosEditor
            #endif
        }
        .onAppear { appleMusicAuthorized = MusicAuthorization.currentStatus == .authorized }
        .task(id: "\(owner.id)#\(appleMusicAuthorized)#\(library.visibleSongCollectionRevision)#\(library.artworkCatalogIsReadable)") {
            guard owner.kind == .artist, appleMusicAuthorized else { appleMusicArtistID = nil; return }
            let hasSongs = await library.artistHasAppleMusicSongsOffTheMain(owner.id)
            if !Task.isCancelled { appleMusicArtistID = hasSongs ? owner.id : nil }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { appleMusicAuthorized = MusicAuthorization.currentStatus == .authorized }
        }
    }

    #if os(iOS)
    private var iosEditor: some View {
        NavigationStack {
            List {
                if offersSongCoverSync {
                    Section {
                        Toggle("artwork_apply_to_album_songs", isOn: $appliesCoverToSongs)
                    } footer: {
                        Text("artwork_apply_to_album_songs_footer")
                    }
                }

                Section {
                    Button {
                        if library.setAutomaticArtwork(for: owner) {
                            dismiss()
                        }
                    } label: {
                        artworkActionLabel(
                            titleKey: automaticTitleKey,
                            systemImage: "wand.and.stars",
                            isSelected: resolution == .automatic
                        )
                    }

                    if owner.kind == .artist, appleMusicAuthorized, appleMusicArtistID == owner.id {
                        appleMusicArtworkButton
                    }
                    uploadControl
                } footer: {
                    Text("artwork_storage_hint")
                }

                if owner.kind == .album {
                    Section {
                        AlbumMotionCoverRow(albumID: owner.id)
                    }
                }

                if !folderPictures.isEmpty {
                    Section("artwork_choose_folder_image") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 12) {
                                ForEach(folderPictures) { picture in
                                    folderPictureChoice(picture, size: 76, isSelected: false)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                Section("artwork_choose_song") {
                    if songs.isEmpty {
                        Text("artwork_no_songs")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(songs) { song in
                            songChoice(song)
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .topBarTrailing) {
                    Button("cancel") { dismiss() }
                }
                #else
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { dismiss() }
                }
                #endif
            }
            .disabled(isProcessing)
            .interactiveDismissDisabled(isProcessing)
            .task { await loadFolderPictures() }
            .overlay {
                if let songCoverProgress {
                    songCoverProgressView(songCoverProgress)
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                } else if isProcessing {
                    ProgressView("artwork_processing")
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .modifier(songCoverFailureAlert)
            .alert(
                String(localized: "artwork_upload_failed"),
                isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } }
                )
            ) {
                Button("ok", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
        .onChange(of: selectedPhoto) { _, item in
            guard let item, !isProcessing else { return }
            isProcessing = true
            errorMessage = nil
            Task {
                defer { selectedPhoto = nil }
                do {
                    guard let data = try await item.loadTransferable(type: Data.self),
                          !data.isEmpty,
                          data.count <= LibraryArtworkImageProcessor.maximumInputBytes else {
                        isProcessing = false
                        errorMessage = String(localized: "artwork_invalid_image")
                        return
                    }
                    processUpload(data)
                } catch {
                    isProcessing = false
                    if !isUserCancellation(error) {
                        errorMessage = error.localizedDescription
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false,
            onCompletion: handleFileImport
        )
    }
    #endif

    #if os(macOS)
    private enum MacArtworkChoice: Equatable {
        case automatic
        case selectedSong(String)
        case uploaded(String)
        case pendingUpload
    }

    private var resolvedMacChoice: MacArtworkChoice {
        switch resolution {
        case .automatic:
            return .automatic
        case .selectedSong(let songID):
            return .selectedSong(songID)
        case .uploaded(let contentID):
            return .uploaded(contentID)
        }
    }

    private var macChoice: MacArtworkChoice {
        macDraftChoice ?? resolvedMacChoice
    }

    private var macHasChanges: Bool {
        macChoice != resolvedMacChoice
    }

    private var macEditor: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: title)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                    Text("artwork_storage_hint")
                        .font(.system(size: 11.5))
                        .foregroundStyle(PMColor.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 16)
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(PMColor.glassBtn, in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("cancel"))
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 14) {
                    macArtworkPreview
                        .frame(width: 176, height: 176)
                        .background(PMColor.bgDeep, in: .rect(cornerRadius: PMRadius.l))
                        .clipShape(RoundedRectangle(cornerRadius: PMRadius.l, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: PMRadius.l, style: .continuous)
                                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
                        }
                        .shadow(color: .black.opacity(0.18), radius: 16, y: 7)

                    VStack(spacing: 8) {
                        macChoiceButton(
                            titleKey: automaticTitleKey,
                            systemImage: "wand.and.stars",
                            choice: .automatic
                        )

                        if owner.kind == .artist, appleMusicAuthorized, appleMusicArtistID == owner.id {
                            appleMusicArtworkButton
                        }

                        Button {
                            isFileImporterPresented = true
                        } label: {
                            macChoiceLabel(
                                titleKey: "artwork_choose_file",
                                systemImage: "folder",
                                isSelected: {
                                    switch macChoice {
                                    case .uploaded, .pendingUpload: true
                                    default: false
                                    }
                                }()
                            )
                        }
                        .buttonStyle(.plain)

                        if owner.kind == .album {
                            MotionCoverMacButton(owner: .album(owner.id)) {
                                macChoiceLabel(
                                    titleKey: "motion_cover_title",
                                    systemImage: "film",
                                    isSelected: MotionCoverStore.shared.asset(for: .album(owner.id)) != nil
                                )
                            }
                        }
                    }

                    if offersSongCoverSync {
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("artwork_apply_to_album_songs", isOn: $appliesCoverToSongs)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 12))
                            Text("artwork_apply_to_album_songs_footer")
                                .font(.system(size: 10.5))
                                .foregroundStyle(PMColor.textMuted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(width: 176)

                VStack(alignment: .leading, spacing: 12) {
                    if !folderPictures.isEmpty {
                        Text("artwork_choose_folder_image")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(PMColor.text)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 12) {
                                ForEach(folderPictures) { picture in
                                    folderPictureChoice(
                                        picture,
                                        size: 86,
                                        isSelected: macChoice == .pendingUpload && chosenFolderPictureID == picture.id
                                    )
                                }
                            }
                            .padding(1)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack {
                        Text("artwork_choose_song")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(PMColor.text)
                        Spacer()
                        Text(verbatim: songs.count.formatted())
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(PMColor.textFaint)
                    }

                    if songs.isEmpty {
                        ContentUnavailableView(
                            String(localized: "artwork_no_songs"),
                            systemImage: "photo.on.rectangle.angled"
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView(.vertical) {
                            LazyVGrid(
                                columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4),
                                alignment: .leading,
                                spacing: 14
                            ) {
                                ForEach(songs) { song in
                                    macSongChoice(song)
                                }
                            }
                            .padding(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(24)

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            HStack(spacing: 10) {
                if let songCoverProgress {
                    songCoverProgressView(songCoverProgress)
                        .controlSize(.small)
                        .frame(width: 220)
                } else if isProcessing {
                    ProgressView()
                        .controlSize(.small)
                    Text("artwork_processing")
                        .font(.system(size: 11.5))
                        .foregroundStyle(PMColor.textMuted)
                }
                Spacer()
                Button("cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("save") { applyMacChoice() }
                    .buttonStyle(.borderedProminent)
                    .tint(PMColor.brand)
                    .keyboardShortcut(.defaultAction)
                    // 只勾了「同时用作专辑内歌曲的封面」、专辑封面不变时也能保存:把现在这张写给歌曲。
                    .disabled(!(macHasChanges || (syncsCoverToSongs && macChoice != .automatic)) || isProcessing)
            }
            .controlSize(.regular)
            .padding(.horizontal, 24)
            .frame(height: 58)
        }
        // 专辑多一行「动态封面」，加高一点免得左栏挤出去。
        .frame(width: 700, height: owner.kind == .album ? 580 : 540)
        .background(PMColor.bg)
        .disabled(isProcessing)
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false,
            onCompletion: handleFileImport
        )
        .alert(
            String(localized: "artwork_upload_failed"),
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("ok", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .modifier(songCoverFailureAlert)
        .task { await loadFolderPictures() }
        .onAppear { macDraftChoice = resolvedMacChoice }
        .task(id: resolvedMacChoice) {
            guard case .uploaded(let contentID) = resolvedMacChoice else {
                macUploadedPreview = nil
                return
            }
            let preview = await LibraryArtworkFileImportHelper.loadUploadedPreview(contentID: contentID)
            guard !Task.isCancelled else { return }
            macUploadedPreview = preview
        }
    }

    private func macChoiceButton(
        titleKey: LocalizedStringKey,
        systemImage: String,
        choice: MacArtworkChoice
    ) -> some View {
        Button {
            macDraftChoice = choice
        } label: {
            macChoiceLabel(
                titleKey: titleKey,
                systemImage: systemImage,
                isSelected: macChoice == choice
            )
        }
        .buttonStyle(.plain)
    }

    private func macChoiceLabel(
        titleKey: LocalizedStringKey,
        systemImage: String,
        isSelected: Bool
    ) -> some View {
        HStack(spacing: 9) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isSelected ? PMColor.brand : PMColor.textMuted)
                .frame(width: 16)
            Text(titleKey)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(PMColor.text)
            Spacer(minLength: 6)
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 13))
                .foregroundStyle(isSelected ? PMColor.brand : PMColor.textFaint)
        }
        .padding(.horizontal, 11)
        .frame(height: 36)
        .background(isSelected ? PMColor.brand.opacity(0.12) : PMColor.bgElev,
                    in: .rect(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isSelected ? PMColor.brand.opacity(0.5) : PMColor.cardBorder,
                              lineWidth: 0.5)
        }
        .contentShape(Rectangle())
    }

    private var macArtworkPreview: some View {
        Group {
            switch macChoice {
            case .automatic:
                macAutomaticPreview
            case .selectedSong(let songID):
                if let song = songs.first(where: { $0.id == songID }) {
                    macArtwork(for: song, size: 176)
                } else {
                    macPreviewPlaceholder
                }
            case .uploaded(let contentID):
                if let image = macUploadedPreview
                    ?? MetadataAssetStore.shared.customArtworkData(contentID: contentID).flatMap(PlatformImage.init(data:)) {
                    UploadedArtworkAnimation(contentID: contentID, presentationRole: .animatedHero) {
                        Image(platformImage: image).resizable().aspectRatio(contentMode: .fill)
                    }
                } else {
                    macPreviewPlaceholder
                }
            case .pendingUpload:
                if let image = macUploadedPreview {
                    UploadedArtworkAnimation(previewData: macPendingUploadData, presentationRole: .animatedHero) {
                        Image(platformImage: image).resizable().aspectRatio(contentMode: .fill)
                    }
                } else {
                    macPreviewPlaceholder
                }
            }
        }
    }

    @ViewBuilder
    private var macAutomaticPreview: some View {
        switch owner.kind {
        case .album:
            if let album = library.visibleAlbum(id: owner.id) {
                CachedArtworkView(
                    albumID: album.id,
                    albumTitle: album.title,
                    artistName: album.artistName,
                    size: 176,
                    cornerRadius: 0
                )
            } else if let song = songs.first {
                macArtwork(for: song, size: 176)
            } else {
                macPreviewPlaceholder
            }
        case .artist:
            if let artist = library.visibleArtist(id: owner.id) {
                CachedArtworkView(
                    artistID: artist.id,
                    artistName: artist.name,
                    artworkReference: artist.thumbnailPath,
                    size: 176,
                    cornerRadius: 0
                )
            } else if let song = songs.first {
                macArtwork(for: song, size: 176)
            } else {
                macPreviewPlaceholder
            }
        case .playlist:
            if resolution == .automatic, let playlist = library.playlist(id: owner.id) {
                PlaylistArtworkView(playlist: playlist, size: 176, cornerRadius: 0)
            } else if let song = songs.first {
                macArtwork(for: song, size: 176)
            } else {
                macPreviewPlaceholder
            }
        }
    }

    private var macPreviewPlaceholder: some View {
        ZStack {
            PMColor.bgDeep
            Image(systemName: "photo")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(PMColor.textFaint)
        }
    }

    private func macSongChoice(_ song: PrimuseKit.Song) -> some View {
        let isSelected: Bool = {
            guard case .selectedSong(let songID) = macChoice else { return false }
            return songID == song.id
        }()
        let isAvailable = artworkAvailability[song.id] == true
        return Button {
            macDraftChoice = .selectedSong(song.id)
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                ZStack(alignment: .topTrailing) {
                    macArtwork(for: song, size: 86)
                        .frame(width: 86, height: 86)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 17))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, PMColor.brand)
                            .padding(6)
                    }
                }
                Text(song.title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(PMColor.text)
                    .lineLimit(1)
                Text(
                    library.artistDisplayName(for: song)
                        ?? String(localized: "unknown_artist")
                )
                    .font(.system(size: 10.5))
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(1)
            }
            .padding(7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? PMColor.brand.opacity(0.12) : .clear,
                        in: .rect(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isSelected ? PMColor.brand.opacity(0.55) : PMColor.cardBorder,
                                  lineWidth: 0.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable)
        .opacity(isAvailable ? 1 : 0.45)
    }

    private func macArtwork(for song: PrimuseKit.Song, size: CGFloat) -> some View {
        CachedArtworkView(
            coverRef: song.coverArtFileName,
            songID: song.id,
            size: size,
            cornerRadius: 0,
            sourceID: song.sourceID,
            filePath: song.filePath,
            fileFormat: song.fileFormat,
            onResolutionChange: { available in
                artworkAvailability[song.id] = available
            }
        )
    }

    private func applyMacChoice() {
        switch macChoice {
        case .automatic:
            if library.setAutomaticArtwork(for: owner) { dismiss() }
        case .selectedSong(let songID):
            guard let song = songs.first(where: { $0.id == songID }),
                  library.setArtwork(for: owner, to: song) else { return }
            finish(syncingCover: { await coverData(of: song) }, skipping: song.id)
        case .uploaded(let contentID):
            guard library.setUploadedArtwork(contentID: contentID, for: owner) else { return }
            finish(syncingCover: { MetadataAssetStore.shared.customArtworkData(contentID: contentID) })
        case .pendingUpload:
            guard let data = macPendingUploadData else { return }
            isProcessing = true
            Task {
                guard let contentID = await MetadataAssetStore.shared.storeCustomArtwork(data),
                      library.setUploadedArtwork(contentID: contentID, for: owner) else {
                    isProcessing = false
                    errorMessage = String(localized: "artwork_invalid_image")
                    return
                }
                isProcessing = false
                finish(syncingCover: { data })
            }
        }
    }
    #endif

    @ViewBuilder
    private var uploadControl: some View {
        #if os(iOS)
        let isUploaded: Bool = {
            if case .uploaded = resolution { return true }
            return false
        }()
        PhotosPicker(selection: $selectedPhoto, matching: .images, preferredItemEncoding: .current) {
            HStack(spacing: 12) {
                Image(systemName: "photo.badge.plus")
                    .frame(width: 28)
                Text("artwork_choose_photo")
                Spacer()
                if isUploaded {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }

        Button {
            isFileImporterPresented = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "folder")
                    .frame(width: 28)
                Text("artwork_choose_file")
                Spacer()
            }
            .contentShape(Rectangle())
        }
        #else
        Button {
            isFileImporterPresented = true
        } label: {
            artworkActionLabel(
                titleKey: "artwork_upload",
                systemImage: "photo.badge.plus",
                isSelected: {
                    if case .uploaded = resolution { return true }
                    return false
                }()
            )
        }
        #endif
    }

    private func artworkActionLabel(
        titleKey: LocalizedStringKey,
        systemImage: String,
        isSelected: Bool
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .frame(width: 28)
            Text(titleKey)
            Spacer()
            if isSelected {
                Image(systemName: "checkmark")
                    .foregroundStyle(.tint)
            }
        }
        .contentShape(Rectangle())
    }

    private var automaticTitleKey: LocalizedStringKey {
        resolution == .automatic
            ? "artwork_mode_automatic"
            : "artwork_restore_automatic"
    }

    private var appleMusicArtworkButton: some View {
        Button {
            fetchAppleMusicArtistArtwork()
        } label: {
            #if os(macOS)
            macChoiceLabel(
                titleKey: "artwork_artist_from_apple_music",
                systemImage: "music.note",
                isSelected: false
            )
            #else
            artworkActionLabel(
                titleKey: "artwork_artist_from_apple_music",
                systemImage: "music.note",
                isSelected: false
            )
            #endif
        }
        #if os(macOS)
        .buttonStyle(.plain)
        #endif
        .accessibilityIdentifier("artwork.artist.appleMusic")
    }

    private func fetchAppleMusicArtistArtwork() {
        guard owner.kind == .artist, !isProcessing else { return }
        isProcessing = true
        Task {
            defer { isProcessing = false }
            guard let artistName = await library.visibleArtistOffTheMain(owner.id)?.name,
                  await ArtworkFetchService.shared.fetchArtistImage(
                artistName: artistName, artistID: owner.id,
                isAppleMusicArtist: await library.artistHasAppleMusicSongsOffTheMain(owner.id), forceRefresh: true
            ) != nil else {
                errorMessage = String(localized: "artwork_artist_apple_music_unavailable")
                return
            }
            if library.setAutomaticArtwork(for: owner) { dismiss() }
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first, !isProcessing else { return }
            isProcessing = true
            errorMessage = nil
            Task {
                let data = await Task.detached(priority: .userInitiated) {
                    LibraryArtworkFileImportHelper.readBoundedImageData(from: url)
                }.value
                guard let data else {
                    isProcessing = false
                    errorMessage = String(localized: "artwork_invalid_image")
                    return
                }
                #if os(macOS)
                chosenFolderPictureID = nil
                #endif
                processUpload(data)
            }
        case .failure(let error):
            guard !isUserCancellation(error) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func isUserCancellation(_ error: Error) -> Bool {
        error is CancellationError
            || (error as? CocoaError)?.code == .userCancelled
    }

    private func songChoice(_ song: PrimuseKit.Song) -> some View {
        let isAvailable = artworkAvailability[song.id] == true
        let isSelected: Bool = {
            guard case .selectedSong(let songID) = resolution else { return false }
            return songID == song.id
        }()
        return Button {
            guard library.setArtwork(for: owner, to: song) else { return }
            finish(syncingCover: { await coverData(of: song) }, skipping: song.id)
        } label: {
            HStack(spacing: 12) {
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: 44,
                    cornerRadius: 6,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat,
                    onResolutionChange: { available in
                        artworkAvailability[song.id] = available
                    }
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .lineLimit(1)
                    Text(
                        library.artistDisplayName(for: song)
                            ?? String(localized: "unknown_artist")
                    )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                } else if !isAvailable {
                    Image(systemName: "photo.slash")
                        .foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable)
    }

    // MARK: 专辑文件夹里的图片

    /// 专辑里的歌所在的文件夹(分碟专辑每张碟一个)都列一遍;专辑文件夹里的排在前面。
    private func loadFolderPictures() async {
        guard owner.kind == .album else { return }
        var seenFolders: Set<String> = []
        var seenPictures: Set<String> = []
        var found: [AlbumFolderImages.Picture] = []
        // Apple Music 资料库的歌没有文件夹可列。
        for song in songsForCoverSync where seenFolders.count < 8
            && song.sourceID != AppleMusicLibraryIdentity.sourceID {
            let folder = "\(song.sourceID)|\((song.filePath as NSString).deletingLastPathComponent)"
            guard seenFolders.insert(folder).inserted,
                  let listing = await AlbumFolderImages.listing(for: song, sourceManager: sourceManager)
            else { continue }
            guard !Task.isCancelled else { return }
            for picture in (listing.albumFolder ?? []) + listing.songFolder
            where seenPictures.insert(picture.id).inserted {
                found.append(picture)
            }
        }
        folderPictures = found
    }

    private func folderPictureChoice(
        _ picture: AlbumFolderImages.Picture,
        size: CGFloat,
        isSelected: Bool
    ) -> some View {
        Button {
            chooseFolderPicture(picture)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    AlbumFolderPictureThumbnail(picture: picture, size: size)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 17))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.accentColor)
                            .padding(6)
                    }
                }
                Text(verbatim: picture.name)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: size, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: picture.name))
    }

    /// 读原图,再和上传的图片走同一条路(压到可同步的大小、存进 Primuse、设为这张专辑的封面)。
    private func chooseFolderPicture(_ picture: AlbumFolderImages.Picture) {
        isProcessing = true
        errorMessage = nil
        Task {
            let data = await AlbumFolderImages.originalData(of: picture, sourceManager: sourceManager)
            isProcessing = false
            guard let data else {
                errorMessage = String(localized: "artwork_invalid_image")
                return
            }
            #if os(macOS)
            chosenFolderPictureID = picture.id
            #endif
            processUpload(data)
        }
    }

    private func processUpload(_ data: Data) {
        isProcessing = true
        errorMessage = nil
        Task {
            let processed = await Task.detached(priority: .userInitiated) {
                LibraryArtworkImageProcessor.processUpload(data)
            }.value
            guard let processed else {
                isProcessing = false
                errorMessage = String(localized: "artwork_invalid_image")
                return
            }
            #if os(macOS)
            let preview = await Task.detached(priority: .userInitiated) {
                LibraryArtworkFileImportHelper.decodePreviewImage(from: processed)
            }.value
            macPendingUploadData = processed
            macUploadedPreview = preview
            macDraftChoice = .pendingUpload
            isProcessing = false
            #else
            guard let contentID = await MetadataAssetStore.shared.storeCustomArtwork(processed),
                  library.setUploadedArtwork(contentID: contentID, for: owner) else {
                isProcessing = false
                errorMessage = String(localized: "artwork_invalid_image")
                return
            }
            isProcessing = false
            finish(syncingCover: { processed })
            #endif
        }
    }

    // MARK: 同时用作专辑内歌曲的封面(#188)

    /// 专辑封面平时只管专辑自己;同专辑的歌各用各的封面。打开这一项,上传或选定的封面也写给专辑里的歌,
    /// 和多选「批量编辑标签」换封面走同一条路:音乐源支持时写进文件,写不进的(Apple Music 资料库、
    /// 只读源)只存在 Primuse,Primuse 里总会显示这张。
    private var songsForCoverSync: [PrimuseKit.Song] {
        songs
    }

    private var offersSongCoverSync: Bool {
        owner.kind == .album && !songsForCoverSync.isEmpty
    }

    private var syncsCoverToSongs: Bool {
        offersSongCoverSync && appliesCoverToSongs
    }

    /// 专辑封面已经换好。开着「同时用作专辑内歌曲的封面」时再把同一张图写给专辑里的歌,写完再收起;
    /// 没开就直接收起。`skippedSongID` 是封面本来就取自的那首,不用再写。
    private func finish(
        syncingCover cover: @escaping @MainActor () async -> Data?,
        skipping skippedSongID: String? = nil
    ) {
        guard syncsCoverToSongs else {
            dismiss()
            return
        }
        isProcessing = true
        Task {
            defer { isProcessing = false }
            guard let data = await cover() else {
                songCoverFailure = String(localized: "artwork_invalid_image")
                return
            }
            if await writeCoverToSongs(data, skipping: skippedSongID) {
                dismiss()
            }
        }
    }

    private func writeCoverToSongs(_ data: Data, skipping skippedSongID: String?) async -> Bool {
        guard let cover = await Task.detached(priority: .userInitiated, operation: {
            LibraryArtworkImageProcessor.processUpload(data)
        }).value else {
            songCoverFailure = String(localized: "artwork_invalid_image")
            return false
        }
        let changes = songsForCoverSync.compactMap { song -> (original: PrimuseKit.Song, updated: PrimuseKit.Song)? in
            guard song.id != skippedSongID else { return nil }
            let current = library.song(id: song.id) ?? song
            return (current, current)
        }
        guard !changes.isEmpty else { return true }
        songCoverProgress = (0, changes.count)
        let outcome = await BatchTagEditService.apply(
            changes,
            coverData: cover,
            sourceManager: sourceManager,
            library: library,
            player: player
        ) { done, total in
            songCoverProgress = (done, total)
        }
        songCoverProgress = nil
        guard outcome.failures.isEmpty else {
            let summary = String(
                format: String(localized: "artwork_apply_to_songs_failed_format"),
                outcome.failures.count
            )
            songCoverKeptLocal = false
            songCoverFailure = ([summary] + outcome.failures.prefix(3).map { "\($0.title): \($0.message)" })
                .joined(separator: "\n")
            return false
        }
        // 音乐源本来收、这次没写进文件的(拒绝写入、连不上):封面已经存在 Primuse,说明一下原因。
        // 只读源本来就不写,打开这一项时的说明已经讲过,不再提示。
        let missed = outcome.localOnlyWrites.filter(\.missedWrite)
        guard missed.isEmpty else {
            let summary = String(
                format: String(localized: "artwork_apply_to_songs_kept_local_format"),
                missed.count
            )
            songCoverKeptLocal = true
            songCoverFailure = ([summary] + missed.prefix(3).map { "\($0.title): \($0.reason ?? "")" })
                .joined(separator: "\n")
            return false
        }
        return true
    }

    /// 选的是某首歌的封面:按播放页大封面同样的取法拿到图,再写给其余的歌。
    private func coverData(of song: PrimuseKit.Song) async -> Data? {
        let image = await CachedArtworkView.resolveImage(
            coverRef: song.coverArtFileName,
            songID: song.id,
            size: 1024,
            sourceID: song.sourceID,
            filePath: song.filePath,
            fileFormat: song.fileFormat,
            sourceManager: sourceManager
        )
        return image?.platformPNGData()
    }

    private func songCoverProgressView(_ progress: (done: Int, total: Int)) -> some View {
        VStack(spacing: 8) {
            ProgressView(value: Double(progress.done), total: Double(max(1, progress.total)))
            Text(verbatim: String(
                format: String(localized: "artwork_applying_to_songs_format"),
                progress.done,
                progress.total
            ))
            .font(.footnote)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        .frame(minWidth: 200)
    }

    private var songCoverFailureAlert: SongCoverFailureAlert {
        SongCoverFailureAlert(
            title: songCoverKeptLocal
                ? String(localized: "tag_editor_writeback_notice_title")
                : String(localized: "artwork_upload_failed"),
            message: $songCoverFailure
        ) { dismiss() }
    }
}

/// 「更换封面」里一张文件夹图片的缩略图。
private struct AlbumFolderPictureThumbnail: View {
    let picture: AlbumFolderImages.Picture
    let size: CGFloat

    @Environment(SourceManager.self) private var sourceManager
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            Color.secondary.opacity(0.12)
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .task(id: picture.id) {
            image = await AlbumFolderImages.image(
                of: picture,
                maxPixel: Int(size * 3),
                sourceManager: sourceManager
            )
        }
    }
}

/// 写给歌曲时有几首没写成或只存在 Primuse。专辑封面本身已经换好,关掉提示框就收起编辑页。
private struct SongCoverFailureAlert: ViewModifier {
    let title: String
    @Binding var message: String?
    let onDismiss: () -> Void

    func body(content: Content) -> some View {
        content.alert(
            title,
            isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } }
            )
        ) {
            Button("ok", role: .cancel) { onDismiss() }
        } message: {
            Text(verbatim: message ?? "")
        }
    }
}
#endif
