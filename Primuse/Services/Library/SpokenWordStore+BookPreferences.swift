import Foundation
import PrimuseKit

extension SpokenWordStore {
    /// 只记在本机的按书设置跟着书换 id:跳过片头片尾、音效、章节顺序(#573)。
    static func carryDeviceBookPreferences(renames: [String: String]) {
        SpokenWordIntroOutroPreferences.shared.carryBookState(renames: renames)
        SpokenWordAudioEffectsPreferences.shared.carryBookState(renames: renames)
        SpokenWordChapterOrderStore.shared.carryBooks(renames: renames)
    }
}
