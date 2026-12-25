import PrimuseKit
import SwiftUI

/// 「下载整个文件夹」从点下去到确认框:要下的歌先数好。
@MainActor
@Observable
final class HomeFolderCacheAction {
    var request: HomeFolderDownloadRequest?
    var folderTitle = ""
    var preparingNodeID: LibraryFolderNodeID?
    @ObservationIgnored private var preparation: Task<Void, Never>?

    init() {}
}

extension HomeFolderCacheAction {
    func prepare(
        node: LibraryFolderNode,
        index: LibraryFolderIndex,
        library: MusicLibrary,
        source: MusicSource?,
        cloudBackedLocalSourceIDs: Set<String>
    ) {
        cancelPreparation()
        preparingNodeID = node.id
        preparation = Task {
            // 模型不在内存里时歌从曲库目录取;答不了(外层 nil)就不弹确认、什么都不下载,不当成文件夹里没有歌。
            let prepared = await HomeFolderSongs.offlineRequest(
                node: node, index: index, library: library, source: source,
                cloudBackedLocalSourceIDs: cloudBackedLocalSourceIDs
            )
            guard !Task.isCancelled else { return }
            folderTitle = HomeDiscoveryText.folderTitle(node)
            if let prepared { request = prepared }
            preparingNodeID = nil
            preparation = nil
        }
    }

    func cancelPreparation() {
        preparation?.cancel()
        preparation = nil
        preparingNodeID = nil
    }
}

/// 文件夹菜单里跟文件打交道的两项:下载整个文件夹、重新读取里面的文件标签(连同子文件夹)。
struct HomeFolderFileMenuItems: View {
    let node: LibraryFolderNode
    let index: LibraryFolderIndex?
    let library: MusicLibrary
    let source: MusicSource?
    let sourceManager: SourceManager
    let action: HomeFolderCacheAction

    var body: some View {
        download
        // 系统资料库的歌单不是文件夹,里面没有文件。
        if node.sourceID != AppleMusicLibraryIdentity.sourceID {
            TagRereadMenuButton(target: .folder(node, index))
        }
    }

    @ViewBuilder
    private var download: some View {
        let ownerID = FolderOfflineDownloadRequest.ownerID(for: node.id)
        if sourceManager.activeOfflineBatchOwnerIDs.contains(ownerID) {
            Button(HomeDiscoveryText.string("folder_cache_cancel"), systemImage: "stop.circle") {
                sourceManager.cancelOfflineBatch(ownerID: ownerID)
            }
            .accessibilityIdentifier("folder.cancelCache")
        } else if let source,
                  OfflineDownloadActionPolicy.allowsFolderDownload(
                    for: source,
                    cloudBackedLocalSourceIDs: sourceManager.cloudBackedLocalSourceIDs
                  ) {
            Button("source_cache_all_confirm", systemImage: "arrow.down.circle") {
                guard let index else { return }
                action.prepare(
                    node: node,
                    index: index,
                    library: library,
                    source: source,
                    cloudBackedLocalSourceIDs: sourceManager.cloudBackedLocalSourceIDs
                )
            }
            .disabled(index == nil || node.descendantSongCount == 0 || action.preparingNodeID != nil)
            .accessibilityIdentifier("folder.cacheAll")
        }
    }
}

struct HomeFolderCacheConfirmation: ViewModifier {
    @Bindable var action: HomeFolderCacheAction
    let sourceManager: SourceManager

    func body(content: Content) -> some View {
        content
            .alert(item: $action.request) { request in
                Alert(
                    title: Text("source_cache_all_confirm"),
                    message: Text(String(
                        format: HomeDiscoveryText.string("folder_cache_confirm_format"),
                        action.folderTitle, request.count
                    )),
                    primaryButton: .default(Text("source_cache_all_confirm")) {
                        request.start(on: sourceManager)
                    },
                    secondaryButton: .cancel()
                )
            }
            .onDisappear { action.cancelPreparation() }
    }
}
