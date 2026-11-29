import Foundation
import PrimuseKit

// 不按平台包起来:iOS 的测试目标也编这个文件,在那里测每一页的显示规则。

enum LibraryPageReadiness: Equatable, Sendable {
    case always
    case catalog
    case legacy

    func showsContent(isUsable: Bool, isReady: Bool) -> Bool {
        switch self {
        case .always: true
        case .catalog, .legacy: isUsable || isReady
        }
    }
}

/// Mac 主窗口里的一页:侧栏选中的一项、标题栏的搜索、详情栈压进来的一页、弹框与右侧面板。
enum MacPageKind: Hashable, Sendable {
    case home
    case listeningStats
    case sources
    case source
    case search
    case section(LibrarySection)
    case likedSongs
    case playlist
    case smartPlaylist
    /// 详情栈里压进来的一页。
    case albumDetail
    case artistDetail
    case playlistDetail
    case smartPlaylistDetail
    case searchCollection
    case appleMusicArtist
    case spokenWordBook
    /// 标题栏「工具」里的弹框:缓存同步、歌词转换、重复歌曲。
    case tool
    /// 「工具」里的设备互传(发送那一侧按源列出整库的歌,U10 单列出来;U12 起从目录列)。
    case transferTool
    /// 右侧的智能推荐面板。
    case recommendationsPanel
    /// 新建智能歌单、AI 歌单的编辑器。
    case smartPlaylistEditor
}

extension MacPageKind {
    /// 这一页此刻的显示规则。还读整库数组的页随各自的单元改过来,一页改一行。
    var readiness: LibraryPageReadiness {
        switch self {
        case .home:
            // U2a:首页从目录读,推荐沿用上一份。
            .catalog
        case .likedSongs, .playlist, .playlistDetail:
            // 歌单的歌按 id 取(`songs(forPlaylist:)`,模型不在内存里时由目录作答),计数与摘要在 19a 改过。
            .catalog
        case .section(let section):
            Self.readiness(for: section)
        case .appleMusicArtist:
            // Apple Music 目录里的艺人,不读本地曲库。
            .always
        case .spokenWordBook:
            // 书的章节随书架从目录分(`SpokenWordCatalogShelf`,U8a)。
            .catalog
        case .smartPlaylist, .smartPlaylistDetail:
            // 规则歌单在曲库目录上匹配;AI 歌单、目录读不了时在内存里匹配,页面自己占用并留着上一份(6c U6a)。
            .catalog
        case .albumDetail, .artistDetail:
            // 专辑页的歌、艺人链接按 id 与范围读目录;艺人页的两排专辑与发行分类从目录算(详情页单元)。
            .catalog
        case .listeningStats:
            // 统计页:历史 + 曲库目录(归属、特征表);目录读不了时页面自己装回模型(6c U6b)。
            .catalog
        case .search, .searchCollection:
            // 搜索的歌、专辑、艺人、有声与环境音从目录答;智能搜索、超大范围的搜索自己占用(U7)。
            .catalog
        case .sources, .source:
            // 音乐源页:卡片上的歌数、扫描状态与进度、上次扫描、错误都是源与扫描的小状态;点进去的文件页、
            // 元数据状态页答不了时各自占用。单个源那一页是歌曲页按源列(`SongListView(sourceID:)`,读目录,
            // 目录给不出的那几种自己占用)(U10)。
            .catalog
        case .tool:
            // 歌词转换不读曲库;重复歌曲在目录上找(读不了时自己装回模型),清理前按目录(或装回的模型)再核一遍;
            // 缓存同步的清单从目录读,答不了时服务自己占用(U10)。
            .catalog
        case .smartPlaylistEditor:
            // 规则编辑器:候选值是格式、音乐源与歌单(小状态),右侧的预览在目录上匹配(同规则歌单),目录答不了时
            // 留着上一份预览;AI 歌单编辑器只在生成时从整库挑歌,生成自己占着模型(UB),其余按 id 取(U10)。
            .catalog
        case .transferTool:
            // 设备互传:发送一侧每个源从目录建(按批物化,只留行号与组号),行上的歌按可见区一批批取;收完重扫后按歌词
            // 文件名主干在目录里找歌;目录答不了时那一处自己占用(U12)。
            .catalog
        case .recommendationsPanel:
            // 窗口右侧的推荐面板与推荐页是同一个视图:候选从曲库目录建的特征表算(与装着时相同),其余只用手上的
            // 几十首歌;「发现新歌」自己占用(R2)。
            .catalog
        }
    }

    private static func readiness(for section: LibrarySection) -> LibraryPageReadiness {
        switch section {
        case .radio, .podcasts, .spokenWord:
            // 与 iPhone 的分类相同(`LibraryReadyContent.readiness(for:)`):电台、播客不读曲库,
            // 有声书架自己先摆上次的书架;本机播客、书架在模型不在内存里时从目录分(U8a)。
            .always
        case .playlists, .albums, .songs:
            // 专辑页(`AlbumGridView`)读曲库目录,还读整库数组的那几种(按发行类别筛)自己占用(6c 单元 4 U4a)。
            // 歌曲页(`SongListView`)的平铺列表、排序、页内查找、来源筛选条与「已下载」一列读目录,
            // 目录版式与离线状态补全前的「已下载」自己占用(U5、U5b)。流派页、环境音页读目录(U6a)。
            .catalog
        case .musicVideos, .favorites:
            // MV 页、收藏页从目录读,答不了时(MV 太多、编辑收藏要挑整库专辑)自己占用(U8b)。
            .catalog
        case .artists:
            // 艺术家左栏从目录按页取;去掉只有单曲的专辑艺人、右边的详情还读整库数组,那两处自己占用(U4b)。
            .catalog
        case .genres, .ambient, .statistics, .folders:
            // 流派、环境音(U6a);统计、目录页(U6b:目录索引按目录建)。
            .catalog
        case .releaseDate:
            // 发行日期页从目录按同样的年代、年份与先后列,专辑按页取;目录答不了时自己占用(U10)。
            .catalog
        case .recommendations:
            // 推荐页:同右侧的推荐面板(R2)。
            .catalog
        }
    }

    /// 收用户输入的编辑器页面保持已输入状态。
    var keepsInputOnRelease: Bool {
        self == .smartPlaylistEditor
    }

    /// 按规则此刻能不能画(`LibraryPageReadiness.showsContent`)。主窗口本身等到可用才出来,
    /// 所以 `.catalog` 在窗口里总是画的。
    static func showsContent(_ readiness: LibraryPageReadiness, isUsable: Bool, isReady: Bool) -> Bool {
        readiness.showsContent(isUsable: isUsable, isReady: isReady)
    }
}
