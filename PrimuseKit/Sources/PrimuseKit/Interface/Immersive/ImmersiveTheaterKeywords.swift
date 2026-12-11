import Foundation

// MARK: - 关键词

/// 歌词里的关键词：选镜头和意象都按它。中文按字，英文按词（`star` 不算 `start`）。
public enum ImmersiveTheaterKeywords {
    /// 英文只认整词（可带复数），避免 star→start、cry→crystal 这类误判。
    static let exactWords: Set<String> = ["star", "tear", "cry", "sun"]

    static let sceneWords: [(ImmersiveTheaterTemplate, [String])] = [
        (.night, ["月", "夜", "星", "moon", "night", "star"]),
        (.rain, ["雨", "泪", "rain", "tear"]),
        (.flower, ["花", "春", "夏", "阳", "sun", "flower", "summer", "spring"]),
    ]

    static let imageryWords: [(ImmersiveTheaterImagery, [String])] = [
        (.tears, ["泪", "哭", "tear", "cry", "cries", "crying"]),
        (.rain, ["雨", "rain"]),
        (.love, ["爱", "喜欢", "love"]),
        (.moon, ["月", "夜", "星", "moon", "night", "star"]),
    ]

    /// 这句歌词该配哪个镜头；没有关键词时为 nil。
    public static func template(in text: String) -> ImmersiveTheaterTemplate? {
        first(in: text, table: sceneWords)
    }

    /// 这句歌词里的意象；没有时为 nil。
    public static func imagery(in text: String) -> ImmersiveTheaterImagery? {
        first(in: text, table: imageryWords)
    }

    private static func first<Value>(in text: String, table: [(Value, [String])]) -> Value? {
        let lowered = text.lowercased()
        guard !lowered.isEmpty else { return nil }
        for (value, words) in table where words.contains(where: { word in Self.contains(lowered, word: word) }) {
            return value
        }
        return nil
    }

    static func contains(_ text: String, word: String) -> Bool {
        guard word.unicodeScalars.allSatisfy(\.isASCII) else { return text.contains(word) }
        var searchStart = text.startIndex
        while let range = text.range(of: word, range: searchStart..<text.endIndex) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            if before.map({ !$0.isLetter }) ?? true {
                if !exactWords.contains(word) { return true }
                let rest = text[range.upperBound...].prefix { $0.isLetter }
                if rest.isEmpty || rest == "s" || rest == "es" { return true }
            }
            searchStart = range.upperBound
        }
        return false
    }
}
