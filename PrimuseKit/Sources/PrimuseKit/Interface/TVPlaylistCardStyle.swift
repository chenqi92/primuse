import Foundation

/// Apple TV 歌单页和「查看全部」里，一张歌单画成什么样子。
///
/// 自己的歌单、智能歌单、「我喜欢」和几档星级都用同一种。只存在这台电视上，不经 iCloud 同步。
public enum TVPlaylistCardStyle: String, CaseIterable, Sendable {
    /// 浅色的唱片封套，上面只有歌单的名字，唱片从右边露出来。
    case sleeve
    /// 一张浅色的印刷碟片，名字和首数印在盘面上。
    case disc
    /// 歌单里四张专辑的封面拼成一块，下面一条写名字和首数。
    case mosaic

    /// 键名不带点号：带点号的键会让 `@AppStorage` 去听整个 UserDefaults 的变更通知（#344）。
    public static let storageKey = "tvPlaylistCardStyle"
    public static let `default` = TVPlaylistCardStyle.sleeve

    /// 存的值认不出来（空串、手改过、以后删掉的项）时按默认。
    public static func resolved(_ rawValue: String) -> TVPlaylistCardStyle {
        TVPlaylistCardStyle(rawValue: rawValue) ?? .default
    }
}

/// 封套、碟片的一种底色：偏灰的浅色，摆在黑底上不刺眼，深色的字压在上面看得清。
public struct TVPlaylistCardTone: Hashable, Sendable {
    /// 封套的纸面、碟片的印刷面，0xRRGGBB。
    public let paper: UInt32
    /// 唱片中间那张圆标：同一个色系里深一些的一种，0xRRGGBB。
    public let label: UInt32
}

extension TVPlaylistCardTone {
    /// 印在纸面上的字用的墨色，0xRRGGBB。
    public static let ink: UInt32 = 0x25211E

    /// 自己的歌单和智能歌单在这几种里取一种。改动顺序或增减都会让已有的歌单换颜色。
    public static let palette: [TVPlaylistCardTone] = [
        TVPlaylistCardTone(paper: 0xE3DCCE, label: 0xAE9E81), // 燕麦
        TVPlaylistCardTone(paper: 0xCBD4DB, label: 0x869DAF), // 雾蓝
        TVPlaylistCardTone(paper: 0xCDD5C8, label: 0x8CA083), // 鼠尾草
        TVPlaylistCardTone(paper: 0xE2D0CD, label: 0xB88B86), // 藕粉
        TVPlaylistCardTone(paper: 0xD4CFDD, label: 0x978CB0), // 丁香灰
        TVPlaylistCardTone(paper: 0xE8D8C5, label: 0xC09873), // 杏
        TVPlaylistCardTone(paper: 0xC8D8D6, label: 0x7AA19E), // 湖青
        TVPlaylistCardTone(paper: 0xE3DBBD, label: 0xB5A066), // 麦
        TVPlaylistCardTone(paper: 0xD7D8D5, label: 0x949691), // 银灰
        TVPlaylistCardTone(paper: 0xDECCC0, label: 0xAE8069), // 陶土
    ]

    /// 「我喜欢」固定这一种。
    public static let liked = TVPlaylistCardTone(paper: 0xE9CBD1, label: 0xC1708A)
    /// 「不喜欢的歌」固定这一种。
    public static let disliked = TVPlaylistCardTone(paper: 0xC6C6C3, label: 0x858583)

    /// 三档星级各固定一种：五星、四星以上，其余按三星以上那一种。
    public static func stars(_ rating: Int) -> TVPlaylistCardTone {
        switch rating {
        case 5: TVPlaylistCardTone(paper: 0xE8D9A8, label: 0xBF9A45)
        case 4: TVPlaylistCardTone(paper: 0xEACCB5, label: 0xC07F57)
        default: TVPlaylistCardTone(paper: 0xC1D8D1, label: 0x639B90)
        }
    }

    /// 按歌单的 id 取一种，不看封面：同一张歌单重启、升级、换一台电视以后还是同一种。
    /// 系统的 `Hasher` 每次启动都换种子，不能用在这里。
    public static func tone(forPlaylistID id: String) -> TVPlaylistCardTone {
        let hash = StableFNV1a64.hash(id)
        return palette[Int((hash ^ (hash >> 32)) % UInt64(palette.count))]
    }
}
