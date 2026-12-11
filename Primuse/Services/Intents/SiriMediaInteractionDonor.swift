import Foundation
import AppIntents
import PrimuseKit

#if os(iOS)
import Intents

/// `INPreferences` raises an Objective-C exception when the process lacks the
/// Siri entitlement. Simulator QA builds are commonly linker-signed without
/// entitlements, so every caller must pass through this boundary instead of
/// querying `INPreferences` directly.
enum SiriAuthorizationRuntime {
    static var status: INSiriAuthorizationStatus {
        #if targetEnvironment(simulator)
        .restricted
        #else
        INPreferences.siriAuthorizationStatus()
        #endif
    }

    static func request(_ completion: @escaping (INSiriAuthorizationStatus) -> Void) {
        #if targetEnvironment(simulator)
        completion(.restricted)
        #else
        INPreferences.requestSiriAuthorization(completion)
        #endif
    }

    /// Station, book and podcast names reach Siri only with permission, and
    /// otherwise only the Siri settings page asks for it. Ask once, the first
    /// time a station is played from the app — the moment the question is
    /// about something the listener just did.
    @MainActor
    static func requestOnceFromPlayback(_ completion: @escaping @MainActor (INSiriAuthorizationStatus) -> Void) {
        guard status == .notDetermined else { return }
        let key = "siri.authorizationRequestedFromPlayback"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        request { status in
            Task { @MainActor in completion(status) }
        }
    }
}
#endif

/// What the person started from a list: a whole album, or a whole playlist
/// (smart ones too). Titles are looked up when donating, so callers that only
/// keep the ID, like CarPlay's detail pages, can pass it as is.
enum SiriMediaDonationContainer {
    case album(id: String)
    case playlist(id: String)
}

#if os(iOS)
/// 容器捐赠里的那一项(整张专辑、整个歌单或一个电台)。点播时就记下, 封面取回来以后再建 `INMediaItem`。
struct SiriMediaDonationTarget: Sendable {
    let identifier: String
    let title: String
    let type: INMediaItemType
    let artist: String?
}
#endif

/// Donates only explicit selections from Primuse's UI. Siri-triggered,
/// automatic-next, restore, and remote-control playback paths do not call this
/// helper because the system already knows about those interactions.
///
/// 系统拿这些捐赠在锁屏、控制中心等处推荐「接着听」, 点推荐时发回的是只带
/// mediaContainer 的请求(PlayMedia.intentdefinition 声明了这种组合)。所以整张
/// 专辑、整个歌单和电台只捐容器, 不逐首捐。捐赠不需要 Siri 授权, 不让它学的人
/// 在系统设置里关掉这个 App 的「从此 App 学习」。
///
/// 推荐卡片上的封面就是捐赠里 `INMediaItem` 带的那张(`SiriMediaArtwork`): 先在主线程外读本机缓存,
/// 最多等一秒, 再按点播的先后交出去; 读不到或超时照样交, 只是不带封面。
@MainActor
enum SiriMediaInteractionDonor {
    static func donate(song: Song) {
        #if os(iOS)
        let artistName = AppServices.shared.musicLibrary.artistDisplayName(for: song)
        let identifier = SiriMediaIdentifier.namespaced(song.id, as: "song")
        SiriMediaDonationQueue.enqueue(artwork: { await SiriMediaArtworkLoader.song(song) }) { cover in
            submit(
                songIntent(song, artistName: artistName, artwork: cover.map(INImage.init(imageData:))),
                identifier: identifier,
                kind: "media",
                artworkBytes: cover?.count
            )
        }
        #endif
    }

    static func donate(_ container: SiriMediaDonationContainer, shuffled: Bool) {
        #if os(iOS)
        let library = AppServices.shared.musicLibrary
        let target: SiriMediaDonationTarget
        let artwork: @Sendable () async -> Data?
        switch container {
        case .album(let id):
            guard let album = library.visibleAlbum(id: id) else { return }
            target = SiriMediaDonationTarget(
                identifier: SiriMediaIdentifier.namespaced(album.id, as: "album"),
                title: album.title,
                type: .album,
                artist: album.artistName
            )
            let albumID = album.id
            artwork = { await SiriMediaArtworkLoader.album(id: albumID) }
        case .playlist(let id):
            let title: String
            if let playlist = library.playlists.first(where: { $0.id == id }) {
                title = playlist.name
                artwork = { await SiriMediaArtworkLoader.playlist(playlist) }
            } else if let smart = library.smartPlaylists.first(where: { $0.id == id }) {
                title = smart.name
                // 智能歌单在 App 里画的是图标, 没有封面可带。
                artwork = { nil }
            } else {
                return
            }
            target = SiriMediaDonationTarget(
                identifier: SiriMediaIdentifier.namespaced(id, as: "playlist"),
                title: title,
                type: .playlist,
                artist: nil
            )
        }
        SiriMediaDonationQueue.enqueue(artwork: artwork) { cover in
            submit(
                containerIntent(target, artwork: cover.map(INImage.init(imageData:)), shuffled: shuffled),
                identifier: target.identifier,
                kind: "media",
                artworkBytes: cover?.count
            )
        }
        #endif
    }

    static func donate(station: RadioStation) {
        #if os(iOS)
        // 电台名进 Siri 词表才听得懂, 词表要授权; 第一次放电台时问一次。
        SiriAuthorizationRuntime.requestOnceFromPlayback { status in
            guard status == .authorized else { return }
            AppServices.shared.refreshSiriCatalog(force: true)
        }
        guard SiriRadioStationCatalog.isSafeIdentifier(station.id),
              let safeName = SiriRadioStationCatalog.safeDisplayName(station.name) else {
            return
        }
        let target = SiriMediaDonationTarget(
            identifier: SiriMediaIdentifier.namespaced(station.id, as: "radio"),
            title: safeName,
            type: .radioStation,
            artist: nil
        )
        SiriMediaDonationQueue.enqueue(artwork: { await SiriMediaArtworkLoader.station(station) }) { cover in
            submit(
                containerIntent(target, artwork: cover.map(INImage.init(imageData:)), shuffled: false),
                identifier: target.identifier,
                kind: "radio",
                artworkBytes: cover?.count
            )
        }
        #endif
    }

    #if os(iOS)
    /// 一首歌的捐赠: 这首歌, 加上它所在的专辑(有专辑名时)。两项都带这首歌的封面。
    static func songIntent(_ song: Song, artistName: String?, artwork: INImage?) -> INPlayMediaIntent {
        let item = INMediaItem(
            identifier: SiriMediaIdentifier.namespaced(song.id, as: "song"),
            title: song.title,
            type: .song,
            artwork: artwork,
            artist: artistName
        )
        let container: INMediaItem?
        if let albumID = song.albumID,
           let albumTitle = song.albumTitle,
           !albumTitle.isEmpty {
            container = INMediaItem(
                identifier: SiriMediaIdentifier.namespaced(albumID, as: "album"),
                title: albumTitle,
                type: .album,
                artwork: artwork,
                artist: artistName
            )
        } else {
            container = nil
        }
        return playMedia(items: [item], container: container, shuffled: false)
    }

    /// 整张专辑、整个歌单或一个电台的捐赠: 只有容器这一项。
    static func containerIntent(
        _ target: SiriMediaDonationTarget,
        artwork: INImage?,
        shuffled: Bool
    ) -> INPlayMediaIntent {
        let item = INMediaItem(
            identifier: target.identifier,
            title: target.title,
            type: target.type,
            artwork: artwork,
            artist: target.artist
        )
        return playMedia(items: nil, container: item, shuffled: shuffled)
    }

    /// 没用到的参数一律留空: 填了 false 也算带了这个参数, 捐赠就对不上
    /// intent 定义里声明的组合, 系统不会拿它来推荐。封面是 `INMediaItem`
    /// 自己的属性, 不是 intent 参数, 不影响这个组合。
    private static func playMedia(
        items: [INMediaItem]?,
        container: INMediaItem?,
        shuffled: Bool
    ) -> INPlayMediaIntent {
        INPlayMediaIntent(
            mediaItems: items,
            mediaContainer: container,
            playShuffled: shuffled ? true : nil,
            playbackRepeatMode: .unknown,
            resumePlayback: nil,
            playbackQueueLocation: .unknown,
            playbackSpeed: nil,
            mediaSearch: nil
        )
    }

    static func playbackInteraction(_ intent: INPlayMediaIntent, identifier: String) -> INInteraction {
        let response = INPlayMediaIntentResponse(code: .success, userActivity: nil)
        let interaction = INInteraction(intent: intent, response: response)
        interaction.identifier = identifier
        interaction.direction = .incoming
        return interaction
    }

    private static func submit(_ intent: INPlayMediaIntent, identifier: String, kind: String, artworkBytes: Int?) {
        if FileLogger.isDiagnosticModeActive {
            plog("Siri \(kind) interaction donation artworkBytes=\(artworkBytes.map(String.init) ?? "none")")
        }
        let interaction = playbackInteraction(intent, identifier: identifier)
        interaction.donate { error in
            if let error {
                let nsError = error as NSError
                plog(
                    "Siri \(kind) interaction donation failed domain=\(nsError.domain) code=\(nsError.code)"
                )
            }
        }
    }
    #endif

    /// Each call replaces the whole set for a vocabulary type, so podcast
    /// shows and stations, which share `.mediaShowTitle`, go in together.
    static func refreshCatalog(stationNames: [String], bookTitles: [String], podcastTitles: [String]) {
        #if DEBUG
        // Hardware tests do not register the host app's catalog with Siri.
        if ProcessInfo.processInfo.environment["PRIMUSE_TEST_DISABLE_SHORTCUT_REGISTRATION"] == "1" {
            return
        }
        #endif
        #if os(iOS)
        if SiriAuthorizationRuntime.status == .authorized {
            let vocabulary = INVocabulary.shared()
            vocabulary.setVocabularyStrings(
                NSOrderedSet(array: podcastTitles + stationNames),
                of: .mediaShowTitle
            )
            vocabulary.setVocabularyStrings(
                NSOrderedSet(array: bookTitles),
                of: .mediaAudiobookTitle
            )
        }
        #endif
        PrimuseShortcuts.updateAppShortcutParameters()
    }
}
