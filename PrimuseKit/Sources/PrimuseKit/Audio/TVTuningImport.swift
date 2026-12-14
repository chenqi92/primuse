import Foundation

/// REW's generic text export prepends measurement metadata and pads the filter bank with None.
/// The APO parser remains strict about commands and filter shapes we cannot reproduce.
public enum TVTuningImport {
    public static func parse(_ text: String, sampleRate: Double) throws -> ParametricEQ {
        guard text.utf8.count <= EqualizerAPOParser.maximumBytes else { throw PEQImportError.tooLarge }
        var lines = text.replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        if let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
           lines[first].trimmingCharacters(in: .whitespaces).lowercased() == "filter settings file" {
            lines[first] = ""
            let headers = ["room eq ", "dated:", "notes:", "equaliser:", "equalizer:", "target level:"]
            for i in (first + 1)..<lines.count {
                let line = lines[i].trimmingCharacters(in: .whitespaces).lowercased()
                if line.hasPrefix("filter") || line.hasPrefix("preamp:") { break }
                if line.contains(":"), !headers.contains(where: line.hasPrefix), !line.hasPrefix("#") {
                    throw PEQImportError.unsupportedLine(i + 1)
                }
                lines[i] = ""
            }
        }
        for i in lines.indices where lines[i].range(
            of: #"^\s*Filter\s+\d+\s*:\s*(?:ON|OFF)\s+None\s*$"#,
            options: [.regularExpression, .caseInsensitive]) != nil {
            lines[i] = ""
        }
        let eq = try EqualizerAPOParser.parse(lines.joined(separator: "\n"))
        guard eq.filters.allSatisfy({ !$0.enabled || $0.frequency < sampleRate / 2 }) else {
            throw PEQImportError.invalidValue(0)
        }
        return eq
    }
}
