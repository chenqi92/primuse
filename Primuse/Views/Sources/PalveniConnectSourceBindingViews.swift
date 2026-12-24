import PalveniConnect
import PrimuseKit
import SwiftUI

/// 源表单里的「Palveni Connect」一节:登录着时直接列出各节点和类型对得上的服务,点一下就选上(打勾的是在用的),
/// HTTPS 与「不再使用」也在这一节;要别的服务时在「显示全部服务」的弹框里挑。
///
/// 隧道是源的一条额外线路,排在源自己的地址之后:在家照旧走内网,出门先走用户自己配的公网线路,最后才走
/// 隧道。它不能固定成唯一线路,这里也不提供。
struct PalveniConnectSourceBindingSection: View {
    @Binding var binding: PalveniConnectBinding?
    let sourceType: MusicSourceType

    @Environment(MusicIntelligenceService.self) private var intelligence
    @State private var showsPicker = false
    @State private var showsSettings = false

    var body: some View {
        content
    }

    /// 这种源能不能走隧道(FTP 要另开数据端口,不行)。
    static func isOffered(for type: MusicSourceType) -> Bool {
        !PalveniConnectServiceKindPolicy.kinds(for: type).isEmpty
    }

    private var service: PalveniConnectService { .shared }
    private var offersTLS: Bool { PalveniConnectServiceKindPolicy.offersTLSChoice(for: sourceType) }

    private var picker: some View {
        PalveniConnectServicePicker(sourceType: sourceType, current: binding, startsShowingAll: true) { binding = $0 }
    }

    #if os(macOS)
    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("palveni_connect_title")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.8)
                    .textCase(.uppercase)
                    .foregroundStyle(PMColor.textFaint)
                SettingsInfoButton {
                    Text(footerKey)
                    if offersTLS { Text("palveni_connect_source_https_footer") }
                }
            }
            .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 0) {
                if service.isSignedIn {
                    nodeRows
                    if let binding, !isListed(binding) {
                        macRow { boundSummary(binding) }
                    }
                    macRow {
                        if binding != nil, offersTLS {
                            Toggle("palveni_connect_source_use_https", isOn: usesTLS)
                        }
                        Spacer(minLength: 12)
                        Button("palveni_connect_source_show_all") { showsPicker = true }
                        if binding != nil {
                            Button("palveni_connect_source_remove", role: .destructive) { self.binding = nil }
                        }
                    }
                } else if let binding {
                    macRow {
                        boundSummary(binding)
                        Spacer(minLength: 12)
                        Button("palveni_connect_source_remove", role: .destructive) { self.binding = nil }
                    }
                } else {
                    macNote("palveni_connect_source_sign_in_hint")
                    macRow {
                        Button("palveni_connect_sign_in") { showsSettings = true }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .pmCard(cornerRadius: 10, overOpaqueBackground: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $showsPicker) { picker }
        .sheet(isPresented: $showsSettings) {
            MacPalveniConnectSettingsSheet().environment(intelligence)
        }
        .task(id: service.isSignedIn) { await refreshNodesIfStale() }
    }

    private func macRow<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 10) { content() }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
    }

    private func macNote(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.system(size: 11.5))
            .foregroundStyle(PMColor.textFaint)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .overlay(alignment: .top) {
                Rectangle().fill(PMColor.divider).frame(height: 0.5)
            }
    }
    #else
    /// iOS 上是表单里的一个 Section。挂在 Section 上的修饰符会分到它的每一行:弹框原来就这样被好几行一起拿着,
    /// 节点列表一刷新(那几行重画)弹框就被收掉、选不了。弹框和刷新只挂在「显示全部服务」这一行上。
    private var content: some View {
        Section {
            if service.isSignedIn {
                nodeRows
                if let binding, !isListed(binding) {
                    boundSummary(binding)
                }
                if binding != nil, offersTLS {
                    Toggle(isOn: usesTLS) {
                        SettingsInfoLabel("palveni_connect_source_use_https") {
                            Text("palveni_connect_source_https_footer")
                        }
                    }
                }
                Button("palveni_connect_source_show_all") { showsPicker = true }
                    .sheet(isPresented: $showsPicker) { picker }
                    .task { await refreshNodesIfStale() }
            } else if let binding {
                boundSummary(binding)
            } else {
                Text("palveni_connect_source_sign_in_hint")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("palveni_connect_sign_in") { showsSettings = true }
                    .sheet(isPresented: $showsSettings) { iosSettingsSheet }
            }
            if binding != nil {
                Button("palveni_connect_source_remove", role: .destructive) { self.binding = nil }
            }
        } header: {
            SettingsInfoHeader("palveni_connect_title") {
                Text(footerKey)
            }
        }
    }
    #endif

    private var footerKey: LocalizedStringKey {
        sourceType == .nfs ? "palveni_connect_source_footer_nfs" : "palveni_connect_source_footer"
    }

    #if !os(macOS)
    private var iosSettingsSheet: some View {
        NavigationStack {
            PalveniConnectSettingsView()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("done") { showsSettings = false }
                    }
                }
        }
        .environment(intelligence)
    }
    #endif

    /// 各节点和它上面类型对得上的服务;没取到节点时说在取或者还没有节点。
    @ViewBuilder
    private var nodeRows: some View {
        if service.nodes.isEmpty {
            nodeListNote(service.isLoadingNodes
                ? LocalizedStringKey("palveni_connect_nodes_loading") : LocalizedStringKey("palveni_connect_nodes_empty"))
        }
        ForEach(service.nodes, id: \.id) { node in
            let services = matchingServices(of: node)
            #if os(macOS)
            macRow { PalveniConnectNodeHeader(node: node) }
                .overlay(alignment: .top) { Rectangle().fill(PMColor.divider).frame(height: 0.5) }
            #else
            PalveniConnectNodeHeader(node: node)
            #endif
            if services.isEmpty {
                nodeListNote("palveni_connect_source_no_matching_services")
            }
            ForEach(services, id: \.id) { item in
                serviceButton(item, node: node)
            }
        }
    }

    private func nodeListNote(_ key: LocalizedStringKey) -> some View {
        #if os(macOS)
        macRow {
            Text(key)
                .font(.system(size: 12.5))
                .foregroundStyle(PMColor.textMuted)
        }
        #else
        Text(key)
            .font(.subheadline)
            .foregroundStyle(.secondary)
        #endif
    }

    private func serviceButton(_ item: ConnectService, node: ConnectNode) -> some View {
        let isSelected = binding?.nodeID == node.id && binding?.serviceID == item.id
        let row = Button {
            pick(item, on: node)
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.name.isEmpty ? item.id : item.name)
                        .foregroundStyle(.primary)
                    Text(verbatim: item.kind)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                }
            }
            .padding(.leading, 13)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        #if os(macOS)
        return macRow { row.buttonStyle(.plain) }
        #else
        return row
        #endif
    }

    /// 已选的服务在不在上面列出的里面(节点不在了、类型对不上、节点还没取到时不在,另起一行说明在用哪个)。
    private func isListed(_ binding: PalveniConnectBinding) -> Bool {
        service.nodes.contains { node in
            node.id == binding.nodeID && matchingServices(of: node).contains { $0.id == binding.serviceID }
        }
    }

    private func matchingServices(of node: ConnectNode) -> [ConnectService] {
        PalveniConnectServiceKindPolicy.arranged(
            node.services, for: sourceType, showsAll: false, kind: \.kind, name: \.name
        )
    }

    /// 点一下就选上;HTTPS 照这类服务的默认值(选好以后可以在这一节改)。
    private func pick(_ item: ConnectService, on node: ConnectNode) {
        guard let controlURL = service.controlURL,
              binding?.nodeID != node.id || binding?.serviceID != item.id else { return }
        let usesTLS = offersTLS && PalveniConnectServiceKindPolicy.defaultUsesTLS(kind: item.kind, for: sourceType)
        binding = PalveniConnectBinding(
            controlURL: controlURL,
            nodeID: node.id,
            nodeName: node.name,
            serviceID: item.id,
            serviceName: item.name,
            scheme: usesTLS ? "https" : "http"
        )
    }

    private var usesTLS: Binding<Bool> {
        Binding(
            snapshot: binding?.usesTLS ?? false,
            set: { on in
                guard var value = binding else { return }
                value.scheme = on ? "https" : "http"
                binding = value
            }
        )
    }

    /// 打开源表单时节点列表太旧(或还没取过)就取一次。
    private func refreshNodesIfStale() async {
        guard service.isSignedIn else { return }
        if !service.nodes.isEmpty, let loadedAt = service.nodesLoadedAt, Date().timeIntervalSince(loadedAt) < 30 { return }
        await service.refreshNodes()
    }

    private func boundSummary(_ binding: PalveniConnectBinding) -> some View {
        let online = service.nodesLoadedAt.map { _ in service.mayReach(binding) }
        return VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: binding.displayDescription)
                .font(.subheadline.weight(.medium))
            HStack(spacing: 6) {
                if let online {
                    Circle()
                        .fill(online ? Color.green : Color.secondary)
                        .frame(width: 7, height: 7)
                    PalveniConnectNodeStateText(online: online)
                }
                if binding.usesTLS {
                    Text(verbatim: "HTTPS")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// 节点那一行:在线与否、名字,别人共享的再带主人的名字。
struct PalveniConnectNodeHeader: View {
    let node: ConnectNode

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(node.online ? Color.green : Color.secondary)
                .frame(width: 7, height: 7)
            Text(verbatim: node.name)
                .font(.subheadline.weight(.semibold))
            if node.shared {
                Text(verbatim: "· \(node.ownerName)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            PalveniConnectNodeStateText(online: node.online)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// 挑节点上的一个服务。默认只列类型对得上的,可以展开全部;HTTP 一类的源再选经隧道用不用 https。
struct PalveniConnectServicePicker: View {
    let sourceType: MusicSourceType
    let current: PalveniConnectBinding?
    let onPick: (PalveniConnectBinding) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showsAllServices: Bool
    @State private var selection: Selection?
    @State private var usesTLS = false

    private struct Selection: Equatable {
        let nodeID: String
        let nodeName: String
        let serviceID: String
        let serviceName: String
    }

    /// `startsShowingAll`:从源表单的「显示全部服务」打开时一开始就列出全部(类型对得上的那一节里已经列着了)。
    init(
        sourceType: MusicSourceType, current: PalveniConnectBinding?, startsShowingAll: Bool = false,
        onPick: @escaping (PalveniConnectBinding) -> Void
    ) {
        self.sourceType = sourceType
        self.current = current
        self.onPick = onPick
        _showsAllServices = State(initialValue: startsShowingAll)
    }

    private var service: PalveniConnectService { .shared }
    private var offersTLS: Bool { PalveniConnectServiceKindPolicy.offersTLSChoice(for: sourceType) }

    var body: some View {
        #if os(macOS)
        // Mac 的弹窗不用窗口工具栏:页名和两个按钮写在弹窗自己的页头里。
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("palveni_connect_source_pick_title")
                    .font(.headline)
                Spacer(minLength: 12)
                Button("cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("done") { confirm() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection == nil || service.controlURL == nil)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()
            serviceList
        }
        .frame(minWidth: 460, minHeight: 440)
        .task { await prepare() }
        #else
        NavigationStack {
            serviceList
                .navigationTitle(Text("palveni_connect_source_pick_title"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("done") { confirm() }
                            .disabled(selection == nil || service.controlURL == nil)
                    }
                }
        }
        .task { await prepare() }
        #endif
    }

    private var serviceList: some View {
        List {
            if service.nodes.isEmpty {
                Section {
                    Group {
                        if service.isLoadingNodes {
                            Text("palveni_connect_nodes_loading")
                        } else {
                            Text("palveni_connect_nodes_empty")
                        }
                    }
                    .foregroundStyle(.secondary)
                }
            }
            ForEach(service.nodes, id: \.id) { node in
                let services = arrangedServices(of: node)
                if !services.isEmpty || showsAllServices {
                    Section {
                        if services.isEmpty {
                            Text("palveni_connect_source_no_matching_services")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(services, id: \.id) { item in
                            serviceRow(item, node: node)
                        }
                    } header: {
                        PalveniConnectNodeHeader(node: node)
                    }
                }
            }
            Section {
                Toggle("palveni_connect_source_show_all", isOn: $showsAllServices)
                if offersTLS, selection != nil {
                    Toggle(isOn: $usesTLS) {
                        SettingsInfoLabel("palveni_connect_source_use_https") {
                            Text("palveni_connect_source_https_footer")
                        }
                    }
                }
            }
        }
    }

    private func prepare() async {
        if let current {
            selection = Selection(
                nodeID: current.nodeID, nodeName: current.nodeName,
                serviceID: current.serviceID, serviceName: current.serviceName
            )
            usesTLS = current.usesTLS
        }
        await service.refreshNodes()
    }

    private func arrangedServices(of node: ConnectNode) -> [ConnectService] {
        PalveniConnectServiceKindPolicy.arranged(
            node.services, for: sourceType, showsAll: showsAllServices,
            kind: \.kind, name: \.name
        )
    }

    private func serviceRow(_ item: ConnectService, node: ConnectNode) -> some View {
        let isSelected = selection?.nodeID == node.id && selection?.serviceID == item.id
        return Button {
            selection = Selection(nodeID: node.id, nodeName: node.name, serviceID: item.id, serviceName: item.name)
            usesTLS = PalveniConnectServiceKindPolicy.defaultUsesTLS(kind: item.kind, for: sourceType)
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.name.isEmpty ? item.id : item.name)
                        .foregroundStyle(.primary)
                    Text(verbatim: item.kind)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func confirm() {
        guard let selection, let controlURL = service.controlURL else { return }
        onPick(PalveniConnectBinding(
            controlURL: controlURL,
            nodeID: selection.nodeID,
            nodeName: selection.nodeName,
            serviceID: selection.serviceID,
            serviceName: selection.serviceName,
            scheme: offersTLS && usesTLS ? "https" : "http"
        ))
        dismiss()
    }
}

/// 线路条上隧道那一格:开着的隧道走直连还是中转。每隔几秒问一次端点。
struct PalveniConnectPathLabel: View {
    let binding: PalveniConnectBinding

    @State private var status: PalveniConnectPathStatus?

    var body: some View {
        Group {
            if let status {
                Label(LocalizedStringKey(status.localizationKey), systemImage: status.systemImage)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .pmFadeTransition(motion: .contentAppear)
            }
        }
        .task(id: binding) {
            while !Task.isCancelled {
                status = await PalveniConnectService.shared.pathStatus(for: binding)
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}

/// 「在线」「不在线」。分两支写:`Text(条件 ? "a" : "b")` 会被推断成不做本地化的 `Text(String)`。
struct PalveniConnectNodeStateText: View {
    let online: Bool

    var body: some View {
        if online {
            Text("palveni_connect_node_online")
        } else {
            Text("palveni_connect_node_offline")
        }
    }
}
