import Foundation
import GRDB
import Network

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
    /// 首重新拉一遍。
    public var usesPagedCatalogStaging: Bool {
        isSubsonicFamily || isMediaServer
    }

    /// 目录在分页途中变了时能不能接着走。这两类服务器的每一行都带稳定 id，
    /// 重复出现的行能认出来跳过，所以换到新修订继续读、结果只增改不删，比整轮
    /// 作废重来更可取 —— 公共大服务器几乎一直在入库，Navidrome 的文件监视也会
    /// 在走查中途推进 `lastScan`，严格快照永远走不完。删除仍然只认没漂移过的走查。
    public var toleratesPagedCatalogDrift: Bool {
        isMediaServer || isSubsonicFamily
    }

    /// How much one completed catalogue walk may conclude about rows it did
    /// not see. Jellyfin and Emby enumerate by stable item id and report a
    /// per-library total with every page, so a snapshot that passed first-page,
    /// per-page total and terminal-probe verification really is complete.
    /// Subsonic's `search3` cannot express that, so it stays evidence.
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
             .webdav, .smb, .ftp, .sftp, .nfs, .upnp, .s3,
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
        case .webdav, .smb, .ftp, .sftp, .nfs, .upnp, .s3: return .protocol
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
        case .synology, .qnap, .ugreen, .webdav, .smb, .ftp, .sftp, .nfs, .s3,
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
        case .synology, .qnap, .ugreen, .webdav, .jellyfin, .emby, .plex,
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
        case .synology, .qnap, .ugreen, .fnos, .webdav, .s3,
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

    public var supportsRangeStreaming: Bool {
        category == .cloudDrive
            || isMediaServer
            || self == .webdav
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
        case .smb, .webdav, .ftp: return true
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

/// Decides whether a persisted cloud-sync cursor is still safe to reuse after
/// the app's supported source types change. An older build can consume a
/// CloudKit change for a source type it cannot decode; without a cursor reset,
/// upgrading that device never delivers the skipped record again.
public enum CloudSourceTypeCompatibilityPolicy {
    public enum PersistedStateAction: Equatable, Sendable {
        case preserve
        case resetAndRefetch
    }

    public static var currentFingerprint: String {
        fingerprint(for: MusicSourceType.allCases.map(\.rawValue))
    }

    public static func fingerprint(for rawValues: [String]) -> String {
        Array(Set(rawValues)).sorted().joined(separator: "\u{1F}")
    }

    /// 只有「现在认识、上次不认识」的类型才可能被旧版本跳过，才需要丢游标重拉；
    /// 只是少了类型（上次的集合包含现在的）时游标照旧可用。没有记录过指纹的
    /// 旧版本无从判断，仍然重拉一次。
    public static func action(
        storedFingerprint: String?,
        currentFingerprint: String = currentFingerprint
    ) -> PersistedStateAction {
        guard let storedFingerprint else { return .resetAndRefetch }
        guard storedFingerprint != currentFingerprint else { return .preserve }
        let stored = Set(storedFingerprint.split(separator: "\u{1F}").map(String.init))
        let current = Set(currentFingerprint.split(separator: "\u{1F}").map(String.init))
        return current.isSubset(of: stored) ? .preserve : .resetAndRefetch
    }
}

/// The source-audio part of a destructive song deletion. Sidecar cleanup is
/// deliberately not represented as a failure here: once the audio is gone (or
/// was already absent), keeping an unplayable library row would be worse than
/// reporting a best-effort sidecar warning.
public enum SourceAudioDeletionStatus: Equatable, Sendable {
    case deleted
    case alreadyMissing
    case failed
}

/// Pure policy shared by row, Now Playing, macOS and duplicate-cleanup entry
/// points. Keeping the decision here makes it impossible for a view to treat a
/// transport error as a successful library deletion.
public enum SourceFileDeletionPolicy {
    public struct FileKey: Hashable, Sendable {
        public let sourceID: String
        public let path: String

        public init(_ song: Song) {
            sourceID = song.sourceID
            path = song.filePath
        }
    }

    public enum WholeFileWarning: Equatable {
        case file(named: String)
        case selectionIncludesSegments
    }

    public static func wholeFileWarning(for songs: [Song]) -> WholeFileWarning? {
        guard let segment = songs.first(where: isFileSegment) else { return nil }
        if songs.allSatisfy({ $0.sourceID == segment.sourceID && $0.filePath == segment.filePath }) {
            return .file(named: (segment.filePath as NSString).lastPathComponent)
        }
        return .selectionIncludesSegments
    }

    public static func isFileSegment(_ song: Song) -> Bool {
        song.cueSheetPath != nil || song.cueStartTime != nil
    }

    public static func affectedSongs(deleting selected: [Song], in catalogue: [Song]) -> [Song] {
        let sharedFiles = Set(selected.lazy.filter(isFileSegment).map(FileKey.init))
        guard !sharedFiles.isEmpty else { return selected }
        var seen = Set(selected.map(\.id))
        var songs = selected
        for song in catalogue where sharedFiles.contains(FileKey(song)) && seen.insert(song.id).inserted {
            songs.append(song)
        }
        return songs
    }

    public static func shouldShowDeleteAction(for sourceType: MusicSourceType?) -> Bool {
        sourceType?.supportsFileDeletion == true
    }

    public static func duplicateCleanupRemovesSourceFile(for sourceType: MusicSourceType) -> Bool {
        sourceType.supportsFileDeletion
    }

    /// 这一首能不能删源文件：源类型能删，而且这一首背后确有一个能单独删的文件。
    /// 只在服务端歌单里出现的歌（`CollectionOnlySongStore`，比如飞牛音乐扩展塞进歌单的在线歌曲）
    /// 背后没有文件；音乐服务器里的 CUE 分轨，服务端删的是整轨原文件还是这一轨没有证据。
    /// 这两种都只能「仅从本设备移除」。
    public static func canDeleteSourceFile(
        of song: Song,
        sourceType: MusicSourceType?,
        isCollectionOnly: Bool
    ) -> Bool {
        guard let sourceType, sourceType.supportsFileDeletion, !isCollectionOnly else { return false }
        if sourceType.deletesThroughMusicServer, isFileSegment(song) {
            return false
        }
        return true
    }

    /// 界面用：仅歌单的歌从共享登记表里查。
    @MainActor
    public static func shouldShowDeleteAction(for song: Song, sourceType: MusicSourceType?) -> Bool {
        canDeleteSourceFile(
            of: song,
            sourceType: sourceType,
            isCollectionOnly: CollectionOnlySongStore.shared.songIDs.contains(song.id)
        )
    }

    public static func shouldRemoveLibraryRecord(
        after audioStatus: SourceAudioDeletionStatus,
        sidecarWarningCount: Int = 0
    ) -> Bool {
        switch audioStatus {
        case .deleted, .alreadyMissing:
            return true
        case .failed:
            return false
        }
    }
}

/// 从音乐服务器删歌（`MusicSourceType.deletesThroughMusicServer`）要在常规确认之后再确认一次：
/// 服务器连同文件一起删，这台服务器上的所有用户和客户端都会失去这些歌。
public enum ServerSongDeletionPolicy {
    /// 要删的歌里走音乐服务器删除的那些来源，按第一次出现的顺序；空表示不用第二次确认。
    public static func serverSources(deleting songs: [Song], sources: [MusicSource]) -> [MusicSource] {
        let sourceByID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        var result: [MusicSource] = []
        for song in songs where seen.insert(song.sourceID).inserted {
            if let source = sourceByID[song.sourceID], source.type.deletesThroughMusicServer {
                result.append(source)
            }
        }
        return result
    }
}

/// 同一个文件经两个来源进了资料库：群晖 File Station 和用同一个目录建库的 Navidrome、SMB 和 WebDAV
/// 挂着同一个共享、飞牛音乐和同一台 NAS 的 SMB …… 两行看着是重复，其实是一个文件，删哪一份另一份都跟着没了。
///
/// 只能按两边都拿得到的东西判断。服务器来源的歌在资料库里只有合成路径（服务器上的真实路径不入库），
/// 所以服务器那一边只能靠大小和时长；两边都是按真实路径寻址的来源时再比文件名。判不准时宁可当成同一个文件：
/// 代价只是这一份不在「重复歌曲」里删（还能只在本设备隐藏），反过来错了就是把唯一的文件删掉。
///
/// 1. 来自两个不同的来源（同一个来源里的两行是两个文件）。
/// 2. 存储可能是同一处：任一边是 Apple Music 时不是；网盘只和同一种网盘可能是。
/// 3. 两边都报了文件大小时必须一字节不差；有一边没报就不拿大小排除。
/// 4. 两边都有时长时相差不超过 2 秒。
/// 5. 两边都按真实路径寻址时（本机、NAS 文件协议、按路径的网盘），文件名必须一样（不分大小写）。
/// 6. 大小有一边不知道、文件名又比不了时，至少一边是音乐服务器才当可能同一个文件。
///
/// 误判成同一个文件：两台 NAS 上一字节不差、同名的备份；同一个文件同名拷进同一种网盘的另一个账号。
/// 漏判：服务器报的不是原文件大小（库里还是旧版本、标签刚写回还没重扫），服务器之外的两份文件名不同却是硬链接。
/// 漏判时会当成真正的重复，所以从服务器删仍要二次确认，默认保留的也总是音质最好的那份。
public enum DuplicateSameFilePolicy {
    public static let durationTolerance: TimeInterval = 2

    public static func mayBeSameFile(
        _ lhs: Song, sourceType lhsType: MusicSourceType,
        _ rhs: Song, sourceType rhsType: MusicSourceType
    ) -> Bool {
        guard lhs.sourceID != rhs.sourceID,
              storageMayOverlap(lhsType, rhsType) else { return false }
        let sizesKnown = lhs.fileSize > 0 && rhs.fileSize > 0
        if sizesKnown, lhs.fileSize != rhs.fileSize { return false }
        if lhs.duration > 0, rhs.duration > 0,
           abs(lhs.duration - rhs.duration) > durationTolerance {
            return false
        }
        if let lhsName = fileName(of: lhs, sourceType: lhsType),
           let rhsName = fileName(of: rhs, sourceType: rhsType) {
            return lhsName == rhsName
        }
        return sizesKnown || lhsType.category == .mediaServer || rhsType.category == .mediaServer
    }

    /// 一组里和别的来源的某一份可能是同一个文件的副本：歌曲 id → 同一个文件的其它副本 id。
    /// 关系按传递合并（A≈B、B≈C 时三份算同一个文件）。
    public static func sameFileCopies(
        in songs: [Song],
        sourceTypesByID: [String: MusicSourceType]
    ) -> [String: Set<String>] {
        guard songs.count > 1 else { return [:] }
        var parent = Array(songs.indices)
        func root(_ index: Int) -> Int {
            var current = index
            while parent[current] != current { current = parent[current] }
            return current
        }
        for lhs in songs.indices {
            guard let lhsType = sourceTypesByID[songs[lhs].sourceID] else { continue }
            for rhs in songs.indices where rhs > lhs {
                guard let rhsType = sourceTypesByID[songs[rhs].sourceID],
                      mayBeSameFile(songs[lhs], sourceType: lhsType, songs[rhs], sourceType: rhsType)
                else { continue }
                let lhsRoot = root(lhs)
                let rhsRoot = root(rhs)
                if lhsRoot != rhsRoot { parent[rhsRoot] = lhsRoot }
            }
        }
        var members: [Int: Set<String>] = [:]
        for index in songs.indices {
            members[root(index), default: []].insert(songs[index].id)
        }
        var result: [String: Set<String>] = [:]
        for index in songs.indices {
            guard let cluster = members[root(index)], cluster.count > 1 else { continue }
            result[songs[index].id] = cluster.subtracting([songs[index].id])
        }
        return result
    }

    static func storageMayOverlap(_ lhs: MusicSourceType, _ rhs: MusicSourceType) -> Bool {
        let catalogueOnly: Set<MusicSourceType> = [.appleMusic, .appleMusicLibrary]
        if catalogueOnly.contains(lhs) || catalogueOnly.contains(rhs) { return false }
        if lhs.category == .cloudDrive || rhs.category == .cloudDrive { return lhs == rhs }
        return true
    }

    /// 按真实路径寻址的来源才有可比的文件名；服务器来源、UPnP 资源地址和按文件 ID 寻址的网盘没有。
    static func fileName(of song: Song, sourceType: MusicSourceType) -> String? {
        switch sourceType.category {
        case .nas, .protocol:
            guard sourceType != .upnp else { return nil }
        case .local:
            guard sourceType == .local else { return nil }
        case .cloudDrive:
            guard !sourceType.usesOpaqueDirectoryIdentifiers else { return nil }
        default:
            return nil
        }
        let raw = (song.filePath as NSString).lastPathComponent
        let decoded = raw.removingPercentEncoding ?? raw
        let name = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased()
        return name.isEmpty ? nil : name
    }
}

/// 「重复歌曲」里哪些副本能删。界面挑保留与删除、清理服务做最后一道关，都按这一份判断。
///
/// - 一份副本自己能删：来源能删、背后有单独的文件（`SourceFileDeletionPolicy.canDeleteSourceFile`），
///   而且不是 CUE 分轨 —— 不论哪种来源，删的都是整轨原文件，同一张盘的其它曲目会一起没掉。
/// - 在一组里还要不和别的来源的副本是同一个文件（`DuplicateSameFilePolicy`）：那种不是重复，
///   只给「仅在本设备隐藏这一份」。
public struct DuplicateCleanupDeletionScope: Hashable, Sendable {
    public enum IndividualAction: Equatable, Sendable {
        case deleteSourceFile
        case removeFromDevice
        case keep
    }

    public let sourceTypesByID: [String: MusicSourceType]
    // crash-pattern: allow song-id-collection-property playlist-only song IDs scoped to duplicate groups under inspection
    public let collectionOnlySongIDs: Set<String>

    public init(sources: [MusicSource], collectionOnlySongIDs: Set<String> = []) {
        var types: [String: MusicSourceType] = [:]
        for source in sources where types[source.id] == nil {
            types[source.id] = source.type
        }
        self.sourceTypesByID = types
        self.collectionOnlySongIDs = collectionOnlySongIDs
    }

    /// 能删文件的来源，Mac 上算「可腾出空间」用。
    public var fileDeletingSourceIDs: Set<String> {
        Set(sourceTypesByID.lazy.filter { $0.value.supportsFileDeletion }.map(\.key))
    }

    /// 这一份副本本身删不删得了，不看同组的其它副本。
    public func canDeleteCopy(_ song: Song) -> Bool {
        guard !SourceFileDeletionPolicy.isFileSegment(song) else { return false }
        return SourceFileDeletionPolicy.canDeleteSourceFile(
            of: song,
            sourceType: sourceTypesByID[song.sourceID],
            isCollectionOnly: collectionOnlySongIDs.contains(song.id)
        )
    }

    /// 同组里可能和别的来源的某一份是同一个文件的副本：歌曲 id → 同一个文件的其它副本 id。
    public func sameFileCopies(in songs: [Song]) -> [String: Set<String>] {
        DuplicateSameFilePolicy.sameFileCopies(in: songs, sourceTypesByID: sourceTypesByID)
    }

    /// 一组重复里可删可留的副本，顺序照传入的。不在里面的只保留。
    public func writableSongs(in songs: [Song]) -> [Song] {
        let shared = sameFileCopies(in: songs)
        return songs.filter { canDeleteCopy($0) && shared[$0.id] == nil }
    }

    /// Manual choices may replace the recommended copy. Automatic cleanup
    /// still retains a writable copy, even alongside read-only catalogues.
    public func individualAction(for song: Song, in songs: [Song]) -> IndividualAction {
        guard songs.contains(where: { $0.id == song.id }),
              songs.contains(where: { $0.id != song.id }) else { return .keep }
        if SourceFileDeletionPolicy.isFileSegment(song) { return .removeFromDevice }
        guard !songs.contains(where: {
                  $0.id != song.id && $0.sourceID == song.sourceID && $0.filePath == song.filePath
              }) else { return .keep }
        return writableSongs(in: songs).contains(where: { $0.id == song.id })
            ? .deleteSourceFile : .removeFromDevice
    }
}

/// A failed batch can contain both successful and failed deletions. Confirm
/// each item before updating its library row, regardless of the aggregate error.
public enum SourceBatchDeletionFailurePolicy {
    public static func shouldRetryIndividually(
        batchCount: Int,
        aggregateErrorIndicatesMissing: Bool
    ) -> Bool {
        batchCount > 1
    }
}

// MARK: - Auth Types

public enum SourceAuthType: String, Codable, Sendable {
    case password
    case sshKey
    case apiKey
    case cookie
    case oauth
    case none
}

public enum FTPEncryption: String, Codable, Sendable, CaseIterable {
    case none
    case implicitTLS
    case explicitTLS

    public var displayName: String {
        switch self {
        case .none: return PMString("ftp.encryption.none")
        case .implicitTLS: return PMString("ftp.encryption.implicitTLS")
        case .explicitTLS: return PMString("ftp.encryption.explicitTLS")
        }
    }
}

/// FTP 的数据连接怎么建立。
public enum FTPDataConnectionMode: String, Codable, Sendable, CaseIterable {
    /// 先试 EPSV,服务器不支持再用 PASV;PASV 报出的是内网地址时改连用户填的服务器地址。
    case automatic
    /// PASV:连服务器在回复里报出的地址(报的是内网地址而用户填的不是时,改连用户填的地址)。
    case passive
    /// EPSV:回复里只有端口,连的是用户填的服务器地址。
    case extendedPassive
    /// PORT / EPRT:本机开端口,服务器连进来。只在与服务器同一网络时连得上,蜂窝网络和
    /// 大多数路由器后面收不到服务器发起的连接。
    case active

    public var displayName: String {
        switch self {
        case .automatic: return PMString("ftp.data_connection.automatic")
        case .passive: return PMString("ftp.data_connection.passive")
        case .extendedPassive: return PMString("ftp.data_connection.extendedPassive")
        case .active: return PMString("ftp.data_connection.active")
        }
    }
}

public enum NFSVersion: String, Codable, Sendable, CaseIterable {
    case auto
    case v3
    case v4

    public var displayName: String {
        switch self {
        case .auto: return PMString("nfs.version.auto")
        case .v3: return "NFSv3"
        case .v4: return "NFSv4"
        }
    }

    /// Ordered protocol attempts used by the connector. Auto deliberately
    /// prefers v3 for broad NAS compatibility, then falls back to v4.
    public var connectionAttemptOrder: [NFSVersion] {
        switch self {
        case .auto: return [.v3, .v4]
        case .v3: return [.v3]
        case .v4: return [.v4]
        }
    }

    /// Whether a v3-only client can make this mode's first connection attempt.
    /// Auto qualifies because it deliberately starts with v3, but the caller
    /// must not claim that it can perform Auto's v4 fallback.
    public var canStartWithV3OnlyBackend: Bool {
        connectionAttemptOrder.first == .v3
    }

    /// Returns the other protocol only for Auto. This also covers a connector
    /// that is already on v4 and later encounters a path or protocol error.
    public func fallbackVersion(after attemptedVersion: NFSVersion) -> NFSVersion? {
        guard self == .auto else { return nil }

        switch attemptedVersion {
        case .v3: return .v4
        case .v4: return .v3
        case .auto: return nil
        }
    }

    /// Commits a fallback protocol only after its operation has succeeded.
    /// A failed candidate leaves the currently active protocol unchanged so a
    /// retry starts from the same deterministic state.
    public func versionAfterFallback(to candidateVersion: NFSVersion, succeeded: Bool) -> NFSVersion {
        succeeded ? candidateVersion : self
    }
}

// MARK: - Adaptive connection routes

/// Synology QuickConnect and Feiniu FN Connect are remote discovery/relay
/// methods, not ordinary URLs. Only one remote method is active at a time, but
/// both the direct endpoint and vendor identifier remain persisted.
public enum SourceRemoteAccessMode: String, Codable, Sendable, CaseIterable {
    case direct
    case vendor
}

/// A complete address entry. Port and transport belong to the endpoint rather
/// than the source so a LAN service port and a public reverse-proxy port never
/// overwrite each other. `pathPrefix` is used only by HTTP-style source types.
public struct SourceConnectionEndpoint: Codable, Hashable, Sendable {
    public var host: String
    public var port: Int
    public var useSsl: Bool
    public var pathPrefix: String?

    public init(host: String, port: Int, useSsl: Bool, pathPrefix: String? = nil) {
        self.host = host
        self.port = port
        self.useSsl = useSsl
        self.pathPrefix = pathPrefix
    }

    /// Canonicalizes a full URL or `host:port` entry into the fields consumed
    /// by every connector. A URL's explicit scheme, port and path win over the
    /// adjacent form controls; this keeps reverse-proxy URLs working in older
    /// resolvers that only understand a host plus a separate base path.
    public var normalized: SourceConnectionEndpoint {
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.isEmpty == false else { return self }

        // A bare IPv6 literal must never reach URLComponents: `http://fd7a::1`
        // parses the tail of the address as a port, leaving a host of `fd7a`.
        // Both the bare and the bracketed form are canonicalized to the literal
        // sockets want; URL builders re-add brackets via `NetworkHostAuthority`.
        if address.contains("://") == false,
           NetworkHostAuthority.addressFamily(of: address) == .ipv6 || address.hasPrefix("[") {
            let split = NetworkHostAuthority.splitHostAndPort(address)
            if NetworkHostAuthority.addressFamily(of: split.host) == .ipv6 {
                return SourceConnectionEndpoint(
                    host: NetworkHostAuthority.canonicalHost(split.host),
                    port: split.port ?? port,
                    useSsl: useSsl,
                    pathPrefix: Self.normalizedPath(pathPrefix)
                )
            }
        }

        let components: URLComponents? = {
            if address.contains("://") {
                return URLComponents(string: address)
            }
            return URLComponents(string: "http://\(address)")
        }()
        guard let rawParsedHost = components?.host, rawParsedHost.isEmpty == false else {
            var copy = self
            copy.host = NetworkHostAuthority.canonicalHost(address)
            copy.pathPrefix = Self.normalizedPath(pathPrefix)
            return copy
        }
        // Foundation is not consistent about whether a parsed IPv6 host keeps
        // its brackets, so store the canonical literal either way.
        let parsedHost = NetworkHostAuthority.canonicalHost(rawParsedHost)
        guard parsedHost.isEmpty == false else {
            var copy = self
            copy.host = NetworkHostAuthority.canonicalHost(address)
            copy.pathPrefix = Self.normalizedPath(pathPrefix)
            return copy
        }

        let explicitScheme = address.contains("://")
            ? components?.scheme?.lowercased()
            : nil
        let normalizedSSL: Bool
        switch explicitScheme {
        case "https", "wss", "ftps": normalizedSSL = true
        case "http", "ws", "ftp": normalizedSSL = false
        default: normalizedSSL = useSsl
        }

        let urlPath = Self.normalizedPath(components?.percentEncodedPath.removingPercentEncoding)
        // 粘贴进来的反代地址(`https://proxy.example.com/https://nav:4533`)里,
        // 端口属于外层代理,而端口框里预填的是源类型的默认端口(Navidrome 的
        // 4533 之类),一定是错的。地址自己没写端口就按 scheme 取 443/80。
        let proxyPort = ProxyPrefixedBasePathPolicy.embeddedURLProxyPort(
            for: ProxyPrefixedBasePathPolicy.splitAddress(address)
        )
        return SourceConnectionEndpoint(
            host: parsedHost,
            port: components?.port ?? proxyPort ?? port,
            useSsl: normalizedSSL,
            pathPrefix: urlPath ?? Self.normalizedPath(pathPrefix)
        )
    }

    public var isUsable: Bool {
        let endpoint = normalized
        return endpoint.host.isEmpty == false && (1...65_535).contains(endpoint.port)
    }

    /// The host in the form a URL needs: IPv6 literals bracketed. Connectors
    /// that hand the host to a socket keep using `normalized.host`.
    public var urlHost: String {
        NetworkHostAuthority.urlHost(normalized.host)
    }

    /// A compact, credential-free label suitable for source cards. Keeping the
    /// formatting on the endpoint prevents LAN and public addresses from being
    /// flattened into one ambiguous, heavily-truncated summary string.
    public var displayDescription: String {
        let endpoint = normalized
        let hostPart = endpoint.urlHost
        let path = endpoint.pathPrefix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedPath = path.isEmpty || path == "/"
            ? ""
            : (path.hasPrefix("/") ? path : "/\(path)")
        return "\(hostPart):\(endpoint.port)\(normalizedPath)"
    }

    private static func normalizedPath(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.isEmpty == false,
              trimmed != "/" else {
            return nil
        }
        return trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
    }
}

/// Rebuilds a source-owned absolute resource URL on the endpoint selected at
/// request time. Catalogues often persist artwork URLs containing the LAN host;
/// carrying only the service-relative suffix across routes prevents those URLs
/// from becoming stale after Wi-Fi changes.
public enum SourceConnectionURLRewriter {
    public static func rebasedURL(
        for reference: URL,
        onto baseURL: URL,
        pathMarkers: [String],
        removingQueryItemsNamed namesToRemove: Set<String> = [],
        addingQueryItems: [URLQueryItem] = []
    ) -> URL? {
        guard let referenceScheme = reference.scheme?.lowercased(),
              referenceScheme == "http" || referenceScheme == "https",
              let baseScheme = baseURL.scheme?.lowercased(),
              baseScheme == "http" || baseScheme == "https",
              let referenceComponents = URLComponents(
                url: reference,
                resolvingAgainstBaseURL: false
              ),
              var destination = URLComponents(
                url: baseURL,
                resolvingAgainstBaseURL: false
              ) else {
            return nil
        }

        let sourcePath = referenceComponents.percentEncodedPath
        guard let suffix = pathMarkers.lazy.compactMap({ rawMarker -> String? in
            let marker = rawMarker.hasPrefix("/") ? rawMarker : "/\(rawMarker)"
            guard let range = sourcePath.range(
                of: marker,
                options: [.caseInsensitive]
            ) else {
                return nil
            }
            return String(sourcePath[range.lowerBound...])
        }).first else {
            return nil
        }

        var prefix = destination.percentEncodedPath
        while prefix.count > 1, prefix.hasSuffix("/") {
            prefix.removeLast()
        }
        if prefix == "/" { prefix = "" }
        destination.percentEncodedPath = prefix + suffix

        let replacedNames = Set(
            namesToRemove.map { $0.lowercased() }
                + addingQueryItems.map { $0.name.lowercased() }
        )
        var queryItems = (referenceComponents.queryItems ?? []).filter {
            !replacedNames.contains($0.name.lowercased())
        }
        queryItems.append(contentsOf: addingQueryItems)
        destination.queryItems = queryItems.isEmpty ? nil : queryItems
        destination.fragment = nil
        return destination.url
    }
}

public struct SourceConnectionAlternative: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public var endpoint: SourceConnectionEndpoint

    public init(id: UUID = UUID(), endpoint: SourceConnectionEndpoint) {
        self.id = id
        self.endpoint = endpoint
    }
}

/// Keep the original address slots readable by older clients. Every further
/// direct endpoint has its own identity, including endpoints on the same network.
public struct SourceConnectionConfiguration: Codable, Hashable, Sendable {
    public var localEndpoint: SourceConnectionEndpoint?
    public var publicEndpoint: SourceConnectionEndpoint?
    public var remoteAccessMode: SourceRemoteAccessMode
    public var vendorIdentifier: String?
    public var additionalEndpoints: [SourceConnectionAlternative]
    /// 存盘的手动线路;读写都经 `selectedRoute`(`MusicSource+PalveniConnect.swift`),Palveni Connect 记成自动。
    var persistedSelectedRoute: SourceConnectionCandidateKind?
    public private(set) var legacyRouteRestriction: LegacyRouteRestriction?

    public var effectiveSelectedRoute: SourceConnectionCandidateKind? {
        if let selectedRoute { return selectedRoute }
        switch legacyRouteRestriction {
        case .localOnly: return .localAddress
        case .remoteOnly: return remoteAccessMode == .vendor ? .vendorRemote : .publicAddress
        case nil: return nil
        }
    }

    public enum LegacyRouteRestriction: String, Codable, Sendable {
        case localOnly
        case remoteOnly
    }

    public init(
        localEndpoint: SourceConnectionEndpoint? = nil,
        publicEndpoint: SourceConnectionEndpoint? = nil,
        remoteAccessMode: SourceRemoteAccessMode = .direct,
        vendorIdentifier: String? = nil,
        additionalEndpoints: [SourceConnectionAlternative] = [],
        selectedRoute: SourceConnectionCandidateKind? = nil
    ) {
        self.localEndpoint = localEndpoint
        self.publicEndpoint = publicEndpoint
        self.remoteAccessMode = remoteAccessMode
        self.vendorIdentifier = vendorIdentifier
        self.additionalEndpoints = additionalEndpoints
        self.persistedSelectedRoute = selectedRoute?.persistableRoute
        self.legacyRouteRestriction = nil
    }

    private enum CodingKeys: String, CodingKey {
        case localEndpoint, publicEndpoint, remoteAccessMode, vendorIdentifier
        case preference, additionalEndpoints, selectedRoute
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        localEndpoint = try c.decodeIfPresent(SourceConnectionEndpoint.self, forKey: .localEndpoint)
        publicEndpoint = try c.decodeIfPresent(SourceConnectionEndpoint.self, forKey: .publicEndpoint)
        remoteAccessMode = try c.decodeIfPresent(
            SourceRemoteAccessMode.self,
            forKey: .remoteAccessMode
        ) ?? .direct
        vendorIdentifier = try c.decodeIfPresent(String.self, forKey: .vendorIdentifier)
        additionalEndpoints = try c.decodeIfPresent([SourceConnectionAlternative].self, forKey: .additionalEndpoints) ?? []
        persistedSelectedRoute = try c.decodeIfPresent(SourceConnectionCandidateKind.self, forKey: .selectedRoute)?.persistableRoute
        // Decoded as a raw String rather than an enum so an unrecognized value
        // means "no restriction" instead of failing the whole decode.
        switch try c.decodeIfPresent(String.self, forKey: .preference) {
        case "localOnly": legacyRouteRestriction = .localOnly
        case "remoteOnly": legacyRouteRestriction = .remoteOnly
        default: legacyRouteRestriction = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(localEndpoint, forKey: .localEndpoint)
        try c.encodeIfPresent(publicEndpoint, forKey: .publicEndpoint)
        try c.encode(remoteAccessMode, forKey: .remoteAccessMode)
        try c.encodeIfPresent(vendorIdentifier, forKey: .vendorIdentifier)
        if !additionalEndpoints.isEmpty {
            try c.encode(additionalEndpoints, forKey: .additionalEndpoints)
        }
        try c.encodeIfPresent(selectedRoute?.persistableRoute, forKey: .selectedRoute)
        switch legacyRouteRestriction {
        case .localOnly: try c.encode("localOnly", forKey: .preference)
        case .remoteOnly: try c.encode("remoteOnly", forKey: .preference)
        case nil: break
        }
    }

    public mutating func clearLegacyRouteRestriction() {
        legacyRouteRestriction = nil
    }
}

public enum SourceConnectionCandidateKind: RawRepresentable, Codable, Hashable, Sendable {
    case localAddress
    case publicAddress
    case vendorRemote
    case alternative(UUID)
    /// 只在运行时出现,不写进任何持久化字段(见 `MusicSource+PalveniConnect.swift`)。
    case palveniConnect

    public var isAlternative: Bool {
        if case .alternative = self { return true }
        return false
    }

    public var rawValue: String {
        switch self {
        case .localAddress: return "localAddress"
        case .publicAddress: return "publicAddress"
        case .vendorRemote: return "vendorRemote"
        case let .alternative(id): return "alternative:" + id.uuidString
        case .palveniConnect: return "palveniConnect"
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "localAddress": self = .localAddress
        case "publicAddress": self = .publicAddress
        case "vendorRemote": self = .vendorRemote
        case "palveniConnect": self = .palveniConnect
        default:
            let prefix = "alternative:"
            guard rawValue.hasPrefix(prefix),
                  let id = UUID(uuidString: String(rawValue.dropFirst(prefix.count))) else { return nil }
            self = .alternative(id)
        }
    }
}

/// Bounds the protocol/authentication handshake only when a route can safely
/// fall back. TCP reachability alone does not prove that the private address is
/// the user's server: another device on a different WLAN may accept the port
/// and then stall during TLS or application login.
public enum SourceConnectionHandshakePolicy {
    public static let localFallbackTimeout: TimeInterval = 8
    /// A public route crosses the Internet and may have to wake a sleeping NAS
    /// through a reverse proxy, so its budget is wider than the LAN's — but it
    /// is no longer unbounded. An unbounded remote handshake is what made the
    /// first playback or scan hang when the public address accepted the TCP
    /// connection and then stalled: a router without NAT hairpinning, or a proxy
    /// waiting on a dead upstream.
    public static let remoteFallbackTimeout: TimeInterval = 20
    /// Vendor relays (QuickConnect, FN Connect) and the Palveni Connect tunnel
    /// negotiate the relay itself before the service handshake can even start.
    public static let vendorFallbackTimeout: TimeInterval = 25
    /// A source with no alternative route has nothing to fall back to, so this is
    /// not a fallback budget but a hang breaker. Without any deadline a peer that
    /// accepts the TCP connection and then stalls in TLS or application login —
    /// another device answering the same private address on a visited network —
    /// leaves `connect()` awaiting for as long as the transport allows, and the
    /// UI spins with no error to show. Wide enough for a cold NAS, a vendor relay
    /// negotiation, or a user tapping through a certificate prompt; a granted
    /// trust decision is persisted even if this attempt is abandoned, so the next
    /// one no longer waits on it.
    public static let soleRouteTimeout: TimeInterval = 45

    public static func timeout(
        for candidate: SourceConnectionCandidateKind,
        availableKinds: [SourceConnectionCandidateKind]
    ) -> TimeInterval? {
        // Only a route that has somewhere to fall back to may be abandoned on its
        // own short budget; a single-route source keeps waiting for its own
        // errors, but not forever.
        guard availableKinds.contains(where: { $0 != candidate }) else {
            return soleRouteTimeout
        }
        switch candidate {
        case .localAddress: return localFallbackTimeout
        case .publicAddress, .alternative: return remoteFallbackTimeout
        case .vendorRemote, .palveniConnect: return vendorFallbackTimeout
        }
    }
}

/// Presentation state for one route card. A transient disconnect falls back
/// to the last confirmed route instead of making the selected endpoint flash
/// off while the router is attempting the same or another route.
public enum SourceConnectionRoutePresentationState: Equatable, Sendable {
    case idle
    case active
    case recent

    public static func resolve(
        candidate: SourceConnectionCandidateKind,
        active: SourceConnectionCandidateKind?,
        lastSuccessful: SourceConnectionCandidateKind?
    ) -> Self {
        if candidate == active { return .active }
        if active == nil, candidate == lastSuccessful { return .recent }
        return .idle
    }
}

/// Runtime-only candidate produced from a persisted configuration.
public struct SourceConnectionCandidate: Hashable, Sendable, Identifiable {
    public let kind: SourceConnectionCandidateKind
    public let endpoint: SourceConnectionEndpoint?
    public let vendorIdentifier: String?

    public init(
        kind: SourceConnectionCandidateKind,
        endpoint: SourceConnectionEndpoint? = nil,
        vendorIdentifier: String? = nil
    ) {
        self.kind = kind
        self.endpoint = endpoint
        self.vendorIdentifier = vendorIdentifier
    }

    public var id: String { kind.rawValue }
}

/// Device-local route memory shared by scanners and stream resolvers. It never
/// enters source JSON or CloudKit; a network-path change invalidates it so the
/// next request can prefer a newly available LAN route again.
public actor SourceConnectionRuntime {
    public static let shared = SourceConnectionRuntime()

    private var activeKinds: [String: SourceConnectionCandidateKind] = [:]
    /// Throttle failed LAN probes without making a temporary outage sticky for
    /// the lifetime of an otherwise unchanged Wi-Fi connection.
    public static let localRetryInterval: TimeInterval = 30
    /// The first cooldown after a timeout; consecutive ones grow (`SourceLocalTimeoutBackoff`).
    public static let localTimeoutRetryInterval = SourceLocalTimeoutBackoff.firstInterval
    private var rejectedLocalSources: [String: Date] = [:]
    /// Consecutive timeouts of the private route on this path; a success or a path change clears it.
    private var localTimeoutCounts: [String: Int] = [:]
    /// Private routes that accepted TCP and then could not finish their
    /// protocol handshake on this path, with the consecutive-failure count that
    /// sizes the next cooldown (`SourceLocalHandshakeBackoff`). Shared by every
    /// connector instance of a source: playback, scanning and write-back
    /// connectors are separate routers and must not each pay for the same
    /// dead private route.
    private var localHandshakeFailureCounts: [String: Int] = [:]
    private var localHandshakeBackoffUntil: [String: Date] = [:]
    private var observedCondition: SourceRoutePathCondition?
    private var generation: UInt64 = 0

    public init() {
        _ = SourceConnectionNetworkObserver.shared
    }

    public func orderedCandidates(
        for source: MusicSource,
        prefersLocalNetwork: Bool? = nil
    ) -> [SourceConnectionCandidate] {
        let candidates = source.connectionCandidates
        guard let preferredKind = preferredKind(
            for: source.id,
            availableKinds: candidates.map(\.kind),
            prefersLocalNetwork: prefersLocalNetwork
        ),
        let preferredIndex = candidates.firstIndex(where: { $0.kind == preferredKind }),
        preferredIndex > 0 else {
            return candidates
        }
        var ordered = candidates
        let preferred = ordered.remove(at: preferredIndex)
        ordered.insert(preferred, at: 0)
        return ordered
    }

    /// Resolves the route to try next from the current interface and the LAN
    /// verdict for this exact network path. Wi-Fi/wired paths try an unknown LAN
    /// once, then retry after a short network-failure cooldown or path change.
    /// Cellular paths start with the public/vendor route.
    public func preferredKind(
        for sourceID: String,
        availableKinds: [SourceConnectionCandidateKind],
        prefersLocalNetwork: Bool? = nil,
        now: Date = Date()
    ) -> SourceConnectionCandidateKind? {
        guard availableKinds.isEmpty == false else { return nil }

        let prefersLocalNetwork = prefersLocalNetwork
            ?? observedCondition?.prefersPrivateRouteFirst
            ?? true
        let activeKind = activeKinds[sourceID].flatMap { active in
            availableKinds.contains(active) ? active : nil
        }
        // A successful race between same-network addresses remains valid on this
        // path. Keep a scheduled retry of a previously failed LAN endpoint.
        if let activeKind, availableKinds.contains(where: \.isAlternative),
           rejectedLocalSources[sourceID] == nil, localHandshakeBackoffUntil[sourceID] == nil {
            return activeKind
        }
        let localKind: SourceConnectionCandidateKind? = availableKinds.contains(.localAddress)
            ? .localAddress
            : nil
        let remoteKind = availableKinds.first { $0 != .localAddress }

        if prefersLocalNetwork, let localKind {
            if let remoteKind, isLocalRouteBackedOff(for: sourceID, now: now) {
                return activeKind.flatMap { $0 == localKind ? nil : $0 } ?? remoteKind
            }
            if activeKind == localKind { return localKind }
            if let retryAt = rejectedLocalSources[sourceID], now < retryAt {
                return activeKind ?? remoteKind ?? localKind
            }
            rejectedLocalSources.removeValue(forKey: sourceID)
            return localKind
        }

        if let remoteKind {
            return activeKind.flatMap { $0 == .localAddress ? nil : $0 } ?? remoteKind
        }
        return activeKind ?? localKind ?? availableKinds.first
    }

    public func activeKind(for sourceID: String) -> SourceConnectionCandidateKind? {
        activeKinds[sourceID]
    }

    public func record(_ kind: SourceConnectionCandidateKind, for sourceID: String) {
        activeKinds[sourceID] = kind
        if kind == .localAddress {
            rejectedLocalSources.removeValue(forKey: sourceID)
            localTimeoutCounts.removeValue(forKey: sourceID)
            localHandshakeFailureCounts.removeValue(forKey: sourceID)
            localHandshakeBackoffUntil.removeValue(forKey: sourceID)
        }
    }

    /// How long a connection check's "the private route does not work here"
    /// holds. The check tried every route end to end, which is far stronger
    /// evidence than one timed-out probe; without it, the folder picker opened
    /// right afterwards waited out the dead LAN address all over again. A
    /// network change still clears it at once.
    public static let diagnosedLocalFailureHold: TimeInterval = 5 * 60

    /// Takes over what a connection check (`SourceDiagnosedRoutePolicy`)
    /// learned: the route that worked becomes the active one, and a private
    /// route that failed is only a last resort for `diagnosedLocalFailureHold`.
    public func recordDiagnosis(_ verdict: SourceDiagnosedRouteVerdict, for sourceID: String, now: Date = Date()) {
        if verdict.workingKind == .localAddress {
            record(.localAddress, for: sourceID)
            return
        }
        activeKinds[sourceID] = verdict.workingKind
        guard verdict.localFailed else { return }
        let until = now.addingTimeInterval(Self.diagnosedLocalFailureHold)
        localHandshakeBackoffUntil[sourceID] = max(localHandshakeBackoffUntil[sourceID] ?? until, until)
    }

    /// The private route answered (or seemed to answer) TCP but its protocol
    /// handshake timed out, dropped or failed TLS while an alternative route
    /// exists. Callers only report this when the source has an alternative;
    /// a LAN-only source must keep trying its one route.
    /// - Returns: the cooldown that was applied.
    @discardableResult
    public func recordLocalHandshakeFailure(
        for sourceID: String,
        now: Date = Date()
    ) -> TimeInterval {
        let failures = (localHandshakeFailureCounts[sourceID] ?? 0) + 1
        localHandshakeFailureCounts[sourceID] = failures
        let interval = SourceLocalHandshakeBackoff.interval(afterConsecutiveFailures: failures)
        let until = now.addingTimeInterval(interval)
        localHandshakeBackoffUntil[sourceID] = max(localHandshakeBackoffUntil[sourceID] ?? until, until)
        if activeKinds[sourceID] == .localAddress {
            activeKinds.removeValue(forKey: sourceID)
        }
        return interval
    }

    /// Whether the private route is inside a handshake cooldown on this path.
    public func isLocalRouteBackedOff(for sourceID: String, now: Date = Date()) -> Bool {
        guard let until = localHandshakeBackoffUntil[sourceID] else { return false }
        return now < until
    }

    public func localHandshakeFailureCount(for sourceID: String) -> Int {
        localHandshakeFailureCounts[sourceID] ?? 0
    }

    /// Retires a route after a transport failure. A failed private endpoint gets a bounded retry cooldown
    /// (longer with each consecutive timeout); a source with no remote alternative still uses its only LAN route.
    public func recordFailure(
        of kind: SourceConnectionCandidateKind,
        for sourceID: String,
        reason: SourceRouteFailureReason = .refused,
        now: Date = Date()
    ) {
        if activeKinds[sourceID] == kind {
            activeKinds.removeValue(forKey: sourceID)
        }
        guard kind == .localAddress else { return }
        if reason == .timedOut { localTimeoutCounts[sourceID, default: 0] += 1 }
        let interval = reason == .timedOut
            ? SourceLocalTimeoutBackoff.interval(afterConsecutiveTimeouts: localTimeoutCounts[sourceID] ?? 1)
            : Self.localRetryInterval
        rejectedLocalSources[sourceID] = now.addingTimeInterval(interval)
    }

    /// Receives the interface preference from the same NWPath that invalidates
    /// route memory, so route ordering cannot briefly use a stale Wi-Fi/cellular
    /// value from a second monitor.
    public func observeNetworkPath(
        condition: SourceRoutePathCondition,
        pathChanged: Bool
    ) {
        observedCondition = condition
        guard pathChanged else { return }
        activeKinds.removeAll()
        rejectedLocalSources.removeAll()
        localTimeoutCounts.removeAll()
        localHandshakeFailureCounts.removeAll()
        localHandshakeBackoffUntil.removeAll()
        generation &+= 1
    }

    /// Convenience for callers that only know whether the private route should
    /// be preferred, without the rest of the path classification.
    public func observeNetworkPath(
        prefersLocalNetwork: Bool,
        pathChanged: Bool
    ) {
        observeNetworkPath(
            condition: SourceRoutePathCondition(
                interfaceClass: prefersLocalNetwork ? .directLocal : .cellular
            ),
            pathChanged: pathChanged
        )
    }

    /// The last observed path, for probe budgets and diagnostics. Defaults to
    /// `.unknown`, which keeps private routes eligible before the first path
    /// arrives.
    public func pathCondition() -> SourceRoutePathCondition {
        observedCondition ?? .unknown
    }

    public func invalidate(sourceID: String) {
        activeKinds.removeValue(forKey: sourceID)
        rejectedLocalSources.removeValue(forKey: sourceID)
        localHandshakeFailureCounts.removeValue(forKey: sourceID)
        localHandshakeBackoffUntil.removeValue(forKey: sourceID)
    }

    public func invalidateAll() {
        activeKinds.removeAll()
        rejectedLocalSources.removeAll()
        localHandshakeFailureCounts.removeAll()
        localHandshakeBackoffUntil.removeAll()
        generation &+= 1
    }

    public func routeGeneration() -> UInt64 {
        generation
    }
}

private final class SourceConnectionNetworkObserver: @unchecked Sendable {
    static let shared = SourceConnectionNetworkObserver()

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.primuse.connection-routes.network")
    private let lock = NSLock()
    private var lastFingerprint: SourceNetworkPathFingerprint?

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handle(path)
        }
        monitor.start(queue: queue)
    }

    private func handle(_ path: NWPath) {
        // Only a material change (interfaces, gateways, address families,
        // cost) is a new network. Repeated callbacks for the same path used to
        // wipe every route verdict every few seconds.
        let fingerprint = SourceNetworkPathFingerprint(path: path)
        lock.lock()
        let transition = SourceNetworkPathFingerprint.transition(from: lastFingerprint, to: fingerprint)
        lastFingerprint = fingerprint
        lock.unlock()
        let pathChanged = transition == .changed

        // Interface types cannot tell a tunnel that reaches the user's NAS from
        // one that does not, so the condition is carried whole and the router
        // proves the routes by probing them concurrently.
        let condition = SourceRoutePathCondition(path: path)
        // Do not collapse two Wi-Fi paths merely because both are unmetered
        // IPv4: moving from one WLAN to another changes the gateways, and the
        // next operation must prove the LAN service again.
        Task {
            await SourceConnectionRuntime.shared.observeNetworkPath(
                condition: condition,
                pathChanged: pathChanged
            )
        }
    }
}

// MARK: - Music Source Entity

public struct MusicSource: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var type: MusicSourceType
    public var host: String?
    public var port: Int?
    public var useSsl: Bool
    /// Synology connection entry chosen by the user. `nil` means a legacy
    /// direct host record, so snapshots from older releases keep their exact
    /// connection behavior instead of being reinterpreted as QuickConnect.
    public var synologyConnectionMode: SynologyConnectionMode?
    /// Feiniu Music connection entry chosen by the user. `nil` means a legacy
    /// direct address so sources created before FN Connect support never change
    /// transport behavior after an upgrade.
    public var fnMusicConnectionMode: FnMusicConnectionMode?
    /// Optional adaptive routing configuration. A missing value means a legacy
    /// single-route record and is projected without changing its behavior.
    public var connectionConfiguration: SourceConnectionConfiguration?
    /// Optional FN Connect gateway authentication binding for third-party HTTP
    /// services accessed through fnOS remote relay domains (`*.<fnID>.fnos.net`).
    public var fnConnectGateway: FnConnectGatewayBinding?
    /// 经 Palveni Connect 访问的额外线路;端口只在运行时有(见 `MusicSource+PalveniConnect.swift`)。
    /// 改了它这份源就算认识绑定(合并规则见 `PalveniConnectBindingSync.swift`)。
    public var palveniConnect: PalveniConnectBinding? { didSet { palveniConnectWriter.knowsBinding = true } }
    public var palveniConnectWriter = PalveniConnectWriterMark()
    public var username: String?
    // Password stored in Keychain
    public var basePath: String?
    public var shareName: String? // SMB share name
    public var exportPath: String? // NFS export path
    public var authType: SourceAuthType
    public var ftpEncryption: FTPEncryption?
    /// nil 与 `.automatic` 相同。
    public var ftpDataConnectionMode: FTPDataConnectionMode?
    public var nfsVersion: NFSVersion?
    public var autoConnect: Bool
    public var rememberDevice: Bool // for 2FA
    public var deviceId: String? // Synology device memory
    public var lastScannedAt: Date?
    public var isEnabled: Bool
    public var songCount: Int
    public var extraConfig: String? // JSON for type-specific config
    /// User-facing names for selected scan roots keyed by the stable value in
    /// `scannedDirectories`. Unlike the legacy UserDefaults cache, this travels
    /// with the source through CloudKit and snapshot synchronization.
    public var scannedDirectoryDisplayNames: [String: String]
    /// Wall-clock time of the most recent user edit to this source. Drives
    /// CloudKit conflict resolution: the side with the larger `modifiedAt`
    /// wins on a conflicting save.
    public var modifiedAt: Date
    /// Soft-delete flag. Hidden from the regular UI but kept around so the
    /// 30-day prune can clear it for good once all devices have converged.
    public var isDeleted: Bool
    public var deletedAt: Date?
    /// Set only by an explicit recycle-bin restore. Ordinary edits to an active
    /// source must not be mistaken for a restore that can supersede a deletion.
    public var restoredAt: Date?
    /// Links this mount to its owning `CloudAccount` for OAuth-typed
    /// sources. nil for local / NAS / protocol-typed sources whose
    /// identity is already rooted in host+credentials. Populated by the
    /// OAuth flow when `MusicSourceType.requiresOAuth` is true.
    public var cloudAccountID: String?
    /// Plex 源用账号登录、从服务器清单里选出来时，那台服务器在 plex.tv 上的
    /// clientIdentifier。有它才能在服务器换了地址后用账号重新查到新线路；
    /// 手填地址和 token 的 Plex 源一直是 nil。
    public var plexServerIdentifier: String?
    /// 按库组织的服务器源里不同步的库（Jellyfin/Emby 的库、Plex 的分区、Audiobookshelf 的
    /// library）。存「排除」而不是「包含」：服务器上新建的库默认照常进来，和一直以来的
    /// 整库行为一致；改了它算内容范围变了，下次扫描会重新对账。
    public var excludedServerLibraryIDs: [String]
    /// Google Drive 源的访问方式,授权时写入(见 `GoogleDrivePickerPolicy`)。nil 是这一版之前
    /// 授权的整盘源。旧版本 App 读得出带这个字段的源,但存回去时会丢掉它,所以合并远端改动时
    /// nil 不覆盖本机的值(`GoogleDrivePickerPolicy.mergedStoredAccessMode`)。
    public var googleDriveAccessMode: GoogleDrivePickerPolicy.AccessMode?

    public init(
        id: String = UUID().uuidString,
        name: String,
        type: MusicSourceType,
        host: String? = nil,
        port: Int? = nil,
        useSsl: Bool? = nil,
        synologyConnectionMode: SynologyConnectionMode? = nil,
        fnMusicConnectionMode: FnMusicConnectionMode? = nil,
        connectionConfiguration: SourceConnectionConfiguration? = nil,
        fnConnectGateway: FnConnectGatewayBinding? = nil,
        palveniConnect: PalveniConnectBinding? = nil,
        username: String? = nil,
        basePath: String? = nil,
        shareName: String? = nil,
        exportPath: String? = nil,
        authType: SourceAuthType = .password,
        ftpEncryption: FTPEncryption? = nil,
        ftpDataConnectionMode: FTPDataConnectionMode? = nil,
        nfsVersion: NFSVersion? = nil,
        autoConnect: Bool = false,
        rememberDevice: Bool = false,
        deviceId: String? = nil,
        lastScannedAt: Date? = nil,
        isEnabled: Bool = true,
        songCount: Int = 0,
        extraConfig: String? = nil,
        scannedDirectoryDisplayNames: [String: String] = [:],
        modifiedAt: Date = Date(),
        isDeleted: Bool = false,
        deletedAt: Date? = nil,
        restoredAt: Date? = nil,
        cloudAccountID: String? = nil,
        plexServerIdentifier: String? = nil,
        excludedServerLibraryIDs: [String] = [],
        googleDriveAccessMode: GoogleDrivePickerPolicy.AccessMode? = nil
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.host = host
        let resolvedUseSSL = useSsl ?? type.defaultSSL
        self.port = port ?? type.defaultPort(useSsl: resolvedUseSSL)
        self.useSsl = resolvedUseSSL
        self.synologyConnectionMode = synologyConnectionMode
        self.fnMusicConnectionMode = fnMusicConnectionMode
        self.connectionConfiguration = connectionConfiguration
        self.fnConnectGateway = fnConnectGateway
        self.palveniConnect = palveniConnect
        self.username = username
        self.basePath = basePath
        self.shareName = shareName
        self.exportPath = exportPath
        self.authType = authType
        self.ftpEncryption = ftpEncryption
        self.ftpDataConnectionMode = ftpDataConnectionMode
        self.nfsVersion = nfsVersion
        self.autoConnect = autoConnect
        self.rememberDevice = rememberDevice
        self.deviceId = deviceId
        self.lastScannedAt = lastScannedAt
        self.isEnabled = isEnabled
        self.songCount = songCount
        self.extraConfig = extraConfig
        self.scannedDirectoryDisplayNames = scannedDirectoryDisplayNames
        self.modifiedAt = modifiedAt
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.restoredAt = restoredAt
        self.cloudAccountID = cloudAccountID
        self.plexServerIdentifier = plexServerIdentifier
        self.excludedServerLibraryIDs = excludedServerLibraryIDs
        self.googleDriveAccessMode = googleDriveAccessMode
    }

    public var supportsRangeStreaming: Bool {
        type.supportsRangeStreaming
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.type = try c.decode(MusicSourceType.self, forKey: .type)
        self.host = try c.decodeIfPresent(String.self, forKey: .host)
        self.port = try c.decodeIfPresent(Int.self, forKey: .port)
        self.useSsl = try c.decode(Bool.self, forKey: .useSsl)
        self.synologyConnectionMode = try c.decodeIfPresent(
            SynologyConnectionMode.self,
            forKey: .synologyConnectionMode
        )
        self.fnMusicConnectionMode = try c.decodeIfPresent(
            FnMusicConnectionMode.self,
            forKey: .fnMusicConnectionMode
        )
        self.connectionConfiguration = try c.decodeIfPresent(
            SourceConnectionConfiguration.self,
            forKey: .connectionConfiguration
        )
        self.fnConnectGateway = (try? c.decodeIfPresent(
            FnConnectGatewayBinding.self,
            forKey: .fnConnectGateway
        )) ?? nil
        self.palveniConnect = (try? c.decodeIfPresent(PalveniConnectBinding.self, forKey: .palveniConnect)) ?? nil
        self.palveniConnectWriter = PalveniConnectWriterMark(decodedFrom: decoder)
        self.username = try c.decodeIfPresent(String.self, forKey: .username)
        self.basePath = try c.decodeIfPresent(String.self, forKey: .basePath)
        self.shareName = try c.decodeIfPresent(String.self, forKey: .shareName)
        self.exportPath = try c.decodeIfPresent(String.self, forKey: .exportPath)
        self.authType = try c.decode(SourceAuthType.self, forKey: .authType)
        self.ftpEncryption = try c.decodeIfPresent(FTPEncryption.self, forKey: .ftpEncryption)
        // 以后加的方式旧版本不认识, 当作没设, 别让整条音乐源读不出来。
        self.ftpDataConnectionMode = (try? c.decodeIfPresent(
            FTPDataConnectionMode.self, forKey: .ftpDataConnectionMode
        )) ?? nil
        self.nfsVersion = try c.decodeIfPresent(NFSVersion.self, forKey: .nfsVersion)
        self.autoConnect = try c.decode(Bool.self, forKey: .autoConnect)
        self.rememberDevice = try c.decode(Bool.self, forKey: .rememberDevice)
        self.deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
        self.lastScannedAt = try c.decodeIfPresent(Date.self, forKey: .lastScannedAt)
        self.isEnabled = try c.decode(Bool.self, forKey: .isEnabled)
        self.songCount = try c.decode(Int.self, forKey: .songCount)
        self.extraConfig = try c.decodeIfPresent(String.self, forKey: .extraConfig)
        self.scannedDirectoryDisplayNames = try c.decodeIfPresent(
            [String: String].self,
            forKey: .scannedDirectoryDisplayNames
        ) ?? [:]
        // Default to .distantPast so any subsequent edit on this device wins
        // over the migration default — but loses to a fresh remote write.
        self.modifiedAt = try c.decodeIfPresent(Date.self, forKey: .modifiedAt) ?? .distantPast
        self.isDeleted = try c.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
        self.deletedAt = try c.decodeIfPresent(Date.self, forKey: .deletedAt)
        self.restoredAt = try c.decodeIfPresent(Date.self, forKey: .restoredAt)
        // decodeIfPresent so old JSON snapshots (pre-CloudAccount) decode
        // cleanly with cloudAccountID = nil. The migration in stage 4
        // will populate this for existing OAuth sources.
        self.cloudAccountID = try c.decodeIfPresent(String.self, forKey: .cloudAccountID)
        self.plexServerIdentifier = try c.decodeIfPresent(String.self, forKey: .plexServerIdentifier)
        self.excludedServerLibraryIDs = try c.decodeIfPresent([String].self, forKey: .excludedServerLibraryIDs) ?? []
        // 以后新加的方式旧版本不认识时当作没写,别让整条音乐源读不出来。
        self.googleDriveAccessMode = (try? c.decodeIfPresent(
            GoogleDrivePickerPolicy.AccessMode.self, forKey: .googleDriveAccessMode
        )) ?? nil
    }
}

/// Device-local libraries are backed by a sandbox path, security-scoped
/// bookmark, or platform media database. Their configuration cannot be opened
/// on another device, so it must stay out of both granular CloudKit records and
/// the CloudKit library snapshot.
public enum MusicSourceCloudSyncPolicy {
    public static func isDeviceLocal(_ source: MusicSource) -> Bool {
        source.type.category == .local
    }

    public static func isEligible(_ source: MusicSource) -> Bool {
        !isDeviceLocal(source)
    }

    public static func eligibleSources(_ sources: [MusicSource]) -> [MusicSource] {
        sources.filter(isEligible)
    }

    public static func deviceLocalSourceIDs(in sources: [MusicSource]) -> Set<String> {
        Set(sources.lazy.filter(isDeviceLocal).map(\.id))
    }

    /// Cross-device library snapshots must not carry songs whose backing path
    /// exists only inside one device's sandbox, security scope, or media DB.
    public static func eligibleSongs(
        _ songs: [Song],
        sources: [MusicSource]
    ) -> [Song] {
        let excludedSourceIDs = deviceLocalSourceIDs(in: sources)
        guard !excludedSourceIDs.isEmpty else { return songs }
        return songs.filter { !excludedSourceIDs.contains($0.sourceID) }
    }

    public static func foreignDeviceLocalSourceIDs(
        in sources: [MusicSource],
        ownedSourceIDs: Set<String>
    ) -> Set<String> {
        Set(sources.lazy.filter { source in
            isDeviceLocal(source) && !ownedSourceIDs.contains(source.id)
        }.map(\.id))
    }
}

// MARK: - Per-device source settings

/// 一个音乐源在这台设备上的设置。启用与否就是本机 sources.json 里的 `MusicSource.isEnabled`,
/// 只在这台设备上生效;这里记的是与它配套、同样不出设备的几项。
public struct MusicSourceDeviceSetting: Codable, Equatable, Sendable {
    /// 同步配置(CloudKit 记录、整库快照)里的那份 `isEnabled`。本机往外写源配置时写回
    /// 这个值,还认这个字段的旧版本就不会被这台设备的启用选择带着改。
    public var syncedIsEnabled: Bool
    /// 关掉后这台设备不再上传、也不再套用这个源的配置(连同删除);云端已有的那份不动。
    public var syncsViaICloud: Bool
    /// 关着期间收到的最新一份远端配置(可能是墓碑),重新打开时按原有规则合并。
    public var parkedRemote: MusicSource?
    /// 关掉那一刻本机这行的时钟。重新打开时没收到过远端配置,就靠它判断本机期间改没改过。
    public var localClockAtOptOut: Date?

    public init(
        syncedIsEnabled: Bool,
        syncsViaICloud: Bool = true,
        parkedRemote: MusicSource? = nil,
        localClockAtOptOut: Date? = nil
    ) {
        self.syncedIsEnabled = syncedIsEnabled
        self.syncsViaICloud = syncsViaICloud
        self.parkedRemote = parkedRemote
        self.localClockAtOptOut = localClockAtOptOut
    }

    private enum CodingKeys: String, CodingKey {
        case syncedIsEnabled, syncsViaICloud, parkedRemote, localClockAtOptOut
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        syncedIsEnabled = try c.decodeIfPresent(Bool.self, forKey: .syncedIsEnabled) ?? true
        syncsViaICloud = try c.decodeIfPresent(Bool.self, forKey: .syncsViaICloud) ?? true
        // 存着的远端配置读不出来(更新的版本写的)就当没收到过,别让整份设置读不出来。
        parkedRemote = (try? c.decodeIfPresent(MusicSource.self, forKey: .parkedRemote)) ?? nil
        localClockAtOptOut = try c.decodeIfPresent(Date.self, forKey: .localClockAtOptOut)
    }
}

/// 重新打开一个源的 iCloud 同步时要做的两件事。
public struct MusicSourceSyncRejoinPlan: Equatable, Sendable {
    /// 关着期间收到的远端配置,先按原有规则(较新的为准、删除优先于未明确恢复的修改)并进本机。
    public var remoteToMerge: MusicSource?
    /// 本机这份比云端新,或者云端从来没有过它,要传上去。
    public var uploadsLocal: Bool

    public init(remoteToMerge: MusicSource?, uploadsLocal: Bool) {
        self.remoteToMerge = remoteToMerge
        self.uploadsLocal = uploadsLocal
    }
}

/// 全部音乐源在这台设备上的设置,存在本机 `source-device-settings.json`,从不同步。
public struct MusicSourceDeviceSettings: Codable, Equatable, Sendable {
    public static let fileName = "source-device-settings.json"

    public var entries: [String: MusicSourceDeviceSetting]

    public init(entries: [String: MusicSourceDeviceSetting] = [:]) {
        self.entries = entries
    }

    public func syncsViaICloud(_ sourceID: String) -> Bool {
        entries[sourceID]?.syncsViaICloud ?? true
    }

    public var optedOutSourceIDs: Set<String> {
        Set(entries.lazy.filter { !$0.value.syncsViaICloud }.map(\.key))
    }

    /// 升级到按设备启用的那一次(以及每个第一次见到的源):还没有记录的源,以它现在的启用
    /// 状态作为同步值。本机的启用状态本来就是同步来的这个值,所以升级不会翻转任何一个源。
    @discardableResult
    public mutating func seed(from sources: [MusicSource]) -> Bool {
        var changed = false
        for source in sources where entries[source.id] == nil {
            entries[source.id] = MusicSourceDeviceSetting(syncedIsEnabled: source.isEnabled)
            changed = true
        }
        return changed
    }

    /// 同步配置里的启用状态变了(远端那份落地、本机新建)。
    @discardableResult
    public mutating func noteSyncedIsEnabled(_ value: Bool, for sourceID: String) -> Bool {
        if var entry = entries[sourceID] {
            guard entry.syncedIsEnabled != value else { return false }
            entry.syncedIsEnabled = value
            entries[sourceID] = entry
        } else {
            entries[sourceID] = MusicSourceDeviceSetting(syncedIsEnabled: value)
        }
        return true
    }

    /// 往 iCloud 写的那份:启用状态换成同步值,本机的启用选择不出设备。
    public func outgoing(_ source: MusicSource) -> MusicSource {
        guard let synced = entries[source.id]?.syncedIsEnabled,
              synced != source.isEnabled else { return source }
        var copy = source
        copy.isEnabled = synced
        return copy
    }

    /// 整库快照里的源清单。这台设备关了同步的源不写本机这行;服务器上原来有它就原样
    /// 带上,别的设备照旧看得到,也不会被当成删掉。
    public func outgoingSnapshotSources(
        _ local: [MusicSource],
        carryingRemote remote: [MusicSource] = []
    ) -> [MusicSource] {
        let optedOut = optedOutSourceIDs
        var result = local.compactMap { source -> MusicSource? in
            optedOut.contains(source.id) ? nil : outgoing(source)
        }
        guard !optedOut.isEmpty else { return result }
        var carried = Set<String>()
        for row in remote where optedOut.contains(row.id) && carried.insert(row.id).inserted {
            result.append(row)
        }
        return result
    }

    /// 远端或快照里的一行落到本机:本机已有这行就保留这台设备的启用状态,新来的行先用
    /// 同步来的值。
    public static func applyingLocalEnablement(
        to incoming: MusicSource,
        local: MusicSource?
    ) -> MusicSource {
        guard let local, local.isEnabled != incoming.isEnabled else { return incoming }
        var merged = incoming
        merged.isEnabled = local.isEnabled
        return merged
    }

    /// 关着同步时收到的远端配置:只留最新的一份。
    @discardableResult
    public mutating func park(_ remote: MusicSource) -> Bool {
        var entry = entries[remote.id] ?? MusicSourceDeviceSetting(
            syncedIsEnabled: remote.isEnabled,
            syncsViaICloud: false
        )
        if let parked = entry.parkedRemote,
           MusicSourceLifecyclePolicy.winner(local: parked, remote: remote) == .local {
            return false
        }
        guard entry.parkedRemote != remote else { return false }
        entry.parkedRemote = remote
        entries[remote.id] = entry
        return true
    }

    /// 打开或关掉一个源的 iCloud 同步。打开时返回要做的合并;没有变化时返回 nil。
    @discardableResult
    public mutating func setSyncsViaICloud(
        _ syncs: Bool,
        for sourceID: String,
        localRow: MusicSource?
    ) -> MusicSourceSyncRejoinPlan? {
        var entry = entries[sourceID] ?? MusicSourceDeviceSetting(
            syncedIsEnabled: localRow?.isEnabled ?? true
        )
        guard entry.syncsViaICloud != syncs else { return nil }
        if syncs {
            let plan = MusicSourceSyncRejoinPolicy.plan(local: localRow, setting: entry)
            entry.syncsViaICloud = true
            entry.parkedRemote = nil
            entry.localClockAtOptOut = nil
            entries[sourceID] = entry
            return plan
        }
        entry.syncsViaICloud = false
        entry.parkedRemote = nil
        entry.localClockAtOptOut = localRow.map(MusicSourceLifecyclePolicy.lifecycleClock)
        entries[sourceID] = entry
        return MusicSourceSyncRejoinPlan(remoteToMerge: nil, uploadsLocal: false)
    }

    // MARK: Persistence

    public static func load(from url: URL) -> MusicSourceDeviceSettings? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(MusicSourceDeviceSettings.self, from: data)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}

/// 重新打开同步时本机与云端怎么合:关着期间收到过远端配置,就按原有规则比新旧;没收到过,
/// 本机这行在关掉之后改过(或者从没传上去过)才上传。只在这台设备上删掉的源不会因为重新
/// 打开而把删除传出去。
public enum MusicSourceSyncRejoinPolicy {
    public static func plan(
        local: MusicSource?,
        setting: MusicSourceDeviceSetting?
    ) -> MusicSourceSyncRejoinPlan {
        let parked = setting?.parkedRemote
        guard let local, !local.isDeleted else {
            return MusicSourceSyncRejoinPlan(remoteToMerge: parked, uploadsLocal: false)
        }
        if let parked {
            return MusicSourceSyncRejoinPlan(
                remoteToMerge: parked,
                uploadsLocal: MusicSourceLifecyclePolicy.winner(local: local, remote: parked) == .local
            )
        }
        let clockAtOptOut = setting?.localClockAtOptOut ?? .distantPast
        return MusicSourceSyncRejoinPlan(
            remoteToMerge: nil,
            uploadsLocal: MusicSourceLifecyclePolicy.lifecycleClock(local) > clockAtOptOut
        )
    }
}

/// Durable evidence that a source identifier was deleted. The optional full
/// tombstone lets CloudKit and snapshot sync continue publishing the deletion
/// after the user-facing row has been permanently removed.
public struct MusicSourceDeletionRecord: Codable, Identifiable, Equatable, Sendable {
    public static let fileName = "source-deletions.json"

    public var id: String
    public var deletedAt: Date
    public var tombstone: MusicSource?

    public init(id: String, deletedAt: Date, tombstone: MusicSource? = nil) {
        self.id = id
        self.deletedAt = deletedAt
        self.tombstone = tombstone
    }

    public init(tombstone: MusicSource) {
        self.id = tombstone.id
        self.deletedAt = tombstone.deletedAt ?? tombstone.modifiedAt
        self.tombstone = tombstone
    }
}

/// Pure lifecycle ordering shared by the local store, CloudKit conflict
/// resolution and snapshot merging.
public enum MusicSourceLifecyclePolicy {
    public enum Winner: Equatable, Sendable {
        case local
        case remote
    }

    public static func coalescing(
        current: MusicSourceDeletionRecord?,
        incoming: MusicSourceDeletionRecord
    ) -> MusicSourceDeletionRecord {
        guard let current else { return incoming }
        guard current.id == incoming.id else { return incoming }
        let deletedAt = max(current.deletedAt, incoming.deletedAt)
        var tombstone: MusicSource?
        if incoming.deletedAt.timeIntervalSinceReferenceDate >= current.deletedAt.timeIntervalSinceReferenceDate {
            tombstone = incoming.tombstone ?? current.tombstone
        } else {
            tombstone = current.tombstone ?? incoming.tombstone
        }
        if var normalized = tombstone {
            normalized.isDeleted = true
            normalized.deletedAt = deletedAt
            normalized.modifiedAt = max(normalized.modifiedAt, deletedAt)
            tombstone = normalized
        }
        return MusicSourceDeletionRecord(
            id: current.id,
            deletedAt: deletedAt,
            tombstone: tombstone
        )
    }

    /// An active row can supersede a deletion only when a user explicitly
    /// restored that exact source ID after the delete event.
    public static func isExplicitRestore(
        _ active: MusicSource,
        after deletion: MusicSourceDeletionRecord
    ) -> Bool {
        guard active.id == deletion.id,
              !active.isDeleted,
              let restoredAt = active.restoredAt else { return false }
        return restoredAt > deletion.deletedAt
    }

    public static func shouldSuppress(
        active: MusicSource,
        with deletion: MusicSourceDeletionRecord
    ) -> Bool {
        guard active.id == deletion.id else { return false }
        return !isExplicitRestore(active, after: deletion)
    }

    public static func winner(local: MusicSource, remote: MusicSource) -> Winner {
        if local.isDeleted != remote.isDeleted {
            let deleted = local.isDeleted ? local : remote
            let active = local.isDeleted ? remote : local
            let deletion = MusicSourceDeletionRecord(tombstone: deleted)
            let activeWins = isExplicitRestore(active, after: deletion)
            if activeWins {
                return local.isDeleted ? .remote : .local
            }
            return local.isDeleted ? .local : .remote
        }

        let localClock = lifecycleClock(local)
        let remoteClock = lifecycleClock(remote)
        return localClock > remoteClock ? .local : .remote
    }

    public static func lifecycleClock(_ source: MusicSource) -> Date {
        max(
            source.modifiedAt,
            max(source.deletedAt ?? .distantPast, source.restoredAt ?? .distantPast)
        )
    }
}

public enum SourceDirectoryLabelPolicy {
    /// Returns a readable path-derived fallback, or nil when the provider uses
    /// opaque identifiers that must never be exposed as labels.
    public static func readableFallback(path: String, sourceType: MusicSourceType) -> String? {
        guard !sourceType.usesOpaqueDirectoryIdentifiers else { return nil }
        let component = (path as NSString).lastPathComponent
        return component.isEmpty ? (path.isEmpty ? nil : path) : component
    }
}

public extension MusicSource {
    /// Legacy Synology sources had only host/port/SSL, so they remain direct.
    var effectiveSynologyConnectionMode: SynologyConnectionMode {
        if let synologyConnectionMode { return synologyConnectionMode }
        return .address
    }

    /// Legacy Feiniu Music sources stored a concrete host/port and remain
    /// direct. Only an explicit new field enables FN Connect resolution.
    var effectiveFnMusicConnectionMode: FnMusicConnectionMode {
        if let fnMusicConnectionMode { return fnMusicConnectionMode }
        return .address
    }

    /// FN Connect gateway hosts referenced by this source's configured endpoints.
    /// Excludes `.fnMusic`, which uses Feiniu Music's own direct/relay API.
    var fnConnectGatewayAddresses: [FnConnectGatewayAddress] {
        guard type != .fnMusic, type.usesHTTPTransport else { return [] }
        var rawHosts: [String] = []
        if effectiveConnectionConfiguration != nil {
            for candidate in configuredConnectionCandidates {
                if let endpoint = candidate.endpoint, endpoint.isUsable {
                    rawHosts.append(endpoint.host)
                }
            }
        }
        if rawHosts.isEmpty, let host = host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            rawHosts.append(host)
        }
        var seen = Set<String>()
        var result: [FnConnectGatewayAddress] = []
        for raw in rawHosts {
            let hostValue: String
            if raw.contains("://"), let urlHost = URL(string: raw)?.host {
                hostValue = urlHost
            } else {
                hostValue = raw
            }
            guard let parsed = FnConnectGatewayAddress.parseHost(hostValue),
                  seen.insert(parsed.host).inserted else { continue }
            result.append(parsed)
        }
        return result
    }

    /// Explicit multi-route data when present; otherwise a compatibility view
    /// over the legacy host/port fields. Legacy direct hosts are classified only
    /// to choose a UI slot — with one candidate their actual behavior is exact.
    var effectiveConnectionConfiguration: SourceConnectionConfiguration? {
        guard type.supportsAdaptiveConnections else { return nil }
        if let connectionConfiguration { return connectionConfiguration }

        let trimmedHost = host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard trimmedHost.isEmpty == false else {
            return SourceConnectionConfiguration()
        }

        if type.usesSynologyConnectionMode, effectiveSynologyConnectionMode == .quickConnect {
            return SourceConnectionConfiguration(
                remoteAccessMode: .vendor,
                vendorIdentifier: trimmedHost
            )
        }
        if type == .fnMusic, effectiveFnMusicConnectionMode == .fnConnect {
            return SourceConnectionConfiguration(
                remoteAccessMode: .vendor,
                vendorIdentifier: trimmedHost
            )
        }

        let endpoint = SourceConnectionEndpoint(
            host: trimmedHost,
            port: port ?? type.defaultPort(useSsl: useSsl),
            useSsl: useSsl,
            pathPrefix: type.supportsEndpointSpecificPath ? basePath : nil
        ).normalized
        if Self.isLikelyLocalEndpoint(trimmedHost) {
            return SourceConnectionConfiguration(localEndpoint: endpoint)
        }
        return SourceConnectionConfiguration(publicEndpoint: endpoint)
    }

    /// Candidates that scanners, players and connection tests may actually contact.
    var connectionCandidates: [SourceConnectionCandidate] {
        guard let configuration = effectiveConnectionConfiguration else { return [] }
        if let selection = configuration.effectiveSelectedRoute {
            return configuredConnectionCandidates.filter { $0.kind == selection }
        }
        return configuredConnectionCandidates
    }

    /// All active configuration rows, including alternatives hidden by a manual selection.
    var configuredConnectionCandidates: [SourceConnectionCandidate] {
        guard let configuration = effectiveConnectionConfiguration else { return [] }
        let vendorMode = type.supportsVendorRemoteAccess && configuration.remoteAccessMode == .vendor
        return allStoredConnectionCandidates.filter { candidate in
            if let endpoint = candidate.endpoint, !endpoint.isUsable { return false }
            switch candidate.kind {
            case .vendorRemote: return vendorMode
            case .publicAddress: return !vendorMode
            case .localAddress, .alternative, .palveniConnect: return true
            }
        }
    }

    private var allStoredConnectionCandidates: [SourceConnectionCandidate] {
        guard let configuration = effectiveConnectionConfiguration else { return [] }
        var candidates: [SourceConnectionCandidate] = []
        func appendEndpoint(_ endpoint: SourceConnectionEndpoint?, kind: SourceConnectionCandidateKind) {
            guard let value = endpoint?.normalized else { return }
            candidates.append(SourceConnectionCandidate(kind: kind, endpoint: value))
        }
        appendEndpoint(configuration.localEndpoint, kind: .localAddress)
        appendEndpoint(configuration.publicEndpoint, kind: .publicAddress)
        if type.supportsVendorRemoteAccess,
           let identifier = configuration.vendorIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !identifier.isEmpty {
            candidates.append(SourceConnectionCandidate(kind: .vendorRemote, vendorIdentifier: identifier))
        }
        for route in configuration.additionalEndpoints {
            appendEndpoint(route.endpoint, kind: .alternative(route.id))
        }
        if let tunnel = palveniConnectCandidate { candidates.append(tunnel) }
        return candidates
    }

    var diagnosticConnectionCandidates: [SourceConnectionCandidate] {
        if effectiveConnectionConfiguration?.selectedRoute != nil { return connectionCandidates }
        // Historical restrictions only affected routing; keep their diagnostic behavior.
        return allStoredConnectionCandidates
    }

    /// Applies one candidate to the legacy fields consumed by existing source
    /// connectors and stream resolvers. The full configuration stays attached.
    func applyingConnectionCandidate(_ candidate: SourceConnectionCandidate) -> MusicSource {
        var projected = self
        switch candidate.kind {
        case .localAddress, .publicAddress, .alternative:
            guard let endpoint = candidate.endpoint else { return projected }
            if (type == .synology || type == .qnap || type == .ugreen || type == .s3),
               endpoint.pathPrefix != nil {
                projected.host = Self.addressEmbeddingPath(for: endpoint)
            } else {
                projected.host = endpoint.host.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            projected.port = endpoint.port
            projected.useSsl = endpoint.useSsl
            if type.supportsEndpointSpecificPath {
                projected.basePath = endpoint.pathPrefix
            }
            if type.usesSynologyConnectionMode { projected.synologyConnectionMode = .address }
            if type == .fnMusic { projected.fnMusicConnectionMode = .address }
        case .palveniConnect: return projectingPalveniConnect(candidate)
        case .vendorRemote:
            guard let identifier = candidate.vendorIdentifier else { return projected }
            projected.host = identifier
            projected.port = type.defaultPort(useSsl: true)
            projected.useSsl = true
            if type.usesSynologyConnectionMode {
                projected.synologyConnectionMode = .quickConnect
                // QuickConnect 解析出的就是 DSM 根地址,反代前缀只属于直连端点。
                if type == .synologyAudioStation { projected.basePath = nil }
            } else if type == .fnMusic {
                projected.fnMusicConnectionMode = .fnConnect
                projected.basePath = nil
            }
        }
        return projected
    }

    /// A LAN HTTPS endpoint is commonly reached by a private IP while the NAS
    /// presents the publicly trusted certificate used by its Internet name.
    /// For a projected LAN candidate, return that configured public identity so
    /// the transport can validate the certificate without sending traffic over
    /// the public route or pinning every routine certificate renewal to the IP.
    ///
    /// This is intentionally unavailable for vendor relay mode, cleartext
    /// endpoints, public-to-public pairs, and legacy single-route records. The
    /// transport must still pass normal system trust for this exact hostname.
    /// A copy resolved onto the Palveni Connect loopback uses the binding's `originalHost`.
    var alternateTLSValidationHostname: String? {
        guard useSsl,
              let configuration = connectionConfiguration,
              configuration.remoteAccessMode == .direct,
              let local = configuration.localEndpoint?.normalized,
              let remote = configuration.publicEndpoint?.normalized,
              local.isUsable,
              remote.isUsable,
              local.useSsl,
              remote.useSsl,
              Self.isLikelyLocalEndpoint(local.host),
              !Self.isLikelyLocalEndpoint(remote.host),
              let currentHost = host.flatMap(InsecureHTTPHostPolicy.normalizedHost),
              let localHost = InsecureHTTPHostPolicy.normalizedHost(local.host),
              let remoteHost = InsecureHTTPHostPolicy.normalizedHost(remote.host),
              currentHost == localHost,
              (port ?? type.defaultPort(useSsl: useSsl)) == local.port else {
            return palveniConnectTLSValidationHostname
        }
        return remoteHost
    }

    /// Keeps legacy consumers functional by mirroring the first enabled stored
    /// route (never Palveni Connect) into host/port/useSsl, keeping every route.
    func projectingPreferredConnectionForLegacy() -> MusicSource {
        guard let candidate = connectionCandidates.first(where: \.kind.isPersistable) else { return self }
        return applyingConnectionCandidate(candidate)
    }

    /// Compact user-facing summary of the currently enabled routes. Each
    /// endpoint always includes its own port so different LAN/WAN mappings are
    /// visible without opening the edit form.
    var connectionSummary: String? {
        guard connectionConfiguration != nil else {
            guard let host = host?.trimmingCharacters(in: .whitespacesAndNewlines),
                  host.isEmpty == false else {
                return nil
            }
            guard let port, port > 0 else { return host }
            return Self.endpointDescription(
                SourceConnectionEndpoint(
                    host: host,
                    port: port,
                    useSsl: useSsl,
                    pathPrefix: basePath
                )
            )
        }

        let parts = connectionCandidates.compactMap { candidate -> String? in
            switch candidate.kind {
            case .localAddress:
                guard let endpoint = candidate.endpoint else { return nil }
                return "\(PMString("source_connection_local")) \(endpoint.displayDescription)"
            case .publicAddress:
                guard let endpoint = candidate.endpoint else { return nil }
                return "\(PMString("source_connection_public_direct")) \(endpoint.displayDescription)"
            case .alternative:
                return candidate.endpoint?.displayDescription
            case .vendorRemote:
                guard let identifier = candidate.vendorIdentifier else { return nil }
                let label = type.usesSynologyConnectionMode
                    ? PMString("synology_connection_quickconnect")
                    : PMString("fnmusic_connection_fnconnect")
                return "\(label) \(identifier)"
            case .palveniConnect: return palveniConnectSummary
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func endpointDescription(_ endpoint: SourceConnectionEndpoint) -> String {
        endpoint.displayDescription
    }

    private static func addressEmbeddingPath(for endpoint: SourceConnectionEndpoint) -> String {
        let endpoint = endpoint.normalized
        // Assembled through the shared builder rather than URLComponents: an
        // IPv6 literal needs its brackets applied before the string is parsed,
        // which the components setter does not guarantee.
        let url = NetworkHostAuthority.baseURL(
            address: endpoint.host,
            defaultScheme: endpoint.useSsl ? "https" : "http",
            port: endpoint.port,
            path: endpoint.pathPrefix
        )
        return url?.absoluteString ?? endpoint.host
    }

    private static func isLikelyLocalEndpoint(_ rawHost: String) -> Bool {
        let host: String
        if let components = URLComponents(string: rawHost), let parsedHost = components.host {
            host = parsedHost
        } else if let components = URLComponents(string: "http://\(rawHost)"),
                  let parsedHost = components.host {
            host = parsedHost
        } else {
            host = rawHost
        }
        return PrivateOverlayHostPolicy.isPrivateOrOverlayHost(host)
    }
}

// MARK: - extraConfig accessors

/// `extraConfig` is overloaded. Every source persists its user-selected scan
/// directory list there as a bare `[String]` JSON array — *except* S3, which
/// also has to stash its region. For S3 the slot holds a JSON object
/// `{"region":..., "dirs":[...]}` so region and the dir list coexist; every
/// other type keeps a bare array, and these helpers preserve that so old
/// snapshots stay readable. All scan-dir / S3-region access must go through
/// here so the two layouts never collide again.
public extension MusicSource {
    /// Google Drive 源授权时存下的是「已选文件」。没存(这一版之前授权的)按整盘算。
    var usesGoogleDrivePickedFiles: Bool {
        type == .googleDrive
            && GoogleDrivePickerPolicy.effectiveMode(stored: googleDriveAccessMode) == .pickedFiles
    }

    /// User-selected scan directories persisted in `extraConfig`.
    var scannedDirectories: [String] {
        MusicSource.decodeScannedDirectories(extraConfig, type: type)
    }

    /// S3 region persisted in `extraConfig`; nil for non-S3 sources.
    var s3Region: String? {
        guard type == .s3 else { return nil }
        return MusicSource.decodeS3Config(extraConfig).region
    }

    static func decodeScannedDirectories(_ config: String?, type: MusicSourceType) -> [String] {
        if type == .s3 {
            return repairedS3DirectoryPrefixes(decodeS3Config(config).dirs ?? [])
        }
        guard let config, let data = config.data(using: .utf8),
              let dirs = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return dirs
    }

    /// Write `dirs` back into `extraConfig`, preserving S3's region key.
    static func encodeScannedDirectories(_ dirs: [String], into config: String?, type: MusicSourceType) -> String? {
        if type == .s3 {
            var cfg = decodeS3Config(config)
            cfg.dirs = dirs
            return cfg.encoded()
        }
        return (try? JSONEncoder().encode(dirs)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Write the S3 `region` into `extraConfig`, preserving the dir list.
    static func encodeS3Region(_ region: String, into config: String?) -> String? {
        var cfg = decodeS3Config(config)
        cfg.region = region
        return cfg.encoded()
    }

    /// The S3 list parser of 1.10.1–1.11.1 appended the indentation of
    /// Backblaze B2's XML to every CommonPrefix, so folders picked then were
    /// saved as `"Music/\n    "`. A real S3 directory prefix always ends with
    /// the `/` delimiter, so whitespace after that final `/` can only be that
    /// artifact and is dropped; anything else is returned untouched.
    static func repairedS3DirectoryPrefixes(_ dirs: [String]) -> [String] {
        var seen: Set<String> = []
        return dirs.compactMap { dir in
            var repaired = dir
            while let last = repaired.last, last.isWhitespace { repaired.removeLast() }
            if !repaired.hasSuffix("/") { repaired = dir }
            return seen.insert(repaired).inserted ? repaired : nil
        }
    }
}

/// S3's `extraConfig` payload — region plus the scanned-directory list. Both
/// fields are optional so an old `{"region":...}` snapshot (no dirs yet) still
/// decodes cleanly and a partially-filled config never drops the other half.
private struct S3ExtraConfig: Codable {
    var region: String?
    var dirs: [String]?

    func encoded() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) }
    }
}

private extension MusicSource {
    static func decodeS3Config(_ config: String?) -> S3ExtraConfig {
        guard let config, let data = config.data(using: .utf8),
              let cfg = try? JSONDecoder().decode(S3ExtraConfig.self, from: data) else {
            return S3ExtraConfig()
        }
        return cfg
    }
}

extension MusicSource: FetchableRecord, PersistableRecord {
    public static var databaseTableName: String { "sources" }
}

// MARK: - Server playback reports
// (Kept in this file: a new Kit source file would also need an Xcode project entry.)

/// 往服务端曲库源回报播放(「正在播放」与「已播放」)的公共规则,手机、Mac、电视共用。
public enum ServerPlaybackReportPolicy {
    /// 这类源能把一次「已播放」记进服务器(播放次数、最近播放、播放记录)。
    public static func supportsPlayedReport(_ type: MusicSourceType) -> Bool {
        if type.isSubsonicFamily { return true }
        switch type {
        case .songloft, .fnMusic, .daoliyu, .jellyfin, .emby, .plex:
            return true
        default:
            return false
        }
    }

    /// 这类源有不计次数的「正在播放」。
    ///
    /// Jellyfin / Emby 收到开始播放(`/Sessions/Playing`)时自己就把播放次数加一、改最近播放时间,
    /// 再报「已播放」会算两次;Plex 的进度回报(`/:/timeline`)要一直报下去,只报开头会在
    /// 服务器上留下一个停在 0 秒的播放会话。这三家只报「已播放」。
    public static func supportsNowPlayingReport(_ type: MusicSourceType) -> Bool {
        type.isSubsonicFamily || type == .songloft
    }

    /// 有声内容（有声书、评书、讲座）在这类源上只在这个文件听完时报「已播放」。
    /// Jellyfin / Emby / Plex 把条目标成已播放会清掉它的续播位置；照音乐「听够一半或 4 分钟」算，
    /// 单文件的有声书听几分钟就成了整本听过。
    public static func reportsSpokenWordOnlyWhenFinished(_ type: MusicSourceType) -> Bool {
        switch type {
        case .jellyfin, .emby, .plex: return true
        default: return false
        }
    }

    /// 这一刻该不该向这个源报。音乐看「向服务器回传音乐播放记录」开关；有声内容一律回传，
    /// 不看开关（Audiobookshelf、Ting Reader 另有进度同步，不在这里）。
    public static func reports(
        _ moment: ServerPlaybackReportMoment,
        sourceType: MusicSourceType,
        isSpokenWord: Bool,
        musicReportingEnabled: Bool
    ) -> Bool {
        guard supportsPlayedReport(sourceType) else { return false }
        if moment == .started, !supportsNowPlayingReport(sourceType) { return false }
        guard isSpokenWord else { return musicReportingEnabled && moment != .finished }
        if reportsSpokenWordOnlyWhenFinished(sourceType) { return moment == .finished }
        return moment != .finished
    }
}

/// 一次播放回报发生在哪一刻。
public enum ServerPlaybackReportMoment: Sendable, Equatable {
    /// 开始播放：「正在播放」。
    case started
    /// 听够了计入规则（`ListenCountRule`）：「已播放」。
    case listenedEnough
    /// 有声内容的这个文件在本机放到了结尾。
    case finished
}

/// 一首歌听够多少才算「听过」。服务器回传与 Last.fm / ListenBrainz 都按它，本机听歌记录可选跟随。
///
/// 默认听够一半、长歌听满 4 分钟也算，即 Last.fm 的提交规矩；可选的档位只会比它严：
/// 不给低于一半的档，也不给 100%（淡入淡出、无缝衔接会让结尾几秒判不准）。
public struct ListenCountRule: Codable, Equatable, Sendable {
    public static let percentChoices = [50, 60, 70, 80, 90]
    public static let minimumPercent = 50
    public static let maximumPercent = 90
    /// 「长歌听满这么久也算」的时长。
    public static let longTrackSeconds: TimeInterval = 240
    /// 短于这个长度的歌不算。
    public static let minimumTrackSeconds: TimeInterval = 30
    public static let `default` = ListenCountRule()

    public var percent: Int
    public var countsAfterFourMinutes: Bool

    public init(percent: Int = 50, countsAfterFourMinutes: Bool = true) {
        self.percent = percent
        self.countsAfterFourMinutes = countsAfterFourMinutes
    }

    private enum CodingKeys: String, CodingKey { case percent, countsAfterFourMinutes }

    /// 缺哪项按默认补：它跟别的设置存在一起，解不开会连累整份设置回到默认。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        percent = (try? container.decodeIfPresent(Int.self, forKey: .percent)) ?? Self.minimumPercent
        countsAfterFourMinutes = (try? container.decodeIfPresent(Bool.self, forKey: .countsAfterFourMinutes)) ?? true
    }

    /// 实际生效的比例：存下来的值超出可选范围时拉回 50–90。
    public var effectivePercent: Int {
        min(max(percent, Self.minimumPercent), Self.maximumPercent)
    }

    /// 这首歌要实听多少秒才算听过。时长不明或短于 30 秒的歌返回 nil：这首不算。
    public func requiredListenSeconds(forDuration duration: TimeInterval) -> TimeInterval? {
        guard duration.isFinite, duration >= Self.minimumTrackSeconds else { return nil }
        let byRatio = duration * Double(effectivePercent) / 100
        return countsAfterFourMinutes ? min(byRatio, Self.longTrackSeconds) : byRatio
    }

    /// 本机听歌记录记不记这一次。总要听满 `minimumListenSeconds`；`followsRule` 打开时还要过这条规则，
    /// 时长不明（还没读出来）的歌只看前一条。
    public func recordsLocalListen(
        listenedSeconds: TimeInterval,
        duration: TimeInterval,
        followsRule: Bool,
        minimumListenSeconds: TimeInterval
    ) -> Bool {
        guard listenedSeconds.isFinite, listenedSeconds >= minimumListenSeconds else { return false }
        guard followsRule, let required = requiredListenSeconds(forDuration: duration) else { return true }
        return listenedSeconds >= required
    }
}

// MARK: - 请求

/// Subsonic `scrobble` 的参数。`time` 只跟「已播放」走:补报时服务器按它记播放时间,
/// 「正在播放」不进播放记录,不带。
public enum SubsonicScrobbleRequest {
    public static func queryItems(songID: String, submission: Bool, playedAt: Date) -> [URLQueryItem] {
        var items = [
            URLQueryItem(name: "id", value: songID),
            URLQueryItem(name: "submission", value: submission ? "true" : "false"),
        ]
        if submission {
            items.append(URLQueryItem(
                name: "time",
                value: String(ServerPlaybackReportTime.millisecondsSince1970(playedAt))
            ))
        }
        return items
    }
}

/// Jellyfin / Emby / Plex 记一次「已播放」的请求(路径相对服务器根地址)。
public struct MediaServerPlaybackReportRequest: Equatable, Sendable {
    public let method: String
    public let path: String
    public let queryItems: [URLQueryItem]

    public init(method: String, path: String, queryItems: [URLQueryItem]) {
        self.method = method
        self.path = path
        self.queryItems = queryItems
    }

    /// Jellyfin:播放次数加一,最近播放时间记成 `playedAt`。不带播放时间时服务器只把歌标成
    /// 已播放,次数不会往上加。旧路径 Jellyfin 10.9 起标成过时但一直留着,收藏也走同一组旧路径。
    public static func jellyfinPlayed(userID: String, itemID: String, playedAt: Date) -> Self {
        Self(
            method: "POST",
            path: "/Users/\(userID)/PlayedItems/\(itemID)",
            queryItems: [URLQueryItem(name: "datePlayed", value: ServerPlaybackReportTime.iso8601(playedAt))]
        )
    }

    /// Jellyfin 10.9 起的新路径。旧路径哪天被拿掉(回 404)时退到这里。
    public static func jellyfinUserPlayedItem(userID: String, itemID: String, playedAt: Date) -> Self {
        Self(
            method: "POST",
            path: "/UserPlayedItems/\(itemID)",
            queryItems: [
                URLQueryItem(name: "userId", value: userID),
                URLQueryItem(name: "datePlayed", value: ServerPlaybackReportTime.iso8601(playedAt)),
            ]
        )
    }

    /// Emby:同 Jellyfin,但播放时间只认 `yyyyMMddHHmmss`(UTC),写成 ISO 8601 服务器解析报错。
    public static func embyPlayed(userID: String, itemID: String, playedAt: Date) -> Self {
        Self(
            method: "POST",
            path: "/Users/\(userID)/PlayedItems/\(itemID)",
            queryItems: [URLQueryItem(name: "DatePlayed", value: ServerPlaybackReportTime.embyCompact(playedAt))]
        )
    }

    /// Plex:标成已播放,播放次数加一、最近播放记成现在。没有带播放时间的写法。和 `/:/rate`
    /// 不同,Plex 自己的客户端发这个用 GET。
    public static func plexScrobble(ratingKey: String) -> Self {
        Self(
            method: "GET",
            path: "/:/scrobble",
            queryItems: [
                URLQueryItem(name: "key", value: ratingKey),
                URLQueryItem(name: "identifier", value: "com.plexapp.plugins.library"),
            ]
        )
    }
}

/// 各家服务器认的播放时间写法,一律按 UTC。
public enum ServerPlaybackReportTime {
    public static func millisecondsSince1970(_ date: Date) -> Int64 {
        let milliseconds = (date.timeIntervalSince1970 * 1_000).rounded(.down)
        guard milliseconds.isFinite else { return 0 }
        return Int64(max(0, min(milliseconds, Double(Int64.max / 2))))
    }

    /// `2026-11-14T08:30:00Z`。不带小数秒:每个版本都认这种。
    public static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    /// `20261114083000`。
    public static func embyCompact(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter.string(from: date)
    }
}

// MARK: - 没送到的回报

/// 回报没送到以后怎么办。
public enum ServerPlaybackReportFailureDisposition: String, Sendable, Equatable {
    /// 断网、连不上、超时、服务器暂时出错:留着,过一会儿再送。
    case retryLater
    /// 认证被拒、这首对不上号、服务器不认这个请求:再送一次也一样,丢掉。
    case drop
}

public enum ServerPlaybackReportFailurePolicy {
    /// 服务器回了这个状态。401/403 是认证被拒,其余 4xx 除了 408(超时)和 429(太频繁)
    /// 都是请求本身不对,丢掉;5xx 是服务器一时出错,留着。
    public static func disposition(httpStatus status: Int) -> ServerPlaybackReportFailureDisposition {
        if status == 408 || status == 429 || status >= 500 { return .retryLater }
        return .drop
    }

    /// 请求没拿到回应。只有地址本身不对、要用户处理认证或系统禁止的才丢,
    /// 其余(没网、连不上、超时、连接断了、证书一时验不过)都等下次。
    public static func disposition(urlErrorCode code: Int) -> ServerPlaybackReportFailureDisposition {
        switch URLError.Code(rawValue: code) {
        case .badURL, .unsupportedURL, .userAuthenticationRequired,
             .userCancelledAuthentication, .appTransportSecurityRequiresSecureConnection:
            return .drop
        default:
            return .retryLater
        }
    }
}

/// 一次没送到的「已播放」。「正在播放」只表示当下,从来不留。
public struct PendingServerPlaybackReport: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let sourceID: String
    /// 只用于日志。
    public let songID: String
    /// 连接器认的那条路径(`Song.filePath`)。
    public let songPath: String
    /// 听满的那一刻;补报时原样带给服务器。
    public let playedAt: Date
    /// 同一个源别的回报送得到、这一条却没送到的次数。
    public var failedAttempts: Int

    public init(
        id: UUID = UUID(),
        sourceID: String,
        songID: String,
        songPath: String,
        playedAt: Date,
        failedAttempts: Int = 0
    ) {
        self.id = id
        self.sourceID = sourceID
        self.songID = songID
        self.songPath = songPath
        self.playedAt = playedAt
        self.failedAttempts = failedAttempts
    }
}

/// 一个源要补报的那一批,最早听的在前。
public struct PendingServerPlaybackReportBatch: Equatable, Sendable {
    public let sourceID: String
    public let reports: [PendingServerPlaybackReport]
}

/// 待补报队列的规则:留多久、留多少、按什么顺序送、什么时候放弃。
public enum PendingServerPlaybackReportQueuePolicy {
    /// 最多留这么多条,满了丢最早听的。
    public static let maximumEntries = 500
    /// 一个月前听的就不补了。
    public static let retention: TimeInterval = 30 * 24 * 60 * 60
    /// 播放时间比现在晚这么多的是改过系统时间留下的,不送。
    public static let futureTolerance: TimeInterval = 24 * 60 * 60
    /// 同一个源明明连得上,这一条却连着这么多次没送到(比如服务器只对这一首回 500),就放弃,
    /// 不让它一直卡在这个源的队头。源本身连不上时不计数,只按 `retention` 过期。
    public static let maximumFailedAttempts = 8

    public static func isExpired(_ report: PendingServerPlaybackReport, now: Date) -> Bool {
        let age = now.timeIntervalSince(report.playedAt)
        return age > retention || age < -futureTolerance
    }

    /// 去掉过期的和重复的,按播放时间从早到晚排好,超出上限时只留最近的。
    public static func retained(_ entries: [PendingServerPlaybackReport], now: Date) -> [PendingServerPlaybackReport] {
        var seen = Set<UUID>()
        let kept = entries.filter { report in
            !isExpired(report, now: now) && seen.insert(report.id).inserted
        }
        let ordered = kept.enumerated().sorted { lhs, rhs in
            if lhs.element.playedAt != rhs.element.playedAt {
                return lhs.element.playedAt < rhs.element.playedAt
            }
            return lhs.offset < rhs.offset
        }.map { $0.element }
        return Array(ordered.suffix(maximumEntries))
    }

    public static func adding(
        _ report: PendingServerPlaybackReport,
        to entries: [PendingServerPlaybackReport],
        now: Date
    ) -> [PendingServerPlaybackReport] {
        retained(entries + [report], now: now)
    }

    /// 一次没送到以后的这一条:丢掉时返回 nil。`sourceReachable` 表示同一个源刚有别的回报送到。
    public static func afterFailure(
        _ report: PendingServerPlaybackReport,
        disposition: ServerPlaybackReportFailureDisposition,
        sourceReachable: Bool
    ) -> PendingServerPlaybackReport? {
        guard disposition == .retryLater else { return nil }
        guard sourceReachable else { return report }
        var updated = report
        updated.failedAttempts += 1
        return updated.failedAttempts >= maximumFailedAttempts ? nil : updated
    }

    /// 按源分批:先送最早有记录的那个源,每个源里从最早听的开始送。
    public static func deliveryPlan(_ entries: [PendingServerPlaybackReport]) -> [PendingServerPlaybackReportBatch] {
        var order: [String] = []
        var bySource: [String: [PendingServerPlaybackReport]] = [:]
        let ordered = entries.enumerated().sorted { lhs, rhs in
            if lhs.element.playedAt != rhs.element.playedAt {
                return lhs.element.playedAt < rhs.element.playedAt
            }
            return lhs.offset < rhs.offset
        }.map { $0.element }
        for report in ordered {
            if bySource[report.sourceID] == nil { order.append(report.sourceID) }
            bySource[report.sourceID, default: []].append(report)
        }
        return order.map { PendingServerPlaybackReportBatch(sourceID: $0, reports: bySource[$0] ?? []) }
    }
}
