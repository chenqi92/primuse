import Foundation

/// Apple TV 顶栏上的一级页。
///
/// 顺序与显隐按 rawValue 存盘,所以 case 名一旦发布就不能改:读回来认不出的
/// 名字会被丢掉,而不是让整份配置解不出来退回默认。设置不在这里 —— 它是顶栏
/// 右上角的独立按钮(侧栏里固定在最下面),永远在,用户不会把自己关在设置外面。
/// 「正在播放」以前也是一页(存盘名 `nowPlaying`),现在由顶栏的迷你播放器和侧栏里的
/// 「正在播放」打开,旧配置里的这一项按认不出的名字丢掉。
public enum TVTabBarItem: String, CaseIterable, Codable, Hashable, Sendable {
    case home
    case library
    case radio
    case spokenWord
    /// 订阅的播客。默认收起,在设置里打开;没订阅时这一页就是发现。
    case podcasts
    case playlists
    case sources
    case search

    /// 电台没有台、有声没有内容时,这一页本来就不出现
    /// (`TVRoot.isTabAvailable(_:)`)。用户打开了它也不一定看得到。
    public var dependsOnContent: Bool {
        switch self {
        case .radio, .spokenWord: true
        default: false
        }
    }
}

/// 电视顶栏的顺序与显隐。整份存成一个 JSON 字符串;没改过(或恢复默认)时存空串。
public struct TVTabBarConfiguration: Equatable, Sendable {
    public static let storageKey = "primuse.tv.tabBar.v1"

    /// 与 iPhone / iPad / Mac 一致:首页、音乐、电台、有声、播客,再是电视端自己的几页。
    public static let defaultOrder: [TVTabBarItem] = [
        .home, .library, .radio, .spokenWord, .podcasts, .playlists, .sources, .search,
    ]

    /// 默认收起的页。播客要先订阅才有东西听,用的人自己打开。
    public static let defaultHidden: Set<TVTabBarItem> = [.podcasts]

    public static let `default` = TVTabBarConfiguration(order: defaultOrder, hidden: defaultHidden)

    /// 全部页面,按用户排的顺序(含被隐藏的)。
    public private(set) var order: [TVTabBarItem]
    public private(set) var hidden: Set<TVTabBarItem>

    public init(order: [TVTabBarItem], hidden: Set<TVTabBarItem>) {
        self.order = Self.completedOrder(order)
        self.hidden = hidden
        ensureReachablePage()
    }

    // MARK: 存取

    public static func decode(_ rawValue: String) -> TVTabBarConfiguration {
        guard !rawValue.isEmpty,
              let data = rawValue.data(using: .utf8),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else {
            return .default
        }
        // 按字符串解:以后删掉的页面、别的版本写进来的新页面都只丢那一项。
        let order = stored.order.compactMap(TVTabBarItem.init(rawValue:))
        var hidden = Set(stored.hidden.compactMap(TVTabBarItem.init(rawValue:)))
        // 存盘时还没有这一页(新版本才加的默认收起页):照默认收起,别凭空多出一页。
        let storedNames = Set(stored.order)
        hidden.formUnion(defaultHidden.filter { !storedNames.contains($0.rawValue) })
        return TVTabBarConfiguration(order: order, hidden: hidden)
    }

    /// 默认配置编成空串:「恢复默认」之后以后版本改默认顺序也能跟上。
    public func encoded() -> String {
        guard !isDefault else { return "" }
        let stored = Stored(
            order: order.map(\.rawValue),
            hidden: order.filter { hidden.contains($0) }.map(\.rawValue)
        )
        guard let data = try? JSONEncoder().encode(stored) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    public var isDefault: Bool { self == .default }

    private struct Stored: Codable {
        var order: [String]
        var hidden: [String]
    }

    // MARK: 查询

    public func isShown(_ item: TVTabBarItem) -> Bool { !hidden.contains(item) }

    /// 顶栏上真正出现的页:用户打开的、且当下有内容可看的。
    /// 永远至少有一页(不依赖内容的页至少留一个打开,见 `canHide`)。
    public func visibleItems(isAvailable: (TVTabBarItem) -> Bool) -> [TVTabBarItem] {
        let items = order.filter { isShown($0) && isAvailable($0) }
        if !items.isEmpty { return items }
        // 只有存盘被写坏才会走到这里;宁可多出一页也不能让顶栏空掉。
        return [order.first { !$0.dependsOnContent } ?? .library]
    }

    /// 能不能关掉这一页。不依赖内容的页至少要留一个打开:否则电台删空、有声没内容时
    /// 顶栏上就只剩设置按钮了。
    public func canHide(_ item: TVTabBarItem) -> Bool {
        guard isShown(item) else { return false }
        guard !item.dependsOnContent else { return true }
        return order.contains { $0 != item && !$0.dependsOnContent && isShown($0) }
    }

    public func canMove(_ item: TVTabBarItem, by offset: Int) -> Bool {
        guard let index = order.firstIndex(of: item) else { return false }
        return order.indices.contains(index + offset) && offset != 0
    }

    /// 冷启动停在哪一页(`landing`),以及内容到了以后要不要再切过去(`pending`)。
    ///
    /// 用户排在最前面的那一页要看内容(电台没有台、有声没有内容时那一页暂时不出现):先停在第一个
    /// 不看内容的页,内容一到、用户还没动过就切过去。系统侧栏里搜索固定在最上面、不参与排序,
    /// 也不当冷启动的落地页(一进来就是输入框);侧栏里除了搜索都看内容时才落在搜索上。
    public func launchTabs(for style: TVNavigationStyle) -> (landing: TVTabBarItem, pending: TVTabBarItem?) {
        let candidates = order.filter { isShown($0) && (style == .classic || $0 != .search) }
        let landing = candidates.first { !$0.dependsOnContent } ?? (style == .sidebar ? .search : .home)
        let pending = candidates.first.flatMap { $0.dependsOnContent ? $0 : nil }
        return (landing, pending)
    }

    // MARK: 修改

    /// 打开或关掉一页。关不掉(最后一个不依赖内容的页)时返回 false、不改。
    @discardableResult
    public mutating func setShown(_ shown: Bool, for item: TVTabBarItem) -> Bool {
        if shown {
            hidden.remove(item)
            return true
        }
        guard canHide(item) else { return false }
        hidden.insert(item)
        return true
    }

    /// 往前(负数)或往后(正数)挪几格;挪出边界时夹在首尾。
    public mutating func move(_ item: TVTabBarItem, by offset: Int) {
        guard let index = order.firstIndex(of: item) else { return }
        let target = min(max(index + offset, 0), order.count - 1)
        guard target != index else { return }
        order.remove(at: index)
        order.insert(item, at: target)
    }

    // MARK: 归一

    /// 去重,再把存盘里没有的页(新版本加的)插回默认顺序里它前一个邻居的后面。
    private static func completedOrder(_ stored: [TVTabBarItem]) -> [TVTabBarItem] {
        var seen = Set<TVTabBarItem>()
        var order = stored.filter { seen.insert($0).inserted }
        for (defaultIndex, item) in defaultOrder.enumerated() where !seen.contains(item) {
            let anchor = defaultOrder[..<defaultIndex].reversed().first { seen.contains($0) }
            let insertAt = anchor.flatMap { order.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            order.insert(item, at: insertAt)
            seen.insert(item)
        }
        return order
    }

    private mutating func ensureReachablePage() {
        guard !order.contains(where: { !$0.dependsOnContent && isShown($0) }),
              let first = order.first(where: { !$0.dependsOnContent }) else { return }
        hidden.remove(first)
    }
}

/// Apple TV 一级页之间换页时怎么过渡(经典顶栏)。播放页不是一页,由当前这一层盖上来,不走这里。
public enum TVPageTransition: Equatable, Sendable {
    /// 直接换(减弱动态效果)。
    case none
    /// 顶栏上横着换:往后(顶栏右边)换时新页从后面那一侧滑进来、旧页往前面那一侧退。
    case slide(forward: Bool)
}

public enum TVPageTransitionPolicy {
    /// - Parameters:
    ///   - order: 顶栏上此刻的顺序;不在里面的页(刚被收起的电台、有声)按默认顺序比前后。
    public static func transition(
        from: TVTabBarItem,
        to: TVTabBarItem,
        order: [TVTabBarItem],
        reduceMotion: Bool
    ) -> TVPageTransition {
        guard from != to, !reduceMotion else { return .none }
        if let fromIndex = order.firstIndex(of: from), let toIndex = order.firstIndex(of: to) {
            return .slide(forward: toIndex > fromIndex)
        }
        let fallback = TVTabBarConfiguration.defaultOrder
        let fromIndex = fallback.firstIndex(of: from) ?? 0
        let toIndex = fallback.firstIndex(of: to) ?? 0
        return .slide(forward: toIndex >= fromIndex)
    }
}
