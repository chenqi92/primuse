import SwiftUI
import PrimuseKit
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct SourceTypeSelectionView<ConnectionContent: View>: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) var dismiss
    @Environment(ThemeService.self) var theme
    @Environment(AppleMusicService.self) private var appleMusic
    @Environment(SourcesStore.self) var sourceStore
    let submitIntent: AddSourceSubmitIntent
    let restoredDraft: AddSourceDraftRestoration.Pending?
    let initialPalveniPrefill: PalveniConnectSourcePrefill?
    var onOfflineSave: (() -> Void)?
    let onAdd: (MusicSource) throws -> Void
    let onConnectionStart: (MusicSource) -> Void
    let onConnectionFinish: (MusicSource) -> Void
    let onConnectionCancel: (MusicSource) -> Void
    let connectionContent: (MusicSource, Binding<[String]>?, ((Bool) -> Void)?) -> ConnectionContent

    init(
        submitIntent: AddSourceSubmitIntent = .save,
        restoredDraft: AddSourceDraftRestoration.Pending? = nil,
        initialPalveniPrefill: PalveniConnectSourcePrefill? = nil,
        onAdd: @escaping (MusicSource) throws -> Void,
        onConnectionStart: @escaping (MusicSource) -> Void,
        onConnectionFinish: @escaping (MusicSource) -> Void,
        onConnectionCancel: @escaping (MusicSource) -> Void,
        @ViewBuilder connectionContent: @escaping (MusicSource, Binding<[String]>?, ((Bool) -> Void)?) -> ConnectionContent
    ) {
        self.submitIntent = submitIntent
        self.restoredDraft = restoredDraft
        self.initialPalveniPrefill = initialPalveniPrefill
        self.onAdd = onAdd
        self.onConnectionStart = onConnectionStart
        self.onConnectionFinish = onConnectionFinish
        self.onConnectionCancel = onConnectionCancel
        self.connectionContent = connectionContent
        if let restoredDraft, let type = restoredDraft.sourceType {
            if CloudDriveSourceFlowPolicy.usesConnectionPage(for: type) {
                _pendingRestoredCloudDraft = State(initialValue: restoredDraft)
            } else {
                _addTarget = State(initialValue: .type(type))
                _activeRestoredDraft = State(initialValue: restoredDraft)
            }
        } else if let initialPalveniPrefill {
            _addTarget = State(initialValue: .palveniConnect(initialPalveniPrefill))
        }
    }

    /// 合并成单一 item 驱动一个 .sheet,避免发现服务刷新时多个 sheet 互相收掉。
    enum AddSourceTarget: Identifiable {
        case type(MusicSourceType)
        case device(DiscoveredDevice)
        case palveniConnect(PalveniConnectSourcePrefill)
        var id: String {
            switch self {
            case .type(let type): return "type-\(type.rawValue)"
            case .device(let device): return "device-\(device.id)"
            case .palveniConnect(let prefill): return "palveni-\(prefill.id)"
            }
        }

        var sourceType: MusicSourceType {
            switch self {
            case .type(let type): return type
            case .device(let device): return device.sourceType
            case .palveniConnect(let prefill): return prefill.sourceType
            }
        }
    }
    @State var addTarget: AddSourceTarget?
    /// 交给当前这张表单的草稿。表单一关就清掉: 取消之后再点同一种类型,
    /// 应该是一张空表。
    @State private var activeRestoredDraft: AddSourceDraftRestoration.Pending?
    /// Apple Music 没有表单可填 —— 点它就是请求授权, 通过之后直接建源并同步。
    @State private var isAuthorizingAppleMusic = false
    @State private var showAppleMusicAuthorizationAlert = false
    @State private var synologyLogin: SynologyCreationStage?
    @State var connectionSource: MusicSource?
    @State var connectionCommitIsDeferred = false
    @State var connectionWasCommitted = false
    /// 新建网盘时授权拿到的账号（见 `CloudDriveCreationStage`）和要直达连接页的旧网盘草稿。
    @State var stagedCloudAccount: CloudAccount?
    @State var pendingRestoredCloudDraft: AddSourceDraftRestoration.Pending?
    @State var discoveryService = NetworkDiscoveryService()
    @State var searchQuery = ""
    @State var expandedCategories = SourceCatalogPresentationPolicy.initiallyExpandedCategories
    #if os(macOS)
    @State var pendingType: MusicSourceType?
    #endif
    @State var presentedLocalImportMode: LocalImportPickerMode?
    @State private var localImportAlert: LocalSourceImportSupport.ImportAlert?
    @State private var startedLocalImportHere = false

    var localImportProgress: LocalImportService.CopyProgress? {
        ExistingLocalImportCoordinator.shared.progress
    }

    var body: some View {
        content
        .modifier(LocalMediaPicker(
            mode: $presentedLocalImportMode, onCopy: startLocalImport, onReference: addLocalReferences
        ))
        #if os(macOS)
        .disabled(localImportProgress != nil)
        .overlay {
            if let progress = localImportProgress {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(LocalSourceImportSupport.progressMessage(progress))
                    Button("cancel", action: cancelLocalImport)
                        .disabled(progress.phase == .cancelling)
                }
                .padding(24)
                .background(.regularMaterial, in: .rect(cornerRadius: 12))
            }
        }
        #endif
        .onChange(of: ExistingLocalImportCoordinator.shared.hasUnannouncedOutcome) { _, hasOutcome in
            guard hasOutcome,
                  let outcome = ExistingLocalImportCoordinator.shared.takeUnannouncedOutcome() else { return }
            startedLocalImportHere = false
            if let alert = LocalSourceImportSupport.alert(for: outcome, dismissOnSuccess: true) {
                localImportAlert = alert
            } else if outcome.copied > 0 {
                dismiss()
            }
        }
        .onChange(of: ExistingLocalImportCoordinator.shared.cleanCompletionGeneration) { _, _ in
            guard startedLocalImportHere else { return }
            startedLocalImportHere = false
            dismiss()
        }
        .alert(item: $localImportAlert) { alert in
            Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                dismissButton: .default(Text("ok")) {
                    if alert.dismissAfterOK {
                        dismiss()
                    }
                }
            )
        }
        .sheet(item: $addTarget, onDismiss: {
            activeRestoredDraft = nil
            finishConnectionFlowIfNeeded()
        }) { target in
            addFlowContent(for: target)
                .environment(discoveryService)
        }
        .alert(
            "apple_music_source_needs_authorization_title",
            isPresented: $showAppleMusicAuthorizationAlert
        ) {
            Button("open_system_settings") { openAppleMusicPrivacySettings() }
            Button("cancel", role: .cancel) {}
        } message: {
            Text("apple_music_source_needs_authorization_message")
        }
        .onAppear {
            discoveryService.startDiscovery()
            LocalSourceImportSupport.addPage(isOpen: true)
            resumeRestoredCloudDraftIfNeeded()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, discoveryService.localNetworkDenied else { return }
            discoveryService.stopDiscovery()
            discoveryService.startDiscovery()
        }
        .onDisappear {
            discoveryService.stopDiscovery()
            LocalSourceImportSupport.addPage(isOpen: false)
        }
    }

    /// Apple 分组:Apple Music 订阅资料库(两端都有), 外加 macOS 的本机
    /// Apple Music / iTunes 资料库。Apple Music 是系统单例, 已添加就不再列出。
    var appleSectionTypes: [MusicSourceType] {
        var types: [MusicSourceType] = []
        if !appleMusicIsInstalled {
            types.append(.appleMusic)
        }
        #if os(macOS)
        types.append(.appleMusicLibrary)
        #endif
        return types
    }

    /// Apple Music 是系统单例音乐源:已经添加过就不再出现在"添加源"列表里。
    private var appleMusicIsInstalled: Bool {
        AppleMusicSourcePolicy.isInstalled(
            activeSourceIDs: Set(sourceStore.sources.map(\.id))
        )
    }

    /// 统一的类型入口。Apple Music 没有主机 / 凭据要填, 添加它就等于授权 + 开始同步;
    /// 网盘直接进连接页（见 `+CloudDrive`）; 其余进配置表单。
    func selectSourceType(_ type: MusicSourceType) {
        guard !type.isAwaitingPublicAPI else { return }
        if type == .local {
            presentedLocalImportMode = .items
            return
        }
        guard type != .appleMusic else {
            addAppleMusicSource()
            return
        }
        guard !CloudDriveSourceFlowPolicy.usesConnectionPage(for: type) else { return startCloudDriveConnection(type) }
        addTarget = .type(type)
    }

    private func addAppleMusicSource() {
        guard !isAuthorizingAppleMusic, !appleMusicIsInstalled else { return }
        isAuthorizingAppleMusic = true
        Task { @MainActor in
            if appleMusic.authState != .authorized {
                await appleMusic.requestAuthorization()
            }
            isAuthorizingAppleMusic = false
            guard appleMusic.authState == .authorized else {
                showAppleMusicAuthorizationAlert = true
                return
            }
            // 走跟其它源同一条 onAdd:各个宿主(来源页 / 引导页)靠它收尾。
            do {
                try onAdd(AppServices.shared.appleMusicSourceRecord)
            } catch {
                plog("⛔ Apple Music source add failed: \(error.localizedDescription)")
                return
            }
            AppServices.shared.startAppleMusicSourceSync()
            dismiss()
        }
    }

    private func openAppleMusicPrivacySettings() {
        #if os(iOS)
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
        #elseif os(macOS)
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Media"
        ) else { return }
        NSWorkspace.shared.open(url)
        #endif
    }

    @ViewBuilder
    private func addFlowContent(for target: AddSourceTarget) -> some View {
        #if os(macOS)
        if target.sourceType.continuesToDirectorySelectionAfterCreation,
           submitIntent == .continueToConnection || CloudDriveSourceFlowPolicy.usesConnectionPage(for: target.sourceType) {
            addFlowStep(for: target)
                // macOS fixes a sheet's size from its first step. Start the
                // combined form/browser flow at the directory browser width so
                // advancing in place cannot crop the tree view.
                .frame(minWidth: 880, idealWidth: 940, minHeight: 600, idealHeight: 680)
        } else {
            addFlowStep(for: target)
        }
        #else
        addFlowStep(for: target)
        #endif
    }

    @ViewBuilder
    private func addFlowStep(for target: AddSourceTarget) -> some View {
        if let connectionSource {
            if let synologyLogin {
                if submitIntent == .continueToConnection {
                    connectionContent(connectionSource, nil, nil)
                        .environment(\.synologyCreationStage, synologyLogin)
                } else {
                    ConnectionFlowView(source: connectionSource, selectedDirectories: .constant([]), onAuthenticated: {})
                        .environment(\.synologyCreationStage, synologyLogin)
                }
            } else if connectionCommitIsDeferred {
                connectionContent(
                    connectionSource,
                    deferredSelectedDirectories,
                    { connectionValidated in
                        commitDeferredConnection(connectionValidated: connectionValidated)
                    }
                )
                .environment(\.cloudDriveCreationStage, cloudDriveCreationStage)
            } else {
                connectionContent(connectionSource, nil, nil)
            }
        } else {
            switch target {
            case .type(let type):
                AddSourceView(
                    sourceType: type,
                    submitIntent: submitIntent,
                    onSynologyLogin: startSynologyLogin,
                    onCreate: createSource,
                    restoredDraft: activeRestoredDraft
                ) { source in
                    addSourceAndAdvance(source)
                }
            case .device(let device):
                AddSourceView(
                    sourceType: device.sourceType,
                    prefillDevice: device,
                    submitIntent: submitIntent,
                    onSynologyLogin: startSynologyLogin,
                    onCreate: createSource
                ) { source in addSourceAndAdvance(source) }
            case .palveniConnect(let prefill):
                AddSourceView(
                    sourceType: prefill.sourceType,
                    prefillPalveniConnect: prefill,
                    submitIntent: submitIntent,
                    onSynologyLogin: startSynologyLogin,
                    onCreate: createSource
                ) { source in addSourceAndAdvance(source) }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        #if os(macOS)
        macSheet
        #else
        NavigationStack {
            iosList
        }
        #endif
    }

    private func addSourceAndAdvance(_ source: MusicSource) {
        do {
            try createSource(source, verified: true)
        } catch {
            plog("⛔ Source persistence failed — \(error.localizedDescription)")
            localImportAlert = LocalSourceImportSupport.ImportAlert(
                title: String(localized: "local_import_err_title"),
                message: error.localizedDescription,
                dismissAfterOK: false
            )
        }
    }

    private func startSynologyLogin(_ source: MusicSource, password: String, gateway: PreparedFnConnectGatewaySave?) {
        connectionWasCommitted = false
        connectionCommitIsDeferred = true
        synologyLogin = SynologyCreationStage(password: password, gatewayCredential: gateway?.credential) { secret, remember, deviceID, verified in
            guard connectionSource?.id == source.id, !connectionWasCommitted else { return false }
            var updated = source
            updated.rememberDevice = remember
            updated.deviceId = remember ? deviceID : nil
            let manager = AppServices.shared.sourceManager
            let draft = SourceDraftCredentials(source: updated, password: secret, sshKey: "", accessCode: "", headers: [])
            guard draft.persist(for: updated, gateway: gateway, manager: manager) else {
                _ = draft.rollback(for: updated, gateway: gateway, manager: manager)
                return false
            }
            do {
                if verified { try onAdd(updated) } else { try saveOffline(updated) }
            } catch {
                _ = draft.rollback(for: updated, gateway: gateway, manager: manager)
                return false
            }
            connectionWasCommitted = true
            if verified && submitIntent == .continueToConnection { onConnectionStart(updated) }
            return true
        }
        connectionSource = source
    }

    private func saveOffline(_ source: MusicSource) throws {
        // 宿主的 onAdd 可能立即用刚被拒绝的密码再扫一次。
        try sourceStore.addDurably(source)
        onOfflineSave?()
    }

    private func createSource(_ source: MusicSource, verified: Bool) throws {
        guard verified else {
            try saveOffline(source)
            dismiss()
            return
        }
        let continuesToConnection = submitIntent == .continueToConnection
            && source.type.continuesToConnectionAfterCreation
        let defersCommit = continuesToConnection
            && SourceCreationPersistencePolicy
                .defersUntilValidatedDirectorySelection(for: source.type)

        if !defersCommit {
            try onAdd(source)
        }
        if continuesToConnection {
            connectionCommitIsDeferred = defersCommit
            connectionWasCommitted = !defersCommit
            onConnectionStart(source)
            connectionSource = source
        } else {
            dismiss()
        }
    }

    private var deferredSelectedDirectories: Binding<[String]> {
        Binding(
            get: { connectionSource?.scannedDirectories ?? [] },
            set: { newDirectories in
                guard var source = connectionSource else { return }
                source.extraConfig = MusicSource.encodeScannedDirectories(
                    newDirectories,
                    into: source.extraConfig,
                    type: source.type
                )
                connectionSource = source
            }
        )
    }

    func commitDeferredConnection(connectionValidated: Bool) {
        guard connectionCommitIsDeferred,
              !connectionWasCommitted,
              let source = connectionSource,
              SourceCreationPersistencePolicy.canCommitDeferredCreation(
                  for: source.type,
                  connectionValidated: connectionValidated,
                  selectedDirectories: source.scannedDirectories
              ) else { return }

        do {
            connectionSource = try commitDraft(source)
            connectionWasCommitted = true
            addTarget = nil
        } catch {
            plog("⛔ Source persistence failed — \(error.localizedDescription)")
            localImportAlert = LocalSourceImportSupport.ImportAlert(
                title: String(localized: "credential_save_failed_title"),
                message: error.localizedDescription,
                dismissAfterOK: false
            )
        }
    }

    private func finishConnectionFlowIfNeeded() {
        guard let source = connectionSource else { return }
        connectionSource = nil
        let wasSynologyLogin = synologyLogin != nil
        synologyLogin = nil
        let discardsDraft = connectionCommitIsDeferred
            && SourceCreationPersistencePolicy.cancellationDisposition(
                wasPersistedBeforeFlow: false,
                wasCommittedDuringFlow: connectionWasCommitted
            ) == .discardUncommittedDraft
        if discardsDraft {
            if !wasSynologyLogin { discardDraftCredentials(source) }
            onConnectionCancel(source)
        } else {
            onConnectionFinish(source)
        }
        connectionCommitIsDeferred = false
        connectionWasCommitted = false
        stagedCloudAccount = nil
        // 网盘是从类型列表直接进的连接页：丢掉草稿后回到列表，不连添加框一起关。
        if !(discardsDraft && CloudDriveSourceFlowPolicy.usesConnectionPage(for: source.type)) { dismiss() }
    }

    private func addLocalReferences(_ id: String, _ selection: LocalFileSelection) throws {
        if let existing = LocalSourceOverlapPolicy.sourceAlreadyScanning(selection, in: sourceStore.sources) {
            LocalBookmarkStore.remove(sourceID: id)
            let services = AppServices.shared
            services.scanService.scanSource(
                existing,
                sourceManager: services.sourceManager,
                library: services.musicLibrary,
                sourceStore: services.sourcesStore,
                scraperService: services.scraperService
            )
            localImportAlert = LocalSourceImportSupport.ImportAlert(
                title: String(localized: "add_source"),
                message: String(format: String(localized: "radio_batch_duplicate_of %@"), existing.name),
                dismissAfterOK: true
            )
            return
        }
        let first = selection.items[0]
        let suggested = first.isDirectory ? first.url.lastPathComponent : first.url.deletingPathExtension().lastPathComponent
        let name = selection.items.count == 1
            ? (suggested.isEmpty ? String(localized: "local_import_source_name") : suggested)
            : String(format: String(localized: "local_reference_source_name_format"), selection.items.count)
        try onAdd(MusicSource(
            id: id, name: name, type: .local, basePath: first.url.path, authType: .none,
            extraConfig: MusicSource.encodeScannedDirectories(["/"], into: nil, type: .local)
        ))
        dismiss()
    }

    private func startLocalImport(_ urls: [URL]) {
        localImportAlert = nil
        let targetID = LocalImportService.sourceID
        let started = ExistingLocalImportCoordinator.shared.start(
            urls,
            sourceID: targetID,
            cleanupPickedCopies: false
        ) { _ in
            do {
                _ = try LocalSourceImportSupport.ensureManagedImportSourceAndScan()
            } catch {
                PMToastPresenter.shared.show(PMToastItem(
                    key: "macLocalImportPersist",
                    message: error.localizedDescription,
                    systemImage: "exclamationmark.circle",
                    tone: .error
                ))
            }
        }
        if started { startedLocalImportHere = true }
    }

    func cancelLocalImport() {
        ExistingLocalImportCoordinator.shared.cancel()
    }
}

extension MusicSourceType: @retroactive Identifiable {
    public var id: String { rawValue }
}

/// 群晖登录可能需要交互式验证码。在登录页确认能访问共享目录或 Audio Station 后才持久化。
struct SynologyCreationStage {
    let password: String
    let gatewayCredential: FnConnectGatewayCredential?
    let commit: @MainActor (String, Bool, String?, Bool) -> Bool
}

extension EnvironmentValues {
    @Entry var synologyCreationStage: SynologyCreationStage? = nil
}
