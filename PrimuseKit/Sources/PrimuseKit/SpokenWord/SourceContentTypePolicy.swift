import Foundation

/// 编辑音乐源时「内容类型」这一块:整个来源一行,按库组织的服务器再按库各一行。
///
/// 两种行存的都是 `SpokenWordStore` 里的保留键(整源 `/`、库 `/libraries/<id>`)。
/// 规则引擎按 单首手动 > 库标签 > 整源标签 > 文件推断 取值,所以存下的「音乐」会盖过
/// 流派与 .m4b,不存就交回推断。
public enum SourceContentTypePolicy {
    /// 整源一行有没有「自动识别」。源类型自己声明了内容(Audiobookshelf、听书)的,
    /// 不存标签就是声明的那种,用不着这一项。
    public static func offersAutomatic(for sourceType: MusicSourceType) -> Bool {
        sourceType.declaredListeningContentKind == nil
    }

    /// 整源一行打开时显示的选择,nil = 自动识别。
    ///
    /// 只有一个库、不单独列库行时,那个库自己的标签比整源优先,一并算在这一行里,
    /// 免得看到「自动识别」却被藏起来的库标签归成了别的。
    public static func initialWholeChoice(
        sourceType: MusicSourceType,
        storedWholeKind: ListeningContentKind?,
        mergedLibraryKind: ListeningContentKind? = nil
    ) -> ListeningContentKind? {
        mergedLibraryKind ?? storedWholeKind ?? sourceType.declaredListeningContentKind
    }

    /// 整源一行的选择要存成什么标签。自动识别不存;选「音乐」存显式的音乐。
    /// 有声明的源选回声明的那种不存,和没动过一样。
    public static func storedWholeKind(
        for choice: ListeningContentKind?,
        sourceType: MusicSourceType
    ) -> ListeningContentKind? {
        guard let choice else { return nil }
        if let declared = sourceType.declaredListeningContentKind, choice == declared { return nil }
        return choice
    }

    /// 按库各行要不要列出来。只有一个库时整源一行就够了;那个库被设成「不同步」时照样列出,
    /// 不然没处改回来。还没读到、读不到或读到空列表时照旧显示那一行说明。
    public static func listsLibraryRows(libraryCount: Int, hasExcludedLibrary: Bool) -> Bool {
        libraryCount != 1 || hasExcludedLibrary
    }

    /// 编辑音乐源时,判断某条拥有单曲手动归类的曲目在当前表单选择下是否与所选的源 / 资料库类型冲突。
    /// - 当目标为具体类型(如 `.podcast`)时,单曲手动归类与该类型不同即视为冲突;
    /// - 当目标为「自动识别」(`nil`)时,任何残留的单曲手动归类都属于可还原的单独归类;
    /// - 已选「不同步」(`.excluded`)的资料库不参与重置。
    public static func conflictsWithCurrentChoice(
        location: LibrarySongOverrideLocation,
        overrideKind: ListeningContentKind,
        sourceType: MusicSourceType,
        wholeChoice: ListeningContentKind?,
        mergesSingleLibrary: Bool,
        libraryChoices: [String: ServerLibraryChoice]
    ) -> Bool {
        guard !overrideKind.isPlacementOnly else { return false }
        let targetKind: ListeningContentKind?
        if !mergesSingleLibrary,
           let libraryID = location.serverLibraryID,
           let choice = libraryChoices[libraryID] {
            switch choice {
            case .excluded:
                return false
            case .followSource:
                targetKind = wholeChoice ?? sourceType.declaredListeningContentKind
            case .music, .spokenWord, .podcast, .ambient:
                targetKind = choice.storedLibraryKind
            }
        } else {
            targetKind = wholeChoice ?? sourceType.declaredListeningContentKind
        }
        guard let targetKind else { return true }
        return overrideKind != targetKind
    }

    /// 整个音乐源范围内与当前表单选择不一致的单曲手动归类 ID(保持传入顺序)。
    public static func conflictingOverrideSongIDs(
        in locations: [LibrarySongOverrideLocation],
        perSongOverrides: [String: ListeningContentKind],
        sourceType: MusicSourceType,
        wholeChoice: ListeningContentKind?,
        mergesSingleLibrary: Bool,
        libraryChoices: [String: ServerLibraryChoice]
    ) -> [String] {
        locations.compactMap { location in
            guard let kind = perSongOverrides[location.id],
                  conflictsWithCurrentChoice(
                      location: location,
                      overrideKind: kind,
                      sourceType: sourceType,
                      wholeChoice: wholeChoice,
                      mergesSingleLibrary: mergesSingleLibrary,
                      libraryChoices: libraryChoices
                  ) else { return nil }
            return location.id
        }
    }

    /// 单个服务端资料库行内与所选 `choice` 不一致的单曲手动归类 ID。
    public static func conflictingOverrideSongIDs(
        forLibraryID libraryID: String,
        choice: ServerLibraryChoice,
        in locations: [LibrarySongOverrideLocation],
        perSongOverrides: [String: ListeningContentKind],
        sourceType: MusicSourceType,
        wholeChoice: ListeningContentKind?
    ) -> [String] {
        guard choice != .excluded else { return [] }
        let choices = [libraryID: choice]
        return locations.compactMap { location in
            guard location.serverLibraryID == libraryID,
                  let kind = perSongOverrides[location.id],
                  conflictsWithCurrentChoice(
                      location: location,
                      overrideKind: kind,
                      sourceType: sourceType,
                      wholeChoice: wholeChoice,
                      mergesSingleLibrary: false,
                      libraryChoices: choices
                  ) else { return nil }
            return location.id
        }
    }

    /// 目录标签改为 `chosenKind` 时,直接归该目录管辖(未被更内层已打标签的子目录接管)且与 `chosenKind` 冲突的单曲手动归类 ID。
    public static func conflictingDirectoryOverrideSongIDs(
        folderPath: String,
        chosenKind: ListeningContentKind,
        descriptor: LibraryFolderSourceDescriptor,
        existingFolderTags: [String: ListeningContentKind],
        topology: SpokenWordFolderTopology? = nil,
        in locations: [LibrarySongOverrideLocation],
        perSongOverrides: [String: ListeningContentKind]
    ) -> [String] {
        guard !chosenKind.isPlacementOnly, !locations.isEmpty else { return [] }
        if descriptor.pathSemantics == .opaque {
            if SourceDirectorySelectionPolicy.isRootPath(folderPath) {
                let subtags = existingFolderTags.filter { !SpokenWordFolderTag.isReservedPath($0.key) }
                let claimedByChild = topology?.fileKinds(in: subtags) ?? [:]
                return locations.compactMap { location in
                    guard claimedByChild[location.filePath] == nil,
                          let kind = perSongOverrides[location.id],
                          !kind.isPlacementOnly,
                          kind != chosenKind else { return nil }
                    return location.id
                }
            }
            guard let topology, !topology.isEmpty else { return [] }
            let insideTarget = topology.files(inside: [folderPath])
            guard !insideTarget.isEmpty else { return [] }
            var childTags: [String: ListeningContentKind] = [:]
            for (tagPath, tagKind) in existingFolderTags
            where !SpokenWordFolderTag.isReservedPath(tagPath) && !SourceDirectorySelectionPolicy.isSamePath(tagPath, folderPath) {
                if SourceDirectorySelectionPolicy.nearestEnclosing(
                    of: tagPath,
                    among: [folderPath],
                    ancestors: [],
                    for: nil
                ) != nil || isOpaqueDescendant(tagPath, of: folderPath, parents: topology.directoryParents) {
                    childTags[tagPath] = tagKind
                }
            }
            let claimedByChild = childTags.isEmpty ? [:] : topology.fileKinds(in: childTags)
            return locations.compactMap { location in
                guard insideTarget.contains(location.filePath),
                      claimedByChild[location.filePath] == nil,
                      let kind = perSongOverrides[location.id],
                      !kind.isPlacementOnly,
                      kind != chosenKind else { return nil }
                return location.id
            }
        }

        var effectiveTags = existingFolderTags.filter { !SpokenWordFolderTag.isReservedPath($0.key) }
        if SourceDirectorySelectionPolicy.isRootPath(folderPath) {
            let childPaths = effectiveTags.keys.filter { !SourceDirectorySelectionPolicy.isRootPath($0) }.sorted()
            let childPolicy = childPaths.isEmpty
                ? nil
                : LibraryFolderPathPolicy(scanRoots: childPaths, semantics: descriptor.pathSemantics, encoding: descriptor.pathEncoding)
            return locations.compactMap { location in
                if let childPolicy, childPolicy.placement(for: location.filePath).category == .folder {
                    return nil
                }
                guard let kind = perSongOverrides[location.id],
                      !kind.isPlacementOnly,
                      kind != chosenKind else { return nil }
                return location.id
            }
        }

        let targetIdentity = LibraryFolderPathPolicy(
            scanRoots: [folderPath],
            semantics: descriptor.pathSemantics,
            encoding: descriptor.pathEncoding
        ).scanRoots.first?.identityPath
        guard let targetIdentity else { return [] }
        effectiveTags[folderPath] = chosenKind
        let policy = LibraryFolderPathPolicy(
            scanRoots: effectiveTags.keys.sorted(),
            semantics: descriptor.pathSemantics,
            encoding: descriptor.pathEncoding
        )
        return locations.compactMap { location in
            let placement = policy.placement(for: location.filePath)
            guard placement.category == .folder,
                  placement.scanRoot?.identityPath == targetIdentity,
                  let kind = perSongOverrides[location.id],
                  !kind.isPlacementOnly,
                  kind != chosenKind else { return nil }
            return location.id
        }
    }

    private static func isOpaqueDescendant(_ folder: String, of ancestor: String, parents: [String: String]) -> Bool {
        var current = parents[folder]
        var visited = Set<String>()
        while let id = current, visited.insert(id).inserted {
            if id == ancestor { return true }
            current = parents[id]
        }
        return false
    }
}

/// 源设置里一个服务端资料库的去向。
public enum ServerLibraryChoice: String, Hashable, Sendable {
    /// 不存库标签,跟着整源那一行走。
    case followSource
    case music
    case spokenWord
    case podcast
    case ambient
    case excluded

    /// 编辑已有源时按排除项、已存库标签与服务端库类型确定每一行的当前选择。
    /// 库标签里的 `folderOnly`、`excluded` 只给文件夹用,库这里没有这两项;真遇上时跟着整源那一行,不能当成「不同步」——
    /// 保存一次就把库里的歌删了。
    public static func initialChoice(
        for library: ServerLibraryDescriptor,
        sourceType: MusicSourceType,
        isExcluded: Bool,
        storedKind: ListeningContentKind?,
        hasExplicitDecision: Bool,
        hasExplicitPodcastDecision: Bool = false
    ) -> ServerLibraryChoice {
        if isExcluded { return .excluded }
        if let storedKind {
            switch storedKind {
            case .music: return .music
            case .podcast: return .podcast
            case .ambient: return .ambient
            case .folderOnly, .excluded: return .followSource
            case .spokenWord:
                if library.kind == .podcasts, !hasExplicitPodcastDecision { return .podcast }
                return .spokenWord
            }
        }
        if !hasExplicitDecision {
            if library.kind == .podcasts { return .podcast }
            if library.defaultsToSpokenWord { return .spokenWord }
        }
        return .followSource
    }

    /// 保存源设置时落入 `SpokenWordStore` 的库标签。nil = 不存(跟随来源),或该库已排除。
    public var storedLibraryKind: ListeningContentKind? {
        switch self {
        case .followSource, .excluded: return nil
        case .music: return .music
        case .spokenWord: return .spokenWord
        case .podcast: return .podcast
        case .ambient: return .ambient
        }
    }
}
