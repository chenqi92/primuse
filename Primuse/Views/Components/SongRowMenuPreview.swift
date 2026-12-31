import PrimuseKit
import SwiftUI

extension View {
    /// 歌曲行的长按 / 右键菜单。iPhone、iPad 的列表行给一张不透明的预览:行本身没有底色,
    /// iOS 26 起系统把它挪到菜单上方时不再垫底,会和下面那一行的字叠在一起。
    /// 时间线与封面外观自己有卡片底和预览形状,不换。
    @ViewBuilder
    func songRowContextMenu<MenuItems: View, Preview: View>(
        isEnabled: Bool, showsPreview: Bool,
        @ViewBuilder menuItems: () -> MenuItems, @ViewBuilder preview: () -> Preview
    ) -> some View {
        #if os(iOS)
        if isEnabled, showsPreview {
            contextMenu(menuItems: menuItems, preview: preview)
        } else if isEnabled {
            contextMenu(menuItems: menuItems)
        } else {
            self
        }
        #else
        if isEnabled {
            contextMenu {
                menuItems().labelStyle(.titleAndIcon)
            }
        } else {
            self
        }
        #endif
    }
}

/// 长按歌曲行时浮起来的那张卡片:封面、歌名、艺人和专辑,底不透明。
/// 预览由系统放进独立的宿主里画,封面要读的两个模型显式带上。
struct SongRowMenuPreview: View {
    let song: Song
    let artistName: String?
    /// 行所在列表的宽度;还没量出来时为 nil。
    let containerWidth: CGFloat?
    let library: MusicLibrary
    let sourceManager: SourceManager

    static func width(in containerWidth: CGFloat?) -> CGFloat {
        guard let containerWidth, containerWidth.isFinite, containerWidth > 0 else { return 320 }
        return min(max(containerWidth - 48, 240), 420)
    }

    private var subtitle: String {
        [artistName, song.albumTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
            CachedArtworkView(
                coverRef: song.coverArtFileName, songID: song.id, size: 52, cornerRadius: 8,
                sourceID: song.sourceID, filePath: song.filePath, fileFormat: song.fileFormat
            )
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: song.title).font(.body).foregroundStyle(.primary)
                if !subtitle.isEmpty {
                    Text(verbatim: subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(width: Self.width(in: containerWidth))
        #if os(iOS)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        #endif
        .environment(library)
        .environment(sourceManager)
    }
}
