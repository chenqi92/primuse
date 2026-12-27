import PrimuseKit
import SwiftUI

// MARK: - Folder tags

extension ListeningContentKind {
    /// 用哪一类收听的名字、图标和颜色。「其他」「不放进资料库」不是听法,它们的样子看 `DirectoryFolderTagStyle`。
    var directorySpace: ListeningSpace {
        switch self {
        case .music, .folderOnly, .excluded: .music
        case .spokenWord: .spokenWord
        case .podcast: .podcast
        case .ambient: .ambient
        }
    }
}

/// 文件夹标签在选目录页、文件页上的样子。
@MainActor
struct DirectoryFolderTagStyle {
    let title: String
    let systemImage: String
    let tint: Color
    /// 菜单里名字下面那一行。看名字就懂的几种不写。
    let caption: String?

    /// `hidesAfterScan` 见 `DirectoryFolderTag`,只影响「不放进资料库」的那一行说明。
    init(_ kind: ListeningContentKind, hidesAfterScan: Bool = false) {
        switch kind {
        case .excluded:
            title = String(localized: "directory_tag_excluded")
            systemImage = "eye.slash"
            tint = .secondary
            caption = hidesAfterScan
                ? String(localized: "directory_tag_excluded_drive_caption") : String(localized: "directory_tag_excluded_caption")
        case .folderOnly:
            title = String(localized: "directory_tag_folder_only")
            systemImage = "folder"
            tint = .secondary
            caption = String(localized: "directory_tag_folder_only_caption")
        case .music, .spokenWord, .podcast, .ambient:
            let space = kind.directorySpace
            title = space.title
            systemImage = space.systemImage
            tint = space.tint
            caption = nil
        }
    }
}

/// A selected scan folder's content tag; music keeps the usual file inference.
/// A folder without a tag of its own shows the nearest tagged parent's, which
/// is what its songs are classified by.
struct DirectoryFolderTag {
    let state: SpokenWordFolderTagState
    /// 跟随的那一级上级叫什么;给不出时菜单里用通用说法。
    let parentTitle: String?
    /// 这一行就是整个音乐源时不给「不放进资料库」:停用那个源就是了。
    let isWholeSource: Bool
    /// 按文件编号寻址的网盘,一首歌在哪个文件夹里只有扫描走完才知道:新扫到的歌那时才从资料库隐藏,选的时候就说明。
    let hidesAfterScan: Bool
    let set: (ListeningContentKind) -> Void
    var source: MusicSource? = nil
    var folderPath: String? = nil

    var kind: ListeningContentKind { state.kind }
    var space: ListeningSpace { kind.directorySpace }
    var followsParent: Bool { state.followsParent }
    @MainActor var style: DirectoryFolderTagStyle { DirectoryFolderTagStyle(kind) }

    /// 菜单里给哪几项。关了「单独归类环境音」时不给环境音。已经标成的那一项总在里面,好看见它、改回去。
    func options(separatesAmbient: Bool) -> [ListeningContentKind] {
        ListeningContentKind.allCases.filter { option in
            switch option {
            case .music, .spokenWord, .podcast: true
            case .ambient: separatesAmbient || kind == .ambient
            // 整个源都只在目录里列出来是说得通的(一个只放采样、音效的共享文件夹)。
            case .folderOnly: true
            case .excluded: !isWholeSource || kind == .excluded
            }
        }
    }

    /// 菜单标题下那一行:跟着上级时写明跟着谁。
    var followCaption: String? {
        guard followsParent else { return nil }
        guard let parentTitle, !parentTitle.isEmpty else {
            return String(localized: "directory_tag_follows_parent")
        }
        return String(format: String(localized: "directory_tag_follows_format"), parentTitle)
    }

    /// The tag for `path` of `source`, or nil for sources that offer no
    /// folders to choose (media servers and other whole-catalogue servers).
    /// `ancestors` are the folders passed on the way here, outermost first —
    /// on an item-id cloud drive they are the only way to know the parents.
    @MainActor
    static func forFolder(
        path: String,
        of source: MusicSource,
        ancestors: [String] = [],
        parentTitle: (@MainActor (String) -> String?)? = nil,
        store: SpokenWordStore = .shared
    ) -> DirectoryFolderTag? {
        guard SpokenWordFolderTag.supportsFolderTags(for: source.type) else { return nil }
        let sourceID = source.id
        let state = store.folderTagState(
            sourceID: sourceID,
            sourceType: source.type,
            path: path,
            ancestors: ancestors
        )
        let title: String?
        if let parent = state.inheritedFrom, state.followsParent {
            title = SourceDirectorySelectionPolicy.isRootPath(parent)
                ? (source.basePath ?? source.name)
                : parentTitle?(parent)
        } else {
            title = nil
        }
        return DirectoryFolderTag(
            state: state,
            parentTitle: title,
            isWholeSource: SourceDirectorySelectionPolicy.isRootPath(path),
            hidesAfterScan: source.type.usesOpaqueDirectoryIdentifiers,
            set: { store.setFolderKind($0, sourceID: sourceID, path: path, following: state) },
            source: source,
            folderPath: path
        )
    }
}

/// The capsule on a selected folder row; tapping it picks what is inside.
struct DirectoryFolderTagMenu: View {
    let tag: DirectoryFolderTag
    @State private var showsOverrideResetDialog = false
    @State private var pendingOverrideResetIDs: [String] = [] // crash-pattern: allow song-id-collection-property bounded conflicting per-song override IDs for the selected folder

    var body: some View {
        let style = tag.style
        Menu {
            Section {
                ForEach(tag.options(separatesAmbient: SpokenWordStore.shared.separatesAmbient), id: \.rawValue) { kind in
                    option(kind)
                }
            } header: {
                if let caption = tag.followCaption {
                    Text(verbatim: caption)
                } else {
                    Text("directory_tag_menu_title")
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: style.systemImage)
                    .font(.caption2.weight(.semibold))
                Text(style.title)
                    .font(.caption.weight(.semibold))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .opacity(0.7)
            }
            .foregroundStyle(style.tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background {
                // 跟着上级的用虚线框:看得出是有声书,也看得出不是这一级自己标的。
                if tag.followsParent {
                    Capsule()
                        .strokeBorder(style.tint.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                } else {
                    Capsule().fill(style.tint.opacity(0.14))
                }
            }
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(Text("directory_tag_menu_title"))
        .accessibilityValue(Text(verbatim: spokenValue))
        .confirmationDialog("", isPresented: $showsOverrideResetDialog, titleVisibility: .hidden) {
            Button(
                String(
                    format: String(localized: "content_type_apply_to_overrides_format"),
                    Int64(pendingOverrideResetIDs.count)
                )
            ) {
                let ids = pendingOverrideResetIDs
                pendingOverrideResetIDs = []
                SpokenWordStore.shared.clearSongOverrides(ids, in: AppServices.shared.musicLibrary)
            }
            Button("content_type_keep_overrides", role: .cancel) {
                pendingOverrideResetIDs = []
            }
        }
    }

    /// 读屏念的值:跟着上级时连同跟着谁一起念。
    private var spokenValue: String {
        let title = tag.style.title
        guard let caption = tag.followCaption else { return title }
        return title + ", " + caption
    }

    private func option(_ kind: ListeningContentKind) -> some View {
        let style = DirectoryFolderTagStyle(kind, hidesAfterScan: tag.hidesAfterScan)
        let symbol = tag.kind == kind ? "checkmark" : style.systemImage
        return Button {
            select(kind)
        } label: {
            if let caption = style.caption {
                Text(verbatim: style.title)
                Text(verbatim: caption)
                Image(systemName: symbol)
            } else {
                Label(style.title, systemImage: symbol)
            }
        }
    }

    private func select(_ kind: ListeningContentKind) {
        tag.set(kind)
        guard !kind.isPlacementOnly,
              let source = tag.source,
              let folderPath = tag.folderPath else { return }
        Task {
            let conflicts = await SpokenWordStore.shared.conflictingFolderOverrideSongIDs(
                for: source,
                folderPath: folderPath,
                chosenKind: kind,
                in: AppServices.shared.musicLibrary
            )
            guard !conflicts.isEmpty else { return }
            pendingOverrideResetIDs = conflicts
            showsOverrideResetDialog = true
        }
    }
}
