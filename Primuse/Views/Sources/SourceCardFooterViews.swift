import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 卡片底部胶囊的三种分量:中性、强调色、绿色(扫描、同步)。
enum SourceActionProminence {
    case neutral
    case accent
    case success

    var foreground: Color {
        switch self {
        case .neutral: .secondary
        case .accent: .accentColor
        case .success: .green
        }
    }

    var background: Color {
        switch self {
        case .neutral: Color(.tertiarySystemFill)
        case .accent: Color.accentColor.opacity(0.14)
        case .success: Color.green.opacity(0.16)
        }
    }

    var stroke: Color {
        switch self {
        case .neutral: Color.white.opacity(0.04)
        case .accent: Color.accentColor.opacity(0.20)
        case .success: Color.green.opacity(0.24)
        }
    }
}

/// 底部那颗胶囊的样子:默认按内容收窄;次要长文案胶囊允许在极窄宽度下尾截断而不撑破卡片。
struct SourceCardCapsuleLabel: View {
    /// nil 只画图标,用的地方要自己给出 `accessibilityLabel`。
    let title: Text?
    let systemImage: String
    let prominence: SourceActionProminence
    var isLoading = false
    var allowsCompression = false

    var body: some View {
        HStack(spacing: 5) {
            if isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .tint(prominence.foreground)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
            }
            if let title {
                title
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, title == nil ? 10 : 12)
        .frame(minHeight: 32)
        .foregroundStyle(prominence.foreground)
        .background(Capsule().fill(prominence.background))
        .overlay(Capsule().strokeBorder(prominence.stroke, lineWidth: 0.8))
        .contentShape(Capsule())
        .fixedSize(horizontal: !allowsCompression, vertical: true)
    }
}

/// 卡片上的「自动刷新」:关着是灰的,开着带上间隔、换成强调色。点开选间隔或关掉。
struct SourceAutoRefreshCapsule: View {
    let source: MusicSource
    @Environment(SourceManager.self) private var sourceManager

    var body: some View {
        let refresh = AppServices.shared.serverCatalogAutoRefresh
        let isOn = refresh.isEnabled(for: source.id)
        let isOffline = sourceManager.isSourceManuallyOffline(source)
        let currentInterval = refresh.refreshInterval(for: source.id)
        let interval = currentInterval.isOnAppOpen
            ? String(localized: "source_auto_refresh_on_app_open")
            : Duration.seconds(currentInterval.timeInterval).formatted(.units(allowed: [.hours], width: .abbreviated))
        let title = isOn
            ? "\(String(localized: "server_auto_refresh")) \(interval)"
            : String(localized: "server_auto_refresh")
        Menu {
            SourceAutoRefreshPicker(sourceID: source.id)
                .pickerStyle(.inline)
            SourceAutoDownloadMenuControls(source: source)
        } label: {
            SourceCardCapsuleLabel(
                title: Text(verbatim: title),
                systemImage: "clock.arrow.circlepath",
                prominence: isOn && !isOffline ? .accent : .neutral,
                allowsCompression: true
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .disabled(!source.isEnabled || isOffline)
        .opacity(source.isEnabled && !isOffline ? 1 : 0.55)
        .accessibilityLabel(Text("server_auto_refresh"))
        .accessibilityValue(Text(verbatim: isOn ? interval : String(localized: "source_card_metric_off")))
    }
}

/// 停留在音乐源列表时监听网络代次与前台激活,无需点进卡片即自动刷新多线路音乐源的内网/公网状态。
private struct AdaptiveSourceRoutesRefreshModifier: ViewModifier {
    let sources: [MusicSource]

    @Environment(SourceManager.self) private var sourceManager
    @Environment(\.scenePhase) private var scenePhase

    private var triggerToken: String {
        let items = sources.map { source in
            "\(source.id):\(source.isEnabled):\(sourceManager.isSourceManuallyOffline(source))"
        }.joined(separator: ",")
        return "\(NetworkMonitor.shared.pathGeneration)|\(items)"
    }

    func body(content: Content) -> some View {
        content
            .task(id: scenePhase == .active ? triggerToken : nil) {
                let service = PalveniConnectService.shared
                guard scenePhase == .active, service.isSignedIn, !service.isSettlingSession,
                      NetworkMonitor.shared.allowsAutomaticInternetRequests,
                      sources.contains(where: { source in
                          source.isEnabled && !source.isDeleted && !sourceManager.isSourceManuallyOffline(source)
                              && source.usablePalveniConnectBinding != nil
                      }) else { return }
                if let loaded = service.nodesLoadedAt, Date().timeIntervalSince(loaded) < 30 { return }
                await service.refreshNodes()
            }
            .onAppear {
                sourceManager.scheduleAdaptiveRouteRefreshIfNeeded(sources: sources)
            }
            .onChange(of: NetworkMonitor.shared.pathGeneration) { _, _ in
                sourceManager.handleObservedNetworkPathChangeForAdaptiveRoutes()
            }
            .onChange(of: triggerToken) { _, _ in
                sourceManager.scheduleAdaptiveRouteRefreshIfNeeded(sources: sources)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    sourceManager.scheduleAdaptiveRouteRefreshIfNeeded(
                        sources: sources,
                        forceUnresolvedRecheck: true
                    )
                }
            }
    }
}

extension View {
    func refreshingAdaptiveSourceRoutes(sources: [MusicSource]) -> some View {
        modifier(AdaptiveSourceRoutesRefreshModifier(sources: sources))
    }
}
