import Foundation

enum SongCreditsPolicy {
    private static let trim = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
    private static let separators = CharacterSet(charactersIn: "\0;；\r\n")
    private static let emptyCharacters = trim.union(separators).union(CharacterSet(charactersIn: "/／,，、"))

    static func clean(_ value: String?) -> String? {
        guard let name = value?.trimmingCharacters(in: trim),
              name.rangeOfCharacter(from: emptyCharacters.inverted) != nil,
              name.caseInsensitiveCompare("[Unknown Artist]") != .orderedSame else { return nil }
        return name
    }

    static func joinedNames(_ values: [String], separator: String) -> String? {
        var seen = Set<String>()
        var names: [String] = []
        for value in values {
            guard let name = clean(value), seen.insert(name.lowercased()).inserted else { continue }
            names.append(name)
        }
        return names.isEmpty ? nil : names.joined(separator: separator)
    }

    static func joinedTagValues(_ values: [String]) -> String? {
        joinedNames(values, separator: "; ")
    }

    /// Keep punctuation within artist names and the server's formatted credits intact.
    static func displayText(from value: String?) -> String? {
        guard let value, value.rangeOfCharacter(from: separators) != nil else { return clean(value) }
        return joinedNames(value.components(separatedBy: separators), separator: ", ")
    }
}

public extension SongContentMetadata {
    var lyricist: String? {
        get { auxiliaryTags?.lyricist }
        set {
            var next = auxiliaryTags ?? SongAuxiliaryTags()
            next.lyricist = SongAuxiliaryTags.clean(newValue)
            auxiliaryTags = next
        }
    }
}

public extension Song {
    var lyricist: String? {
        get { contentMetadata?.lyricist }
        set {
            let cleaned = SongAuxiliaryTags.clean(newValue)
            guard cleaned != contentMetadata?.lyricist else { return }
            var content = contentMetadata ?? SongContentMetadata()
            content.lyricist = cleaned
            contentMetadata = content
        }
    }

    var displayLyricist: String? {
        SongCreditsPolicy.displayText(from: lyricist)
    }

    var displayComposer: String? {
        SongCreditsPolicy.displayText(from: composer)
    }
}
