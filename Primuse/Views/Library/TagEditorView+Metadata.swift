import Foundation
import PrimuseKit

extension TagEditorView {
    static func metadataEdits(for song: Song, fileName: String, fields: [(TagCleanupField, String)]) -> [TagCleanupProposal] {
        let original = BatchTagEditService.cleanupSong(song)
        return fields.compactMap { field, text in
            let old = field == .year ? song.releaseDateText : original.value(of: field)
            let entered = trimmedOrNil(text)
            guard entered != trimmedOrNil(old ?? "") else { return nil }
            let value: String?
            switch field {
            case .title: value = entered ?? trimmedOrNil(fileName) ?? old
            case .year:
                let parsed = ScrapeManualMetadataForm.parse(text, for: .year)
                guard parsed.error == nil else { return nil }
                value = parsed.value
            case .trackNumber, .discNumber: value = entered.flatMap(Int.init).map(String.init)
            default: value = entered
            }
            guard value != old else { return nil }
            return TagCleanupProposal(songID: song.id, field: field, oldValue: old, newValue: value, reason: .assistant)
        }
    }

    static func trimmedOrNil(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
