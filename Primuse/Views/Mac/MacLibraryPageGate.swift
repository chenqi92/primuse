#if os(macOS)
import SwiftUI

/// Mac 主窗口里一页按它的显示规则(`MacPageKind.readiness`)出现:
/// - `.always`:随时画;
/// - `.catalog`:曲库可用就画;一次性大库升级迁移期间显示迁移进度。
struct MacLibraryPageGate: ViewModifier {
    let kind: MacPageKind
    @Environment(MusicLibrary.self) private var library

    func body(content: Content) -> some View {
        let readiness = kind.readiness
        Group {
            if readiness != .always && library.showsCatalogProgressUI {
                CatalogUpgradeMigrationProgressView(
                    state: library.upgradeMigrationState,
                    replaceState: library.snapshotReplaceState
                )
            } else if MacPageKind.showsContent(readiness, isUsable: library.isUsable, isReady: library.isReady) {
                content
            } else {
                MacLibraryPageLoading()
            }
        }
    }
}

extension View {
    /// 这一页按 `kind` 的显示规则出现。
    func macLibraryPage(_ kind: MacPageKind) -> some View {
        modifier(MacLibraryPageGate(kind: kind))
    }
}

extension MacRoute {
    /// 侧栏、标题栏选中的这一项是哪种页(显示规则见 `MacPageKind.readiness`)。
    var pageKind: MacPageKind {
        switch self {
        case .home: .home
        case .stats: .listeningStats
        case .search: .search
        case .sources: .sources
        case .section(let section): .section(section)
        case .liked: .likedSongs
        case .playlist: .playlist
        case .smartPlaylist: .smartPlaylist
        case .source: .source
        }
    }
}

extension MacTool {
    /// 「工具」弹框是哪种页:设备互传(`.transferTool`,U12 起从目录列),其余三个读目录或不读曲库(`.tool`,U10)。
    var pageKind: MacPageKind {
        self == .deviceTransfer ? .transferTool : .tool
    }
}

/// 一页在等歌曲模型装回来:只铺底色,慢的时候(半秒后)再亮出进度与一句话,同主窗口的启动占位。
struct MacLibraryPageLoading: View {
    @State private var showsProgress = false

    var body: some View {
        ZStack {
            PMColor.bg.ignoresSafeArea()
            if showsProgress {
                VStack(spacing: 16) {
                    ProgressView()
                    Text("library_preparing")
                        .font(.subheadline)
                        .foregroundStyle(PMColor.textMuted)
                }
                .pmFadeTransition(motion: .contentAppear)
            }
        }
        // 弹框里也有个像样的大小(弹框的尺寸本来由里面的页面给)。
        .frame(minWidth: 320, maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
        .task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            showsProgress = true
        }
    }
}
#endif
