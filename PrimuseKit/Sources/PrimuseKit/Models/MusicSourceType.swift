import Foundation

// MARK: - Source Categories

public enum SourceCategory: String, Codable, Sendable, CaseIterable {
    case nas
    case `protocol`
    case mediaServer
    case cloudDrive
    case streaming
    case local

    public var displayName: String {
        switch self {
        case .nas: return "NAS"
        case .protocol: return PMString("src.category.protocol")
        case .mediaServer: return PMString("src.category.mediaServer")
        case .cloudDrive: return PMString("src.category.cloudDrive")
        case .streaming: return PMString("src.category.streaming")
        case .local: return PMString("src.category.local")
        }
    }

    public var displayNameFallback: String { displayName }
}

// MARK: - Source Types

public enum MusicSourceType: String, Codable, Sendable, CaseIterable {
    // NAS devices
    case synology
    case qnap
    case ugreen
    case fnos

    // Protocols
    case webdav
    /// OpenList(AList v3 的社区分支)原生接口:一个登录挂着多家网盘,列目录走分页 JSON,播放走 `/d`
    /// 直链。和 WebDAV 一样按地址加账号连,所以归在协议一组、紧挨 WebDAV。rawValue 会写进同步记录,不能改。
    case openList
    case smb
    case ftp
    case sftp
    case nfs
    case upnp
    case s3

    // Media Servers
    case jellyfin
    case emby
    case plex

    // Server-side music libraries (Subsonic / OpenSubsonic 协议)。
    // 常用实现单列, 方便预填各自默认端口/图标; .subsonic 作通用兜底
    // (Ampache / Funkwhale / LMS / Astiga 等其它兼容服务)。底层共用同一个
    // SubsonicSource connector(按服务端 ping 上报的能力自适应)。
    case subsonic
    case navidrome
    case airsonic
    case gonic
    case zspace

    /// Feiniu Music server catalogue (`trim.music`). This is a music-service
    /// source, kept distinct from the legacy `.fnos` NAS placeholder so synced
    /// source records and connector routing never mix the two protocols.
    case fnMusic

    /// 道理鱼音乐原生 API。它仅暴露服务端曲库，不按 Subsonic 协议解释，
    /// 避免将目前只提供 ping 的兼容路由误当成完整 Subsonic 实现。
    case daoliyu
    case songloft
    /// Audiobookshelf:自托管的有声书 / 播客服务器。里面没有音乐库,整个源都归到有声。
    case audiobookshelf
    /// 群晖 Audio Station(DSM 的音乐套件)。与 `.synology`(经 File Station
    /// 浏览文件夹)是两种源:这里连的是音乐服务本身,整库元数据、歌单与评分都
    /// 来自服务端。rawValue 会写进同步记录,发布后不能改名。
    case synologyAudioStation
    /// Ting Reader:自托管的有声书服务器(本地目录 / WebDAV / RSS 存储库)。和 Audiobookshelf 一样
    /// 没有音乐库,整个源都归到有声。rawValue 会写进同步记录,发布后不能改名。
    case tingReader

    // Cloud Drives
    case baiduPan
    case aliyunDrive
    case googleDrive
    case oneDrive
    case dropbox
    case drime
    case infiniCloud
    case pan115
    case pan123
    /// 光鸭云盘(guangyapan.com)开放平台。Device Code 扫码 / 拉起官方 App 授权,
    /// 或 Web OAuth 2.0 + PKCE；当前连接器仅接入列目录和取直链，尚未接入文件写回。
    case guangya
    /// pCloud(pcloud.com)。美国 / 欧洲两个数据中心共用一套接口,每个源记住授权时
    /// pCloud 指给它的那台 API 主机;OAuth token 不过期,没有 refresh_token。
    case pcloud

    // Streaming
    case appleMusic

    // Local
    case local
    /// macOS-only: reads songs from the user's Apple Music / iTunes library
    /// via `iTunesLibrary.framework`. No host / credentials — gated by the
    /// `com.apple.security.assets.music.read-only` sandbox entitlement and
    /// `NSAppleMusicUsageDescription` privacy prompt.
    case appleMusicLibrary

    /// Vendor-specific NAS integrations that are intentionally unavailable
    /// until their manufacturers publish supported public APIs. The existing
    /// connector scaffolding is not a product-ready implementation.
    public var isAwaitingPublicAPI: Bool {
        switch self {
        case .ugreen, .fnos: return true
        default: return false
        }
    }

    public var displayName: String {
        switch self {
        case .synology: return "Synology"
        case .qnap: return "QNAP"
        case .ugreen:
            return String(localized: "src.displayName.ugreen", bundle: Bundle.primuseKit)
        case .fnos:
            return String(localized: "src.displayName.fnos", bundle: Bundle.primuseKit)
        case .fnMusic:
            return String(localized: "src.displayName.fnMusic", bundle: Bundle.primuseKit)
        case .songloft: return "Songloft"
        case .audiobookshelf: return "Audiobookshelf"
        case .synologyAudioStation: return "Synology Audio Station"
        case .tingReader: return "Ting Reader"
        case .daoliyu:
            return String(localized: "src.displayName.daoliyu", bundle: Bundle.primuseKit)
        case .webdav: return "WebDAV"
        case .openList: return "OpenList"
        case .smb: return "SMB/CIFS"
        case .ftp: return "FTP"
        case .sftp: return "SFTP"
        case .nfs: return "NFS"
        case .upnp: return "UPnP/DLNA"
        case .jellyfin: return "Jellyfin"
        case .emby: return "Emby"
        case .plex: return "Plex"
        case .subsonic: return "Subsonic"
        case .navidrome: return "Navidrome"
        case .airsonic: return "Airsonic"
        case .gonic: return "gonic"
        case .zspace:
            return String(localized: "src.displayName.zspace", bundle: Bundle.primuseKit)
        case .s3: return "S3"
        case .baiduPan:
            return String(localized: "src.displayName.baiduPan", bundle: Bundle.primuseKit)
        case .aliyunDrive:
            return String(localized: "src.displayName.aliyunDrive", bundle: Bundle.primuseKit)
        case .googleDrive: return "Google Drive"
        case .oneDrive: return "OneDrive"
        case .dropbox: return "Dropbox"
        case .pcloud: return "pCloud"
        case .drime: return "Drime"
        case .infiniCloud: return "InfiniCLOUD"
        case .pan115:
            return String(localized: "src.displayName.pan115", bundle: Bundle.primuseKit)
        case .pan123:
            return String(localized: "src.displayName.pan123", bundle: Bundle.primuseKit)
        case .guangya:
            return String(localized: "src.displayName.guangya", bundle: Bundle.primuseKit)
        case .appleMusic: return "Apple Music"
        case .local:
            return PMString("src.displayName.local")
        case .appleMusicLibrary:
            return PMString("src.subtitle.appleMusicLibrary")
        }
    }

    public var iconName: String {
        switch self {
        case .synology: return "xserve"
        case .qnap: return "xserve"
        case .ugreen: return "xserve"
        case .fnos: return "xserve"
        case .fnMusic: return "music.note.list"
        case .songloft: return "music.note.house"
        case .audiobookshelf: return "books.vertical.fill"
        case .synologyAudioStation: return "music.note.house"
        case .tingReader: return "headphones"
        case .daoliyu: return "music.note.house"
        case .webdav: return "globe"
        case .openList: return "square.stack.3d.up"
        case .smb: return "network"
        case .ftp: return "arrow.up.arrow.down.circle"
        case .sftp: return "lock.shield"
        case .nfs: return "externaldrive.connected.to.line.below"
        case .upnp: return "dot.radiowaves.left.and.right"
        case .jellyfin: return "play.rectangle.on.rectangle"
        case .emby: return "play.rectangle.on.rectangle"
        case .plex: return "play.rectangle.on.rectangle"
        case .subsonic, .navidrome, .airsonic, .gonic, .zspace: return "server.rack"
        case .s3: return "cloud"
        case .baiduPan: return "cloud.fill"
        case .aliyunDrive: return "cloud.fill"
        case .googleDrive: return "cloud.fill"
        case .oneDrive: return "cloud.fill"
        case .dropbox: return "cloud.fill"
        case .drime, .infiniCloud: return "cloud.fill"
        case .pan115: return "cloud.fill"
        case .pan123: return "cloud.fill"
        case .guangya: return "cloud.fill"
        case .pcloud: return "cloud.fill"
        case .appleMusic: return "music.note"
        case .local:
            #if os(macOS)
            return "desktopcomputer"
            #elseif os(tvOS)
            return "appletv"
            #else
            return "iphone"
            #endif
        case .appleMusicLibrary: return "music.note.house"
        }
    }

    public var isMediaServer: Bool {
        self == .jellyfin || self == .emby || self == .plex
    }

    public var offersAPIKeyAuthentication: Bool {
        isMediaServer || self == .audiobookshelf || self == .navidrome || self == .subsonic
    }

    /// Subsonic / OpenSubsonic 协议族(通用 Subsonic + Navidrome/Airsonic/Gonic),
    /// 共用同一个 SubsonicSource connector。
    public var isSubsonicFamily: Bool {
        switch self {
        case .subsonic, .navidrome, .airsonic, .gonic, .zspace: return true
        default: return false
        }
    }

    /// 走可续扫的分页暂存目录（`ResumablePagedSongCatalogConnector`）。整页
    /// 校验通过就落进私有 SQLite 暂存区，中断后能从下一页接着走，不必把 7 万
    /// 首重新拉一遍。Audiobookshelf 按条目（书、播客节目）分页，见 `AudiobookshelfCatalogPaging`。
    public var usesPagedCatalogStaging: Bool {
        isSubsonicFamily || isMediaServer || self == .audiobookshelf || self == .songloft
    }

    /// 目录在分页途中变了时能不能接着走。这几类服务器的每一行都带稳定 id，
    /// 重复出现的行能认出来跳过，所以换到新修订继续读、结果只增改不删，比整轮
    /// 作废重来更可取 —— 公共大服务器几乎一直在入库，Navidrome 的文件监视也会
    /// 在走查中途推进 `lastScan`，严格快照永远走不完。删除仍然只认没漂移过的走查。
    public var toleratesPagedCatalogDrift: Bool {
        isMediaServer || isSubsonicFamily || self == .audiobookshelf || self == .songloft
    }

    /// How much one completed catalogue walk may conclude about rows it did
    /// not see. Jellyfin and Emby enumerate by stable item id and report a
    /// per-library total with every page, so a snapshot that passed first-page,
    /// per-page total and terminal-probe verification really is complete.
    /// Subsonic's verified paged walk and album-checked increments do the same.
    public var catalogDeletionAuthority: CatalogDeletionAuthority {
        if isSubsonicFamily { return SubsonicCatalogPagingPolicy.deletionAuthority }
        return .authoritative
    }

    /// 扫描删歌走 `ServerCatalogDeletionConfirmationPolicy` 证词模型的源：完整走查里少了的歌
    /// 可能先留着等后面的走查确认，所以来源卡片上让用户选「确认后移除 / 立即移除」。
    /// 别的服务器源一次完整走查就删，没有可选的。
    public var holdsServerDeletionsForConfirmation: Bool {
        usesPagedCatalogStaging
    }

    /// 服务端整库源：没有"用户选目录"这一步，靠 "/" 哨兵触发 connector
    /// 的全库 `scanSongs(from:)`。媒体服务器(Jellyfin/Emby/Plex)、Subsonic
    /// 系(Navidrome/Airsonic/Gonic)以及飞牛音乐。Apple Music Library 虽也
    /// 整库扫描, 但走 iTunesLibrary 而非 connector "/" 流程, 故不在此列。
    /// 资料库「文件夹」页能单独重扫其中一个文件夹：按目录列文件的源（NAS、文件协议、
    /// 网盘、本机文件夹）。曲库型服务器没有可列的目录，UPnP 的容器 id 不稳定。
    public var supportsFolderRescan: Bool {
        switch category {
        case .nas, .cloudDrive: return true
        case .protocol: return self != .upnp
        case .local: return self == .local
        case .mediaServer, .streaming: return false
        }
    }

    /// 服务端有专辑 / 艺人收藏可以和本机的「喜欢」对账（`LibraryFavorite`）。范围与歌曲
    /// 收藏回写一致（要能从歌曲路径认出服务端的歌曲 id）；Plex 只有 0–10 的评分，专辑上
    /// 没有布尔型收藏，不接。
    public var supportsServerCollectionFavorites: Bool {
        switch self {
        case .navidrome, .subsonic, .zspace, .jellyfin, .emby: return true
        default: return false
        }
    }

    public var isServerLibrary: Bool {
        isMediaServer || isSubsonicFamily || self == .fnMusic || self == .daoliyu || self == .songloft
            || self == .synologyAudioStation || self == .audiobookshelf || self == .tingReader
    }

    /// 条目路径是不是真实的目录。曲库型服务器的路径是按条目 id 合成的（`/songs/<id>`、
    /// `/items/<id>`），整个源都在同一层下；Audiobookshelf 与 Ting Reader 的路径以每本书为一层，
    /// 一本书一个「目录」，仍然算。UPnP / DLNA 的路径是服务端给的资源地址
    /// （`http://…/MediaItems/123.mp3`），整个服务器同一个「目录」，不算。
    public var itemPathsNameFolders: Bool {
        (!isServerLibrary || self == .audiobookshelf || self == .tingReader) && self != .upnp
    }

    /// 分书靠扫描索引里记下的目录认书的源:按文件 ID 寻址的网盘(路径是文件 ID)和
    /// UPnP / DLNA(路径是资源地址,目录是扫描时走过的容器)。两者的路径里都没有目录,
    /// 目录的上下级与名字只在扫描索引里(`SpokenWordFolderTopology`)。
    public var groupsBooksByScannedFolders: Bool {
        usesOpaqueDirectoryIdentifiers || self == .upnp
    }

    /// 源类型本身就决定了内容是哪种听法时在这里声明（有声书服务器里没有音乐）。
    /// nil 表示按文件、用户标签推断。
    public var declaredListeningContentKind: ListeningContentKind? {
        switch self {
        case .audiobookshelf, .tingReader: return .spokenWord
        default: return nil
        }
    }

    /// 按库组织的服务器：用户可以在源设置里按库选「音乐 / 有声 / 不同步」。
    /// Navidrome 的库是 0.58 起的多库(Subsonic 的音乐文件夹),见 `SubsonicLibraryScopePolicy`。
    public var organizesCatalogByServerLibrary: Bool {
        isMediaServer || self == .audiobookshelf || self == .tingReader || self == .navidrome
    }

    /// 连接入口沿用群晖的「QuickConnect / 直连地址」两种模式(`synologyConnectionMode`)。
    /// File Station 与 Audio Station 在同一台 DSM 上,地址、端口与 QuickConnect ID 一致。
    public var usesSynologyConnectionMode: Bool {
        self == .synology || self == .synologyAudioStation
    }

    /// Whether this source exposes a server/file-system operation that really
    /// removes the underlying audio. Read-only catalogue protocols must never
    /// be counted as removable duplicates.
    ///
    /// 音乐服务器里能删的：Jellyfin / Emby（`DELETE /Items/{id}`，账号要有删除媒体的权限）、
    /// Plex（`DELETE /library/metadata/{ratingKey}`，服务器要开「允许删除媒体」）、
    /// Audiobookshelf（`DELETE /api/items/{id}/file/{ino}`、单集 `DELETE /api/podcasts/{id}/episode/{id}?hard=1`，
    /// 账号要有删除权限）、飞牛音乐（1.1 起「文件夹」页的 `POST /folder-view/delete`，只有管理员能删，
    /// 见 `FnMusicAPIProtocol.trackDeletionPath`）。
    /// 没有删除接口的：Subsonic 协议族（含 Navidrome）、UPnP、群晖 Audio Station、倒立鱼、Songloft、
    /// 听书（Ting Reader）、光鸭开放平台、Apple Music。旧的 `.fnos` 占位类型没有连接器。
    public var supportsFileDeletion: Bool {
        switch self {
        case .upnp, .subsonic, .navidrome, .airsonic, .gonic, .zspace, .fnos, .daoliyu, .songloft,
             .synologyAudioStation, .tingReader, .guangya, .appleMusic, .appleMusicLibrary:
            return false
        default:
            return true
        }
    }

    /// 删除走音乐服务器自己的接口：服务器连同文件一起删，这台服务器上的所有用户和客户端都会失去
    /// 这首歌。这类删除在常规确认之后还要再确认一次（`ServerSongDeletionPolicy`）。
    public var deletesThroughMusicServer: Bool {
        supportsFileDeletion && category == .mediaServer
    }

    /// Whether scraped cover art and lyrics can be written beside the source
    /// audio file. Read-only catalogues such as DaoLiYu keep scraped assets in
    /// Primuse's local metadata cache instead.
    public var supportsSidecarWriting: Bool {
        switch self {
        case .local, .synology, .qnap, .webdav, .smb, .ftp, .sftp, .nfs, .s3,
             .oneDrive, .dropbox, .googleDrive, .baiduPan, .aliyunDrive,
             .pan115, .pan123, .drime, .infiniCloud, .pcloud:
            return true
        default:
            return false
        }
    }

    /// True for sources whose "scope" is the whole source itself, with no
    /// per-folder selection step. Drives the Sources UI to show "scan now"
    /// directly instead of a "connect & pick directories" flow.
    public var scansEntireLibrary: Bool {
        switch self {
        case .jellyfin, .emby, .plex, .subsonic, .navidrome, .airsonic, .gonic, .zspace, .fnMusic, .daoliyu, .songloft,
             .audiobookshelf, .synologyAudioStation, .tingReader: return true   // server-side library
        case .local, .appleMusicLibrary: return true // already scoped by basePath / library
        default: return false
        }
    }

    /// True for cloud sources whose new authorizations grant access to individual
    /// user-selected files through the provider's native picker (`drive.file`)
    /// instead of listing arbitrary folders inside Primuse. An existing source of
    /// this type may still hold a legacy full-drive authorization; see
    /// `MusicSource.usesGoogleDrivePickedFiles`.
    public var usesExternalFilePicker: Bool {
        self == .googleDrive
    }

    /// 新建后要不要接着进连接页。选目录的类型之外,Audio Station 也要:
    /// 两步验证只能在那一页输入验证码,顺带申请受信设备令牌;它不选目录,
    /// 登录确认后直接扫描整库。
    public var continuesToConnectionAfterCreation: Bool {
        continuesToDirectorySelectionAfterCreation || self == .synologyAudioStation
    }

    /// Sources that can hand off from creation to the existing connection and
    /// directory picker flow. Whole-library and local-library sources already
    /// have their scope, while Apple Music is configured in Settings.
    public var continuesToDirectorySelectionAfterCreation: Bool {
        switch self {
        case .synology, .qnap, .ugreen, .fnos,
             .webdav, .openList, .smb, .ftp, .sftp, .nfs, .upnp, .s3,
             .baiduPan, .aliyunDrive, .googleDrive, .oneDrive, .dropbox,
             .drime, .pan115, .pan123, .guangya, .pcloud, .infiniCloud:
            return true
        default:
            return false
        }
    }

    public var category: SourceCategory {
        switch self {
        case .synology, .qnap, .ugreen, .fnos: return .nas
        case .webdav, .openList, .smb, .ftp, .sftp, .nfs, .upnp, .s3: return .protocol
        case .jellyfin, .emby, .plex, .subsonic, .navidrome, .airsonic, .gonic, .zspace, .fnMusic, .daoliyu, .songloft,
             .audiobookshelf, .synologyAudioStation, .tingReader:
            return .mediaServer
        case .baiduPan, .aliyunDrive, .googleDrive, .oneDrive, .dropbox, .drime, .pan115, .pan123,
             .guangya, .pcloud, .infiniCloud: return .cloudDrive
        case .appleMusic: return .streaming
        case .local, .appleMusicLibrary: return .local
        }
    }

    public var defaultPort: Int {
        switch self {
        case .synology: return 5001
        case .qnap: return 8080
        case .ugreen: return 9999
        case .fnos: return 5666
        case .fnMusic: return 5666
        case .songloft: return 58091
        case .audiobookshelf: return 13378
        case .synologyAudioStation: return 5001
        case .tingReader: return 3000
        case .daoliyu: return 4000
        case .webdav, .infiniCloud: return 443
        case .openList: return OpenListAPIProtocol.defaultPort
        case .smb: return 445
        case .ftp: return 21
        case .sftp: return 22
        case .nfs: return 2049
        case .upnp: return 0
        case .jellyfin: return 8096
        case .emby: return 8096
        case .plex: return 32400
        case .subsonic: return 4040   // 原生 Subsonic 默认端口
        case .navidrome: return 4533
        case .airsonic: return 4040
        case .gonic: return 4747
        case .zspace: return 8025
        case .s3: return 443
        case .baiduPan: return 0
        case .aliyunDrive: return 0
        case .googleDrive: return 0
        case .oneDrive: return 0
        case .dropbox: return 0
        case .drime: return 0
        case .pan115: return 0
        case .pan123: return 0
        case .guangya: return 0
        case .pcloud: return 0
        case .appleMusic: return 0
        case .local: return 0
        case .appleMusicLibrary: return 0
        }
    }

    /// Returns the conventional port for the selected transport. WebDAV and
    /// S3 follow HTTP(S), while protocol-specific services keep their fixed
    /// default regardless of the SSL toggle shown by some UIs.
    ///
    /// Services that ship two published ports must list both: a form that left
    /// Emby on 8096 after the user turned SSL on was offering a port the server
    /// does not serve TLS on. Only vendor-documented pairs appear here — a type
    /// whose TLS story is "put a reverse proxy in front of it" (Subsonic family,
    /// Plex's single 32400) keeps one port for both transports on purpose.
    public func defaultPort(useSsl: Bool) -> Int {
        switch self {
        case .webdav, .s3:
            return useSsl ? 443 : 80
        case .openList:
            // 自己监听:明文 5244,配置里打开 HTTPS 时是 5245。反代后面的 443 由候选里的协议默认端口覆盖。
            return useSsl ? OpenListAPIProtocol.defaultTLSPort : OpenListAPIProtocol.defaultPort
        case .jellyfin, .emby:
            return useSsl ? 8920 : 8096
        case .synology, .synologyAudioStation:
            return useSsl ? 5001 : 5000
        case .qnap:
            return useSsl ? 443 : 8080
        case .ugreen:
            return useSsl ? 9443 : 9999
        case .fnos, .fnMusic:
            return useSsl ? 5667 : 5666
        default:
            return defaultPort
        }
    }

    public var defaultSSL: Bool {
        switch self {
        case .synology, .synologyAudioStation, .webdav, .s3, .baiduPan, .aliyunDrive, .googleDrive,
             .oneDrive, .dropbox, .drime, .pan115, .pan123, .guangya, .pcloud, .infiniCloud: return true
        default: return false
        }
    }

    public var requiresHost: Bool {
        switch self {
        case .local, .appleMusicLibrary, .upnp, .baiduPan, .aliyunDrive,
             .googleDrive, .oneDrive, .dropbox, .drime, .pan115, .pan123, .guangya, .pcloud,
             .appleMusic, .infiniCloud: return false
        default: return true
        }
    }

    /// Address-backed sources whose service can legitimately expose different
    /// LAN and Internet endpoints. Cloud accounts, discovery-only sources and
    /// unpublished vendor placeholders keep their existing single-entry flow.
    public var supportsAdaptiveConnections: Bool {
        switch self {
        case .synology, .qnap, .ugreen, .webdav, .openList, .smb, .ftp, .sftp, .nfs, .s3,
             .jellyfin, .emby, .plex, .subsonic, .navidrome, .airsonic, .gonic, .zspace,
             .fnMusic, .daoliyu, .songloft, .audiobookshelf, .synologyAudioStation, .tingReader:
            return true
        default:
            return false
        }
    }

    /// HTTP service prefixes may differ when the public route is exposed by a
    /// reverse proxy. Filesystem roots and shares remain source-wide because a
    /// song path must keep the same identity whichever route is active.
    public var supportsEndpointSpecificPath: Bool {
        switch self {
        case .synology, .qnap, .ugreen, .webdav, .openList, .jellyfin, .emby, .plex,
             .subsonic, .navidrome, .airsonic, .gonic, .zspace,
             .fnMusic, .daoliyu, .songloft, .audiobookshelf, .synologyAudioStation, .tingReader:
            return true
        default:
            return false
        }
    }

    /// 地址里的路径前缀是否决定读到哪些文件。只有 WebDAV 是：路径就是目录。
    /// 其余带路径前缀的源都走服务端接口，前缀只是 URL（反向代理）的一段，
    /// 歌曲与文件 ID 跟它无关，换前缀和换主机一样只是换了一条线路。
    public var endpointPathPrefixSelectsContent: Bool {
        self == .webdav
    }

    /// Connection URLs that may include a route-specific HTTP prefix. S3 is
    /// intentionally separate from `supportsEndpointSpecificPath`: its legacy
    /// `basePath` stores the bucket, while a reverse-proxy prefix belongs to
    /// the LAN/public endpoint itself.
    public var supportsEndpointPathPrefix: Bool {
        supportsEndpointSpecificPath || self == .s3
    }

    public var supportsVendorRemoteAccess: Bool {
        usesSynologyConnectionMode || self == .fnMusic
    }

    /// Whether the address a user types is reached over HTTP(S). These are the
    /// types where the transport is a free choice between two schemes, so the
    /// address bar can leave it out and let the app try the alternatives;
    /// SMB/FTP/SFTP/NFS have exactly one wire protocol and one port to try.
    public var usesHTTPTransport: Bool {
        switch self {
        case .synology, .qnap, .ugreen, .fnos, .webdav, .openList, .s3,
             .jellyfin, .emby, .plex,
             .subsonic, .navidrome, .airsonic, .gonic, .zspace,
             .fnMusic, .daoliyu, .songloft, .audiobookshelf, .synologyAudioStation, .tingReader:
            return true
        default:
            return false
        }
    }

    public var isCloudDrive: Bool {
        category == .cloudDrive
    }

    /// 条目路径的最后一段是不是用户认得的文件名。曲库型服务器按条目 id 合成路径(`/songs/<id>.flac`),
    /// ID 寻址的网盘存文件 id,UPnP 是服务端的资源编号,Apple Music 是曲目 id:这些都不能当歌名显示。
    public var itemPathsCarryFileNames: Bool {
        !isServerLibrary && !usesOpaqueDirectoryIdentifiers
            && self != .upnp && self != .appleMusic && self != .appleMusicLibrary
    }

    /// Providers whose directory selection value is an opaque item identifier
    /// rather than a user-facing path. UI must never render these values as a
    /// fallback label when the provider name is unavailable.
    public var usesOpaqueDirectoryIdentifiers: Bool {
        switch self {
        case .aliyunDrive, .googleDrive, .oneDrive, .drime, .pan115, .pan123, .guangya, .pcloud:
            return true
        default:
            return false
        }
    }

    /// 按段读文件时要得比文件还长，也只回到文件末尾为止的源：文件协议按偏移读，WebDAV 对整份应答也认。列表里的大小可能比
    /// 文件慢一步，读 .cue 这类要读全的小文件时靠多要一截。网盘的下载节点不行：阿里云对象存储遇到超出末尾的区间，直接回
    /// 200 和整个文件，读取器按「不认区间」报错。
    public var clipsReadsPastFileEnd: Bool {
        switch self {
        case .smb, .nfs, .sftp, .ftp, .webdav, .infiniCloud: return true
        default: return false
        }
    }

    public var supportsRangeStreaming: Bool {
        category == .cloudDrive
            || isMediaServer
            || self == .webdav
            || self == .openList
            || self == .synology
            || self == .qnap
            || self == .ugreen
            || self == .fnos
            || self == .fnMusic
            || self == .daoliyu
            || self == .songloft
            || self == .audiobookshelf
            || self == .tingReader
            // `method=stream` 回原文件字节。服务端若不认 Range(回 200),连接器
            // 改走整曲下载再切片,播放与离线都不会拿到错位的字节。
            || self == .synologyAudioStation
            || self == .s3
            || self == .smb
            || self == .sftp
            || self == .ftp
            || self == .nfs
            || isSubsonicFamily
    }

    /// File-oriented sources whose Range responses expose the original audio
    /// bytes. Server-library endpoints may support ranged playback while still
    /// returning a transcoded stream, so their catalogue metadata remains the
    /// authority instead of being overwritten by tags from that stream.
    public var supportsEmbeddedMetadataBackfill: Bool {
        supportsRangeStreaming && !isServerLibrary
    }

    /// 曲库接口不给编码、Range 读到的又是原文件字节的服务端源(Subsonic 一族用
    /// `format=raw`)。回填只为 M4A 这类容器读一次文件头认编码,目录里的其他信息
    /// 仍以服务端为准。
    public var readsContainerCodecFromFileHeader: Bool {
        isSubsonicFamily
    }

    /// 标签读取跑在 URLSession 的每主机连接池上: 同一台服务器可以真并发发多个
    /// Range 请求, 多开读取位只是多占几条 keep-alive 连接。
    ///
    /// 不含云盘 —— 同样是 HTTP, 但各家开放平台都按 QPS 限流, 多开读取位换来的
    /// 是 429 和退让。SMB/FTP/SFTP/NFS 见 `supportsParallelMetadataRangeReads`。
    public var usesPooledHTTPMetadataRangeReads: Bool {
        switch self {
        case .webdav, .infiniCloud, .synology, .qnap, .ugreen, .fnos, .s3: return true
        default: return false
        }
    }

    /// 标签读取能真正并行的源: HTTP 连接池型, 加上给标签读取开了专用会话/通道/连接
    /// 的 SMB、FTP、SFTP、NFS(各两三条, 不和播放共用)。补读按它放宽读取位。
    /// 云盘仍按 QPS 限流, 不在内。
    public var supportsParallelMetadataRangeReads: Bool {
        switch self {
        case .smb, .ftp, .sftp, .nfs: return true
        default: return usesPooledHTTPMetadataRangeReads
        }
    }

    public var requiresOAuth: Bool {
        isCloudDrive && self != .infiniCloud
    }

    public var requiresCredentials: Bool {
        switch self {
        case .local, .appleMusicLibrary, .upnp, .nfs, .baiduPan, .aliyunDrive,
             .googleDrive, .oneDrive, .dropbox, .drime, .pan115, .pan123, .guangya, .pcloud,
             .appleMusic: return false
        default: return true
        }
    }

    /// Protocols that allow connecting without a password:
    /// - SMB: guest / anonymous share access
    /// - WebDAV: server-side anonymous PROPFIND
    /// - FTP: standard "anonymous" login
    public var supportsAnonymous: Bool {
        switch self {
        case .smb, .webdav, .openList, .ftp: return true
        default: return false
        }
    }

    public var supports2FA: Bool {
        switch self {
        case .synology, .qnap, .ugreen, .fnos, .synologyAudioStation: return true
        default: return false
        }
    }

    public var subtitle: String {
        switch self {
        case .synology: return "DSM 6/7, OTP"
        case .synologyAudioStation:
            return String(localized: "src.subtitle.synologyAudioStation", bundle: Bundle.primuseKit)
        case .qnap: return "QTS/QuTS"
        case .ugreen, .fnos:
            return String(localized: "src.subtitle.awaitingPublicAPI", bundle: Bundle.primuseKit)
        case .fnMusic:
            return String(localized: "src.subtitle.fnMusic", bundle: Bundle.primuseKit)
        case .songloft: return "Songloft REST API"
        case .audiobookshelf:
            return String(localized: "src.subtitle.audiobookshelf", bundle: Bundle.primuseKit)
        case .tingReader:
            return String(localized: "src.subtitle.tingReader", bundle: Bundle.primuseKit)
        case .daoliyu:
            return String(localized: "src.subtitle.daoliyu", bundle: Bundle.primuseKit)
        case .webdav: return "HTTPS/HTTP"
        case .openList:
            return String(localized: "src.subtitle.openList", bundle: Bundle.primuseKit)
        case .smb: return "SMB2/3, CIFS"
        case .ftp: return "FTP/FTPS/FTPES"
        case .sftp: return PMString("src.subtitle.sftp")
        case .nfs: return "NFSv3/v4"
        case .upnp: return PMString("src.subtitle.upnp")
        case .jellyfin: return PMString("src.subtitle.jellyfin")
        case .emby: return PMString("src.subtitle.emby")
        case .plex: return PMString("src.subtitle.plex")
        case .subsonic: return "Subsonic / OpenSubsonic"
        case .navidrome: return "Navidrome"
        case .airsonic: return "Airsonic / Airsonic-Advanced"
        case .gonic: return "gonic"
        case .zspace: return "Subsonic"
        case .s3: return "AWS S3 / MinIO / R2"
        case .baiduPan:
            return String(localized: "src.subtitle.baiduPan", bundle: Bundle.primuseKit)
        case .aliyunDrive:
            return String(localized: "src.subtitle.aliyunDrive", bundle: Bundle.primuseKit)
        case .googleDrive: return "Google OAuth"
        case .oneDrive: return "Microsoft Graph"
        case .dropbox: return "Dropbox API v2"
        case .pcloud: return "pCloud API"
        case .drime: return "Drime API"
        case .infiniCloud: return "InfiniCLOUD REST API"
        case .pan115:
            return String(localized: "src.subtitle.pan115", bundle: Bundle.primuseKit)
        case .pan123:
            return String(localized: "src.subtitle.pan123", bundle: Bundle.primuseKit)
        case .guangya:
            return String(localized: "src.subtitle.guangya", bundle: Bundle.primuseKit)
        case .appleMusic: return PMString("src.subtitle.appleMusic")
        case .local:
            #if os(macOS)
            return PMString("src.subtitle.local.mac")
            #elseif os(tvOS)
            return PMString("src.subtitle.local.tv")
            #else
            return PMString("src.subtitle.local")
            #endif
        case .appleMusicLibrary:
            return PMString("src.subtitle.appleMusicLibrary")
        }
    }

    /// Types that the "add source" catalogue never offers. `isAwaitingPublicAPI`
    /// entries can only be rendered disabled, so listing them is a dead row the
    /// user cannot act on. They stay in `allCases` on purpose: existing records,
    /// cloud-sync fingerprints and connector routing must keep decoding them.
    public var isHiddenFromSourceCatalog: Bool {
        isAwaitingPublicAPI
    }

    /// The types an "add source" picker may present.
    public static var catalogCases: [MusicSourceType] {
        allCases.filter { !$0.isHiddenFromSourceCatalog }
    }

    /// Categories left without a selectable type are dropped so no picker shows
    /// a section header with nothing under it.
    public static var groupedByCategory: [(SourceCategory, [MusicSourceType])] {
        SourceCategory.allCases.compactMap { cat in
            let types = MusicSourceType.catalogCases.filter { $0.category == cat }
            return types.isEmpty ? nil : (cat, types)
        }
    }
}
