import Foundation

/// 名字(专辑标题、艺人名)的二进制排序键:纯函数,输入只有字符串本身,按字节比较就是名字的先后。
/// 存进目录的 `album.titleSortKey` / `artist.nameSortKey`,索引按它排(`album_k_title`、`artist_k_name`),
/// 所以索引里没有任何系统的比较规则,系统的 `localizedCompare` 自不自洽都碰不到它,也不会因系统或语言变化而失效。
///
/// 键由三层拼成,层与层之间用 0x00 隔开(每一层里的字节都不小于 0x02,首层里没有控制字符):
/// 1. 首字节 + 主层:首字节是首字母桶(`#` 排最前,其后 A 到 Z:数字与符号开头的名字仍排在字母前面,与以前的先后一样);
///    主层是 `LibraryCollationPolicy.songTitleKey` 的读音文本(拉丁字母原样小写,汉字、假名、谚文、西里尔等按读音转写,
///    大小写、重音、全半角都抹掉),所以 "Beyond" 和同读音的汉字名字落在同一个字母下面,各文字不再各占一大块。
/// 2. 次层:重音、组合符号(规范分解后的组合标记及其位置):只差重音的两个名字,没有重音的排前面。
/// 3. 三层:每个字符是否大写(7 位一组):只差大小写的两个名字,小写排前面(与 `localizedCompare` 一样)。
/// 键相同的两个名字就是「比较器判等」的一对(全半角、组合字符的两种写法、可忽略的控制字符),由调用方按行号、先后兜底。
///
/// 转写这一步(`applyingTransform(.toLatin)`)是系统自带的数据,系统升级后个别字的读音可能变:这样存下来的键就过时了,
/// 过时的键仍然是一致的 BINARY 索引(只是个别名字的位置略有出入),不会让写入失败。靠 `generation`(版本号 + 一组探针串的
/// 指纹)发现:指纹变了,后台把所有行的键重算一遍(`LibraryCatalog+NameSortKeys.swift`)。
public enum LibrarySortKey {
    /// 键的算法版本:改了算法(不是系统数据变了)就加一,所有存下来的键重算。
    public static let version = 1

    /// 只取名字开头这么多个字符(去掉首尾空白之后)。再长的名字前面全相同的极少,它们并列、按行号排。
    static let maximumScalars = 256

    /// 一个名字的键。空名字(去掉空白与控制字符之后什么也没有)只有一个字节 0:排在所有名字前面。
    public static func nameKey(for name: String) -> Data {
        // 数组(不是 `String.UnicodeScalarView`):下面按个数去掉开头、截断,要整数下标。
        var scalars = Array(name.unicodeScalars).filter { $0.properties.generalCategory != .control }
        while let last = scalars.last, last.properties.isWhitespace { scalars.removeLast() }
        if let start = scalars.firstIndex(where: { !$0.properties.isWhitespace }) {
            scalars.removeFirst(start)
        } else {
            return Data([0])
        }
        if scalars.count > maximumScalars { scalars.removeLast(scalars.count - maximumScalars) }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        let text = String(view)

        let reading = LibraryCollationPolicy.songTitleKey(for: text.precomposedStringWithCanonicalMapping)
        let bucketCount = LibraryCollationPolicy.letterBuckets.count + 1
        // 读音文本为空时 `songTitleKey` 给的是排最后的占位键(`trailingKey`):这里不要占位的字节,只留首字节。
        let isPlaceholder = reading.bucketIndex == LibraryCollationPolicy.letterBuckets.count
            && reading.text == LibraryCollationPolicy.trailingKey.text
        var bytes: [UInt8] = [UInt8((reading.bucketIndex + 1) % bucketCount)]
        if !isPlaceholder { bytes.append(contentsOf: reading.text.utf8) }

        var secondary: [UInt8] = []
        var uppercase: [Bool] = []
        var position = 0
        for scalar in text.decomposedStringWithCanonicalMapping.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark:
                secondary.append(contentsOf: packed(UInt32(min(position, 0x3FFF)), width: 2))
                secondary.append(contentsOf: packed(scalar.value, width: 3))
            default:
                uppercase.append(scalar.properties.isUppercase)
                position += 1
            }
        }
        bytes.append(0)
        bytes.append(contentsOf: secondary)
        bytes.append(0)
        var group: [UInt8] = []
        var index = 0
        while index < uppercase.count {
            var value: UInt8 = 0
            for offset in 0..<7 {
                value <<= 1
                if index + offset < uppercase.count, uppercase[index + offset] { value |= 1 }
            }
            group.append(0x02 + value)
            index += 7
        }
        // 末尾全是小写的组(值为 0)不存:没有大写的名字三层是空的。
        while let last = group.last, last == 0x02 { group.removeLast() }
        bytes.append(contentsOf: group)
        return Data(bytes)
    }

    /// 把一个数拆成 `width` 个 7 位一组的字节(高位在前),每个字节加 2:不会出现 0x00、0x01,所以层与层的分隔符不会混。
    private static func packed(_ value: UInt32, width: Int) -> [UInt8] {
        (0..<width).map { offset in
            let shift = UInt32(7 * (width - 1 - offset))
            return UInt8((value >> shift) & 0x7F) + 0x02
        }
    }

    /// 两个键按字节比。
    public static func compare(_ lhs: Data, _ rhs: Data) -> ComparisonResult {
        let common = min(lhs.count, rhs.count)
        let order = lhs.withUnsafeBytes { left in
            rhs.withUnsafeBytes { right -> Int32 in
                guard common > 0, let leftBase = left.baseAddress, let rightBase = right.baseAddress else { return 0 }
                return memcmp(leftBase, rightBase, common)
            }
        }
        if order != 0 { return order < 0 ? .orderedAscending : .orderedDescending }
        if lhs.count == rhs.count { return .orderedSame }
        return lhs.count < rhs.count ? .orderedAscending : .orderedDescending
    }

    /// 两个名字按键比(内存里与目录的 `ORDER BY titleSortKey` 同一个先后)。
    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        compare(nameKey(for: lhs), nameKey(for: rhs))
    }

    /// 按名字的键稳定排序:键相同的保持原来的先后(与目录里键相同再按 `firstRowid` 一样)。
    /// 键只算一遍。
    public static func ordered<Element>(_ items: [Element], by name: (Element) -> String) -> [Element] {
        guard items.count > 1 else { return items }
        let keys = items.map { item in autoreleasepool { nameKey(for: name(item)) } }
        let order = items.indices.sorted { lhs, rhs in
            switch compare(keys[lhs], keys[rhs]) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return lhs < rhs
            }
        }
        return order.map { items[$0] }
    }

    // MARK: - 过时检查

    /// 探针串:汉字、假名、谚文、西里尔、希腊、阿拉伯、带重音的拉丁字母、全角、连字、数字与符号。
    /// 它们的键在这台设备的系统数据下的哈希就是 `fingerprint`。
    static let probes: [String] = [
        "Alpha", "ÀÉÎÕÜ", "ａｂｃ", "ﬁ", "Ⅻ", "9 8 7", "_~x", "北京", "你好", "重庆", "长", "银行", "あいうえお", "かきくけこ",
        "さしすせそ", "たちつてと", "なにぬねの", "はひふへほ", "まみむめも", "やゆよ", "らりるれろ", "わをん", "カタカナ",
        "한글", "가나다라", "마바사아", "자차카타", "파하", "Привет", "Жёлтый", "Ωμέγα", "Ελλάδα", "مرحبا", "שלום", "ไทย", "हिन्दी",
    ]

    /// 探针串的键在这台设备上的指纹(FNV-1a 64)。系统的转写数据变了,个别探针的键就变,指纹也变。
    static let fingerprint: UInt64 = {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for probe in probes {
            for byte in LibrarySortKey.nameKey(for: probe) + [UInt8(0xFF)] {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
        }
        return hash
    }()

    /// 存下来的键是按哪一代算的:算法版本加探针指纹。目录里记着建键时的这个值,不一样就要重算。
    public static let generation: String = "\(version):\(String(fingerprint, radix: 16))"
}
