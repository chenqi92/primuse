import Foundation
import PrimuseKit

// MARK: - 发布之后才变得可读的目录

extension MusicLibrary {
    /// 镜像宣布目录可读(转到主线程)时调用:没接上就补接,再把等着目录的艺人名设置、专辑艺人文件夹照最新的一份做掉。
    func catalogBecameReadable() {
        guard attachCatalogIfItBecameReadable() else { return }
        if let configuration = takePreparingArtistNameConfiguration() {
            updateArtistNameConfiguration(configuration)
        }
        if let folders = takePreparingAlbumArtistFolders() {
            updateAlbumArtistFolders(folders)
        }
    }

    /// 发布那一刻目录要是还读不了(上次的整库分组重建没做完,这次打开接着做),`startCatalogIfNeeded()` 接不上它,
    /// 之后也没有别处再接:整个会话里按行写目录的修改都落不进去,改艺人名设置、专辑艺人文件夹直接丢掉。
    /// 发布收尾和目录变得可读时各试一次,接上后按目录重读一次计数与分类。返回目录此刻是否接着、可读。
    @discardableResult
    func attachCatalogIfItBecameReadable() -> Bool {
        guard !isPreparing, hasAuthoritativeCatalog else { return false }
        guard !catalogAttached else { return true }
        startCatalogIfNeeded()
        guard catalogAttached else { return false }
        plog("📚 catalog attached after the library was published")
        catalogCollectionLookups = CatalogCollectionLookups()
        visibleSongCollectionRevision &+= 1
        visibleAlbumsRevision &+= 1
        applyLaunchCountsFromTheCatalog()
        refreshSourceIDsWithPlayableSongs()
        catalogDidChangeWhileTheModelIsOut()
        refreshContentClassification()
        return true
    }

    func takePreparingArtistNameConfiguration() -> ArtistNameConfiguration? {
        defer { preparingArtistNameConfiguration = nil }
        return preparingArtistNameConfiguration
    }

    func takePreparingAlbumArtistFolders() -> AlbumArtistFolderIndex? {
        defer { preparingAlbumArtistFolders = nil }
        return preparingAlbumArtistFolders
    }
}
