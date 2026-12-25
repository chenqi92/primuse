import Foundation
import os

// MARK: - 同一个文件夹里的歌只拿路径比一次标签

/// 按路径寻址的源里,各个文件夹归哪个标签:比过一次就记着,`SpokenWordFolderRules` 的各份拷贝共用这一份。
///
/// 比一次要把路径拆成一级一级、统一写法,再对着各个标签看,十来微秒,中文路径要几十微秒。扫描、补读标签每提交一批一两千首,
/// 新旧两行各要问「看不看得见」「算哪一类」,歌单一次几千首也逐首问,都在主线程上;它们往往只在一两百个文件夹里。标签是值,
/// 换了标签就是另一份规则,记着的答案不会过时。
final class SpokenWordFolderAnswers: Equatable, Sendable {
    /// 记满就清掉重来:整库走一遍时同一个文件夹的歌多半挨着,不用把几万个文件夹都留在内存里。
    private static let capacity = 2_048

    private struct State {
        var count = 0
        /// 源 → 文件夹(路径到最后一个斜杠为止)→ 类别。
        var kinds: [String: [Substring: ListeningContentKind?]] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// 外层 nil:还没比过。
    func kind(sourceID: String, folder: Substring) -> ListeningContentKind?? {
        state.withLock { $0.kinds[sourceID]?[folder] }
    }

    func note(_ kind: ListeningContentKind?, sourceID: String, folder: Substring) {
        state.withLock { state in
            if state.count >= Self.capacity { state = State() }
            if state.kinds[sourceID, default: [:]].updateValue(kind, forKey: folder) == nil { state.count += 1 }
        }
    }

    /// 只是记着的答案,不是规则的一部分:两份规则相不相同不看它。
    static func == (lhs: SpokenWordFolderAnswers, rhs: SpokenWordFolderAnswers) -> Bool { true }
}

extension LibraryFolderPathPolicy {
    /// 路径里到最后一个斜杠为止的那一段:文件名换成别的,`placement(for:)` 给的根也不会变。文件名自己会左右结果时 nil,
    /// 那样的照旧拿整条路径去比:
    /// - 以点开头的(`.`、`..`、`.cache`)、不带点的(`cache`、`Caches` 这些系统目录的名字);
    /// - 可能与某个根同名的:根的名字带点(「Live.2019」),文件的后缀又和它一样(`dottedRootEndings`);
    /// - 斜杠和旁边的组合附标并成了一个字,按字拆路径时不在这里断开;
    /// - 不按原样比的写法里,带 `?`、`#`、`%`、`\`、`@` 或控制字符的。
    func folderPart(of filePath: String, dottedRootEndings: Set<String>) -> Substring? {
        let bytes = filePath.utf8
        guard let slash = bytes.lastIndex(of: UInt8(ascii: "/")) else { return nil }
        let nameStart = bytes.index(after: slash)
        let name = bytes[nameStart...]
        guard let first = name.first, first != UInt8(ascii: "."),
              let dot = name.lastIndex(of: UInt8(ascii: ".")) else { return nil }
        let isLegacy = encoding == .legacyNormalized
        var isASCII = true
        for byte in name {
            switch byte {
            case 0:
                return nil
            case 0x80...:
                isASCII = false
            case ..<0x20, 0x7F, UInt8(ascii: "?"), UInt8(ascii: "#"), UInt8(ascii: "%"), UInt8(ascii: "\\"), UInt8(ascii: "@"):
                if isLegacy { return nil }
            default:
                break
            }
        }
        let isBesideASCII = slash == bytes.startIndex || bytes[bytes.index(before: slash)] < 0x80
        if first >= 0x80 || !isBesideASCII, filePath[slash] != "/" { return nil }
        if isLegacy, !isASCII,
           filePath[nameStart...].unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return nil }
        if !dottedRootEndings.isEmpty {
            let ending = filePath[bytes.index(after: dot)...]
            guard ending.utf8.allSatisfy({ Self.isPlainEndingByte($0) }),
                  !dottedRootEndings.contains(ending.lowercased()) else { return nil }
        }
        return filePath[..<slash]
    }

    private static func isPlainEndingByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"): true
        default: false
        }
    }

    /// 名字里带点的根各自最后一个点之后的那一截。绝大多数是空的。
    var dottedRootEndings: Set<String> {
        Set(scanRoots.compactMap { root in
            let bytes = root.identityPath.utf8
            let name = bytes[(bytes.lastIndex(of: UInt8(ascii: "/")).map { bytes.index(after: $0) } ?? bytes.startIndex)...]
            return name.lastIndex(of: UInt8(ascii: ".")).map { String(root.identityPath[bytes.index(after: $0)...]) }
        })
    }
}

#if DEBUG
/// 测试:一段同步的活里拿路径比了几次文件夹标签。只数在 `during` 里跑的,同时在别的线程上跑的不混进来。
public enum SpokenWordFolderMatches {
    @TaskLocal private static var tally: OSAllocatedUnfairLock<Int>?

    public static func during<T>(_ body: () throws -> T) rethrows -> (value: T, matches: Int) {
        let counter = OSAllocatedUnfairLock(initialState: 0)
        let value = try $tally.withValue(counter) { try body() }
        return (value, counter.withLock { $0 })
    }

    static func note() { tally?.withLock { $0 += 1 } }
}
#endif
