import Foundation

public struct PlaylistOperationAvailability: Equatable, Sendable {
    public let supportsImport: Bool

    public static let standard = PlaylistOperationAvailability(supportsImport: true)
    public static let television = PlaylistOperationAvailability(supportsImport: false)

    public init(supportsImport: Bool) {
        self.supportsImport = supportsImport
    }
}

/// Where the songs of an imported playlist file go.
public enum PlaylistImportDestination: String, CaseIterable, Sendable, Equatable {
    case newPlaylist
    /// One of the listener's own playlists, typically the one this file was
    /// imported into last time. See `PlaylistImportMergePolicy`.
    case existingPlaylist
    /// The built-in liked list. Matched songs join what is already liked.
    case likedSongs
}

/// A liked list can be exported like any playlist, but importing it used to
/// produce an ordinary playlist: the file never said what it was. Exports now
/// carry a marker, and files written before that are recognised by the name
/// the liked list has in any of the app's languages. The result is only the
/// preselected destination; the listener confirms or changes it.
public enum PlaylistImportDestinationPolicy {
    public static let likedKindMarker = "liked"
    /// Ignored as a comment by every other M3U reader.
    public static let m3uKindDirective = "#PRIMUSE-KIND:"

    /// `hasSameNamePlaylist`: one of the listener's own playlists already has
    /// this name, so an updated copy of the same file goes into it instead of
    /// becoming a second playlist with the same name.
    public static func suggestedDestination(
        kindMarker: String?,
        playlistName: String,
        likedPlaylistNames: [String],
        hasSameNamePlaylist: Bool = false
    ) -> PlaylistImportDestination {
        let ordinary: PlaylistImportDestination = hasSameNamePlaylist ? .existingPlaylist : .newPlaylist
        if let kindMarker, !normalized(kindMarker).isEmpty {
            return normalized(kindMarker) == likedKindMarker ? .likedSongs : ordinary
        }
        let name = normalized(playlistName)
        guard !name.isEmpty else { return .newPlaylist }
        return likedPlaylistNames.contains { normalized($0) == name } ? .likedSongs : ordinary
    }

    public static func m3uKindLine(marker: String) -> String {
        m3uKindDirective + marker
    }

    public static func kindMarker(fromM3ULine line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.uppercased().hasPrefix(m3uKindDirective) else { return nil }
        let value = trimmed.dropFirst(m3uKindDirective.count).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    static func normalized(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}

/// 把一个歌单复制到一台音乐服务器上（例如 Apple Music 的歌单放进 Navidrome）时写到哪里。
///
/// 服务端歌单只能放服务器自己曲库里的歌，所以每首都先换成那台服务器上的同一首，换不到的不写。
/// 写入只往里加：服务器上已经有同名、能写的歌单就加进它（同一个歌单再复制一次只补新歌），
/// 没有才新建；服务器不支持新建时，需要先在服务器上建一个同名歌单。
public enum ServerPlaylistCopyPolicy {
    public enum Destination: Sendable, Hashable {
        /// 加进这个已有的服务端歌单（本地镜像的 id）。
        case append(playlistID: String)
        case create
        /// 没有同名的，这台服务器又不能从这里新建。
        case needsServerPlaylist
    }

    /// `writablePlaylists` 是这台服务器上当前账户能加歌的歌单（镜像），同名的里最近改过的优先。
    public static func destination(
        playlistName: String,
        writablePlaylists: [PlaylistImportMergePolicy.Target],
        canCreate: Bool
    ) -> Destination {
        if let sameName = PlaylistImportMergePolicy.sameNameTargets(writablePlaylists, importedName: playlistName).first {
            return .append(playlistID: sameName.id)
        }
        return canCreate ? .create : .needsServerPlaylist
    }
}

/// 一次导入好几份歌单（多选文件、一次贴多个链接）。每份各自有去向，确认时一起写入；
/// 每份能不能写的规则和单个导入的确认按钮是同一套。
public enum PlaylistBatchImportPolicy {
    /// 一份读好、对过曲库的歌单，在确认那一刻的样子。
    public struct Candidate: Sendable, Equatable {
        public var destination: PlaylistImportDestination
        public var name: String
        public var hasMergeTarget: Bool
        public var matchedCount: Int
        public var missingCount: Int
        /// 合并会不会改动目标歌单。还没算出来时为 nil，按会改动算。
        public var mergeHasChanges: Bool?

        public init(
            destination: PlaylistImportDestination,
            name: String,
            hasMergeTarget: Bool,
            matchedCount: Int,
            missingCount: Int,
            mergeHasChanges: Bool? = nil
        ) {
            self.destination = destination
            self.name = name
            self.hasMergeTarget = hasMergeTarget
            self.matchedCount = matchedCount
            self.missingCount = missingCount
            self.mergeHasChanges = mergeHasChanges
        }
    }

    /// 确认时这一份为什么会被跳过。
    public enum SkipReason: Sendable, Equatable {
        /// 新建歌单没有名字。
        case missingName
        /// 没有能写进去的歌或要保留的占位。
        case nothingToWrite
        /// 要合并的歌单里已经都有了。
        case nothingNew
        /// 要合并的歌单不在了。
        case missingTarget
    }

    /// - 合并要有目标，而且不是每首都已经在里面；
    /// - 新建要有名字，至少一首对上的歌，或者保留置灰时至少有一条。
    public static func skipReason(_ candidate: Candidate, keepingMissing: Bool) -> SkipReason? {
        let hasContent = candidate.matchedCount > 0 || (keepingMissing && candidate.missingCount > 0)
        switch candidate.destination {
        case .likedSongs:
            return hasContent ? nil : .nothingToWrite
        case .existingPlaylist:
            guard candidate.hasMergeTarget else { return .missingTarget }
            return candidate.mergeHasChanges == false ? .nothingNew : nil
        case .newPlaylist:
            guard !candidate.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .missingName }
            return hasContent ? nil : .nothingToWrite
        }
    }

    public static func isImportable(_ candidate: Candidate, keepingMissing: Bool) -> Bool {
        skipReason(candidate, keepingMissing: keepingMissing) == nil
    }

    public struct Summary: Sendable, Equatable {
        public var newPlaylistCount = 0
        public var mergedPlaylistCount = 0
        /// 去向是「我喜欢」的份数。
        public var likedCount = 0
        /// 写进去的对上的歌（合并时已经在歌单里的也算在内）。
        public var songCount = 0
        /// 置灰保留的条数。
        public var pendingCount = 0
        /// 不满足写入条件、确认时会跳过的份数。
        public var skippedCount = 0

        public init() {}

        public var importableCount: Int { newPlaylistCount + mergedPlaylistCount + likedCount }
    }

    /// 只数用户勾选了的那些；没勾选的由调用方先滤掉。
    public static func summary(_ candidates: [Candidate], keepingMissing: Bool) -> Summary {
        var summary = Summary()
        for candidate in candidates {
            guard isImportable(candidate, keepingMissing: keepingMissing) else {
                summary.skippedCount += 1
                continue
            }
            switch candidate.destination {
            case .newPlaylist: summary.newPlaylistCount += 1
            case .existingPlaylist: summary.mergedPlaylistCount += 1
            case .likedSongs: summary.likedCount += 1
            }
            summary.songCount += candidate.matchedCount
            if keepingMissing { summary.pendingCount += candidate.missingCount }
        }
        return summary
    }
}

/// 更新过的歌单文件再导入一次时，合并进上次导入的那个歌单，而不是再建一个同名的（#174）。
///
/// 合并只往里加：原有的歌和顺序都不动，文件里删掉的歌也不会从歌单里拿走。
/// 「已经有了」按同一首歌认，不按 id 认 —— 导入时挑的是音质最好的那份，跟歌单里
/// 原来那份可能来自不同的音乐源。
///
/// 能合并进去的只有用户自己的歌单。服务端镜像、Apple Music 镜像和文件夹歌单的内容
/// 由各自的来源决定，下次同步就会被覆盖；它们重名也不算目标，由调用方事先滤掉。
public enum PlaylistImportMergePolicy {
    /// 一个可以接收合并的歌单。
    public struct Target: Sendable, Equatable, Identifiable {
        public let id: String
        public let name: String
        public let updatedAt: Date

        public init(id: String, name: String, updatedAt: Date) {
            self.id = id
            self.name = name
            self.updatedAt = updatedAt
        }
    }

    public static func isSameName(_ lhs: String, _ rhs: String) -> Bool {
        let name = PlaylistImportDestinationPolicy.normalized(lhs)
        return !name.isEmpty && name == PlaylistImportDestinationPolicy.normalized(rhs)
    }

    /// 和导入的歌单同名的目标。重复导入过几次的人会有好几个同名的，最近改过的在前，
    /// 它最可能是上次合并进去的那个。
    public static func sameNameTargets(_ targets: [Target], importedName: String) -> [Target] {
        targets
            .filter { isSameName($0.name, importedName) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// 给选择器用的顺序：同名的排最前，其余保持调用方的顺序（歌单列表的顺序）。
    public static func orderedTargets(_ targets: [Target], importedName: String) -> [Target] {
        let sameName = sameNameTargets(targets, importedName: importedName)
        let sameNameIDs = Set(sameName.map(\.id))
        return sameName + targets.filter { !sameNameIDs.contains($0.id) }
    }

    public struct Member: Sendable, Equatable {
        public fileprivate(set) var id: String
        public let key: ExternalTrackMatchPolicy.Key?
        public let importKey: PlaylistPendingEntry.ImportKey?
        public let isPending: Bool

        public init(id: String, key: ExternalTrackMatchPolicy.Key?, importKey: PlaylistPendingEntry.ImportKey? = nil) {
            self.id = id
            self.key = key
            self.importKey = importKey
            isPending = PlaylistPendingEntry.isPendingID(id)
        }

        /// iCloud 等待认领的歌曲仍沿用原始歌曲 id。
        public init(pending entry: PlaylistPendingEntry) {
            id = entry.id
            key = ExternalTrackMatchPolicy.Key(entry.matchSubject)
            importKey = entry.importKey
            isPending = true
        }
    }

    public struct Plan: Sendable, Equatable {
        /// 合并后的完整成员，按歌单顺序。
        public var memberIDs: [String]
        /// 新增的可播放歌曲。
        public var appendedSongCount = 0
        /// 新增的置灰占位。调用方要把它们的元数据登记进占位表。
        public var appendedPendingIDs: [String] = []
        /// 原来置灰、这次导入的歌对上了，原位换成歌的条数。
        public var resolvedPendingIDs: [String] = []
        public var resolvedPendingCount: Int { resolvedPendingIDs.count }
        /// 原来只有平台 id 的占位，沿用原 id，补上本次取到的详情。
        public var pendingDetails: [String: String] = [:]
        /// 歌单里已经有了而没有再加的条数。
        public var alreadyPresentCount = 0

        public var hasChanges: Bool {
            appendedSongCount > 0 || !appendedPendingIDs.isEmpty || resolvedPendingCount > 0 || !pendingDetails.isEmpty
        }
    }

    /// 先按原位置去重、点亮，再一次拼出结果。这样连续漏掉很多歌时也不用反复挪动数组。
    public static func plan(existing: [Member], incoming: [Member]) -> Plan {
        var plan = Plan(memberIDs: [])
        var members = existing
        var byID: [String: Int] = [:]
        var byImportKey: [PlaylistPendingEntry.ImportKey: Int] = [:]
        var byTitle: [String: [Int]] = [:]

        func register(_ member: Member, at position: Int) {
            byID[member.id] = position
            if let key = member.importKey { byImportKey[key] = position }
            if let key = member.key, key.isMatchable {
                byTitle[key.coreTitle, default: []].append(position)
            }
        }

        func match(_ member: Member) -> Int? {
            if let position = byID[member.id] { return position }
            if let key = member.importKey {
                if case .song(let id) = key, let position = byID[id] { return position }
                if let position = byImportKey[key] { return position }
            }
            if !member.isPending, let position = byImportKey[.song(member.id)] { return position }
            guard let key = member.key, key.isMatchable, let candidates = byTitle[key.coreTitle] else { return nil }
            var pending: Int?
            for position in candidates {
                let candidate = members[position]
                guard let other = candidate.key else { continue }
                let verdict = ExternalTrackMatchPolicy.verdict(key, other)
                if member.isPending {
                    if key == other || verdict >= .probable { return position }
                } else if verdict == .confident {
                    // 其他音乐源里的同一首优先于占位。版本不同或仅可能匹配的歌仍分别保留。
                    if !candidate.isPending { return position }
                    if pending == nil { pending = position }
                }
            }
            return pending
        }

        for (position, member) in existing.enumerated() { register(member, at: position) }
        var gaps: [(before: Int, end: Int)] = []
        var lastAnchor = -1
        for member in incoming {
            guard let position = match(member) else {
                register(member, at: members.count)
                members.append(member)
                continue
            }
            // 只用原歌单里顺序向前的共同成员定位。重复项和用户调过序的成员不能把插入位置往回拉。
            if position < existing.count, position > lastAnchor {
                if members.count > (gaps.last?.end ?? existing.count) {
                    gaps.append((before: position, end: members.count))
                }
                lastAnchor = position
            }
            let previous = members[position]
            if previous.isPending && !member.isPending {
                if position < existing.count {
                    plan.resolvedPendingIDs.append(previous.id)
                    plan.pendingDetails[previous.id] = nil
                }
                members[position] = member
                register(member, at: position)
            } else {
                if previous.isPending, previous.key?.isMatchable != true, member.key?.isMatchable == true {
                    var updated = member
                    if position < existing.count {
                        plan.pendingDetails[previous.id] = member.id
                        updated.id = previous.id
                    }
                    members[position] = updated
                    register(updated, at: position)
                }
                plan.alreadyPresentCount += 1
            }
        }

        plan.memberIDs.reserveCapacity(members.count)
        var oldStart = 0
        var newStart = existing.count
        func insertNew(until end: Int) {
            for member in members[newStart..<end] {
                plan.memberIDs.append(member.id)
                if member.isPending { plan.appendedPendingIDs.append(member.id) }
                else { plan.appendedSongCount += 1 }
            }
            newStart = end
        }
        for gap in gaps {
            plan.memberIDs.append(contentsOf: members[oldStart..<gap.before].lazy.map(\.id))
            insertNew(until: gap.end)
            oldStart = gap.before
        }
        for position in oldStart..<existing.count {
            plan.memberIDs.append(members[position].id)
        }
        insertNew(until: members.count)
        return plan
    }
}
