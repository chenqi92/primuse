import CloudKit
import PrimuseKit
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum CompanionAssetPromptStage: Equatable, Sendable {
    case none
    case limit
    case awaitingCellular
    case cellular
}

struct FamilySharingSession: Identifiable {
    let id = UUID()
    let share: CKShare
    let container: CKContainer
}

enum TrustedDomainDeletionPolicy {
    static func domains(in domains: [String], at offsets: IndexSet) -> [String] {
        offsets.compactMap { domains.indices.contains($0) ? domains[$0] : nil }
    }
}

struct ScraperEditSaveResult {
    let savedConfig: ScraperConfig
    let replacedConfigID: String?
}

enum ScraperEditValidationPolicy {
    /// 编辑单个自定义刮削器时先预览校验，确认只有 1 份配置再落盘，避免多条配置数组污染本地配置表。
    static func validateAndImport(
        json: String,
        originalConfigID: String?,
        store: ScraperConfigStore = .shared
    ) throws -> ScraperEditSaveResult {
        let preview = try store.previewImportFromJSON(json)
        guard preview.configs.count == 1 else {
            throw ScraperConfigError.invalidInput(
                "Edit accepts a single scraper config (got \(preview.configs.count))"
            )
        }
        let saved = try store.importFromJSON(json)
        guard let config = saved.first else {
            throw ScraperConfigError.invalidInput("Edit accepts a single scraper config (got 0)")
        }
        let replacedID = (originalConfigID != nil && originalConfigID != config.id) ? originalConfigID : nil
        return ScraperEditSaveResult(savedConfig: config, replacedConfigID: replacedID)
    }
}

/// 审核页域名标签和权限徽标流式换行布局：逐项按容器宽度限宽，窄屏与辅助大字号下自动折行且不截断安全域名。
struct ScraperSummaryFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = arrange(maxWidth: maxWidth, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + verticalSpacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: maxWidth.isFinite ? maxWidth : width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for item in row.items {
                let rowOffset = (row.height - item.size.height) / 2
                subviews[item.index].place(
                    at: CGPoint(x: x, y: y + rowOffset),
                    proposal: ProposedViewSize(width: item.size.width, height: item.size.height)
                )
                x += item.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private struct PlacedItem {
        let index: Int
        let size: CGSize
    }

    private struct Row {
        var items: [PlacedItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        let itemProposal = ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil)
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(itemProposal)
            let needed = current.items.isEmpty ? size.width : current.width + horizontalSpacing + size.width
            if needed > maxWidth, !current.items.isEmpty {
                rows.append(current)
                current = Row()
            }
            current.width = current.items.isEmpty ? size.width : current.width + horizontalSpacing + size.width
            current.height = max(current.height, size.height)
            current.items.append(PlacedItem(index: index, size: size))
        }
        if !current.items.isEmpty { rows.append(current) }
        return rows
    }
}

/// 保证并发发起的异步刷新按最新代次落盘：早发起但晚返回的统计结果会被丢弃，不会把清理后的最新容量覆盖回去。
struct OrderedRefreshGate: Equatable, Sendable {
    private(set) var latestGeneration: UInt64 = 0

    mutating func begin() -> UInt64 {
        latestGeneration &+= 1
        return latestGeneration
    }

    func isCurrent(_ generation: UInt64) -> Bool {
        generation == latestGeneration
    }
}

struct ScraperImportSummaryView: View {
    let summary: ScraperImportSummary

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                row(String(localized: "scraper_review_source"), summary.sourceDescription)
                row(String(localized: "scraper_review_configs"), summary.configs.map { "\($0.name) (\($0.id))" }.joined(separator: ", "))
                row(String(localized: "scraper_review_capabilities"), summary.capabilities.isEmpty ? String(localized: "scraper_review_unknown") : summary.capabilities.joined(separator: ", "))
                row(String(localized: "scraper_review_requests"), String(format: String(localized: "scraper_review_endpoints_fmt"), summary.endpointCount, summary.methods.joined(separator: ", ")))

                if !summary.domains.isEmpty {
                    tagGroup(title: String(localized: "scraper_review_network_domains"), values: summary.domains)
                }
                if !summary.sslTrustDomains.isEmpty {
                    tagGroup(title: String(localized: "scraper_review_tls_trust_domains"), values: summary.sslTrustDomains)
                }

                ScraperSummaryFlowLayout(horizontalSpacing: 8, verticalSpacing: 6) {
                    permissionBadge(String(localized: "scraper_review_headers"), enabled: summary.includesHeaders)
                    permissionBadge(String(localized: "scraper_review_cookie"), enabled: summary.includesCookie)
                    permissionBadge(String(localized: "scraper_review_secrets"), enabled: summary.includesSecrets)
                    permissionBadge(String(localized: "scraper_review_javascript"), enabled: summary.ruleCount > 0)
                }
                .font(.caption)

                ForEach(summary.warnings, id: \.self) { warning in
                    Label {
                        Text(verbatim: warning)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("scraper_review_header")
        } footer: {
            Text("scraper_review_footer")
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.subheadline)
                .textSelection(.enabled)
        }
    }

    private func tagGroup(title: String, values: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title)
                .font(.caption)
                .foregroundStyle(.secondary)
            ScraperSummaryFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                    Text(verbatim: value)
                        .font(.caption.monospaced())
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
        }
    }

    private func permissionBadge(_ label: String, enabled: Bool) -> some View {
        Label {
            Text(verbatim: label)
        } icon: {
            Image(systemName: enabled ? "checkmark.circle.fill" : "circle")
        }
        .foregroundStyle(enabled ? .primary : .secondary)
    }
}

#if os(iOS)
/// SwiftUI 包装的 `UIActivityViewController`，让任意 view 通过 `.sheet`
/// 弹出系统分享面板（AirDrop / 微信 / 邮件 / 文件 / 等）。
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    var onComplete: (() -> Void)? = nil

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let onComplete {
            controller.completionWithItemsHandler = { _, _, _, _ in onComplete() }
        }
        return controller
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// SwiftUI 包 UICloudSharingController ── Apple 提供的 share 邀请 UI, 自带
/// iMessage / 邮件 / 复制链接发送、成员列表、权限调整、移除成员等全套功能。
struct CloudSharingControllerView: UIViewControllerRepresentable {
    let share: CKShare
    let container: CKContainer
    let onStopSharing: @MainActor () -> Void
    let onDismiss: @MainActor () -> Void

    func makeUIViewController(context: Context) -> UICloudSharingController {
        let vc = UICloudSharingController(share: share, container: container)
        vc.delegate = context.coordinator
        vc.availablePermissions = [.allowReadWrite, .allowPrivate]
        return vc
    }

    func updateUIViewController(_ vc: UICloudSharingController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onStopSharing: onStopSharing) }

    final class Coordinator: NSObject, UICloudSharingControllerDelegate {
        let onStopSharing: @MainActor () -> Void
        init(onStopSharing: @escaping @MainActor () -> Void) { self.onStopSharing = onStopSharing }

        func cloudSharingControllerDidStopSharing(_ csc: UICloudSharingController) {
            onStopSharing()
        }
        func cloudSharingControllerDidSaveShare(_ csc: UICloudSharingController) {}
        func cloudSharingController(_ csc: UICloudSharingController, failedToSaveShareWithError error: Error) {
            plog("⚠️ UICloudSharingController save failed: \(error.localizedDescription)")
        }
        func itemTitle(for csc: UICloudSharingController) -> String? {
            "Primuse Family"
        }
    }
}
#else
/// macOS 等价物 ── 调用 NSSharingServicePicker。SwiftUI sheet 里用 onAppear
/// 在第一次显示时拉起系统分享面板, 然后立即 dismiss 自身。
struct ShareSheet: View {
    let items: [Any]
    var onComplete: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Color.clear.frame(width: 1, height: 1).onAppear {
            MacShareSheetCoordinator.present(items: items, onComplete: onComplete)
            dismiss()
        }
    }
}

struct CloudSharingControllerView: View {
    let share: CKShare
    let container: CKContainer
    let onStopSharing: @MainActor () -> Void
    let onDismiss: @MainActor () -> Void

    var body: some View {
        Color.clear.frame(width: 1, height: 1).onAppear { onDismiss() }
    }
}
#endif

/// 「下载全部封面和歌词」的两个确认框:超出空间上限、在用蜂窝网络。
struct CompanionAssetDownloadAlerts: ViewModifier {
    @Bindable var flow: CompanionAssetDownloadFlow

    func body(content: Content) -> some View {
        content
            .alert(
                Text("companion_assets_limit_title"),
                isPresented: $flow.showsLimitPrompt,
                presenting: flow.plan
            ) { _ in
                Button(raiseTitle) { flow.raiseLimitAndContinue() }
                Button("companion_assets_keep_limit") { flow.keepLimitAndContinue() }
                Button("cancel", role: .cancel) { flow.dismiss() }
            } message: { plan in
                Text(verbatim: String(
                    format: String(localized: "companion_assets_limit_message_format"),
                    plan.coverCount.formatted(),
                    ByteCountFormatter.string(fromByteCount: plan.projectedCoverBytes, countStyle: .binary),
                    CompanionAssetDownloadFlow.limitLabel(ArtworkStoreLimitSetting.currentBytes),
                    CompanionAssetDownloadFlow.limitLabel(flow.suggestedLimit)
                ))
            }
            .alert(
                Text("companion_assets_cellular_title"),
                isPresented: $flow.showsCellularPrompt,
                presenting: flow.plan
            ) { _ in
                Button("companion_assets_download_start") { flow.start() }
                Button("cancel", role: .cancel) { flow.dismiss() }
            } message: { plan in
                Text(verbatim: String(
                    format: String(localized: "companion_assets_cellular_message_format"),
                    plan.coverCount.formatted(),
                    plan.lyricsSongs.count.formatted()
                ))
            }
    }

    private var raiseTitle: String {
        flow.suggestedLimit == ArtworkStoreLimitPolicy.unlimitedBytes
            ? String(localized: "companion_assets_unlimited_and_download")
            : String(
                format: String(localized: "companion_assets_raise_limit_format"),
                CompanionAssetDownloadFlow.limitLabel(flow.suggestedLimit)
            )
    }
}
