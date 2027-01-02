import PalveniConnect
import SwiftUI
import PrimuseKit

/// 音乐源页里的 Palveni Connect 入口。它只服务于音乐源(在外面经家里的节点连到源),所以放在音乐源页,
/// 不放在设置里:尚未添加任何数据源时也直接出现,登录后可直接从节点服务开始添加数据源。
enum PalveniConnectSourcesEntry {
    /// 服务端和节点的开源仓库,部署说明也在那里。
    static let repositoryURL = URL(string: "https://github.com/chenqi92/palveni-connect") ?? URL(fileURLWithPath: "/")
    static let systemImage = "point.3.filled.connected.trianglepath.dotted"

    /// 入口上的状态:登录着的账号,或者没登录、没设置。
    @MainActor static var status: String {
        let service = PalveniConnectService.shared
        if let name = service.username { return name }
        return String(localized: service.isConfigured ? "palveni_connect_signed_out" : "palveni_connect_not_configured")
    }

    /// 音乐源页始终直接展示入口,无须先添加其他数据源。
    @MainActor static func isRelevant(for sources: [MusicSource]) -> Bool {
        true
    }
}

/// iOS 音乐源列表最上面的一段,紧跟在「离线模式」下面,样子也和它一样:左边一块圆角图标,右边标题和一行状态。
/// `SourcesView` 两端共用,Mac 上不画(Mac 的音乐源页有自己的卡片)。
struct PalveniConnectSourcesSection: View {
    let sources: [MusicSource]
    var onAddSource: ((PalveniConnectSourcePrefill) -> Void)? = nil

    var body: some View {
        #if os(iOS)
        if PalveniConnectSourcesEntry.isRelevant(for: sources) {
            let isSignedIn = PalveniConnectService.shared.isSignedIn
            Section {
                NavigationLink {
                    PalveniConnectSettingsView(onAddSource: onAddSource)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: PalveniConnectSourcesEntry.systemImage)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(isSignedIn ? .white : .secondary)
                            .frame(width: 30, height: 30)
                            .background(
                                isSignedIn ? Color.teal.gradient : Color.primary.opacity(0.07).gradient,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            SettingsInfoLabel("palveni_connect_sources_header") {
                                Text("palveni_connect_sources_footer")
                                Link(destination: PalveniConnectSourcesEntry.repositoryURL) {
                                    Label("palveni_connect_open_source", systemImage: "chevron.left.forwardslash.chevron.right")
                                }
                            }
                            .font(.body.weight(.medium))
                            Text(verbatim: String(localized: "palveni_connect_title") + " · " + PalveniConnectSourcesEntry.status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityIdentifier("sources.palveniConnect")
            }
            .task { PalveniConnectService.shared.start() }
        }
        #endif
    }
}

#if os(iOS)
/// iOS 音乐源页还没有任何音乐源时,紧跟在 Palveni Connect 入口下方的空状态卡片。
struct SourcesEmptyListSection: View {
    let onAddSource: () -> Void

    var body: some View {
        Section {
            VStack(spacing: 12) {
                Image(systemName: "externaldrive.badge.plus")
                    .font(.system(size: 38))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("no_sources")
                    .font(.headline)
                Text("no_sources_desc")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button(action: onAddSource) {
                    Label("add_source", systemImage: "plus.circle.fill")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: 240)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .prominentLabelOnAccent()
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
        }
    }
}
#endif

/// 「添加音乐源」类型选择页里的 Palveni Connect 分区:
/// 已登录时直接列出节点上的兼容服务,一键带入新建表单;未登录或还没有节点时可直接打开管理页登录/配对。
struct PalveniConnectPickerDiscoverySection: View {
    let onPick: (PalveniConnectSourcePrefill) -> Void

    @Environment(MusicIntelligenceService.self) private var intelligence
    @State private var showsSettings = false
    @State private var pendingPrefill: PalveniConnectSourcePrefill?

    private var service: PalveniConnectService { .shared }

    private struct ServiceEntry: Identifiable {
        let node: ConnectNode
        let item: ConnectService
        let candidates: [MusicSourceType]
        var id: String { "\(node.id)/\(item.id)" }
        var displayName: String { item.name.isEmpty ? item.id : item.name }
    }

    private var entries: [ServiceEntry] {
        guard service.isSignedIn else { return [] }
        return service.nodes.flatMap { node in
            node.services.compactMap { item in
                let candidates = PalveniConnectServiceKindPolicy.candidateTypes(
                    serviceID: item.id,
                    serviceName: item.name,
                    kind: item.kind
                )
                guard !candidates.isEmpty else { return nil }
                return ServiceEntry(node: node, item: item, candidates: candidates)
            }
        }
    }

    private func prefill(for entry: ServiceEntry, type: MusicSourceType) -> PalveniConnectSourcePrefill? {
        guard let controlURL = service.controlURL else { return nil }
        return PalveniConnectServiceKindPolicy.makePrefill(
            controlURL: controlURL,
            nodeID: entry.node.id,
            nodeName: entry.node.name,
            serviceID: entry.item.id,
            serviceName: entry.item.name,
            serviceKind: entry.item.kind,
            sourceType: type
        )
    }

    var body: some View {
        #if os(macOS)
        macBody
        #else
        iosBody
        #endif
    }

    #if os(iOS)
    private var iosBody: some View {
        Section {
            if service.isSignedIn {
                if entries.isEmpty {
                    if service.isLoadingNodes {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("palveni_connect_nodes_loading")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        NavigationLink {
                            PalveniConnectSettingsView(onAddSource: onPick)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: PalveniConnectSourcesEntry.systemImage)
                                    .foregroundStyle(.teal)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(service.nodes.isEmpty
                                        ? "palveni_connect_nodes_empty"
                                        : "palveni_connect_source_no_matching_services")
                                    Text("palveni_connect_manage")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } else {
                    ForEach(entries) { entry in
                        iosServiceRow(entry)
                    }
                }
            } else {
                NavigationLink {
                    PalveniConnectSettingsView(onAddSource: onPick)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: PalveniConnectSourcesEntry.systemImage)
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("palveni_connect_sources_header")
                            Text(verbatim: PalveniConnectSourcesEntry.status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityIdentifier("sourcePicker.palveniConnect")
            }
        } header: {
            HStack(spacing: 6) {
                Text("palveni_connect_title")
                if service.isSignedIn && service.isLoadingNodes {
                    ProgressView().controlSize(.mini)
                }
            }
        }
        .task(id: service.isSignedIn) {
            service.start()
            if service.isSignedIn { await service.refreshNodes() }
        }
    }

    @ViewBuilder
    private func iosServiceRow(_ entry: ServiceEntry) -> some View {
        if entry.candidates.count == 1, let only = entry.candidates.first {
            Button {
                if let picked = prefill(for: entry, type: only) { onPick(picked) }
            } label: {
                iosServiceLabel(entry, subtitle: "\(entry.node.name) · \(only.displayName)")
            }
            .buttonStyle(.plain)
            .disabled(service.controlURL == nil)
        } else {
            Menu {
                ForEach(entry.candidates, id: \.self) { type in
                    Button(type.displayName) {
                        if let picked = prefill(for: entry, type: type) { onPick(picked) }
                    }
                }
            } label: {
                iosServiceLabel(entry, subtitle: "\(entry.node.name) · \(entry.item.kind)")
            }
            .buttonStyle(.plain)
            .disabled(service.controlURL == nil)
        }
    }

    private func iosServiceLabel(_ entry: ServiceEntry, subtitle: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: PalveniConnectSourcesEntry.systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(Color.teal.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: entry.displayName)
                    .font(.body)
                    .foregroundStyle(.primary)
                Text(verbatim: subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "plus.circle.fill")
                .foregroundStyle(.green)
        }
        .contentShape(Rectangle())
    }
    #endif

    #if os(macOS)
    private var macColumns: [GridItem] {
        [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
    }

    private var macBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("palveni_connect_title")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.8)
                    .textCase(.uppercase)
                    .foregroundStyle(PMColor.textFaint)
                if service.isSignedIn && service.isLoadingNodes {
                    ProgressView().controlSize(.mini)
                }
                Spacer()
                Button(service.isSignedIn ? "palveni_connect_manage" : "palveni_connect_sign_in") {
                    showsSettings = true
                }
                .font(.system(size: 11.5))
                .buttonStyle(.plain)
                .foregroundStyle(PMColor.textMuted)
            }

            if !service.isSignedIn {
                Button { showsSettings = true } label: {
                    HStack(spacing: 10) {
                        Image(systemName: PalveniConnectSourcesEntry.systemImage)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(PMColor.textMuted)
                        Text("palveni_connect_sources_header")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(PMColor.text)
                        Text(verbatim: PalveniConnectSourcesEntry.status)
                            .font(.system(size: 11.5))
                            .foregroundStyle(PMColor.textMuted)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(PMColor.textFaint)
                    }
                    .padding(12)
                    .pmCard(cornerRadius: 8)
                }
                .buttonStyle(.pmPressable)
                .accessibilityIdentifier("sourcePicker.palveniConnect")
            } else if entries.isEmpty {
                Button { showsSettings = true } label: {
                    HStack(spacing: 8) {
                        if service.isLoadingNodes {
                            ProgressView().controlSize(.small)
                            Text("palveni_connect_nodes_loading")
                                .font(.system(size: 12.5))
                                .foregroundStyle(PMColor.textMuted)
                        } else {
                            Image(systemName: PalveniConnectSourcesEntry.systemImage)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(PMColor.textMuted)
                            Text(service.nodes.isEmpty
                                ? "palveni_connect_nodes_empty"
                                : "palveni_connect_source_no_matching_services")
                                .font(.system(size: 12.5))
                                .foregroundStyle(PMColor.textMuted)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .pmCard(cornerRadius: 8)
                }
                .buttonStyle(.pmPressable)
            } else {
                LazyVGrid(columns: macColumns, alignment: .leading, spacing: 8) {
                    ForEach(entries) { entry in
                        macServiceTile(entry)
                    }
                }
            }
        }
        .sheet(isPresented: $showsSettings, onDismiss: {
            if let prefill = pendingPrefill {
                pendingPrefill = nil
                onPick(prefill)
            }
        }) {
            MacPalveniConnectSettingsSheet { prefill in
                pendingPrefill = prefill
                showsSettings = false
            }
            .environment(intelligence)
        }
        .task(id: service.isSignedIn) {
            service.start()
            if service.isSignedIn { await service.refreshNodes() }
        }
    }

    @ViewBuilder
    private func macServiceTile(_ entry: ServiceEntry) -> some View {
        if entry.candidates.count == 1, let only = entry.candidates.first {
            Button {
                if let picked = prefill(for: entry, type: only) { onPick(picked) }
            } label: {
                macTileContent(entry, subtitle: "\(entry.node.name) · \(only.displayName)")
            }
            .buttonStyle(.pmPressable)
            .disabled(service.controlURL == nil)
        } else {
            Menu {
                ForEach(entry.candidates, id: \.self) { type in
                    Button(type.displayName) {
                        if let picked = prefill(for: entry, type: type) { onPick(picked) }
                    }
                }
            } label: {
                macTileContent(entry, subtitle: "\(entry.node.name) · \(entry.item.kind)")
            }
            .menuStyle(.borderlessButton)
            .disabled(service.controlURL == nil)
        }
    }

    private func macTileContent(_ entry: ServiceEntry, subtitle: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: PalveniConnectSourcesEntry.systemImage)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(Color.teal, in: .rect(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: entry.displayName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                    .lineLimit(1)
                Text(verbatim: subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(PMColor.textFaint)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PMColor.ok)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pmCard(cornerRadius: 8)
    }
    #endif
}

#if os(macOS)
/// Mac 音乐源页最上面的卡片:说明 Palveni Connect 是什么,点「管理」在弹出的窗口里登录、管理节点并直接添加源。
struct MacPalveniConnectSourcesCard: View {
    let sources: [MusicSource]
    var onAddSource: ((PalveniConnectSourcePrefill) -> Void)? = nil
    @Environment(MusicIntelligenceService.self) private var intelligence
    @State private var showsSettings = false
    @State private var pendingPrefill: PalveniConnectSourcePrefill?

    var body: some View {
        if PalveniConnectSourcesEntry.isRelevant(for: sources) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: PalveniConnectSourcesEntry.systemImage)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                    .frame(width: 34, height: 34)
                    .background(PMColor.divider, in: .rect(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("palveni_connect_title")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(PMColor.text)
                        SettingsInfoButton {
                            Text("palveni_connect_sources_footer")
                            Link("palveni_connect_open_source", destination: PalveniConnectSourcesEntry.repositoryURL)
                        }
                        Text(verbatim: PalveniConnectSourcesEntry.status)
                            .font(.system(size: 12))
                            .foregroundStyle(PMColor.textMuted)
                    }
                    HStack(spacing: 12) {
                        Button("palveni_connect_manage") { showsSettings = true }
                    }
                    .padding(.top, 2)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .pmCard(cornerRadius: PMRadius.l)
            .sheet(isPresented: $showsSettings, onDismiss: {
                if let prefill = pendingPrefill {
                    pendingPrefill = nil
                    onAddSource?(prefill)
                }
            }) {
                MacPalveniConnectSettingsSheet(
                    onAddSource: onAddSource == nil ? nil : { prefill in
                        pendingPrefill = prefill
                        showsSettings = false
                    }
                )
                .environment(intelligence)
            }
            .task { PalveniConnectService.shared.start() }
            .accessibilityIdentifier("sources.palveniConnect")
        }
    }
}

/// 弹出的 Palveni Connect 设置窗口;内容和以前设置里那一页相同。
struct MacPalveniConnectSettingsSheet: View {
    static let controlWidth: CGFloat = 320

    var onAddSource: ((PalveniConnectSourcePrefill) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(Text("palveni_connect_title")) {
                Button("done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            ScrollView {
                PalveniConnectSettingsView(onAddSource: onAddSource)
                    .padding([.horizontal, .top], MacSheetMetrics.horizontalPadding)
            }
        }
        .frame(minWidth: 640, idealWidth: 720, minHeight: 480, idealHeight: 560, alignment: .top)
    }
}
#endif
