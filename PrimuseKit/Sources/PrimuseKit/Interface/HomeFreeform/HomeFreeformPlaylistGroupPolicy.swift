import Foundation

/// 自由排版首页「选中的歌单」组合部件的条目转换、增删重排与跨设备不可见条目保护策略。
///
/// 底层沿用 `HomeFreeformBlockSource.curatedGroup(entries:)` 中的 `.playlist` 与 `.smartPlaylist`,
/// 使未升级的旧版客户端经 iCloud KVS 同步到方案后仍可无损识别与保留,不会落入未知来源回退。
public enum HomeFreeformPlaylistGroupPolicy {
    /// 按歌单位次交错；同一首只保留最靠前的位置。每加入一份歌单只保留能进播放队列的前缀。
    public struct SongMix {
        public let limit: Int
        private var positions: [(slot: Int, id: String)] = []

        public init(limit: Int) { self.limit = min(max(0, limit), 500) }

        public var ids: [String] { positions.map(\.id) }

        /// 同一位次先选的歌单优先。已有足够候选时，后来的歌单不必读到当前末位。
        public var nextLimit: Int { positions.count < limit ? limit : (positions.last?.slot ?? 0) }

        public mutating func append(_ ids: [String]) {
            guard limit > 0 else { return }
            let incoming = ids.prefix(limit).enumerated().map { (slot: $0.offset, id: $0.element) }
            var seen = Set<String>()
            var result: [(slot: Int, id: String)] = []
            var left = 0
            var right = 0
            while result.count < limit, left < positions.count || right < incoming.count {
                let pick: (slot: Int, id: String)
                if right == incoming.count || (left < positions.count && positions[left].slot <= incoming[right].slot) {
                    pick = positions[left]
                    left += 1
                } else {
                    pick = incoming[right]
                    right += 1
                }
                if !pick.id.isEmpty && seen.insert(pick.id).inserted { result.append(pick) }
            }
            positions = result
        }
    }

    /// 条目对应的歌单引用(`playlist:<id>` / `smart:<id>`),非歌单条目返回 `nil`。
    public static func playlistReference(for entry: HomeFreeformCuratedEntry) -> String? {
        guard !entry.targetID.isEmpty else { return nil }
        switch entry.kind {
        case .playlist:
            return PlaylistGrouping.reference(id: entry.targetID, smart: false)
        case .smartPlaylist:
            return PlaylistGrouping.reference(id: entry.targetID, smart: true)
        default:
            return nil
        }
    }

    public static func isPlaylistEntry(_ entry: HomeFreeformCuratedEntry) -> Bool {
        playlistReference(for: entry) != nil
    }

    /// 非空且全部由普通歌单或智能歌单组成的组合块,按「选中的歌单」部件归类与命名。
    public static func isPlaylistGroup(_ entries: [HomeFreeformCuratedEntry]) -> Bool {
        !entries.isEmpty && entries.allSatisfy(isPlaylistEntry)
    }

    public static func isPlaylistGroup(_ source: HomeFreeformBlockSource) -> Bool {
        guard case .curatedGroup(let entries) = source else { return false }
        return isPlaylistGroup(entries)
    }

    /// 按先后顺序提取不重复的歌单引用列表。
    public static func references(in entries: [HomeFreeformCuratedEntry]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for entry in entries {
            if let ref = playlistReference(for: entry), seen.insert(ref).inserted {
                result.append(ref)
            }
        }
        return result
    }

    public static func contains(_ reference: String, in entries: [HomeFreeformCuratedEntry]) -> Bool {
        entries.contains { playlistReference(for: $0) == reference }
    }

    /// 将 `HomePlaylistEntry` 转为 `HomeFreeformCuratedEntry`;若已有同引用条目则保留其 `id`、配色与自定义属性。
    public static func curatedEntry(
        for item: HomePlaylistEntry,
        preserving existing: HomeFreeformCuratedEntry? = nil
    ) -> HomeFreeformCuratedEntry {
        let ref = item.reference
        switch item {
        case .playlist(let playlist):
            return HomeFreeformCuratedEntry(
                id: existing?.id ?? ref,
                kind: .playlist,
                targetID: playlist.id,
                title: playlist.name,
                subtitle: existing?.subtitle,
                tintHex: existing?.tintHex,
                symbolName: existing?.symbolName ?? "music.note.list"
            )
        case .smart(let smart):
            let defaultSymbol = smart.effectiveKind == .ai ? "sparkles" : "slider.horizontal.3"
            return HomeFreeformCuratedEntry(
                id: existing?.id ?? ref,
                kind: .smartPlaylist,
                targetID: smart.id,
                title: smart.name,
                subtitle: existing?.subtitle,
                tintHex: existing?.tintHex,
                symbolName: existing?.symbolName ?? defaultSymbol
            )
        }
    }

    /// 只保留歌单类条目并按引用去重(从混合组合磁贴切到「选中的歌单」时清理非歌单条目)。
    public static func sanitizedPlaylistEntries(_ entries: [HomeFreeformCuratedEntry]) -> [HomeFreeformCuratedEntry] {
        var seen = Set<String>()
        return entries.filter { entry in
            guard let ref = playlistReference(for: entry) else { return false }
            return seen.insert(ref).inserted
        }
    }

    /// 追加选中的歌单;已存在的保持原位并刷新最新名称。
    public static func adding(
        _ added: [HomePlaylistEntry],
        to entries: [HomeFreeformCuratedEntry]
    ) -> [HomeFreeformCuratedEntry] {
        var base = sanitizedPlaylistEntries(entries)
        var indexByRef: [String: Int] = [:]
        for (idx, entry) in base.enumerated() {
            if let ref = playlistReference(for: entry) {
                indexByRef[ref] = idx
            }
        }
        for item in added {
            let ref = item.reference
            if let existingIndex = indexByRef[ref] {
                base[existingIndex] = curatedEntry(for: item, preserving: base[existingIndex])
            } else {
                indexByRef[ref] = base.count
                base.append(curatedEntry(for: item))
            }
        }
        return base
    }

    public static func removing(
        references removed: [String],
        from entries: [HomeFreeformCuratedEntry]
    ) -> [HomeFreeformCuratedEntry] {
        let removedSet = Set(removed)
        return sanitizedPlaylistEntries(entries).filter { entry in
            guard let ref = playlistReference(for: entry) else { return false }
            return !removedSet.contains(ref)
        }
    }

    public static func toggling(
        _ item: HomePlaylistEntry,
        in entries: [HomeFreeformCuratedEntry]
    ) -> [HomeFreeformCuratedEntry] {
        if contains(item.reference, in: entries) {
            return removing(references: [item.reference], from: entries)
        }
        return adding([item], to: entries)
    }

    /// 在可见歌单列表内移动顺序;当前设备上暂时不可见的歌单保留在原来的相对位置,不会丢失或被挤到末尾。
    public static func moving(
        listedReferences: [String],
        fromOffsets source: IndexSet,
        toOffset destination: Int,
        in entries: [HomeFreeformCuratedEntry]
    ) -> [HomeFreeformCuratedEntry] {
        let clean = sanitizedPlaylistEntries(entries)
        let currentRefs = references(in: clean)
        let movedListed = HomeArrangeOrderPolicy.moving(listedReferences, fromOffsets: source, toOffset: destination)
        let reorderedRefs = PlaylistMemberOrderPolicy.reordered(currentRefs, listedOrder: movedListed)
        var byRef: [String: HomeFreeformCuratedEntry] = [:]
        for entry in clean {
            if let ref = playlistReference(for: entry), byRef[ref] == nil {
                byRef[ref] = entry
            }
        }
        return reorderedRefs.compactMap { byRef[$0] }
    }

    public static func movingSingle(
        listedReferences: [String],
        reference: String,
        by offset: Int,
        in entries: [HomeFreeformCuratedEntry]
    ) -> [HomeFreeformCuratedEntry] {
        guard let fromIndex = listedReferences.firstIndex(of: reference) else { return sanitizedPlaylistEntries(entries) }
        let targetIndex = fromIndex + offset
        guard listedReferences.indices.contains(targetIndex) else { return sanitizedPlaylistEntries(entries) }
        var updatedListed = listedReferences
        updatedListed.swapAt(fromIndex, targetIndex)
        let clean = sanitizedPlaylistEntries(entries)
        let currentRefs = references(in: clean)
        let reorderedRefs = PlaylistMemberOrderPolicy.reordered(currentRefs, listedOrder: updatedListed)
        var byRef: [String: HomeFreeformCuratedEntry] = [:]
        for entry in clean {
            if let ref = playlistReference(for: entry), byRef[ref] == nil {
                byRef[ref] = entry
            }
        }
        return reorderedRefs.compactMap { byRef[$0] }
    }

    /// 已在部件配置中,但当前设备上暂时列不出来的歌单引用(隐藏、删除、音源停用或尚未同步)。
    public static func missingReferences(
        in entries: [HomeFreeformCuratedEntry],
        from listedReferences: [String]
    ) -> [String] {
        let listed = Set(listedReferences)
        return references(in: entries).filter { !listed.contains($0) }
    }

    /// 用户确认移除不可见歌单时执行:确认期间重新恢复可见的歌单保留不删。
    public static func forgetting(
        asked: [String],
        listedReferences: [String],
        in entries: [HomeFreeformCuratedEntry]
    ) -> [HomeFreeformCuratedEntry] {
        let askedSet = Set(asked)
        let stillMissing = missingReferences(in: entries, from: listedReferences).filter { askedSet.contains($0) }
        return removing(references: stillMissing, from: entries)
    }

    /// 解析当前设备上可显示的已选歌单条目,按用户在部件中排好的先后返回。
    public static func resolveVisibleEntries(
        in entries: [HomeFreeformCuratedEntry],
        playlists: [Playlist],
        smartPlaylists: [SmartPlaylist]
    ) -> [HomePlaylistEntry] {
        let wantedRefs = references(in: entries)
        guard !wantedRefs.isEmpty else { return [] }
        let selection = HomePlaylistSelection(scope: .chosen, references: wantedRefs)
        return selection.resolve(playlists: playlists, smartPlaylists: smartPlaylists)
    }

    /// 勾选/取消勾选歌单后联动调整区块显示条数:
    /// 若用户此前未刻意把 `itemLimit` 调到小于已选数量,则跟随新的已选数量(在当前展示样式允许的范围内)。
    public static func adjustedItemLimit(
        afterSelecting newCount: Int,
        previousCount: Int,
        currentLimit: Int,
        style: HomeFreeformDisplayStyle
    ) -> Int {
        guard newCount > 0 else {
            return HomeFreeformPolicy.clampedItemLimit(currentLimit, style: style)
        }
        let targetForPrevious = HomeFreeformPolicy.clampedItemLimit(max(previousCount, 1), style: style)
        let hadCustomSmallerCap = previousCount > 0 && currentLimit < targetForPrevious
        if hadCustomSmallerCap {
            return HomeFreeformPolicy.clampedItemLimit(min(currentLimit, newCount), style: style)
        }
        return HomeFreeformPolicy.clampedItemLimit(newCount, style: style)
    }
}
