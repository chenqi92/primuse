import PalveniConnect
import PrimuseKit
import SwiftUI

/// 评论服务表单里的「Palveni Connect」一节:登录着时列出各节点上的服务,点一下选上(打勾的是在用的),
/// 评论请求就经隧道发到这个服务,地址里的路径和参数照用。没登录或隧道此刻连不上时照评论地址直接连。
///
/// 比音乐源那一节轻:不按服务类型筛选,没有「显示全部服务」的弹框,也不排线路先后。
struct CommentServerPalveniConnectSection: View {
    @Binding var binding: PalveniConnectBinding?
    /// 表单里正在填的评论地址:选服务时照它的协议决定经隧道用不用 HTTPS。
    let address: String

    private var service: PalveniConnectService { .shared }

    var body: some View {
        CommentServerOption(
            title: "palveni_connect_title", symbol: "point.3.connected.trianglepath.dotted",
            summary: binding?.displayDescription ?? ""
        ) {
            if service.isSignedIn {
                nodeRows
                if let binding, !isListed(binding) {
                    boundSummary(binding)
                }
                if binding != nil {
                    Toggle(isOn: usesTLS) {
                        SettingsInfoLabel("palveni_connect_source_use_https") {
                            Text("comments_server_connect_https_footer")
                        }
                    }
                }
            } else if let binding {
                boundSummary(binding)
            } else {
                Text("comments_server_connect_sign_in_hint")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if binding != nil || service.isSignedIn {
                HStack {
                    if binding != nil {
                        Button("palveni_connect_source_remove", role: .destructive) { self.binding = nil }
                    }
                    Spacer()
                    SettingsInfoButton { Text("comments_server_connect_footer") }
                }
            }
        }
    }

    @ViewBuilder
    private var nodeRows: some View {
        if service.nodes.isEmpty {
            note(service.isLoadingNodes
                ? LocalizedStringKey("palveni_connect_nodes_loading") : LocalizedStringKey("palveni_connect_nodes_empty"))
                .task { await refreshNodesIfStale() }
        }
        ForEach(Array(service.nodes.enumerated()), id: \.element.id) { offset, node in
            Group {
                if offset == 0 {
                    PalveniConnectNodeHeader(node: node)
                        .task { await refreshNodesIfStale() }
                } else {
                    PalveniConnectNodeHeader(node: node)
                }
            }
            if node.services.isEmpty {
                note("comments_server_connect_no_services")
            }
            ForEach(node.services, id: \.id) { item in
                serviceButton(item, node: node)
            }
        }
    }

    private func note(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    private func serviceButton(_ item: ConnectService, node: ConnectNode) -> some View {
        let isSelected = binding?.nodeID == node.id && binding?.serviceID == item.id
        return Button {
            if isSelected {
                binding = nil
            } else {
                pick(item, on: node)
            }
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
        #if os(macOS)
        .buttonStyle(.plain)
        #endif
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func isListed(_ binding: PalveniConnectBinding) -> Bool {
        service.nodes.contains { node in
            node.id == binding.nodeID && node.services.contains { $0.id == binding.serviceID }
        }
    }

    private func pick(_ item: ConnectService, on node: ConnectNode) {
        guard let controlURL = service.controlURL else { return }
        let usesTLS = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines))?
            .scheme?.lowercased() == "https"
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

    /// 打开表单时节点列表太旧(或还没取过)就取一次。
    private func refreshNodesIfStale() async {
        guard service.isSignedIn else { return }
        if !service.nodes.isEmpty, let loadedAt = service.nodesLoadedAt, Date().timeIntervalSince(loadedAt) < 30 { return }
        await service.refreshNodes()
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
