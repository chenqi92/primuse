#if os(tvOS)
import PalveniConnect
import PrimuseKit
import SwiftUI

/// 音乐源表单里的「Palveni Connect」:登录着时从节点的服务里挑一项写进源的绑定,或者拿掉绑定。
/// 隧道排在源自己的地址之后,不能固定成唯一线路。
struct TVPalveniConnectSourceField: View {
    @Binding var binding: PalveniConnectBinding?
    let sourceType: MusicSourceType

    @Environment(MusicIntelligenceService.self) private var intelligence
    @State private var showsPicker = false
    @State private var showsSettings = false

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
                } else {
                    TVPillButton(
                        title: String(localized: "palveni_connect_sign_in"),
                        systemImage: "person.badge.key"
                    ) { showsSettings = true }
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
        .tvFullScreenCover(isPresented: $showsSettings) {
            TVPalveniConnectSettingsView().environment(intelligence)
        }
    }
}

/// Apple TV「选择服务类型」页顶部的 Palveni Connect 服务直达区:
/// 已登录时列出节点上的兼容服务,未登录或还没有节点时可当场打开设置页登录、配对。
struct TVPalveniConnectTypePickerSection: View {
    let columns: [GridItem]
    let onPick: (PalveniConnectSourcePrefill) -> Void

    @Environment(MusicIntelligenceService.self) private var intelligence
    @State private var showsSettings = false
    @State private var pendingSettingsPrefill: PalveniConnectSourcePrefill?
    @State private var pendingChoice: ServiceEntry?

    private struct ServiceEntry: Identifiable {
        let node: ConnectNode
        let item: ConnectService
        let candidates: [MusicSourceType]
        var id: String { "\(node.id)/\(item.id)" }
        var displayName: String { item.name.isEmpty ? item.id : item.name }
    }

    private var service: PalveniConnectService { .shared }

    private var entries: [ServiceEntry] {
        guard service.isSignedIn else { return [] }
        return service.nodes.flatMap { node in
            node.services.compactMap { item in
                let candidates = PalveniConnectServiceKindPolicy.candidateTypes(
                    serviceID: item.id,
                    serviceName: item.name,
                    kind: item.kind,
                    among: TVStore.addableTypes
                )
                guard !candidates.isEmpty else { return nil }
                return ServiceEntry(node: node, item: item, candidates: candidates)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            TVEyebrow(text: String(localized: "palveni_connect_title"))
            LazyVGrid(columns: columns, alignment: .leading, spacing: 24) {
                if !entries.isEmpty {
                    ForEach(entries) { entry in
                        serviceCard(entry)
                    }
                }
                manageCard
            }
        }
        .padding(.bottom, 34)
        .tvFullScreenCover(isPresented: $showsSettings, onDismiss: {
            if let prefill = pendingSettingsPrefill {
                pendingSettingsPrefill = nil
                onPick(prefill)
            }
        }) {
            TVPalveniConnectSettingsView { prefill in
                pendingSettingsPrefill = prefill
            }
            .environment(intelligence)
        }
        .confirmationDialog(
            String(localized: "select_source_type"),
            isPresented: Binding(
                get: { pendingChoice != nil },
                set: { if !$0 { pendingChoice = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingChoice
        ) { entry in
            ForEach(entry.candidates, id: \.self) { type in
                Button(type.displayName) {
                    pendingChoice = nil
                    select(entry, type: type)
                }
            }
            Button(String(localized: "cancel"), role: .cancel) { pendingChoice = nil }
        }
        .task(id: service.isSignedIn) {
            service.start()
            if service.isSignedIn { await service.refreshNodes() }
        }
    }

    private func serviceCard(_ entry: ServiceEntry) -> some View {
        let badge = entry.candidates.count == 1 ? entry.candidates[0].displayName : entry.item.kind.uppercased()
        return TVFocusButton(radius: 16, scale: 1.08, lift: 10, action: {
            if entry.candidates.count == 1, let only = entry.candidates.first {
                select(entry, type: only)
            } else {
                pendingChoice = entry
            }
        }) { focused in
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    TVSourceTypeIcon(
                        type: entry.candidates.count == 1 ? entry.candidates.first : nil,
                        symbol: "point.3.filled.connected.trianglepath.dotted",
                        size: 52, glyphSize: 24, cornerRadius: 12,
                        foreground: TVColor.onBrand, fill: TVColor.brand
                    )
                    Spacer(minLength: 0)
                    Text(verbatim: badge).tvFont(.meta, weight: .heavy).lineLimit(1)
                        .foregroundStyle(TVColor.onBrand)
                        .padding(.horizontal, 11).padding(.vertical, 5)
                        .background(TVColor.brand, in: Capsule())
                }
                Spacer(minLength: 16)
                Text(verbatim: entry.displayName).tvFont(.rowTitle, weight: .bold)
                    .foregroundStyle(TVColor.text).lineLimit(1)
                Text(verbatim: entry.node.name).tvFont(.meta, design: .monospaced)
                    .foregroundStyle(TVColor.textMuted).lineLimit(1)
            }
            .padding(22).frame(height: 178, alignment: .topLeading).frame(maxWidth: .infinity, alignment: .leading)
            .background(focused ? TVColor.cardElev : TVColor.card)
        }
        .disabled(service.controlURL == nil)
    }

    private var manageCard: some View {
        TVFocusButton(radius: 16, scale: 1.08, lift: 10, action: { showsSettings = true }) { focused in
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    TVSourceTypeIcon(
                        type: nil,
                        symbol: "point.3.filled.connected.trianglepath.dotted",
                        size: 52, glyphSize: 24, cornerRadius: 12,
                        foreground: focused ? TVColor.onBrand : TVColor.text,
                        fill: focused ? TVColor.brand : TVColor.surfaceStrong
                    )
                    Spacer(minLength: 0)
                }
                Spacer(minLength: 16)
                Text(String(localized: "palveni_connect_sources_header")).tvFont(.rowTitle, weight: .bold)
                    .foregroundStyle(TVColor.text).lineLimit(1)
                Text(verbatim: manageCardSubtitle).tvFont(.meta)
                    .foregroundStyle(TVColor.textMuted).lineLimit(1)
            }
            .padding(22).frame(height: 178, alignment: .topLeading).frame(maxWidth: .infinity, alignment: .leading)
            .background(focused ? TVColor.cardElev : TVColor.card)
        }
    }

    private var manageCardSubtitle: String {
        if service.isSignedIn, entries.isEmpty, !service.nodes.isEmpty {
            return String(localized: "palveni_connect_source_no_matching_services")
        }
        return TVPalveniConnectSettingsView.summary
    }

    private func select(_ entry: ServiceEntry, type: MusicSourceType) {
        guard let controlURL = service.controlURL else { return }
        onPick(PalveniConnectServiceKindPolicy.makePrefill(
            controlURL: controlURL,
            nodeID: entry.node.id,
            nodeName: entry.node.name,
            serviceID: entry.item.id,
            serviceName: entry.item.name,
            serviceKind: entry.item.kind,
            sourceType: type
        ))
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
