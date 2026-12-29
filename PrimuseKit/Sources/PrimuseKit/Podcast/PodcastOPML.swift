import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// 播客订阅的 OPML 导入导出,和其他播客 App 互相搬家用。
public enum PodcastOPML {
    public struct Entry: Hashable, Sendable {
        public var title: String?
        public var feedURL: URL

        public init(title: String?, feedURL: URL) {
            self.title = title
            self.feedURL = feedURL
        }
    }

    public enum Failure: Error, Equatable, Sendable {
        case notOPML
    }

    /// 读出全部 `xmlUrl`(嵌套分组也读),同一个地址只留一次。
    public static func parse(_ data: Data) throws -> [Entry] {
        if let text = MediaImportText.decode(data) {
            let format = MediaImportText.fileExtension(for: text)
            if format.isEmpty {
                var seen = Set<String>()
                let entries = MediaImportText.lines(text).compactMap { line -> Entry? in
                    guard !line.hasPrefix("#"), let url = PodcastFeedURL.normalized(line),
                          seen.insert(PodcastFeedURL.identityKey(for: url)).inserted else { return nil }
                    return Entry(title: nil, feedURL: url)
                }
                guard !entries.isEmpty else { throw Failure.notOPML }
                return entries
            }
        }
        let delegate = OPMLDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        _ = parser.parse()
        if !delegate.sawOPML && delegate.entries.isEmpty, let text = MediaImportText.decode(data) {
            let format = MediaImportText.fileExtension(for: text)
            if ["rss", "atom"].contains(format) {
                delegate.entries = PodcastFeedDiscovery.feedURLs(in: text).map { Entry(title: nil, feedURL: $0) }
            } else if format.isEmpty || format == "txt" {
                delegate.entries = MediaImportText.lines(text).compactMap { line in
                    guard !line.hasPrefix("#"), let url = PodcastFeedURL.normalized(line) else { return nil }
                    return Entry(title: nil, feedURL: url)
                }
            }
        }
        guard delegate.sawOPML || !delegate.entries.isEmpty else { throw Failure.notOPML }
        var positions: [String: Int] = [:]
        var entries: [Entry] = []
        for entry in delegate.entries {
            let key = PodcastFeedURL.identityKey(for: entry.feedURL)
            if let index = positions[key] {
                if entries[index].title == nil { entries[index].title = entry.title }
            } else {
                positions[key] = entries.count
                entries.append(entry)
            }
        }
        return entries
    }

    public static func export(_ shows: [PodcastShow], title: String = "Primuse Podcasts", now: Date = Date()) -> Data {
        let dateText = ISO8601DateFormatter().string(from: now)
        var lines = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<opml version="2.0">"#,
            "  <head>",
            "    <title>\(escape(title))</title>",
            "    <dateCreated>\(dateText)</dateCreated>",
            "  </head>",
            "  <body>",
        ]
        for show in shows {
            var attributes = [
                #"type="rss""#,
                #"text="\#(escape(show.title))""#,
                #"title="\#(escape(show.title))""#,
                #"xmlUrl="\#(escape(show.feedURL.absoluteString))""#,
            ]
            if let website = show.websiteURL {
                attributes.append(#"htmlUrl="\#(escape(website.absoluteString))""#)
            }
            lines.append("    <outline " + attributes.joined(separator: " ") + "/>")
        }
        lines.append(contentsOf: ["  </body>", "</opml>", ""])
        return Data(lines.joined(separator: "\n").utf8)
    }

    static func escape(_ value: String) -> String {
        var encoded = ""
        encoded.reserveCapacity(value.utf8.count)
        for scalar in value.unicodeScalars {
            switch scalar {
            case "&": encoded += "&amp;"
            case "<": encoded += "&lt;"
            case ">": encoded += "&gt;"
            case "\"": encoded += "&quot;"
            case "\t": encoded += "&#9;"
            case "\n": encoded += "&#10;"
            case "\r": encoded += "&#13;"
            default:
                guard scalar.value >= 0x20, scalar.value != 0xFFFE, scalar.value != 0xFFFF else { continue }
                encoded.unicodeScalars.append(scalar)
            }
        }
        return encoded
    }

    private final class OPMLDelegate: NSObject, XMLParserDelegate {
        var entries: [Entry] = []
        var sawOPML = false
        private static let feedTypes: Set<String> = [
            "rss", "atom", "feed", "podcast", "pie", "rdf", "xml",
            "application/rss+xml", "application/atom+xml", "application/rdf+xml", "application/xml", "text/xml"
        ]

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes: [String: String] = [:]) {
            switch elementName.lowercased() {
            case "opml":
                sawOPML = true
            case "outline":
                let lowered = Dictionary(attributes.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
                func field(_ name: String) -> String? {
                    guard let value = lowered[name]?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !value.isEmpty else { return nil }
                    return value
                }
                let type = field("type")?.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces).lowercased()
                let acceptsLegacyURL = type.map(Self.feedTypes.contains) ?? true
                guard let raw = field("xmlurl") ?? (acceptsLegacyURL ? field("url") : nil),
                      let url = PodcastFeedURL.normalized(raw) else { return }
                entries.append(Entry(title: field("title") ?? field("text"), feedURL: url))
            default:
                break
            }
        }
    }
}
