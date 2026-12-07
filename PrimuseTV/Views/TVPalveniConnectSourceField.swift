#if os(tvOS)
import PalveniConnect
import PrimuseKit
import SwiftUI

/// 音乐源表单里的「Palveni Connect」:登录着时从节点的服务里挑一项写进源的绑定,或者拿掉绑定。
/// 隧道排在源自己的地址之后,不能固定成唯一线路。
struct TVPalveniConnectSourceField: View {
    @Binding var binding: PalveniConnectBinding?
    let sourceType: MusicSourceType

    @State private var showsPicker = false

    private var service: PalveniConnectService { .shared }

    static func isOffered(for type: MusicSourceType) -> Bool {
        !PalveniConnectServiceKindPolicy.kinds(for: type).isEmpty
    }

    /// 表单里的这一块:这种源能走隧道时才出现,宽度与上面的地址块对齐。
    @ViewBuilder
    static func row(binding: Binding<PalveniConnectBinding?>, sourceType: MusicSourceType) -> some View {
        if isOffered(for: sourceType) {
            TVPalveniConnectSourceField(binding: binding, sourceType: sourceType)
                .frame(maxWidth: 760, alignment: .leading)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "palveni_connect_title"))
                .tvFont(.sectionTitle)
                .foregroundStyle(TVColor.textMuted)
            if let binding {
                Text(verbatim: binding.displayDescription + (binding.usesTLS ? " · HTTPS" : ""))
                    .tvFont(.cardTitle, weight: .semibold)
            }
            HStack(spacing: 18) {
                if service.isSignedIn {
                    TVPillButton(
                        title: String(localized: binding == nil
                            ? "palveni_connect_source_choose" : "palveni_connect_source_change"),
                        systemImage: "point.3.filled.connected.trianglepath.dotted"
                    ) { showsPicker = true }
                }
                if binding != nil {
                    TVPillButton(title: String(localized: "palveni_connect_source_remove"), systemImage: "minus.circle") {
                        binding = nil
                    }
                }
            }
            Text(String(localized: service.isSignedIn ? "palveni_connect_source_footer" : "palveni_connect_source_sign_in_hint"))
                .tvFont(.meta)
                .foregroundStyle(TVColor.textFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 12)
        .focusSection()
        .tvFullScreenCover(isPresented: $showsPicker) {
            TVPalveniConnectServicePicker(sourceType: sourceType, current: binding) { binding = $0 }
        }
    }
}

/// 挑节点上的一个服务:默认只列类型对得上的,可以展开全部;HTTP 一类的源再选经隧道用不用 https。
private struct TVPalveniConnectServicePicker: View {
    let sourceType: MusicSourceType
    let current: PalveniConnectBinding?
    let onPick: (PalveniConnectBinding) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showsAllServices = false
    @State private var usesTLS = false

    private var service: PalveniConnectService { .shared }
    private var offersTLS: Bool { PalveniConnectServiceKindPolicy.offersTLSChoice(for: sourceType) }

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 24) {
                        Text(String(localized: "palveni_connect_source_pick_title")).tvFont(.pageTitle)
                        Spacer(minLength: 0)
                        TVPillButton(title: String(localized: "cancel"), systemImage: "xmark") { dismiss() }
                    }
                    .focusSection()
                    .padding(.bottom, 28)

                    TVAISection(title: String(localized: "palveni_connect_source_options")) {
                        TVAIToggleRow(
                            icon: "list.bullet",
                            title: String(localized: "palveni_connect_source_show_all"),
                            isOn: $showsAllServices
                        )
                        if offersTLS {
                            TVAIDivider()
                            TVAIToggleRow(
                                icon: "lock",
                                title: String(localized: "palveni_connect_source_use_https"),
                                isOn: $usesTLS
                            )
                        }
                    }

                    if service.nodes.isEmpty {
                        TVAISection(title: String(localized: "palveni_connect_nodes_section")) {
                            TVAINoteRow(
                                icon: "externaldrive.badge.questionmark",
                                tint: TVColor.textMuted,
                                text: String(localized: service.isLoadingNodes
                                    ? "palveni_connect_nodes_loading" : "palveni_connect_nodes_empty")
                            )
                        }
                    }
                    ForEach(service.nodes, id: \.id) { node in
                        let services = PalveniConnectServiceKindPolicy.arranged(
                            node.services, for: sourceType, showsAll: showsAllServices,
                            kind: \.kind, name: \.name
                        )
                        if !services.isEmpty {
                            TVAISection(title: nodeTitle(node)) {
                                ForEach(Array(services.enumerated()), id: \.element.id) { index, item in
                                    if index > 0 { TVAIDivider() }
                                    TVAIActionRow(
                                        icon: isCurrent(node: node, service: item) ? "checkmark.circle.fill" : "circle",
                                        title: item.name.isEmpty ? item.id : item.name,
                                        subtitle: item.kind,
                                        isEnabled: service.controlURL != nil
                                    ) { pick(node: node, service: item) }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 80)
                .padding(.vertical, 48)
            }
        }
        .foregroundStyle(TVColor.text)
        .onExitCommand { dismiss() }
        .task {
            usesTLS = current?.usesTLS ?? false
            await service.refreshNodes()
        }
    }

    private func nodeTitle(_ node: ConnectNode) -> String {
        let state = String(localized: node.online ? "palveni_connect_node_online" : "palveni_connect_node_offline")
        return "\(node.name) · \(state)"
    }

    private func isCurrent(node: ConnectNode, service item: ConnectService) -> Bool {
        current?.refers(toNodeID: node.id, serviceID: item.id) == true
    }

    private func pick(node: ConnectNode, service item: ConnectService) {
        guard let controlURL = service.controlURL else { return }
        let tls = offersTLS && (usesTLS || PalveniConnectServiceKindPolicy.defaultUsesTLS(kind: item.kind, for: sourceType))
        onPick(PalveniConnectBinding(
            controlURL: controlURL,
            nodeID: node.id,
            nodeName: node.name,
            serviceID: item.id,
            serviceName: item.name,
            scheme: tls ? "https" : "http"
        ))
        dismiss()
    }
}
#endif
