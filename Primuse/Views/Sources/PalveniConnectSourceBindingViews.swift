import PalveniConnect
import PrimuseKit
import SwiftUI

/// 源表单里的「Palveni Connect」一节:登录着时从节点的服务里挑一项写进源的绑定,或者拿掉绑定。
///
/// 隧道是源的一条额外线路,排在源自己的地址之后:在家照旧走内网,出门先走用户自己配的公网线路,最后才走
/// 隧道。它不能固定成唯一线路,这里也不提供。
struct PalveniConnectSourceBindingSection: View {
    @Binding var binding: PalveniConnectBinding?
    let sourceType: MusicSourceType

    @State private var showsPicker = false

    var body: some View {
        content
            .sheet(isPresented: $showsPicker) {
                PalveniConnectServicePicker(sourceType: sourceType, current: binding) { binding = $0 }
            }
    }

    /// 这种源能不能走隧道(FTP 要另开数据端口,不行)。
    static func isOffered(for type: MusicSourceType) -> Bool {
        !PalveniConnectServiceKindPolicy.kinds(for: type).isEmpty
    }

    private var service: PalveniConnectService { .shared }

    #if os(macOS)
    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("palveni_connect_title")
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.8)
                .textCase(.uppercase)
                .foregroundStyle(PMColor.textFaint)
                .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 0) {
                if let binding {
                    macRow {
                        boundSummary(binding)
                        Spacer(minLength: 12)
                        Button("palveni_connect_source_change") { showsPicker = true }
                            .disabled(!service.isSignedIn)
                        Button("palveni_connect_source_remove", role: .destructive) { self.binding = nil }
                    }
                } else if service.isSignedIn {
                    macRow {
                        Text("palveni_connect_source_none")
                            .font(.system(size: 12.5))
                            .foregroundStyle(PMColor.textMuted)
                        Spacer(minLength: 12)
                        Button("palveni_connect_source_choose") { showsPicker = true }
                    }
                } else {
                    macNote("palveni_connect_source_sign_in_hint")
                }
                macNote(footerKey)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .pmCard(cornerRadius: 10, overOpaqueBackground: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
    private var content: some View {
        Section {
            if let binding {
                boundSummary(binding)
                Button("palveni_connect_source_change") { showsPicker = true }
                    .disabled(!service.isSignedIn)
                Button("palveni_connect_source_remove", role: .destructive) { self.binding = nil }
            } else if service.isSignedIn {
                Button("palveni_connect_source_choose") { showsPicker = true }
            } else {
                Text("palveni_connect_source_sign_in_hint")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("palveni_connect_title")
        } footer: {
            Text(footerKey)
        }
    }
    #endif

    private var footerKey: LocalizedStringKey {
        sourceType == .nfs ? "palveni_connect_source_footer_nfs" : "palveni_connect_source_footer"
    }

    private func boundSummary(_ binding: PalveniConnectBinding) -> some View {
        let node = service.node(id: binding.nodeID)
        return VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: binding.displayDescription)
                .font(.subheadline.weight(.medium))
            HStack(spacing: 6) {
                if let node {
                    Circle()
                        .fill(node.online ? Color.green : Color.secondary)
                        .frame(width: 7, height: 7)
                    PalveniConnectNodeStateText(online: node.online)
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

/// 挑节点上的一个服务。默认只列类型对得上的,可以展开全部;HTTP 一类的源再选经隧道用不用 https。
struct PalveniConnectServicePicker: View {
    let sourceType: MusicSourceType
    let current: PalveniConnectBinding?
    let onPick: (PalveniConnectBinding) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showsAllServices = false
    @State private var selection: Selection?
    @State private var usesTLS = false

    private struct Selection: Equatable {
        let nodeID: String
        let nodeName: String
        let serviceID: String
        let serviceName: String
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
                        nodeHeader(node)
                    }
                }
            }
            Section {
                Toggle("palveni_connect_source_show_all", isOn: $showsAllServices)
                if offersTLS, selection != nil {
                    Toggle("palveni_connect_source_use_https", isOn: $usesTLS)
                }
            } footer: {
                if offersTLS {
                    Text("palveni_connect_source_https_footer")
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

    private func nodeHeader(_ node: ConnectNode) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(node.online ? Color.green : Color.secondary)
                .frame(width: 7, height: 7)
            Text(verbatim: node.name)
            if node.shared {
                Text(verbatim: "· \(node.ownerName)")
            }
            Spacer(minLength: 4)
            PalveniConnectNodeStateText(online: node.online)
        }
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
