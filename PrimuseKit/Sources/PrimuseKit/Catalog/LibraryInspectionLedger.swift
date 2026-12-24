import Foundation
import MachO

/// 哪几行还有事:标签没读完、读不出来、读不全、文件有问题。只记行号,不记数:数要看此刻的设置和本次启动的状态,现算。
///
/// 说的是:`sources` 里的一个源,行号不超过 `coveredThrough`(单独看到一半的不超过它的 `reached`)的歌,不在它的 `rowids` 里、
/// `cursor` 之后也没有流水点过名的,都没有事。
/// 多记几行无妨,少记一行就是一首歌再也没人读:拿不准就不要这份账,从头看一遍。
///
/// 行号只增不重用,所以 `coveredThrough` 之后的歌不管是谁写进来的(导入不记流水,旧版也不记)都会被整段读到;
/// 从头看的那一遍走到一半存一次,被系统结束了下次从那儿接着走。
public struct LibraryInspectionLedger: Sendable, Equatable {
    /// 一个源的那一份。行分开记:停用着的源不必每次都把它的行读出来。
    public struct Source: Sendable, Equatable {
        /// 判的时候用的规则(各位的含义由调用方定)。
        public var rule: Int
        /// 这个源来得晚、或者规则变了,正单独从头看它:看到了哪一行。nil:`coveredThrough` 之前的都看过。
        public var reached: Int32?
        /// 从小到大,不重复。
        public var rowids: [Int32]

        public init(rule: Int, reached: Int32? = nil, rowids: [Int32] = []) {
            self.rule = rule
            self.reached = reached
            self.rowids = rowids
        }
    }

    /// 有事的多过这么多就不记账,每次照旧整库看。
    public static let maximumRows = 100_000

    /// 判法跟着程序走,见 `programStamp(image:)`。
    public var program: String
    /// 判过的源。停用、暂时读不到的也留着:它们的歌改了,流水照样点名。
    public var sources: [String: Source]
    public var cursor: LibraryCatalogInspectionCursor
    public var coveredThrough: Int32

    public init(
        program: String, sources: [String: Source] = [:], cursor: LibraryCatalogInspectionCursor, coveredThrough: Int32 = 0
    ) {
        self.program = program
        self.sources = sources
        self.cursor = cursor
        self.coveredThrough = coveredThrough
    }

    /// 各个源的行合起来多少。
    public var rowCount: Int { sources.values.reduce(0) { $0 + $1.rowids.count } }

    /// 这个源的这一行按哪条规则判。nil:没判过这个源,或者正单独看它、还没看到这一行。
    public func rule(for sourceID: String, at rowid: Int32) -> Int? {
        guard let source = sources[sourceID], rowid <= source.reached ?? .max else { return nil }
        return source.rule
    }

    /// `rules` 里的源都整个判过,用的也是这几条规则。
    public func covers(_ rules: [String: Int]) -> Bool {
        rules.allSatisfy { wanted in
            guard let source = sources[wanted.key] else { return false }
            return source.rule == wanted.value && source.reached == nil
        }
    }

    /// 是哪个程序判的:`image` 与本模块两个映像的编号,加系统版本。编号由链接器按内容给,判法、掩码、解码哪一样改了都会变;
    /// 版本号不够用,两次自己装的构建可以号相同、判法不同。认不出编号时每次启动都不同,账就只在这一次启动里有用。
    public static func programStamp(image: UnsafeRawPointer) -> String {
        let own: UnsafeRawPointer = #dsohandle
        let images = [image, own].map { (imageIdentifier(of: $0) ?? UUID()).uuidString }
        return (["1"] + images + [ProcessInfo.processInfo.operatingSystemVersionString]).joined(separator: "|")
    }

    /// Mach-O 头后面的 `LC_UUID`。
    static func imageIdentifier(of image: UnsafeRawPointer) -> UUID? {
        let header = image.load(as: mach_header_64.self)
        guard header.magic == MH_MAGIC_64 else { return nil }
        var position = image + MemoryLayout<mach_header_64>.size
        for _ in 0..<header.ncmds {
            let command = position.load(as: load_command.self)
            if command.cmd == UInt32(LC_UUID) { return UUID(uuid: position.load(as: uuid_command.self).uuid) }
            position += Int(command.cmdsize)
        }
        return nil
    }
}

extension LibraryInspectionLedger: Codable {
    private enum CodingKeys: String, CodingKey {
        case program, sources, cursor, coveredThrough
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let covered = try container.decode(Int32.self, forKey: .coveredThrough)
        let sources = try container.decode([String: Source].self, forKey: .sources)
        let isSound = sources.values.allSatisfy { source in
            let seen: Int32 = source.reached ?? covered
            return seen <= covered && (source.rowids.last ?? 0) <= seen
        }
        guard isSound else {
            throw DecodingError.dataCorruptedError(forKey: .sources, in: container, debugDescription: "rows beyond what it covers")
        }
        self.init(
            program: try container.decode(String.self, forKey: .program), sources: sources,
            cursor: try container.decode(LibraryCatalogInspectionCursor.self, forKey: .cursor), coveredThrough: covered
        )
    }

    /// 只记与前一个差多少,七位一组:连着的行一首一字节,十万行也就一百来 KB。
    static func packed(_ rowids: [Int32]) -> Data {
        var bytes = Data()
        bytes.reserveCapacity(rowids.count * 2)
        var previous: Int32 = 0
        for rowid in rowids {
            var step = UInt32(bitPattern: rowid &- previous)
            previous = rowid
            while step >= 0x80 {
                bytes.append(UInt8(truncatingIfNeeded: step) | 0x80)
                step >>= 7
            }
            bytes.append(UInt8(truncatingIfNeeded: step))
        }
        return bytes
    }

    /// 对不上(半截、不是递增、超出行号范围)时为 nil。
    static func unpacked(_ bytes: Data) -> [Int32]? {
        var rowids: [Int32] = []
        var (last, step, shift) = (Int64(0), Int64(0), 0)
        for byte in bytes {
            guard shift < 35 else { return nil }
            step |= Int64(byte & 0x7F) << Int64(shift)
            guard byte & 0x80 == 0 else {
                shift += 7
                continue
            }
            last += step
            guard step > 0, let rowid = Int32(exactly: last) else { return nil }
            rowids.append(rowid)
            (step, shift) = (0, 0)
        }
        return shift == 0 ? rowids : nil
    }
}

extension LibraryInspectionLedger.Source: Codable {
    private enum CodingKeys: String, CodingKey {
        case rule, reached, rowids
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let rowids = LibraryInspectionLedger.unpacked(try container.decode(Data.self, forKey: .rowids)) else {
            throw DecodingError.dataCorruptedError(forKey: .rowids, in: container, debugDescription: "unreadable row numbers")
        }
        self.init(
            rule: try container.decode(Int.self, forKey: .rule),
            reached: try container.decodeIfPresent(Int32.self, forKey: .reached), rowids: rowids
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(rule, forKey: .rule)
        try container.encodeIfPresent(reached, forKey: .reached)
        try container.encode(LibraryInspectionLedger.packed(rowids), forKey: .rowids)
    }
}
