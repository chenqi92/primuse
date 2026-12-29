import SwiftUI
import PrimuseKit

/// 没有对应浏览行的已选目录（包括尚未展开的子目录）仍能从扫描范围移除。
struct UnlistedDirectoryRows: View {
    let source: MusicSource?
    @Binding var selectedDirectories: [String]
    let paths: [String]

    init(source: MusicSource?, selectedDirectories: Binding<[String]>,
         listedPaths: some Sequence<String>, currentPath: String?) {
        self.source = source
        _selectedDirectories = selectedDirectories
        paths = SourceDirectorySelectionPolicy.unlistedSelections(
            selectedDirectories.wrappedValue, listedPaths: listedPaths, currentPath: currentPath
        )
    }

    private func directoryTitle(_ path: String, index: Int, names: [String: String]) -> String {
        guard let source else { return path }
        if SourceDirectorySelectionPolicy.isRootPath(path) { return source.name }
        return source.scannedDirectoryDisplayNames[path] ?? names[path]
            ?? SourceDirectoryLabelPolicy.readableFallback(path: path, sourceType: source.type)
            ?? "\(String(localized: "library_browse_folder")) \(index + 1)"
    }

    var body: some View {
        if !paths.isEmpty {
            let names = source.flatMap { $0.type.isCloudDrive ? CloudDirectoryNameStore.displayNames(for: $0.id) : nil } ?? [:]
            ForEach(Array(paths.enumerated()), id: \.element) { index, path in
                let title = directoryTitle(path, index: index, names: names)
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                        if title != path, path.contains("/"), source?.type.usesOpaqueDirectoryIdentifiers != true {
                            Text(verbatim: path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 4)
                    Button {
                        pmWithAnimation(.list) {
                            selectedDirectories.removeAll { SourceDirectorySelectionPolicy.isSamePath($0, path) }
                        }
                    } label: {
                        Label("remove", systemImage: "xmark.circle.fill")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.secondary)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(Text(verbatim: title))
                    .accessibilityIdentifier("source.files.removeSelection")
                }
            }
        }
    }
}

struct ConnectorDirectoryBrowserView: View {
    let source: MusicSource
    let connector: any MusicSourceConnector
    @Binding var selectedDirectories: [String]
    var onConfirm: ((Bool) -> Void)? = nil
    /// 失败态「修改地址」的出口。这个视图不知道自己是怎么被呈现的 —— 关掉当前
    /// sheet、再打开该源的编辑表单全由宿主负责。新建源的事务里没有可回去的
    /// 表单,宿主不传,按钮就不出现。
    var onEditAddress: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(SourcesStore.self) private var sourcesStore
    @State private var navigation = DirectoryBrowserNavigationState(
        rootTitle: String(localized: "shared_folders")
    )
    @State private var items: [RemoteFileItem] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var hasLoadedRoot = false
    @State private var rootConnectionValidated = false
    @State private var loadTask: Task<Void, Never>?
    @State private var failureReport = SourceConnectionFailureReport()
    @State private var openListPrompt: OpenListCredentialPrompt?

    var body: some View {
        Group {
            #if os(macOS)
            MacDirTreeBrowser(
                title: String(
                    format: String(localized: "browse_source_format"),
                    source.type.displayName,
                    source.name
                ),
                subtitle: macConnectionString,
                rootTitle: source.basePath ?? source.name,
                selectedDirectories: policySelectedDirectories,
                load: { path in
                    try await OpenListCredentialPrompt.retryingWithPrompts(source: source) {
                        try await DirectoryBrowserTransportTrust.ensureInsecureHTTPAccess(for: source)
                        let loaded = try await browse(at: path)
                        await MainActor.run {
                            persistDirectoryNames(from: loaded)
                        }
                        return loaded
                    }
                },
                rootPath: SourceDirectorySelectionPolicy.connectorPath(
                    for: source.type,
                    browserPath: "/"
                ),
                sourceType: source.type,
                selectableRootPath: SourceDirectorySelectionPolicy.selectableRootPath(
                    for: source.type,
                    browserPath: "/"
                ),
                onConfirm: onConfirm,
                failureSource: source,
                onEditAddress: onEditAddress,
                tagSource: source
            )
            #else
            iosBody
            #endif
        }
        .transportTrustAlerts()
    }

    #if os(macOS)
    /// 顶栏副标题用的连接串, 例如 `smb://10.0.0.4/Music`。
    private var macConnectionString: String {
        let scheme = source.type.displayName.lowercased()
        let host = source.host ?? ""
        let share = source.shareName ?? ""
        if host.isEmpty { return scheme }
        if share.isEmpty { return "\(scheme)://\(host)" }
        return "\(scheme)://\(host)/\(share)"
    }
    #endif

    private var iosBody: some View {
        NavigationStack {
            VStack(spacing: 0) {
                DirectoryBreadcrumb(
                    segments: navigation.segments.map { .init(path: $0.path, title: $0.title) },
                    onSelect: navigateTo
                )
                Divider()

                if isLoading {
                    Spacer()
                    ProgressView()
                        .pmAppearFade(.contentAppear)
                    Text("loading_directories")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                        .pmAppearFade(.contentAppear)
                    Spacer()
                } else if let errorMessage {
                    Spacer()
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title)
                            .foregroundStyle(.orange)
                        SourceConnectionFailureDetails(
                            report: failureReport,
                            errorText: errorMessage,
                            emphasis: .inline
                        )
                        Button("retry") { loadDirectory() }
                            .buttonStyle(.bordered)
                        SourceConnectionEditAddressButton(
                            report: failureReport,
                            onEditAddress: onEditAddress
                        )
                    }
                    .padding(.horizontal, 40)
                    .pmAppearFade(.contentAppear)
                    Spacer()
                } else {
                    browserContent
                        .pmAppearFade(.contentAppear)
                }

                BrowserBottomBar(
                    selectedCount: selectedDirectories.count,
                    chips: selectionChips,
                    onRemove: { path in
                        pmWithAnimation(.list) {
                            policySelectedDirectories.wrappedValue = selectedDirectories.filter { $0 != path }
                        }
                    }
                ) {
                    pmWithAnimation(.list) { selectedDirectories.removeAll() }
                }
            }
            .navigationTitle(source.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                DirectoryBrowserToolbar(
                    onCancel: { dismiss() },
                    onConfirm: confirmSelection,
                    confirmationDisabled: deferredConfirmationDisabled
                )
            }
        }
        .directoryBrowserSheetFrame()
        .openListCredentialPrompt($openListPrompt) { loadDirectory() }
        .onAppear {
            guard !hasLoadedRoot else { return }
            hasLoadedRoot = true
            loadDirectory()
        }
    }

    private var directoryList: some View {
        let directories = items.filter(\.isDirectory)
        let presentation = SourceDirectorySelectionPolicy.browserPresentation(
            for: source.type,
            browserPath: navigation.currentPath,
            itemDirectoryFlags: items.map(\.isDirectory)
        )

        // 当前目录之上的各级(外层在前)。勾了其中一级,下面的行都显示「已包含」。
        let enclosingPaths = navigation.segments.dropLast().map(\.path)
        let currentChain = navigation.segments.map(\.path)

        return List {
            if let selectableCurrentPath = currentDirectorySelectionPath(presentation) {
                DirectoryCheckRow(
                    name: String(localized: "current_directory"),
                    subtitle: navigation.currentPath == "/" ? source.basePath : currentDirectorySubtitle,
                    path: selectableCurrentPath,
                    icon: navigation.currentPath == "/" ? "shippingbox.fill" : "folder.fill",
                    iconColor: .orange,
                    isNavigable: false,
                    selectedDirectories: policySelectedDirectories,
                    folderTag: DirectoryFolderTag.forFolder(
                        path: selectableCurrentPath,
                        of: source,
                        ancestors: enclosingPaths,
                        parentTitle: selectionTitle(for:)
                    ),
                    ancestorPaths: enclosingPaths,
                    sourceType: source.type,
                    ancestorTitle: selectionTitle(for:)
                )
            }

            if presentation.showsNoSubdirectories {
                ContentUnavailableView(
                    "no_subdirectories",
                    systemImage: "folder",
                    description: Text("no_subdirectories_desc")
                )
            } else {
                ForEach(directories, id: \.path) { item in
                    DirectoryCheckRow(
                        name: item.name,
                        subtitle: nil,
                        path: item.path,
                        icon: "folder.fill",
                        iconColor: .blue,
                        isNavigable: true,
                        selectedDirectories: policySelectedDirectories,
                        onNavigate: { enterDirectory(item) },
                        folderTag: DirectoryFolderTag.forFolder(
                            path: item.path,
                            of: source,
                            ancestors: currentChain,
                            parentTitle: selectionTitle(for:)
                        ),
                        ancestorPaths: currentChain,
                        sourceType: source.type,
                        ancestorTitle: selectionTitle(for:)
                    )
                }
            }

            if showsFolderTagHint {
                Text("directory_tag_hint")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .directoryBrowserListStyle()
    }

    @ViewBuilder
    private var browserContent: some View {
        #if os(macOS)
        HStack(spacing: 0) {
            directoryList
            Rectangle().fill(PMColor.divider).frame(width: 0.5)
            DirectoryPreviewPane(
                title: navigation.segments.last?.title ?? source.name,
                path: navigation.currentPath,
                items: items,
                selectedCount: selectedDirectories.count
            )
        }
        #else
        directoryList
        #endif
    }

    /// Every selected folder, wherever it is in the tree, for the bottom bar.
    private var selectionChips: [BrowserSelectionChip] {
        let tagsSupported = SpokenWordFolderTag.supportsFolderTags(for: source.type)
        let cloudNames = source.type.isCloudDrive ? CloudDirectoryNameStore.displayNames(for: source.id) : [:]
        return selectedDirectories.enumerated().map { index, path in
            let title = source.scannedDirectoryDisplayNames[path]
                ?? cloudNames[path]
                ?? SourceDirectoryLabelPolicy.readableFallback(path: path, sourceType: source.type)
                ?? "\(String(localized: "library_browse_folder")) \(index + 1)"
            return BrowserSelectionChip(
                id: path,
                // S3 的桶根存成 "",同样显示成源本身的名字。
                title: SourceDirectorySelectionPolicy.isRootPath(path) ? (source.basePath ?? source.name) : title,
                kind: tagsSupported
                    ? SpokenWordStore.shared.folderTagState(
                        sourceID: source.id, sourceType: source.type, path: path
                    ).kind
                    : .music
            )
        }
    }

    /// 「当前目录」行勾的是哪条路径。根目录本来不能勾的源,如果已存的选择里
    /// 有根(比如电视端存的「整个音乐源」),也在根目录显示出来,好让它能被取消。
    private func currentDirectorySelectionPath(
        _ presentation: SourceDirectorySelectionPolicy.BrowserPresentation
    ) -> String? {
        if let selectable = presentation.selectableCurrentPath { return selectable }
        guard navigation.currentPath == "/" else { return nil }
        return SourceDirectorySelectionPolicy.storedRootSelection(in: selectedDirectories)
    }

    /// 「已包含在「…」中」里上级目录的名字。浏览经过的那几级面包屑一定叫得出名字;
    /// ID 寻址的网盘退到已存的目录名,再给不出就用通用说法,不把 ID 露出来。
    private func selectionTitle(for path: String) -> String? {
        if let segment = navigation.segments.last(where: {
            SourceDirectorySelectionPolicy.isSamePath($0.path, path)
        }), segment.path != "/" {
            return segment.title
        }
        if let name = source.scannedDirectoryDisplayNames[path], !name.isEmpty {
            return name
        }
        if source.type.isCloudDrive,
           let name = CloudDirectoryNameStore.displayName(for: path, sourceID: source.id),
           !name.isEmpty {
            return name
        }
        return SourceDirectoryLabelPolicy.readableFallback(path: path, sourceType: source.type)
    }

    /// Explains the tag capsule once something is selected on a source that
    /// supports tags.
    private var showsFolderTagHint: Bool {
        !selectedDirectories.isEmpty
            && SpokenWordFolderTag.supportsFolderTags(for: source.type)
    }

    private var currentDirectorySubtitle: String? {
        guard navigation.currentPath != "/" else { return nil }
        if source.type.isCloudDrive {
            return navigation.segments.last?.title
        }
        return navigation.currentPath
    }

    private func enterDirectory(_ item: RemoteFileItem) {
        guard navigation.enterDirectory(path: item.path, title: item.name) else { return }
        loadDirectory()
    }

    private func navigateTo(index: Int) {
        guard navigation.navigateToBreadcrumb(at: index) else { return }
        loadDirectory()
    }

    private func loadDirectory() {
        loadTask?.cancel()

        isLoading = true
        errorMessage = nil
        failureReport = SourceConnectionFailureReport()

        // 捕获本次请求对应的路径, 写回前校验仍是当前目录, 避免快速导航时晚到的响应覆盖列表。
        let request = navigation.beginRequest()
        loadTask = Task {
            do {
                let loaded = try await loadItems(at: request.path)
                guard !Task.isCancelled, navigation.accepts(request) else { return }
                applyLoadedItems(loaded)
                if request.path == "/" {
                    rootConnectionValidated = true
                }
                isLoading = false
            } catch {
                guard !Task.isCancelled, navigation.accepts(request) else { return }
                let trusted = await DirectoryBrowserTransportTrust.promptTrust(for: error)
                guard !Task.isCancelled, navigation.accepts(request) else { return }
                if trusted {
                    do {
                        let loaded = try await loadItems(at: request.path)
                        guard !Task.isCancelled, navigation.accepts(request) else { return }
                        applyLoadedItems(loaded)
                        if request.path == "/" {
                            rootConnectionValidated = true
                        }
                    } catch {
                        guard !Task.isCancelled, navigation.accepts(request) else { return }
                        await presentFailure(error)
                    }
                } else {
                    await presentFailure(error)
                }
                isLoading = false
            }
        }
    }

    /// 先把「这次连的是哪个地址」问出来再落错误文本,免得失败页先闪一下只有
    /// 错误、随后才补上地址那一行。
    private func presentFailure(_ error: Error) async {
        openListPrompt = OpenListCredentialPrompt.request(for: error, source: source)
        failureReport = await SourceConnectionFailureReport.resolve(
            for: source,
            suggestsAddressEdit: SourceConnectionFailureReport.errorSuggestsAddressEdit(error)
        )
        errorMessage = error.localizedDescription
    }

    private var deferredConfirmationDisabled: Bool {
        guard onConfirm != nil else { return false }
        return !SourceCreationPersistencePolicy.canCommitDeferredCreation(
            for: source.type,
            connectionValidated: rootConnectionValidated,
            selectedDirectories: selectedDirectories
        )
    }

    private func confirmSelection() {
        guard let onConfirm else {
            dismiss()
            return
        }
        guard !deferredConfirmationDisabled else { return }
        onConfirm(rootConnectionValidated)
    }

    private func loadItems(at path: String) async throws -> [RemoteFileItem] {
        let connectorPath = SourceDirectorySelectionPolicy.connectorPath(
            for: source.type,
            browserPath: path
        )
        return try await DirectoryBrowserNetworkRetry.loadWithLocalNetworkAuthorizationGrace {
            try await DirectoryBrowserTransportTrust.ensureInsecureHTTPAccess(for: source)
            return try await browse(at: connectorPath)
        }
    }

    private func browse(at path: String) async throws -> [RemoteFileItem] {
        if onConfirm != nil, source.type == .webdav, path == "/", let dav = connector as? WebDAVSource {
            return try await dav.openRootDirectory()
        }
        try await connector.connect()
        return try await connector.listFiles(at: path)
    }

    private var policySelectedDirectories: Binding<[String]> {
        Binding(
            get: { selectedDirectories },
            set: {
                let normalized = SourceDirectorySelectionPolicy.normalizedSelections(
                    $0,
                    for: source.type
                )
                selectedDirectories = normalized
                persistSelectedDirectoryNames(normalized)
            }
        )
    }

    private func applyLoadedItems(_ loaded: [RemoteFileItem]) {
        items = loaded
        if source.type.isCloudDrive {
            persistDirectoryNames(from: loaded)
            if let current = navigation.segments.last {
                CloudDirectoryNameStore.saveName(current.title, for: current.path, sourceID: source.id)
                persistSelectedDirectoryNames(selectedDirectories)
            }
        }
    }

    private func persistDirectoryNames(from loaded: [RemoteFileItem]) {
        guard source.type.isCloudDrive else { return }
        CloudDirectoryNameStore.save(loaded, for: source.id)
        persistSelectedDirectoryNames(selectedDirectories)
    }

    private func persistSelectedDirectoryNames(_ selections: [String]) {
        guard source.type.isCloudDrive, !selections.isEmpty else { return }
        let localNames = CloudDirectoryNameStore.displayNames(for: source.id)
        let names = selections.reduce(into: [String: String]()) { result, path in
            if let name = localNames[path], !name.isEmpty {
                result[path] = name
            }
        }
        sourcesStore.mergeDirectoryDisplayNames(names, sourceID: source.id)
    }
}

/// 列目录前后要用户点头的两件事:明文 HTTP 的公网地址先问一次;证书不受信或明文被拦时
/// 弹信任询问,点了信任再列一次。选目录页和文件页共用,免得一边列得出、一边读不出。
@MainActor
enum DirectoryBrowserTransportTrust {
    static func ensureInsecureHTTPAccess(for source: MusicSource) async throws {
        guard usesHTTPTransport(source.type),
              let url = NetworkURLBuilder.baseURL(
                  host: source.host ?? "",
                  scheme: source.useSsl ? "https" : "http",
                  port: source.port
              ),
              TrustedHTTPTransport.requiresPlainSocket(for: url),
              let trustTarget = TrustedHTTPTransport.trustTarget(for: url),
              !SSLTrustStore.shared.allowsInsecureHTTP(domain: trustTarget) else {
            return
        }

        let approved = await SSLTrustStore.shared.requestInsecureHTTPTrust(domain: trustTarget)
        guard approved else {
            throw TrustedHTTPTransportError.permissionRequired(host: trustTarget)
        }
    }

    /// 出错后问一次信任;返回 true 表示用户信任了,值得再列一次。
    static func promptTrust(for error: Error) async -> Bool {
        if case TrustedHTTPTransportError.permissionRequired(let host) = error {
            return await SSLTrustStore.shared.requestInsecureHTTPTrust(domain: host)
        }
        guard let domain = SSLTrustStore.sslErrorDomain(from: error) else { return false }
        return await SSLTrustStore.shared.requestTrust(domain: domain)
    }

    private static func usesHTTPTransport(_ type: MusicSourceType) -> Bool {
        switch type {
        case .qnap, .ugreen, .fnos, .webdav, .openList, .s3:
            return true
        default:
            return false
        }
    }
}
