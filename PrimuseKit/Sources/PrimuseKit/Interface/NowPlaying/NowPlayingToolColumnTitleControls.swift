import Foundation

// MARK: - 侧边竖栏时歌名旁的两格

/// iPhone Duo 把播放页按钮排进系统竖栏那一列时(`NowPlayingBarToolColumnPolicy`),歌名旁边还能另放的两格。
/// rawValue 是配置里的键并经 iCloud 同步,发布后不能改名;「同一个按钮只留前面那格」按这里的先后。
public enum NowPlayingToolColumnTitleSlot: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case primary
    case secondary

    public var id: String { rawValue }
}

/// 竖栏那一列一开,歌名那一行只剩歌名:「歌名旁」那一格和别的按钮都排进竖栏,竖栏不够高时还会收进「更多」。
/// 这两格让用户把常点的(喜欢、评论……)留在歌名旁;默认都空着,和这个功能出现之前一样。
/// 放在这里的按钮竖栏里不再重复。只有竖版播放器的歌名那一行画这两格(外屏竖握、内屏分栏的左栏与竖握);
/// 手机横屏那一副骨架(外屏横握、内屏收起右栏)歌名那一行没有位置,这两颗照旧在竖栏里。
public struct NowPlayingToolColumnTitleControls: Equatable, Sendable {
    public typealias Slot = NowPlayingToolColumnTitleSlot

    /// 键名不带点号(见 #344 的教训)。
    public static let storageKey = "playerToolColumnTitleControls"
    public static let `default` = NowPlayingToolColumnTitleControls(stored: [:])

    private static let followHeaderToken = "@header"

    /// 位置 → 存下来的值:「@header」是跟封面那一面「歌名旁」那一格,空串是空着,其余是按钮名
    /// (认不出的名字原样保留)。只记和默认(空着)不同的格。
    private var stored: [String: String]

    private init(stored: [String: String]) {
        self.stored = stored
    }

    public static func decode(_ rawValue: String) -> NowPlayingToolColumnTitleControls {
        NowPlayingToolColumnTitleControls(stored: NowPlayingSurfaceStorage.decodeSlots(rawValue))
    }

    public func encoded() -> String {
        NowPlayingSurfaceStorage.encodeSlots(stored)
    }

    public var isDefault: Bool { stored.isEmpty }

    public func choice(in slot: Slot) -> NowPlayingSlotChoice {
        guard let raw = stored[slot.rawValue], !raw.isEmpty else { return .empty }
        if raw == Self.followHeaderToken { return .followHeader }
        return NowPlayingControlAction(rawValue: raw).map(NowPlayingSlotChoice.action) ?? .empty
    }

    /// 歌名旁不放的:隔空播放在竖栏下面一组有固定的位置,全屏键和竖栏里的全屏效果是同一件事。
    public static func allows(_ action: NowPlayingControlAction) -> Bool {
        action != .airPlay && action != .fullScreen
    }

    /// 封面那一面「歌名旁」那一格跟过来是什么(隔空播放、全屏键不跟过来,照旧在竖栏里)。
    public static func followedHeaderAction(_ header: NowPlayingControlAction?) -> NowPlayingControlAction? {
        header.flatMap { allows($0) ? $0 : nil }
    }

    /// 两格此刻实际摆的按钮。「跟歌名旁」跟的是 `layout` 歌名旁那一格;已经摆在播放键两端的不再放
    /// (就在下面那一行),同一个按钮出现两次只留前面那格。
    public func actions(in layout: NowPlayingControlLayout) -> [Slot: NowPlayingControlAction] {
        var seen = Set(NowPlayingControlSlot.transportEdges.compactMap { layout.action(in: $0) })
        var result: [Slot: NowPlayingControlAction] = [:]
        for slot in Slot.allCases {
            let action: NowPlayingControlAction?
            switch choice(in: slot) {
            case .followHeader: action = Self.followedHeaderAction(layout.action(in: .header))
            case .action(let picked): action = Self.allows(picked) ? picked : nil
            case .empty: action = nil
            }
            guard let action, !seen.contains(action) else { continue }
            seen.insert(action)
            result[slot] = action
        }
        return result
    }

    /// 从前往后排好的那几颗(播放页歌名旁照这个顺序画)。
    public func orderedActions(in layout: NowPlayingControlLayout) -> [NowPlayingControlAction] {
        let actions = actions(in: layout)
        return Slot.allCases.compactMap { actions[$0] }
    }

    public func canPlace(_ choice: NowPlayingSlotChoice, in slot: Slot) -> Bool {
        guard case .action(let action) = choice else { return true }
        return Self.allows(action)
    }

    /// 放不进去时原样返回。按钮(或「跟歌名旁」)原来在另一格时两格对调;只改动到的格,
    /// 另一格里认不出的名字原样留着。
    public func placing(_ choice: NowPlayingSlotChoice, in slot: Slot) -> NowPlayingToolColumnTitleControls {
        guard canPlace(choice, in: slot) else { return self }
        var stored = self.stored
        if choice != .empty,
           let from = Slot.allCases.first(where: { $0 != slot && self.choice(in: $0) == choice }) {
            Self.store(self.choice(in: slot), in: from, into: &stored)
        }
        Self.store(choice, in: slot, into: &stored)
        return NowPlayingToolColumnTitleControls(stored: stored)
    }

    private static func store(_ choice: NowPlayingSlotChoice, in slot: Slot, into stored: inout [String: String]) {
        switch choice {
        case .followHeader: stored[slot.rawValue] = followHeaderToken
        case .action(let action): stored[slot.rawValue] = action.rawValue
        case .empty: stored.removeValue(forKey: slot.rawValue)
        }
    }
}
