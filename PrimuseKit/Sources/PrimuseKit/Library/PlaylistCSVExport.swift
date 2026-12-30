import Foundation

/// 歌单导出成 CSV 表格:一首一行,列是 Title、Artist、Album、Duration(秒)、ISRC。
///
/// 表格软件能直接打开,歌单迁移工具也认这几列,可以借它们再导到别的音乐平台。按 RFC 4180 写:
/// 逗号、双引号、换行所在的字段整段加双引号,字段里的双引号写两遍,每行以 CRLF 结尾。文件开头
/// 带 UTF-8 BOM,Excel 才会按 UTF-8 读、中文不乱码。歌单里置灰的占位也写进去(它们本来就只有
/// 歌名、艺人这些元数据)。
public enum PlaylistCSVExport {
    public struct Row: Equatable, Sendable {
        public var title: String
        public var artist: String
        public var album: String
        /// 秒,四舍五入成整数;不知道时为 nil,写成空字段。
        public var durationSeconds: Int?
        public var isrc: String?

        public init(title: String, artist: String?, album: String?, duration: Double?, isrc: String? = nil) {
            self.title = title
            self.artist = artist ?? ""
            self.album = album ?? ""
            if let duration, duration.isFinite, duration > 0, duration < Double(Int32.max) {
                self.durationSeconds = Int(duration.rounded())
            } else {
                self.durationSeconds = nil
            }
            self.isrc = isrc
        }
    }

    public static let columns = ["Title", "Artist", "Album", "Duration", "ISRC"]
    public static let byteOrderMark = Data([0xEF, 0xBB, 0xBF])
    public static let lineEnding = "\r\n"

    /// 表头那一行(带行尾)。
    public static var headerLine: String { line(columns) }

    /// 一首歌那一行(带行尾)。
    public static func line(for row: Row) -> String {
        line([row.title, row.artist, row.album, row.durationSeconds.map(String.init) ?? "", row.isrc ?? ""])
    }

    public static func line(_ fields: [String]) -> String {
        fields.map(field).joined(separator: ",") + lineEnding
    }

    /// 一个字段:含逗号、双引号、回车或换行时整段加引号,里面的双引号写两遍;其余原样。
    public static func field(_ value: String) -> String {
        let quote = UInt8(ascii: "\"")
        guard value.utf8.contains(where: { $0 == 0x2C || $0 == quote || $0 == 0x0A || $0 == 0x0D }) else {
            return value
        }
        var bytes: [UInt8] = [quote]
        bytes.reserveCapacity(value.utf8.count + 2)
        for byte in value.utf8 {
            if byte == quote { bytes.append(quote) }
            bytes.append(byte)
        }
        bytes.append(quote)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// 整份文件:BOM、表头、每首一行。
    public static func document(_ rows: [Row]) -> Data {
        var data = byteOrderMark
        data.append(Data(headerLine.utf8))
        for row in rows { data.append(Data(line(for: row).utf8)) }
        return data
    }
}
