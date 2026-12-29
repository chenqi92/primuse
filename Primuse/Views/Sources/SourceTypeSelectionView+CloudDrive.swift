import SwiftUI
import PrimuseKit

/// 网盘没有表单：点类型直接拿一份新草稿进连接页，选完目录（Google Drive 选完文件）才落库；
/// 取消、授权失败、选目录前退出都不留源、不留钥匙串（`SourceCreationPersistencePolicy`）。
extension SourceTypeSelectionView {
    func startCloudDriveConnection(_ type: MusicSourceType, preferredName: String? = nil) {
        guard addTarget == nil, connectionSource == nil else { return }
        let typedName = preferredName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = typedName.isEmpty
            ? CloudDriveSourceFlowPolicy.defaultName(base: type.displayName, existingNames: sourceStore.sources.map(\.name))
            : typedName
        let draft = CloudDriveSourceFlowPolicy.draftSource(type: type, name: name)
        stagedCloudAccount = nil
        connectionCommitIsDeferred = true
        connectionWasCommitted = false
        onConnectionStart(draft)
        connectionSource = draft
        addTarget = .type(type)
        plog("☁️ New cloud source draft type=\(type.rawValue) id=\(draft.id.prefix(8))… opens its connection page")
    }

    /// 上次没填完、进程又被结束的是网盘那张旧表单：网盘已经没有表单了，直接进连接页，名称沿用草稿里填的。
    func resumeRestoredCloudDraftIfNeeded() {
        guard let restored = pendingRestoredCloudDraft, let type = restored.sourceType else { return }
        pendingRestoredCloudDraft = nil
        #if os(iOS)
        AddSourceDraftStore.clear()
        #endif
        startCloudDriveConnection(type, preferredName: restored.draft.name)
    }

    /// 放进连接页环境的约定；只在新建网盘、还没落库时有。
    var cloudDriveCreationStage: CloudDriveCreationStage? {
        guard connectionCommitIsDeferred,
              let draft = connectionSource,
              CloudDriveSourceFlowPolicy.usesConnectionPage(for: draft.type) else { return nil }
        return CloudDriveCreationStage(
            draft: Binding(get: { connectionSource ?? draft }, set: { connectionSource = $0 }),
            account: $stagedCloudAccount,
            commit: { connectionValidated in commitDeferredConnection(connectionValidated: connectionValidated) }
        )
    }

    /// 落库。网盘先补上授权时记下的账号和所选目录的名字，落库后马上把凭据包里这一项推上去
    /// （草稿期它不在源列表里，授权那一刻推不出去）。
    func commitDraft(_ draft: MusicSource) throws -> MusicSource {
        guard CloudDriveSourceFlowPolicy.usesConnectionPage(for: draft.type) else {
            try onAdd(draft)
            return draft
        }
        let source = CloudDriveCreationStage.preparedForCommit(draft, account: stagedCloudAccount, sourcesStore: sourceStore)
        try onAdd(source)
        SourceCredentialBundlePusher.shared.schedule(sourceID: source.id)
        plog("☁️ New cloud source saved type=\(source.type.rawValue) id=\(source.id.prefix(8))… dirs=\(source.scannedDirectories.count) account=\(source.cloudAccountID != nil)")
        return source
    }

    /// 草稿没落库就关了：删掉为它写过的密码，网盘再删令牌、客户端凭据和目录名缓存。
    func discardDraftCredentials(_ source: MusicSource) {
        if !KeychainService.deletePassword(for: source.id) {
            plog("⛔ Draft source credential rollback failed id=\(source.id.prefix(8))…")
        }
        if SourcePermanentDeletionPolicy.requiredCredentialStores(for: source.type, authType: source.authType)
            .contains(.cloudCredentials) {
            CloudDriveCreationStage.discardStoredCredentials(sourceID: source.id)
        }
    }
}

extension SourceTypeSelectionView where ConnectionContent == SourceCreationDefaultConnectionContent {
    /// 没有自己连接页的宿主（引导页、发到电视）：别的类型照旧是表单「保存」；
    /// 网盘一样直达连接页，选完目录落库后在这里开扫（这两个宿主自己只给 Jellyfin 开扫）。
    init(
        submitIntent: AddSourceSubmitIntent = .save,
        onOfflineSave: (() -> Void)? = nil,
        onAdd: @escaping (MusicSource) throws -> Void
    ) {
        self.init(
            submitIntent: submitIntent,
            onAdd: { source in
                try onAdd(source)
                SourceCreationDefaultConnectionContent.scanAfterCreation(source)
            },
            onConnectionStart: { _ in },
            onConnectionFinish: { _ in },
            onConnectionCancel: { source in
                Task { await AppServices.shared.sourceManager.removeConnector(for: source.id) }
            },
            connectionContent: { source, stagedDirectories, _ in
                SourceCreationDefaultConnectionContent(source: source, selectedDirectories: stagedDirectories)
            }
        )
        self.onOfflineSave = onOfflineSave
    }
}
