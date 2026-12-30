import Foundation

/// Serializes Primuse `LyricLine` documents to Apple Music-compatible TTML,
/// preserving group/chorus agents (`v1000`), primary replacement tracks in
/// `<head><metadata><iTunesMetadata>`, subtitle translations, multiple
/// transliteration tracks, backing vocals, and word-level timing cues.
enum TTMLLyricsSerializer {
    private struct ReplacementTrackKey: Hashable {
        let languageCode: String?
    }

    private struct ReplacementRow {
        let key: String
        let text: String
        let syllables: [LyricSyllable]?
        let languageCode: String?
        let backing: [ReplacementBackingRow]
    }

    private struct ReplacementBackingRow {
        let begin: TimeInterval?
        let end: TimeInterval?
        let text: String
        let syllables: [LyricSyllable]?
        let languageCode: String?
    }

    static func serialize(_ lines: [LyricLine]) -> String {
        let usesSecondaryVoice = lines.contains { $0.voice == .secondary }
        let usesGroupVoice = lines.contains { $0.voice == .group }
        let declaredLanguageCode = lines.lazy
            .compactMap(\.metadataLines)
            .compactMap(LyricManualTranslationPolicy.declaredLanguageCode(in:))
            .first
        let hasReplacements = lines.contains(where: lineHasReplacement)

        let languageAttribute = declaredLanguageCode.map { " xml:lang=\"\(escapeXMLAttribute($0))\"" } ?? ""
        let itunesNamespace = hasReplacements
            ? " xmlns:itunes=\"http://music.apple.com/lyric-ttml-internal\""
            : ""

        var agentLines = ["      <ttm:agent xml:id=\"v1\" type=\"person\"/>"]
        if usesSecondaryVoice {
            agentLines.append("      <ttm:agent xml:id=\"v2\" type=\"person\"/>")
        }
        if usesGroupVoice {
            agentLines.append("      <ttm:agent xml:id=\"v1000\" type=\"group\"/>")
        }

        var replacementOrder: [ReplacementTrackKey] = []
        var replacementRowsByTrack: [ReplacementTrackKey: [ReplacementRow]] = [:]
        var nextLineKey = 1

        let paragraphs = lines.compactMap { line -> String? in
            let text = line.text.trimmingCharacters(in: .whitespaces)
            guard text.contains(where: { !$0.isWhitespace }) else { return nil }

            var attributes: [String] = []
            if line.isSynchronized {
                attributes.append("begin=\"\(formatTimestamp(line.timestamp))\"")
            }
            if let end = line.endTimestamp, end >= line.timestamp {
                attributes.append("end=\"\(formatTimestamp(end))\"")
            }
            attributes.append("ttm:agent=\"\(agentID(for: line.voice))\"")

            var lineKey: String?
            if hasReplacements, lineHasReplacement(line) {
                let assigned = "L\(nextLineKey)"
                nextLineKey += 1
                lineKey = assigned
                attributes.append("itunes:key=\"\(assigned)\"")
            }

            if let lineLanguageCode = line.languageCode,
               lineLanguageCode != declaredLanguageCode {
                attributes.append("xml:lang=\"\(escapeXMLAttribute(lineLanguageCode))\"")
            }
            let attributeText = attributes.isEmpty ? "" : " " + attributes.joined(separator: " ")

            if let lineKey {
                collectReplacements(
                    from: line,
                    lineKey: lineKey,
                    order: &replacementOrder,
                    rowsByTrack: &replacementRowsByTrack
                )
            }

            let effectiveLineLanguage = line.languageCode ?? declaredLanguageCode
            if line.isBackingVocal {
                let backing = backgroundSpan(line, parentLanguageCode: effectiveLineLanguage, indent: "        ")
                return "      <p\(attributeText)>\n\(backing)\n      </p>"
            }

            let syllableLine = syllableSpans(
                line.syllables,
                lineLanguageCode: effectiveLineLanguage,
                indent: ""
            ).joined()
            var children: [String] = syllableLine.isEmpty ? [] : ["        " + syllableLine]
            children += (line.background ?? []).map { background in
                backgroundSpan(
                    background,
                    parentLanguageCode: effectiveLineLanguage,
                    indent: "        "
                )
            }
            children += subtitleTranslationSpans(
                in: line,
                lineLanguageCode: effectiveLineLanguage,
                indent: "        "
            )
            children += romanizationSpans(in: line, indent: "        ")

            guard !children.isEmpty else {
                return "      <p\(attributeText)>\(escapeTTMLText(text))</p>"
            }
            let inlineText = line.syllables?.isEmpty == false ? "" : escapeTTMLText(text)
            return """
                  <p\(attributeText)>\(inlineText)
            \(children.joined(separator: "\n"))
                  </p>
            """
        }.joined(separator: "\n")

        var metadataChildren = agentLines
        if !replacementOrder.isEmpty {
            metadataChildren.append(
                iTunesReplacementMetadata(order: replacementOrder, rowsByTrack: replacementRowsByTrack)
            )
        }

        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata"\(itunesNamespace)\(languageAttribute)>
          <head>
            <metadata>
        \(metadataChildren.joined(separator: "\n"))
            </metadata>
          </head>
          <body>
            <div>
        \(paragraphs)
            </div>
          </body>
        </tt>
        """
    }

    private static func agentID(for voice: LyricVoice) -> String {
        switch voice {
        case .primary: "v1"
        case .secondary: "v2"
        case .group: "v1000"
        }
    }

    private static func lineHasReplacement(_ line: LyricLine) -> Bool {
        if line.replacementTracks.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return true
        }
        return line.background?.contains(where: lineHasReplacement) ?? false
    }

    private static func collectReplacements(
        from line: LyricLine,
        lineKey: String,
        order: inout [ReplacementTrackKey],
        rowsByTrack: inout [ReplacementTrackKey: [ReplacementRow]]
    ) {
        var tracksOnLine: [ReplacementTrackKey] = []
        var primaryByTrack: [ReplacementTrackKey: LyricManualTranslation] = [:]
        for track in line.replacementTracks {
            let trimmed = track.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = ReplacementTrackKey(languageCode: track.languageCode)
            if primaryByTrack[key] == nil {
                primaryByTrack[key] = track
                tracksOnLine.append(key)
            }
        }
        var backingByTrack: [ReplacementTrackKey: [ReplacementBackingRow]] = [:]
        for background in line.background ?? [] {
            for track in background.replacementTracks {
                let trimmed = track.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let key = ReplacementTrackKey(languageCode: track.languageCode)
                if !tracksOnLine.contains(key) { tracksOnLine.append(key) }
                backingByTrack[key, default: []].append(ReplacementBackingRow(
                    begin: background.isSynchronized ? background.timestamp : nil,
                    end: background.endTime,
                    text: trimmed,
                    syllables: track.syllables,
                    languageCode: track.languageCode
                ))
            }
        }
        for key in tracksOnLine {
            if rowsByTrack[key] == nil { order.append(key) }
            let primary = primaryByTrack[key]
            rowsByTrack[key, default: []].append(ReplacementRow(
                key: lineKey,
                text: primary?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                syllables: primary?.syllables,
                languageCode: key.languageCode,
                backing: backingByTrack[key] ?? []
            ))
        }
    }

    private static func iTunesReplacementMetadata(
        order: [ReplacementTrackKey],
        rowsByTrack: [ReplacementTrackKey: [ReplacementRow]]
    ) -> String {
        let blocks = order.compactMap { trackKey -> String? in
            guard let rows = rowsByTrack[trackKey], !rows.isEmpty else { return nil }
            let langAttribute = trackKey.languageCode.map { " xml:lang=\"\(escapeXMLAttribute($0))\"" } ?? ""
            let entries = rows.map { row -> String in
                var parts: [String] = []
                if !row.text.isEmpty {
                    parts.append(annotationContent(row.text, syllables: row.syllables, languageCode: row.languageCode))
                }
                for bg in row.backing {
                    var attrs = "ttm:role=\"x-bg\""
                    if let begin = bg.begin { attrs += " begin=\"\(formatTimestamp(begin))\"" }
                    if let end = bg.end, bg.begin.map({ end >= $0 }) ?? true {
                        attrs += " end=\"\(formatTimestamp(end))\""
                    }
                    let bgContent = annotationContent(bg.text, syllables: bg.syllables, languageCode: bg.languageCode)
                    parts.append("<span \(attrs)>\(bgContent)</span>")
                }
                let endAttr = row.syllables?.last.flatMap { last in
                    last.endTiming == .inferred ? " end=\"\(formatTimestamp(last.end))\"" : nil
                } ?? ""
                return "            <text for=\"\(escapeXMLAttribute(row.key))\"\(endAttr)>\(parts.joined())</text>"
            }
            return """
                      <translation type="replacement"\(langAttribute)>
            \(entries.joined(separator: "\n"))
                      </translation>
            """
        }
        return """
              <iTunesMetadata xmlns="http://music.apple.com/lyric-ttml-internal">
                <translations>
        \(blocks.joined(separator: "\n"))
                </translations>
              </iTunesMetadata>
        """
    }

    private static func syllableSpans(
        _ syllables: [LyricSyllable]?,
        lineLanguageCode: String?,
        indent: String
    ) -> [String] {
        guard let syllables else { return [] }
        return syllables.map { syllable in
            var attributes = "begin=\"\(formatTimestamp(syllable.start))\""
            if syllable.endTiming == .explicit, syllable.end >= syllable.start {
                attributes += " end=\"\(formatTimestamp(syllable.end))\""
            }
            if let syllableLanguageCode = syllable.languageCode,
               syllableLanguageCode != lineLanguageCode {
                attributes += " xml:lang=\"\(escapeXMLAttribute(syllableLanguageCode))\""
            }
            return "\(indent)<span \(attributes)>\(escapeTTMLText(syllable.text))</span>"
        }
    }

    private static func annotationContent(
        _ text: String,
        syllables: [LyricSyllable]?,
        languageCode: String?
    ) -> String {
        guard let syllables, !syllables.isEmpty,
              syllables.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines) == text
        else { return escapeTTMLText(text) }
        return syllableSpans(syllables, lineLanguageCode: languageCode, indent: "").joined()
    }

    private static func subtitleTranslationSpans(
        in line: LyricLine,
        lineLanguageCode: String?,
        indent: String
    ) -> [String] {
        line.subtitleTranslations.compactMap { translation in
            let text = translation.text.trimmingCharacters(in: .whitespaces)
            guard text.contains(where: { !$0.isWhitespace }) else { return nil }
            var attributes = "ttm:role=\"x-translation\""
            if let languageCode = translation.languageCode,
               languageCode != lineLanguageCode {
                attributes += " xml:lang=\"\(escapeXMLAttribute(languageCode))\""
            } else if translation.languageCode == nil, lineLanguageCode != nil {
                attributes += " xml:lang=\"\""
            }
            if let last = translation.syllables?.last, last.endTiming == .inferred {
                attributes += " end=\"\(formatTimestamp(last.end))\""
            }
            let content = annotationContent(text, syllables: translation.syllables, languageCode: translation.languageCode)
            return "\(indent)<span \(attributes)>\(content)</span>"
        }
    }

    private static func romanizationSpans(in line: LyricLine, indent: String) -> [String] {
        line.allTransliterations.compactMap { reading in
            let text = reading.text.trimmingCharacters(in: .whitespaces)
            guard text.contains(where: { !$0.isWhitespace }) else { return nil }
            var attributes = "ttm:role=\"x-roman\""
            if let languageCode = reading.languageCode, !languageCode.isEmpty {
                attributes += " xml:lang=\"\(escapeXMLAttribute(languageCode))\""
            }
            if let last = reading.syllables?.last, last.endTiming == .inferred {
                attributes += " end=\"\(formatTimestamp(last.end))\""
            }
            let content = annotationContent(text, syllables: reading.syllables, languageCode: reading.languageCode)
            return "\(indent)<span \(attributes)>\(content)</span>"
        }
    }

    private static func backgroundSpan(
        _ line: LyricLine,
        parentLanguageCode: String?,
        indent: String
    ) -> String {
        var attributes = "ttm:role=\"x-bg\""
        if line.isSynchronized {
            attributes += " begin=\"\(formatTimestamp(line.timestamp))\""
        }
        if let end = line.endTime, end >= line.timestamp {
            attributes += " end=\"\(formatTimestamp(end))\""
        }
        let languageCode = line.languageCode
        if let languageCode, languageCode != parentLanguageCode {
            attributes += " xml:lang=\"\(escapeXMLAttribute(languageCode))\""
        }

        let childIndent = indent + "  "
        let syllableLine = syllableSpans(
            line.syllables,
            lineLanguageCode: languageCode ?? parentLanguageCode,
            indent: ""
        ).joined()
        var children: [String] = syllableLine.isEmpty ? [] : [childIndent + syllableLine]
        children += subtitleTranslationSpans(
            in: line,
            lineLanguageCode: languageCode ?? parentLanguageCode,
            indent: childIndent
        )
        children += romanizationSpans(in: line, indent: childIndent)

        let text = line.text.trimmingCharacters(in: .whitespaces)
        guard !children.isEmpty else {
            return "\(indent)<span \(attributes)>\(escapeTTMLText(text))</span>"
        }
        let inlineText = line.syllables?.isEmpty == false ? "" : escapeTTMLText(text)
        return """
        \(indent)<span \(attributes)>\(inlineText)
        \(children.joined(separator: "\n"))
        \(indent)</span>
        """
    }

    private static func formatTimestamp(_ time: TimeInterval) -> String {
        let milliseconds = max(0, (time * 1_000).rounded()).finiteInt()
        let hours = milliseconds / 3_600_000
        let minutes = (milliseconds % 3_600_000) / 60_000
        let seconds = (milliseconds % 60_000) / 1_000
        let fraction = milliseconds % 1_000
        return String(format: "%02d:%02d:%02d.%03d", hours, minutes, seconds, fraction)
    }

    private static func escapeXMLAttribute(_ text: String) -> String {
        escapeTTMLText(text, attribute: true)
    }

    private static func escapeTTMLText(_ text: String, attribute: Bool = false) -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        let scalars = text.unicodeScalars
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            scalars.formIndex(after: &index)
            switch scalar {
            case "\r", "\n":
                if scalar == "\r", index < scalars.endIndex, scalars[index] == "\n" {
                    scalars.formIndex(after: &index)
                }
                result += attribute ? "&#xA;" : "<br/>"
            case "\t" where attribute: result += "&#x9;"
            case "\"" where attribute: result += "&quot;"
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            default:
                // XML 1.0 不能通过字符引用保留这些控制符。
                if (scalar.value < 0x20 && scalar != "\t") || scalar == "\u{FFFE}" || scalar == "\u{FFFF}" {
                    continue
                }
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}

/// Parses W3C / Apple Music TTML time expressions (`ms`, `s`, `m`, `h`, `f`, `t`,
/// `HH:MM:SS.mmm`, and SMPTE `HH:MM:SS:FF.subframe` clocks).
struct TTMLClockParameters {
    let nominalFrames: Double
    let frames: Double
    let subframes: Double
    let ticks: Double

    init(attributes: [String: String] = [:], attributeLookup: (String, [String: String]) -> String? = { _, _ in nil }) {
        func positive(_ key: String) -> Double? {
            guard let value = attributeLookup(key, attributes).flatMap(Int.init), value > 0 else { return nil }
            return Double(value)
        }
        let specifiedFrames = positive("frameRate")
        nominalFrames = specifiedFrames ?? 30
        subframes = positive("subFrameRate") ?? 1
        let multiplier = attributeLookup("frameRateMultiplier", attributes)?
            .split(whereSeparator: \.isWhitespace)
        if let multiplier, multiplier.count == 2,
           let numerator = Int(multiplier[0]), numerator > 0,
           let denominator = Int(multiplier[1]), denominator > 0 {
            frames = nominalFrames * Double(numerator) / Double(denominator)
        } else {
            frames = nominalFrames
        }
        let defaultTicks = specifiedFrames != nil ? frames * subframes : 1
        ticks = positive("tickRate") ?? defaultTicks
    }

    func parseTimestamp(_ rawValue: String) -> TimeInterval? {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !value.isEmpty else { return nil }

        let units: [(suffix: String, multiplier: Double)] = [
            ("ms", 0.001), ("h", 3_600), ("m", 60), ("s", 1),
            ("f", 1 / frames), ("t", 1 / ticks),
        ]
        for unit in units where value.hasSuffix(unit.suffix) {
            guard let amount = Double(value.dropLast(unit.suffix.count)) else { return nil }
            return Self.validatedTime(amount * unit.multiplier)
        }

        let components = value
            .replacingOccurrences(of: ",", with: ".")
            .split(separator: ":", omittingEmptySubsequences: false)
        if components.count == 4 {
            let frameParts = components[3].split(separator: ".", omittingEmptySubsequences: false)
            guard let hours = Int(components[0]), hours >= 0,
                  let mins = Int(components[1]), (0..<60).contains(mins),
                  let secs = Int(components[2]), (0..<60).contains(secs),
                  (1...2).contains(frameParts.count),
                  let frame = Int(frameParts[0]), (0..<nominalFrames).contains(Double(frame)) else { return nil }
            let subframe = frameParts.count == 2 ? Int(frameParts[1]) : 0
            guard let subframe, (0..<subframes).contains(Double(subframe)) else { return nil }
            let seconds = Double(hours) * 3600 + Double(mins * 60 + secs)
            return Self.validatedTime(seconds + (Double(frame) + Double(subframe) / subframes) / frames)
        }
        guard (1...3).contains(components.count),
              let last = components.last.flatMap({ Double($0) }),
              last >= 0 else { return nil }

        let result: Double
        switch components.count {
        case 1:
            result = last
        case 2:
            guard let minutes = Double(components[0]), minutes >= 0, last < 60 else { return nil }
            result = minutes * 60 + last
        case 3:
            guard let hours = Double(components[0]), hours >= 0,
                  let minutes = Double(components[1]), (0..<60).contains(minutes),
                  last < 60 else { return nil }
            result = hours * 3_600 + minutes * 60 + last
        default:
            return nil
        }
        return Self.validatedTime(result)
    }

    private static func validatedTime(_ value: TimeInterval) -> TimeInterval? {
        guard value.isFinite, value >= 0, value <= 7 * 24 * 3_600 else { return nil }
        return value
    }
}
