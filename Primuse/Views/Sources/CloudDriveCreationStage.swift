import SwiftUI
import PrimuseKit

/// 新建网盘源时连接页和「添加音乐源」弹框之间的约定。源还没落库：授权时要写进源的东西先记在这里，
/// 选完目录（Google Drive 选完文件）由弹框一次落库；取消、授权失败、选目录前退出都不留源、不留钥匙串。
/// 由 `SourceTypeSelectionView` 放进环境，宿主各自的连接页内容不用改。
struct CloudDriveCreationStage {
    /// 还没落库的那份源。流程中途只往里写不进作用域指纹的字段（访问方式、扫描范围），
    /// 和建连接器之前填的客户端 ID。
    let draft: Binding<MusicSource>
    /// 授权拿到的账号。`cloudAccountID` 在作用域指纹里，落库时再写，免得流程中途让已建的连接器对不上。
    let account: Binding<CloudAccount?>
    /// 落库。参数同选目录页的 `onConfirm`：根目录是否已经列成功。
    let commit: (Bool) -> Void
}

private struct CloudDriveCreationStageKey: EnvironmentKey {
    static var defaultValue: CloudDriveCreationStage? { nil }
}

extension EnvironmentValues {
    var cloudDriveCreationStage: CloudDriveCreationStage? {
        get { self[CloudDriveCreationStageKey.self] }
        set { self[CloudDriveCreationStageKey.self] = newValue }
    }
}

extension CloudDriveCreationStage {
    /// 落库前补上授权时记下的账号，和所选目录的名字（选目录页平时直接写进库里的源，草稿不在库里，那一下是空的）。
    @MainActor
    static func preparedForCommit(
        _ draft: MusicSource,
        account: CloudAccount?,
        sourcesStore: SourcesStore
    ) -> MusicSource {
        var source = draft
        if let account {
            sourcesStore.upsertAccount(account)
            source.cloudAccountID = account.id
        }
        let selected = Set(source.scannedDirectories)
        for (path, rawName) in CloudDirectoryNameStore.displayNames(for: source.id) where selected.contains(path) {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { source.scannedDirectoryDisplayNames[path] = name }
        }
        return source
    }

    /// 草稿没落库就关了：删掉这份草稿名下写过的令牌、客户端凭据和目录名缓存。
    static func discardStoredCredentials(sourceID: String) {
        if !CloudTokenManager.deleteStoredCredentials(for: sourceID) {
            plog("⛔ Draft cloud credential rollback failed id=\(sourceID.prefix(8))…")
        }
        CloudDirectoryNameStore.deleteAll(for: sourceID)
    }
}

/// 没有自己连接页的宿主（引导页、发到电视）用的连接页内容。只有网盘会走到这里：别的类型在这两处仍是表单「保存」。
struct SourceCreationDefaultConnectionContent: View {
    let source: MusicSource
    let selectedDirectories: Binding<[String]>?

    var body: some View {
        let services = AppServices.shared
        page
            .environment(services.sourceManager)
            .environment(services.sourcesStore)
            .environment(services.musicLibrary)
            .environment(services.themeService)
    }

    @ViewBuilder
    private var page: some View {
        if CloudDriveSourceFlowPolicy.usesConnectionPage(for: source.type) {
            #if os(macOS)
            MacSourceCredentialAccess(source: source) {
                CloudDriveConnectionView(source: source, selectedDirectories: selectedDirectories ?? .constant([]))
            }
            #else
            CloudDriveConnectionView(source: source, selectedDirectories: selectedDirectories ?? .constant([]))
            #endif
        }
    }

    /// 宿主的 `onAdd` 之后调：网盘落库时已经选好了目录，这里开扫（这两个宿主原来只给 Jellyfin 开扫）。
    @MainActor
    static func scanAfterCreation(_ source: MusicSource) {
        guard CloudDriveSourceFlowPolicy.usesConnectionPage(for: source.type) else { return }
        let services = AppServices.shared
        services.scanService.scanAfterDirectorySelectionChange(
            sourceID: source.id,
            previousDirectories: [],
            sourceManager: services.sourceManager,
            library: services.musicLibrary,
            sourceStore: services.sourcesStore,
            scraperService: services.scraperService
        )
    }
}
