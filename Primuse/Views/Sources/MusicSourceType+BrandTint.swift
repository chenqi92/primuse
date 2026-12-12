import SwiftUI
import PrimuseKit

private func sourceBrandColor(_ hex: UInt32) -> Color {
    Color(red: Double((hex >> 16) & 0xFF) / 255,
          green: Double((hex >> 8) & 0xFF) / 255,
          blue: Double(hex & 0xFF) / 255)
}

extension MusicSourceType {
    /// 来源图标彩块的底色。同一分组里的来源大量共用一个类别字形——9 个网盘都是
    /// `cloud.fill`,4 个 NAS 都是 `xserve`,4 个 Subsonic 实现都是 `server.rack`
    /// ——颜色是把它们分开的那条线索,所以同一分组内的取值按色相拉开。
    /// 取的是品牌近似色,不是厂商官方色值;亮度统一压到白色字形至少 3:1 对比。
    var brandTint: Color {
        switch self {
        // NAS
        case .synology: sourceBrandColor(0x2E5FA3)
        case .qnap: sourceBrandColor(0x0290B3)
        case .ugreen: sourceBrandColor(0x2F8F76)
        case .fnos: sourceBrandColor(0x7E57C2)

        // 协议
        case .webdav: sourceBrandColor(0x4B7BEC)
        // OpenList 图标的底色(深石板灰);白字 13:1,与同组最近的 SMB 相差 ΔE 34。
        case .openList: sourceBrandColor(0x263238)
        case .smb: sourceBrandColor(0x6B8291)
        case .ftp: sourceBrandColor(0x8D6E63)
        case .sftp: sourceBrandColor(0x00796B)
        case .nfs: sourceBrandColor(0x6E5AA8)
        case .upnp: sourceBrandColor(0x5E35B1)
        case .s3: sourceBrandColor(0xC96F14)

        // 媒体服务器与服务端曲库
        case .jellyfin: sourceBrandColor(0x7B4FD6)
        case .emby: sourceBrandColor(0x3E9142)
        case .plex: sourceBrandColor(0xBD7E0A)
        case .subsonic: sourceBrandColor(0x2F6FED)
        case .navidrome: sourceBrandColor(0x0097A7)
        case .airsonic: sourceBrandColor(0xC2185B)
        case .gonic: sourceBrandColor(0x6D4C41)
        case .zspace: sourceBrandColor(0x2467C9)
        case .fnMusic: sourceBrandColor(0xF4511E)
        case .daoliyu: sourceBrandColor(0x8E24AA)
        case .songloft: sourceBrandColor(0x7E7E1C)
        case .audiobookshelf: sourceBrandColor(0x9E3D22)
        // 与群晖直连同一色相、更深一档:两者会在「我的音乐源」里并排出现。
        case .synologyAudioStation: sourceBrandColor(0x1A4F7A)
        case .tingReader: sourceBrandColor(0x2D6A4F)

        // 网盘
        case .baiduPan: sourceBrandColor(0x2932E1)
        case .aliyunDrive: sourceBrandColor(0xF25C00)
        case .googleDrive: sourceBrandColor(0x0E8C4E)
        case .oneDrive: sourceBrandColor(0x1789C9)
        case .dropbox: sourceBrandColor(0x0061FF)
        case .drime: sourceBrandColor(0xA13BB8)
        case .infiniCloud: sourceBrandColor(0x3998C5)
        case .pan115: sourceBrandColor(0xD81B60)
        case .pan123: sourceBrandColor(0x00838F)
        case .guangya: sourceBrandColor(0x8A6D1F)
        // pCloud 的品牌青色太浅(白字只有 2.3:1),而深青已经是 123 云盘的;
        // 往绿那边挪一点、压暗到 3:1,与 123 云盘拉开 ΔE 25。
        case .pcloud: sourceBrandColor(0x00A690)

        // Apple 与本机
        case .appleMusic: sourceBrandColor(0xFA2D48)
        case .appleMusicLibrary: sourceBrandColor(0x5E5CE6)
        case .local: sourceBrandColor(0x5A6270)
        }
    }
}
