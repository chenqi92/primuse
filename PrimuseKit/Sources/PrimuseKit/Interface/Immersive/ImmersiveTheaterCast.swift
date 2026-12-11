import Foundation

// MARK: - 角色与站位

public enum ImmersiveTheaterCharacter: String, CaseIterable, Sendable {
    /// 猿音：主唱，永远在中间。
    case yuanyin
    /// 小黑：鼓手、伴舞。
    case xiaohei
    /// 阿酒：施法打光。
    case ajiu
    /// 小火驴：节拍器、客串。
    case xiaohuolv
}

/// 四个站位：中间主唱、左右两侧、后排。
public enum ImmersiveTheaterSlot: String, CaseIterable, Sendable {
    case lead
    case left
    case right
    case back

    /// 前后：0 后排，2 最前。
    public var depth: Int {
        switch self {
        case .lead: 2
        case .left, .right: 1
        case .back: 0
        }
    }

    /// 在画面左半边（-1）、中间（0）还是右半边（1）。
    public var side: Double {
        switch self {
        case .lead: 0
        case .left: -1
        case .right, .back: 1
        }
    }
}

public enum ImmersiveTheaterPersonality: String, Sendable {
    /// 活泼：动作幅度 ×1.2。
    case lively
    /// 慵懒：动作幅度 ×0.72。
    case lazy

    public var amplitude: Double { self == .lively ? 1.2 : 0.72 }
}

/// 这首歌谁在场、站哪、什么性子。按歌名定种子，同一首每次都一样。
public enum ImmersiveTheaterCast {
    public struct Member: Equatable, Sendable {
        public var character: ImmersiveTheaterCharacter
        public var slot: ImmersiveTheaterSlot
        public var personality: ImmersiveTheaterPersonality
        /// 0…1，错开各自的小动作。
        public var phase: Double

        public init(
            character: ImmersiveTheaterCharacter,
            slot: ImmersiveTheaterSlot,
            personality: ImmersiveTheaterPersonality,
            phase: Double
        ) {
            self.character = character
            self.slot = slot
            self.personality = personality
            self.phase = phase
        }
    }

    /// 猿音总在场、站中间；另外三位按种子洗牌，来 1–3 位，站左、右、后排。返回的顺序是由后往前画的顺序。
    public static func plan(seed: UInt64) -> [Member] {
        var random = ImmersiveRandom(seed: seed ^ 0xC0FF_EE00_7EA7_E2A5)
        var others: [ImmersiveTheaterCharacter] = [.xiaohei, .ajiu, .xiaohuolv]
        shuffle(&others, random: &random)
        let count = 1 + Int(random.unit() * 3)
        var sides: [ImmersiveTheaterSlot] = [.left, .right]
        shuffle(&sides, random: &random)
        let slots = sides + [.back]
        var members: [Member] = []
        for character in ImmersiveTheaterCharacter.allCases {
            let lively = random.unit() < (character == .yuanyin ? 0.7 : 0.55)
            let slot: ImmersiveTheaterSlot
            if character == .yuanyin {
                slot = .lead
            } else if let index = others.firstIndex(of: character), index < min(count, 3) {
                slot = slots[index]
            } else {
                continue
            }
            var phaseRandom = ImmersiveRandom(seed: seed ^ ImmersiveRandom.seed(for: character.rawValue))
            members.append(Member(
                character: character,
                slot: slot,
                personality: lively ? .lively : .lazy,
                phase: phaseRandom.unit()
            ))
        }
        return members.sorted { lhs, rhs in
            if lhs.slot.depth != rhs.slot.depth { return lhs.slot.depth < rhs.slot.depth }
            return lhs.slot.side < rhs.slot.side
        }
    }

    static func shuffle<Element>(_ values: inout [Element], random: inout ImmersiveRandom) {
        guard values.count > 1 else { return }
        for index in stride(from: values.count - 1, to: 0, by: -1) {
            let other = min(Int(random.unit() * Double(index + 1)), index)
            values.swapAt(index, other)
        }
    }
}
