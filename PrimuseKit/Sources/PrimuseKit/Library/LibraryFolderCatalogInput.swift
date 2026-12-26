import Foundation

/// 按曲库目录建文件夹索引的输入。
public struct LibraryFolderCatalogInput: Sendable {
    public let catalog: LibraryCatalog
    /// 已启用源里的哪些类别进索引:nil 是全部可见的歌(首页、车机),`folderKinds` 是音乐加上标成「其他」的文件夹里的(歌曲页、搜索、电视)。
    public var kinds: Set<LibraryCatalogContentKind>?
    /// 全是有声(有声书、播客)的文件夹按书架的章节顺序读,相当于旧接口传进整库的有声 id。
    public var ordersSpokenWordLikeShelf: Bool
    /// 只建这一个源(按源看的歌曲页):只读这个源的行。
    public var sourceID: String?
    /// 连标成「不放进资料库」的一起(`kinds` 为 nil 时)。绑在文件夹上的歌单要:它的成员是那个文件夹里的歌,少读了,
    /// 下次扫描提交时就会把它们从歌单里去掉。
    public var includesExcluded: Bool

    public init(
        catalog: LibraryCatalog,
        kinds: Set<LibraryCatalogContentKind>?,
        ordersSpokenWordLikeShelf: Bool,
        sourceID: String? = nil,
        includesExcluded: Bool = false
    ) {
        self.catalog = catalog
        self.kinds = kinds
        self.ordersSpokenWordLikeShelf = ordersSpokenWordLikeShelf
        self.sourceID = sourceID
        self.includesExcluded = includesExcluded
    }
}

extension LibraryFolderCatalogInput {
    var scope: LibrarySongScope {
        LibrarySongScope(kinds: kinds, sourceID: sourceID, includesExcluded: includesExcluded)
    }

    /// 索引里会有的类别。索引建好之后才标成「不放进资料库」的歌,按 id 来问时也认得出它不在里面了。
    var listedKinds: Set<LibraryCatalogContentKind>? {
        kinds ?? (includesExcluded ? nil : LibraryCatalogContentKind.libraryKinds)
    }

    /// 自己就标成「不放进资料库」的扫描根不先建好:里面没有看得见的歌,建出来只是个空文件夹。里面另外标成音乐、有声书的
    /// 子文件夹有歌时,它照样随着那些歌出现。
    func leavesOut(root path: String, sourceID: String) -> Bool {
        !includesExcluded && catalog.groupingConfiguration.classification.excludesFolder(path, sourceID: sourceID)
    }
}
