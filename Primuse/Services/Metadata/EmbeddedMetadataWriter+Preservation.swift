import Foundation
import PrimuseKit

/// 这次保存要改文件里的哪几项、改成什么。写入器按它把其余的标签还原成原来的字节
/// (见 `EmbeddedTagPreservation`、`TrailingTagPreservation`)。
extension EmbeddedMetadataEdits {
    /// `extended` 是算上备注的那一份(写入器把 `comment` 并进去之后的)。
    func changedTagFields(extended: ExtendedTagEdits) -> EmbeddedTagFields {
        var fields: EmbeddedTagFields = []
        if tags != nil {
            let names: [(TagMetadataWritebackField, EmbeddedTagFields)] = [
                (.title, .title), (.artist, .artist), (.albumArtist, .albumArtist), (.album, .album), (.genre, .genre),
                (.year, .year), (.trackNumber, .trackNumber), (.discNumber, .discNumber),
            ]
            for (field, tag) in names where writes(field) { fields.insert(tag) }
        }
        if lyrics != .keep { fields.insert(.lyrics) }
        if coverData != nil { fields.insert(.cover) }
        if extended.comment != .keep { fields.insert(.comment) }
        if extended.composer != .keep { fields.insert(.composer) }
        if extended.bpm != .keep { fields.insert(.bpm) }
        if extended.mood != .keep { fields.insert(.mood) }
        if extended.language != .keep { fields.insert(.language) }
        return fields
    }

    /// 文件末尾旧式标签里要改成的值。
    func trailingTagValues(extended: ExtendedTagEdits) -> TrailingTagPreservation.Values {
        var values = TrailingTagPreservation.Values(cover: coverData)
        if let tags {
            values.text[.title] = tags.title
            values.text[.artist] = tags.artist
            values.text[.albumArtist] = tags.albumArtist
            values.text[.album] = tags.albumTitle
            values.text[.genre] = tags.genre
            values.text[.year] = tags.year.map(String.init)
            values.text[.trackNumber] = tags.trackNumber.map(String.init)
            values.text[.discNumber] = tags.discNumber.map(String.init)
        }
        if case .set(let text) = lyrics { values.text[.lyrics] = text }
        if case .set(let text) = extended.comment { values.text[.comment] = text }
        if case .set(let text) = extended.composer { values.text[.composer] = text }
        if case .set(let bpm) = extended.bpm { values.text[.bpm] = bpm.flatMap { $0 > 0 ? String($0) : nil } }
        if case .set(let text) = extended.mood { values.text[.mood] = text }
        if case .set(let text) = extended.language { values.text[.language] = text }
        return values
    }
}
