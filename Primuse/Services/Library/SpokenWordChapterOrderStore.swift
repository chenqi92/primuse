import Foundation
import Observation
import PrimuseKit

/// 每本有声书各自的章节顺序(#573):本来的顺序、按标题,或者自己拖出来的。
///
/// 分书(`SpokenWordBookGrouping`)在哪个线程都读 PrimuseKit 里那一份
/// (`SpokenWordBookChapterOrders`),这里是界面看的那一份,改的时候两边一起换。
/// 只记在本机,和本地播客节目的单集排法一样不进 iCloud:书 id 由各台设备自己的曲库分组得出。
@MainActor
@Observable
final class SpokenWordChapterOrderStore {
    private(set) var settingsByBookID: SpokenWordBookChapterOrders.Table
    /// 每改一次加一。书架按它判断分好的书还能不能接着用(`SpokenWordCatalogShelf.groupingRevision`)。
    private(set) var revision = 0

    init() {
        settingsByBookID = SpokenWordBookChapterOrders.current
    }
}

extension SpokenWordChapterOrderStore {
    static let shared = SpokenWordChapterOrderStore()

    func settings(for bookID: String) -> SpokenWordChapterOrderSettings {
        settingsByBookID[bookID] ?? .default
    }

    func update(_ bookID: String, _ change: (inout SpokenWordChapterOrderSettings) -> Void) {
        var settings = settings(for: bookID)
        change(&settings)
        var next = settingsByBookID
        next[bookID] = settings == .default ? nil : settings
        adopt(next)
    }

    /// 存下拖出来的顺序,并换成「自定义顺序」。
    func saveCustomOrder(_ ids: [String], for bookID: String) {
        update(bookID) {
            $0.customOrder = ids
            $0.order = .custom
        }
    }

    /// 书换了 id(读出标签后分组变了,old → new):顺序跟到新 id 上。新 id 已经有自己的
    /// 顺序时那是之后才设的,留着它。
    func carryBooks(renames: [String: String]) {
        var next = settingsByBookID
        for oldID in renames.keys.sorted() {
            guard let newID = renames[oldID], !newID.isEmpty,
                  let settings = next.removeValue(forKey: oldID) else { continue }
            if next[newID] == nil { next[newID] = settings }
        }
        adopt(next)
    }

    private func adopt(_ next: SpokenWordBookChapterOrders.Table) {
        guard next != settingsByBookID else { return }
        settingsByBookID = next
        revision &+= 1
        SpokenWordBookChapterOrders.replace(with: next)
        // 书架、详情页、播放页、CarPlay、电视都按有声内容那份账的修订号重读分好的书;
        // 顺序本身不进有声同步文档。
        SpokenWordStore.shared.didChange(cloud: nil)
    }
}
