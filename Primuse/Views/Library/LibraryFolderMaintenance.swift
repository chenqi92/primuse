import PrimuseKit
import SwiftUI

/// 歌曲页文件夹「⋯」里的「增量扫描此目录」与「重新读取文件标签」。服务由页面在自己的视图
/// 层级里取好再交进来：导航栏菜单的宿主拿不到环境（见 `FolderPlaylistMenuButton`）。
@MainActor
struct LibraryFolderMaintenanceActions {
    var rescan: (() -> Void)?
    /// 重读哪一处。读不了的（标签由服务器给的）点了说原因，见 `TagRereadFlow`。
    var reread: TagRereadFlow.Target

    static func make(
        nodeID: LibraryFolderNodeID,
        index: LibraryFolderIndex?,
        scanService: ScanService,
        sourceManager: SourceManager,
        sourcesStore: SourcesStore,
        library: MusicLibrary,
        scraperService: MusicScraperService
    ) -> LibraryFolderMaintenanceActions? {
        // 系统资料库的歌单不是文件夹，里面没有文件。
        guard nodeID.sourceID != AppleMusicLibraryIdentity.sourceID,
              let index, let node = index.node(withID: nodeID),
              let source = sourcesStore.source(id: nodeID.sourceID),
              source.isEnabled, !source.isDeleted else { return nil }
        var actions = LibraryFolderMaintenanceActions(reread: .folder(node, index))
        if nodeID.kind == .folder || nodeID.kind == .scanRoot,
           ScanService.supportsFolderRescan(source),
           let anchor = LibraryFolderRescanAnchor.make(for: nodeID, in: index) {
            actions.rescan = {
                _ = scanService.rescanFolder(
                    of: source,
                    request: SourceFolderRescanRequest(
                        anchorSongID: anchor.songID,
                        levelsAbove: anchor.levelsAbove
                    ),
                    sourceManager: sourceManager,
                    library: library,
                    sourceStore: sourcesStore,
                    scraperService: scraperService
                )
            }
        }
        return actions
    }
}

struct LibraryFolderMaintenanceMenuItems: View {
    let actions: LibraryFolderMaintenanceActions

    var body: some View {
        if let rescan = actions.rescan {
            Button(action: rescan) {
                Label("folder_scan_incremental", systemImage: "arrow.clockwise")
            }
            .accessibilityIdentifier("libraryFolder.rescan")
        }
        TagRereadMenuButton(target: actions.reread)
    }
}

/// 扫描、重读标签的进度只在这一行里读：扫描时 `scanStates` 一秒变好几次，放在页面主体上会让整页
/// 跟着重绘（见扫描时音乐源页卡顿那次的教训）。
struct LibraryFolderMaintenanceStatus: View {
    @Environment(ScanService.self) private var scanService

    let sourceID: String

    var body: some View {
        if scanService.scanStates[sourceID]?.isScanning == true {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("scan_in_progress")
                    .font(.footnote)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .accessibilityElement(children: .combine)
        }
        TagRereadStrip(sourceID: sourceID)
    }
}
