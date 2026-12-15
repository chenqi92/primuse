#if os(tvOS)
import AVFoundation
import Foundation
import PrimuseKit

struct TVResolvedRadioStream: Equatable, Sendable {
    let url: URL
    let headers: [String: String]
}

/// 艺人和曲名只在同一个时间组里配对，避免用上一首的艺人补下一首。
struct TVRadioMetadataGroup: Sendable {
    private enum Kind { case streamTitle, title, artist }

    // AVFoundation 提供的只读元数据项，跨到异步加载任务后只读 stringValue / dataValue。
    private struct Field: @unchecked Sendable {
        let kind: Kind
        let item: AVMetadataItem

        init?(_ item: AVMetadataItem) {
            let key = item.key.map { String(describing: $0).lowercased() }?.split(separator: "/").last
            let identifier = item.identifier?.rawValue.lowercased().split(separator: "/").last
            let common = item.commonKey?.rawValue.lowercased()
            if key == "streamtitle" || identifier == "streamtitle" {
                kind = .streamTitle
            } else if common == "title" || key == "title" || identifier == "title" ||
                        key == "tit2" || identifier == "tit2" {
                kind = .title
            } else if common == "artist" || key == "artist" || identifier == "artist" ||
                        key == "tpe1" || identifier == "tpe1" {
                kind = .artist
            } else {
                return nil
            }
            self.item = item
        }

        func text() async -> String? {
            let raw: String
            if let value = try? await item.load(.stringValue) {
                raw = value
            } else if kind == .streamTitle, let data = try? await item.load(.dataValue),
                      let value = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) {
                raw = value
            } else {
                return nil
            }
            let value = String(raw.prefix { $0 != "\0" }).trimmingCharacters(in: .whitespacesAndNewlines)
            if value.localizedCaseInsensitiveContains("streamtitle='") ||
                value.localizedCaseInsensitiveContains("streamurl='") {
                return RadioICYMetadataParser.parse(value).streamTitle
            }
            return value.isEmpty ? nil : value
        }
    }

    private let fields: [Field]

    init?(items: [AVMetadataItem]) {
        fields = items.compactMap(Field.init)
        guard fields.contains(where: { $0.kind != .artist }) else { return nil }
    }

    func displayTitle() async -> String? {
        var title: String?
        var artist: String?
        for field in fields.reversed() {
            guard let value = await field.text() else { continue }
            switch field.kind {
            case .streamTitle: return RadioStreamTitleParser.parse(value)?.rawText
            case .title: title = title ?? value
            case .artist: artist = artist ?? value
            }
        }
        guard let title = RadioStreamTitleParser.parse(title) else { return nil }
        guard let artist = RadioStreamTitleParser.parse(artist)?.rawText,
              title.artist?.localizedCaseInsensitiveCompare(artist) != .orderedSame,
              title.rawText.localizedCaseInsensitiveCompare(artist) != .orderedSame else { return title.rawText }
        return "\(artist) - \(title.rawText)"
    }
}
#endif
