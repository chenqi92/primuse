import PrimuseKit
import SwiftUI

// MARK: - 首页「有声书」挑哪几本

extension HomeAudiobooksSection {
    /// 挑书用到的输入:书架是哪一份,首页编辑里的挑选与书架顺序,放几本,要不要让开在听的书。
    struct SelectionInputs: Equatable {
        let snapshotGeneration: UInt
        let selectionRawValue: String
        let shelfOrderRawValue: String
        let limit: Int
        let excludesInProgressWhenAutomatic: Bool
    }

    /// 这一排的书:没挑过时按书架顺序(「在听的书」开着时去掉听到一半的),挑过就照挑选来,最多 `limit` 本。
    /// 给了 `generation` 时同一份书架、同样的挑选只挑一次:首页整页重画(后台里也会)时不再把全部书复制、重排一遍。
    static func resolvedEntries(
        _ snapshot: SpokenWordLibrarySnapshot,
        generation: UInt?,
        cache: ObservedDerivation<SelectionInputs, [SpokenWordLibrarySnapshot.Entry]>,
        selectionRawValue: String,
        shelfOrderRawValue: String,
        limit: Int,
        excludesInProgressWhenAutomatic: Bool
    ) -> [SpokenWordLibrarySnapshot.Entry] {
        let resolve = {
            let selection = HomeSpotlightSelection.decode(selectionRawValue)
            let entries = snapshot.allEntries(shelfOrder: shelfOrderRawValue)
            let candidates = selection.isAutomatic && excludesInProgressWhenAutomatic
                ? entries.filter { !$0.book.isInProgress }
                : entries
            return selection.resolve(
                candidates, limit: limit, id: \.id, name: \.book.title, lastListenedAt: \.book.lastListenedAt
            )
        }
        guard let generation else { return resolve() }
        let inputs = SelectionInputs(
            snapshotGeneration: generation, selectionRawValue: selectionRawValue, shelfOrderRawValue: shelfOrderRawValue,
            limit: limit, excludesInProgressWhenAutomatic: excludesInProgressWhenAutomatic
        )
        return cache.value(for: inputs, compute: resolve)
    }
}
