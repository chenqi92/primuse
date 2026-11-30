import Foundation

/// Resolves vocal parts from structured lyric agent metadata, separating lead,
/// duet partner, and chorus/group lines (`type="group"` / `v1000`).
public enum LyricVoiceResolutionPolicy {
    /// Maps a TTML `ttm:agent` attribute to a `LyricVoice` using declared
    /// `<ttm:agent xml:id="..." type="..."/>` metadata when available.
    ///
    /// - Group agents (`type="group"` / `type="organization"`), Apple Music's
    ///   conventional `v1000` (unless explicitly declared `type="person"` or
    ///   `type="character"`), and multi-agent references (`ttm:agent="v1 v2"`)
    ///   map to `.group`.
    /// - `v1` maps to `.primary`; `v2`, `v2000`, and `type="other"` map to
    ///   `.secondary`; other person/character IDs assign the first seen ID to
    ///   `primaryAgent` unless `v1` is declared in `agentTypesByID`.
    public static func resolveTTMLVoice(
        agent: String,
        agentTypesByID: [String: String],
        primaryAgent: inout String?
    ) -> LyricVoice {
        let trimmed = agent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .primary }

        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        if tokens.count > 1 {
            return .group
        }

        let lowered = tokens[0].lowercased()
        if let declaredType = agentTypesByID[lowered] {
            if declaredType == "group" || declaredType == "organization" {
                return .group
            }
            if lowered == "v1000", declaredType != "person", declaredType != "character" {
                return .group
            }
            if declaredType == "other" {
                return .secondary
            }
        } else if lowered == "v1000" {
            return .group
        }

        switch lowered {
        case "v1":
            primaryAgent = "v1"
            return .primary
        case "v2", "v2000":
            return .secondary
        default:
            if primaryAgent == nil {
                primaryAgent = agentTypesByID["v1"] != nil ? "v1" : lowered
            }
            return lowered == primaryAgent ? .primary : .secondary
        }
    }

    /// Maps an OpenSubsonic cue-line agent (`role` and `id`) to a `LyricVoice`.
    public static func resolveOpenSubsonicVoice(agentID: String?, role: String?) -> LyricVoice {
        let normalizedRole = role?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedID = agentID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedRole == "group" || normalizedRole == "chorus"
            || normalizedRole == "organization" || normalizedID == "v1000" {
            return .group
        }
        if normalizedRole == "voice" || normalizedRole == "bg" || normalizedRole == "other"
            || normalizedID == "v2" || normalizedID == "v2000" {
            return .secondary
        }
        return .primary
    }
}

/// Resolves pretty-printed XML newline indentation between sibling `<span>`
/// elements in TTML tracks without breaking syllable-split or CJK spans.
enum TTMLFormattingWhitespacePolicy {
    /// Checks whether `<body>` already encodes inter-word spaces inside `<span>`
    /// boundaries (e.g. `<span>LO </span>` or `<span> my</span>`) or on single
    /// lines (`</span> <span>`), indicating intra-word syllable spans should not
    /// receive inferred spaces across XML formatting newlines.
    static func bodyEncodesExplicitBoundarySpaces(in content: String) -> Bool {
        guard let bodyStart = content.range(of: "<body", options: .caseInsensitive) else {
            return false
        }
        let body = content[bodyStart.lowerBound...]
        var cursor = body.startIndex
        while let spanOpen = body.range(of: "<span", options: .caseInsensitive, range: cursor..<body.endIndex),
              let tagEnd = body[spanOpen.upperBound...].firstIndex(of: ">") {
            if body[body.index(before: tagEnd)] == "/" {
                cursor = body.index(after: tagEnd)
                continue
            }
            let textStart = body.index(after: tagEnd)
            guard let nextTag = body[textStart...].firstIndex(of: "<") else { break }
            let slice = body[textStart..<nextTag]
            if !slice.isEmpty,
               !slice.contains(where: \.isNewline),
               body[nextTag...].lowercased().hasPrefix("</span") {
                if let first = slice.first, first.isWhitespace { return true }
                if let last = slice.last, last.isWhitespace { return true }
            }
            cursor = nextTag
        }
        return false
    }

    static func containsExplicitBoundarySpace(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if text.allSatisfy({ $0.isWhitespace && !$0.isNewline }) {
            return true
        }
        if let first = text.first, first.isWhitespace, !first.isNewline {
            return true
        }
        if let last = text.last, last.isWhitespace, !last.isNewline {
            return true
        }
        return false
    }

    static func requiresWordSpace(after precedingText: String, before followingText: String) -> Bool {
        guard let left = precedingText.unicodeScalars.last,
              let right = followingText.unicodeScalars.first else {
            return false
        }
        if CharacterSet.whitespacesAndNewlines.contains(left)
            || CharacterSet.whitespacesAndNewlines.contains(right) {
            return false
        }
        if isLeadingTightPunctuation(left) || isTrailingTightPunctuation(right) {
            return false
        }
        if isContinuousScriptScalar(left) && isContinuousScriptScalar(right) {
            return false
        }
        return true
    }

    private static func isLeadingTightPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0022, 0x0023, 0x0024, 0x0027, 0x0028, 0x002D, 0x002F, 0x003C,
             0x0040, 0x005B, 0x007B, 0x00A1, 0x00AB, 0x00BF,
             0x2010...0x2015, 0x2018, 0x201C, 0x2039:
            return true
        default:
            return false
        }
    }

    private static func isTrailingTightPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0021, 0x0022, 0x0025, 0x0027, 0x0029, 0x002C, 0x002D, 0x002E,
             0x002F, 0x003A, 0x003B, 0x003E, 0x003F, 0x005D, 0x007D, 0x00BB,
             0x2010...0x2015, 0x2019, 0x201D, 0x2026, 0x203A:
            return true
        default:
            return false
        }
    }

    /// Scripts written without spaces between words (CJK Han, Kana, Bopomofo,
    /// fullwidth punctuation, Yi, Thai, Lao, Tibetan, Myanmar, Khmer).
    private static func isContinuousScriptScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x0FFF,
             0x1000...0x109F,
             0x1780...0x17FF,
             0x2E80...0x30FF,
             0x3100...0x312F,
             0x31A0...0x31FF,
             0x3400...0x4DBF,
             0x4E00...0xA4CF,
             0xF900...0xFAFF,
             0xFE30...0xFE4F,
             0xFF01...0xFF9F,
             0xFFE0...0xFFEE,
             0x1B000...0x1B16F,
             0x20000...0x323AF:
            return true
        default:
            return false
        }
    }
}
