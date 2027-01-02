import Foundation
import PrimuseKit
import SwiftUI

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

    // MARK: - 艺术家与专辑艺术家

    /// 改艺术家。专辑艺术家和它一样时跟着一起变：多半是文件里没写、拿歌曲艺术家顶上的。两项都摆在眼前，
    /// 不想跟着变就单独改回去，保存时各写各的。
    func setArtist(_ value: String) {
        albumArtist = Self.albumArtist(following: albumArtist, artistChangedFrom: artist, to: value)
        artist = value
    }

    static func albumArtist(following albumArtist: String, artistChangedFrom old: String, to new: String) -> String {
        !old.isEmpty && albumArtist == old ? new : albumArtist
    }

    var artistText: Binding<String> {
        Binding(get: { artist }, set: { setArtist($0) })
    }

    /// 艺术家候选。已经填成候选值的那一项就不再重复列出来。
    private var artistCandidates: [String] {
        cachedArtistChips.filter { $0.lowercased() != artist.lowercased() }
    }

    var artistField: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                fieldLabel("tag_editor_artist")
                Spacer()
                if !artistCandidates.isEmpty {
                    Text("tag_editor_tap_candidate_hint")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            editableField(text: artistText, placeholder: "tag_editor_artist")

            chipRow(artistCandidates) { candidate in
                setArtist(candidate)
            }
        }
    }

    var albumArtistField: some View {
        VStack(alignment: .leading, spacing: 7) {
            fieldLabel("album_metadata_album_artist")
            editableField(text: $albumArtist, placeholder: "album_metadata_album_artist")
                .accessibilityIdentifier("tagEditor.albumArtist")
            Text("tag_editor_album_artist_hint")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    static func trimmedOrNil(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
