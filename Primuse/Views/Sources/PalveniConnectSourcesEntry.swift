import SwiftUI
import PrimuseKit

/// 音乐源页里的 Palveni Connect 入口。它只服务于音乐源(在外面经家里的节点连到源),所以放在音乐源页,
/// 不放在设置里:说明它是什么,点进去登录和管理节点,并链接到服务端和节点的开源仓库。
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

    /// 有走得了隧道的源,或者已经登录时才显示入口;只有本机文件、Apple Music 这类源时没什么可连的。
    @MainActor static func isRelevant(for sources: [MusicSource]) -> Bool {
        PalveniConnectService.shared.isSignedIn || sources.contains { $0.supportsPalveniConnectRoute }
    }
}

/// iOS 音乐源列表最下面的一段。`SourcesView` 两端共用,Mac 上不画(Mac 的音乐源页有自己的卡片)。
struct PalveniConnectSourcesSection: View {
    let sources: [MusicSource]

    var body: some View {
        #if os(iOS)
        if PalveniConnectSourcesEntry.isRelevant(for: sources) {
            Section {
                NavigationLink {
                    PalveniConnectSettingsView()
                } label: {
                    LabeledContent {
                        Text(verbatim: PalveniConnectSourcesEntry.status)
                    } label: {
                        Label("palveni_connect_title", systemImage: PalveniConnectSourcesEntry.systemImage)
                    }
                }
                Link(destination: PalveniConnectSourcesEntry.repositoryURL) {
                    Label("palveni_connect_open_source", systemImage: "chevron.left.forwardslash.chevron.right")
                }
            } header: {
                Text("palveni_connect_sources_header")
            } footer: {
                Text("palveni_connect_sources_footer")
            }
        }
        #endif
    }
}

#if os(macOS)
/// Mac 音乐源页最下面的卡片:说明 Palveni Connect 是什么,点「管理」在弹出的窗口里登录和管理节点。
struct MacPalveniConnectSourcesCard: View {
    let sources: [MusicSource]
    @Environment(MusicIntelligenceService.self) private var intelligence
    @State private var showsSettings = false

    var body: some View {
        if PalveniConnectSourcesEntry.isRelevant(for: sources) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: PalveniConnectSourcesEntry.systemImage)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                    .frame(width: 34, height: 34)
                    .background(PMColor.divider, in: .rect(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("palveni_connect_title")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(PMColor.text)
                        Text(verbatim: PalveniConnectSourcesEntry.status)
                            .font(.system(size: 12))
                            .foregroundStyle(PMColor.textMuted)
                    }
                    Text("palveni_connect_sources_footer")
                        .font(.system(size: 12))
                        .foregroundStyle(PMColor.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 12) {
                        Button("palveni_connect_manage") { showsSettings = true }
                        Link("palveni_connect_open_source", destination: PalveniConnectSourcesEntry.repositoryURL)
                    }
                    .padding(.top, 2)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .pmCard(cornerRadius: PMRadius.l)
            .sheet(isPresented: $showsSettings) {
                MacPalveniConnectSettingsSheet().environment(intelligence)
            }
            .accessibilityIdentifier("sources.palveniConnect")
        }
    }
}

/// 弹出的 Palveni Connect 设置窗口;内容和以前设置里那一页相同。
private struct MacPalveniConnectSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("palveni_connect_title")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                Spacer(minLength: 12)
                Button("done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            Divider()
            PalveniConnectSettingsView()
        }
        .frame(minWidth: 640, idealWidth: 720, minHeight: 560, idealHeight: 680)
    }
}
#endif
