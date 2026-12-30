import Foundation

public enum PodcastFeedDiscovery {
    /// 只跟随页面声明的订阅源，不把任意网页链接或音频文件当作 RSS。
    public static func feedURLs(in text: String, baseURL: URL? = nil) -> [URL] {
        let head = String(decoding: text.utf8.prefix(262_144), as: UTF8.self)
        var rest = head[...]
        var base: URL?
        var links: [String] = []
        while let open = rest.firstIndex(of: "<") {
            rest = rest[rest.index(after: open)...]
            if rest.hasPrefix("!--") {
                guard let end = rest.range(of: "-->") else { break }
                rest = rest[end.upperBound...]
                continue
            }
            guard let first = rest.first, first.isLetter || "/!?".contains(first) else { continue }
            let raw = rest.prefix { !$0.isWhitespace && $0 != ">" && $0 != "/" }
            let name = raw.split(separator: ":").last?.lowercased() ?? ""
            rest = rest[raw.endIndex...]
            guard let body = tagBody(in: &rest) else { break }
            if ["script", "style", "textarea", "title"].contains(name) {
                guard let close = rest.range(of: "</" + name, options: .caseInsensitive) else { break }
                rest = rest[close.upperBound...]
                _ = tagBody(in: &rest)
                continue
            }
            guard name == "link" || name == "base" else { continue }
            let values = attributes(in: body)
            guard let href = values["href"]?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty else { continue }
            if name == "base" {
                if base == nil, let url = URL(string: href, relativeTo: baseURL)?.absoluteURL,
                   let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host != nil {
                    base = url
                }
                continue
            }
            let rel = (values["rel"] ?? "").lowercased().split(whereSeparator: \.isWhitespace)
            let type = (values["type"] ?? "").prefix { $0 != ";" }
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if (rel.contains("alternate") || rel.contains("self")),
               ["application/rss+xml", "application/atom+xml"].contains(type) {
                links.append(href)
            }
        }

        var seen = Set<String>()
        return links.compactMap { href in
            guard let resolved = URL(string: href, relativeTo: base ?? baseURL)?.absoluteURL,
                  let url = PodcastFeedURL.normalized(resolved.absoluteString),
                  seen.insert(PodcastFeedURL.identityKey(for: url)).inserted else { return nil }
            return url
        }
    }

    private static func tagBody(in rest: inout Substring) -> Substring? {
        var quote: Character?
        for index in rest.indices {
            let char = rest[index]
            if char == quote {
                quote = nil
            } else if quote == nil {
                if char == "\"" || char == "'" {
                    quote = char
                } else if char == ">" {
                    let body = rest[..<index]
                    rest = rest[rest.index(after: index)...]
                    return body
                }
            }
        }
        rest = ""
        return nil
    }

    private static func attributes(in body: Substring) -> [String: String] {
        var fields: [String: String] = [:]
        var rest = body
        while !rest.isEmpty {
            rest = rest.drop(while: { $0.isWhitespace || $0 == "/" })
            guard !rest.isEmpty else { break }
            let key = rest.prefix { !$0.isWhitespace && $0 != "=" }
            rest = rest[key.endIndex...].drop(while: \.isWhitespace)
            guard rest.first == "=" else { continue }
            rest = rest.dropFirst().drop(while: \.isWhitespace)
            let value: Substring
            if let quote = rest.first, quote == "'" || quote == "\"" {
                rest = rest.dropFirst()
                value = rest.prefix { $0 != quote }
                rest = rest[value.endIndex...].dropFirst()
            } else {
                value = rest.prefix { !$0.isWhitespace }
                rest = rest[value.endIndex...]
            }
            let name = key.lowercased()
            if ["rel", "type", "href"].contains(name), fields[name] == nil {
                fields[name] = value.replacingOccurrences(of: "&#38;", with: "&")
                    .replacingOccurrences(of: "&amp;", with: "&", options: .caseInsensitive)
            }
        }
        return fields
    }
}
