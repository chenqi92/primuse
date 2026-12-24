import Foundation

/// 这一次要收进系统搜索的是哪一份内容。
public struct SpotlightIndexInputs: Codable, Equatable, Sendable {
    /// 会让每一条都变的东西：收录规则、封面开关、艺人名规则、语言。
    public var settings: String
    /// 曲库内容的键（`LibraryCatalogReader.spotlightContentKey`）。
    public var catalog: String
    /// 曲库比收录上限大时，优先收的是哪些歌；没超过上限为空。
    public var priority: String

    public init(settings: String, catalog: String, priority: String = "") {
        self.settings = settings
        self.catalog = catalog
        self.priority = priority
    }
}

/// 收录清单（`SpotlightIndexManifest`）之后零星改过的条目，连同「上次收录的是哪一份内容」。
///
/// 大曲库的清单有十几万条、十几 MB，改一首歌不值得整份重写；更不值得把系统索引里的每一条都查回来比，真机上改一首歌
/// 曾经要近两分钟的处理器时间。这里记着系统索引里留的记号（`clientState`）：记号对得上，清单加上这份账就是系统索引里
/// 此刻有的东西，下一次只写与它不同的条目。记号对不上（索引被清过、清单重写过），这份账作废。
public struct SpotlightIndexLedger: Codable, Equatable, Sendable {
    /// 记到这么多条就改为重写整份清单，这份账从头记。
    public static let maximumLaterWrites = 10_000
    /// 隔这么久把收录的歌、专辑、艺人都重新过一遍（不查系统索引）：打开看过才存下的封面、只改了文件夹归属的专辑分组，
    /// 曲库内容的键与变更流水里都看不出来。
    public static let reviewInterval: TimeInterval = 24 * 3_600
    /// 条目不超过这么多的，隔一周与系统索引整份核对一次：系统自己丢过条目（#346）。更多的查一遍太久，退到后台的那点时间里
    /// 做不完，只在设置页里核对。
    public static let maximumCheckedItems = 30_000
    public static let checkInterval: TimeInterval = 7 * 24 * 3_600
    /// 从索引里拿掉了的条目。
    private static let removedMark = "-"
    private static let playlistPrefix = "playlist:"

    public let clientState: Data
    /// nil：上一次没有从头到尾做完。
    public var inputs: SpotlightIndexInputs?
    /// 曲库变更流水跟到了哪儿。nil：不知道哪些歌变过，收录的歌全部重读。
    public var cursor: LibraryCatalogChangeCursor?
    /// 上次整批读歌的时刻（`timeIntervalSinceReferenceDate`）。
    public var songsReadAt: TimeInterval
    /// 上次与系统索引整份核对的时刻。
    public var checkedAt: TimeInterval
    /// 收录着的歌单，条目 → 内容签名。服务器歌单的歌数常常变，单独记着就不必为它读清单。
    public var playlists: [String: String]
    public private(set) var laterWrites: [String: String] = [:]

    public init(
        clientState: Data, inputs: SpotlightIndexInputs? = nil, cursor: LibraryCatalogChangeCursor? = nil,
        songsReadAt: TimeInterval = 0, checkedAt: TimeInterval = 0, playlists: [String: String] = [:]
    ) {
        self.clientState = clientState
        self.inputs = inputs
        self.cursor = cursor
        self.songsReadAt = songsReadAt
        self.checkedAt = checkedAt
        self.playlists = playlists
    }

    /// 同样的内容，记到另一份清单名下（清单刚整份重写过）。
    public func restarted(clientState: Data) -> Self {
        Self(clientState: clientState, inputs: inputs, cursor: cursor, songsReadAt: songsReadAt, checkedAt: checkedAt, playlists: playlists)
    }

    /// 开始写之前：这一次还没做完。设置没变时流水的位置照旧有效，下一次接着只读变过的；设置变了，索引里会新旧混着，
    /// 收录的歌要全部重读。
    public mutating func beginWriting(settings: String) {
        if inputs?.settings == settings { inputs?.catalog = "" } else { inputs = nil }
    }

    /// 途中记的账做完了：内容是 `finished` 那一份，动过的条目留着。
    public mutating func finish(as finished: Self) {
        inputs = finished.inputs
        cursor = finished.cursor
        songsReadAt = finished.songsReadAt
        checkedAt = finished.checkedAt
        playlists = finished.playlists
    }

    /// 该重新过一遍了。时钟往回拨过也算。
    public func owesReview(now: TimeInterval) -> Bool {
        Self.isPast(songsReadAt, by: Self.reviewInterval, now: now)
    }

    /// 该与系统索引整份核对一次了。
    public func owesCheck(itemCount: Int, now: TimeInterval) -> Bool {
        itemCount <= Self.maximumCheckedItems && Self.isPast(checkedAt, by: Self.checkInterval, now: now)
    }

    /// 从 `moment` 起满了 `interval`；时钟拨回到它之前也算满了。
    public static func isPast(_ moment: TimeInterval, by interval: TimeInterval, now: TimeInterval) -> Bool {
        now < moment || now - moment >= interval
    }

    public func hasRoom(for count: Int) -> Bool { laterWrites.count + count <= Self.maximumLaterWrites }

    /// 系统索引里此刻有的条目，条目 → 内容签名；没确认写成的是空串。
    public func contents(on manifest: SpotlightIndexManifest) -> [String: String] {
        var contents = manifest.signaturesByIdentifier
        for (identifier, signature) in laterWrites {
            contents[identifier] = signature == Self.removedMark ? nil : signature
        }
        return contents
    }

    /// 其中的歌单。只有歌单变了时用这一份，不必读清单。
    public var playlistContents: [String: String] {
        var contents = playlists
        for (identifier, signature) in laterWrites where identifier.hasPrefix(Self.playlistPrefix) {
            contents[identifier] = signature == Self.removedMark ? nil : signature
        }
        return contents
    }

    /// 记下动过的条目此刻的样子；`contents` 里没有的就是已经从索引里拿掉了。
    public mutating func note(_ identifiers: some Sequence<String>, contents: [String: String]) {
        for identifier in identifiers { laterWrites[identifier] = contents[identifier] ?? Self.removedMark }
    }

    // MARK: 存取

    public static func load(from url: URL) -> Self? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    public func save(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}

/// 设置页核对时发现、本机记着已经写好而系统索引里其实没有（或是旧的）的条目 (#346)。
///
/// 存在盘上：发现之后要等退到后台才补写，App 可能先被系统收走。补写的那一次把它们记成「没确认写成」之后就清掉，
/// 中断了也照账接着写，不从头再来。
public enum SpotlightIndexLosses {
    /// `found`：从系统索引里查回来的。本机自己就知道没写成、没写完的不算。
    public static func between(record: [String: String], found: [String: String]) -> Set<String> {
        Set(record.lazy.filter { identifier, signature in
            signature != SpotlightIndexCheckpoint.unconfirmedSignature && found[identifier] != signature
        }.map(\.key))
    }

    public static func load(from url: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? []
    }

    /// 空的就把文件拿掉。
    public static func save(_ identifiers: Set<String>, to url: URL) throws {
        if !identifiers.isEmpty { return try JSONEncoder().encode(identifiers).write(to: url, options: .atomic) }
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}

/// 把要收录的条目一条条过一遍，挑出与系统索引里不同的；没出现过的就是要拿掉的。
public struct SpotlightIndexDifference: Sendable {
    /// 还没见到的条目。
    private var unseen: [String: String]
    /// 要写的条目，按给的先后。
    public private(set) var changed: [SpotlightIndexRecord] = []
    public private(set) var total = 0

    /// `contents`：系统索引里此刻有的（`SpotlightIndexLedger.contents`）；从头建时是空的。
    public init(contents: [String: String]) {
        unseen = contents
    }

    /// 要收录这一条。返回 true：与索引里的不同，要写。
    public mutating func want(_ record: SpotlightIndexRecord) -> Bool {
        total += 1
        guard unseen.removeValue(forKey: record.identifier) != record.signature else { return false }
        changed.append(record)
        return true
    }

    /// 内容没动过的条目：索引里确认写成的就照旧留着。返回 false：索引里没有、没确认写成，或还缺封面，要读出来再写。
    public mutating func keep(_ identifier: String) -> Bool {
        guard let signature = unseen[identifier], signature != SpotlightIndexCheckpoint.unconfirmedSignature,
              !signature.hasSuffix(SpotlightIndexCheckpoint.textOnlySignatureSuffix) else { return false }
        unseen[identifier] = nil
        total += 1
        return true
    }

    public var removed: [String] { unseen.keys.sorted() }
}
