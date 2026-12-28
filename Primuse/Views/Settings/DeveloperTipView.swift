import PrimuseKit
import StoreKit
import SwiftUI

private struct DeveloperTipLoader: ViewModifier {
    @Environment(\.scenePhase) private var phase
    let enabled: Bool
    let store: DeveloperTipStore

    func body(content: Content) -> some View {
        content.task(id: enabled && phase == .active) {
            guard enabled, phase == .active else { return }
            await store.refresh()
        }
    }
}

extension View {
    @MainActor func loadDeveloperTips(enabled: Bool = true, store: DeveloperTipStore = .shared) -> some View {
        modifier(DeveloperTipLoader(enabled: enabled, store: store))
    }
}

/// 打赏页，三端共用：一句话说明、几档金额、一行付款说明，和设置里别的页一个样子。
struct DeveloperTipView: View {
    @Environment(\.purchase) private var purchase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(MusicIntelligenceService.self) private var intelligence: MusicIntelligenceService?
    var store: DeveloperTipStore = .shared

    var body: some View {
        Group {
            switch store.payment {
            case .thanked: outcome(thankYouMessageKey, icon: "heart.fill")
            case .pending: outcome("developer_tips_pending", icon: "clock")
            case .unverified: outcome("developer_tips_unverified", icon: "questionmark.circle")
            case .idle, .purchasing, .failed: options
            }
        }
        #if os(iOS)
        .navigationTitle("developer_tips")
        .navigationBarTitleDisplayMode(.inline)
        #elseif os(tvOS)
        .onExitCommand { dismiss() }
        #endif
        .loadDeveloperTips(store: store)
        .task(id: phase == .active) {
            guard phase == .active else { return }
            await store.refreshTestFlightNotice()
            if store.isLocalTestFlightSandbox,
               store.remoteTestFlightOnlyBuild == nil,
               let intelligence,
               intelligence.canRefreshBuiltInQuota,
               intelligence.builtInQuota.overview == nil {
                await intelligence.refreshBuiltInQuota()
            }
        }
        .onDisappear { store.resetFeedback() }
    }

    private func outcome(_ message: LocalizedStringKey, icon: String) -> some View {
        VStack(spacing: 20) {
            let summary = store.badgeLedger.summary
            if case .thanked(let tier) = store.payment, !store.lastThankedWasNonProduction,
               summary[tier.badge].count > 0 {
                DeveloperTipBadgeMedallion(
                    badge: tier.badge,
                    stage: summary[tier.badge].stage,
                    size: 144
                )
                if let unlocked = store.newlyUnlockedBadge {
                    Text(String(
                        format: String(localized: "developer_tips_badge_unlocked_format"),
                        String(localized: String.LocalizationValue(unlocked.localizationKey))
                    ))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.tint)
                } else {
                    Text(LocalizedStringKey(tier.badge.localizationKey)).font(.headline)
                }
            } else {
                Image(systemName: icon).font(.largeTitle).foregroundStyle(.tint).accessibilityHidden(true)
            }
            Text(message).font(.headline).multilineTextAlignment(.center)
            Button("done") { dismiss() }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension DeveloperTipView {
    #if os(tvOS)
    private var options: some View {
        let summary = store.badgeLedger.summary
        return ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Text("developer_tips").font(.title2.bold())
                Text("developer_tips_note").foregroundStyle(.secondary)
                VStack(spacing: 16) { offers(summary) }
                footnote.font(.footnote).foregroundStyle(.secondary)
                if summary.total.count > 0 {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("developer_tips_badges_section")
                        DeveloperTipBadgeShowcase(summary: summary)
                        Text("developer_tips_badges_footer")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 12)
                }
            }
            .frame(maxWidth: 910)
            .padding(.vertical, 60)
            .frame(maxWidth: .infinity)
        }
    }
    #else
    private var options: some View {
        let summary = store.badgeLedger.summary
        return Form {
            Section {
                offers(summary)
            } header: {
                Text("developer_tips_note")
                    .font(.body)
                    .foregroundStyle(.primary)
                    .textCase(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 8)
            } footer: {
                footnote
            }

            if summary.total.count > 0 {
                Section {
                    DeveloperTipBadgeShowcase(summary: summary)
                } header: {
                    Text("developer_tips_badges_section")
                } footer: {
                    Text("developer_tips_badges_footer")
                }
            }
        }
        .formStyle(.grouped)
    }
    #endif

    private var quotaOverview: BuiltInAIQuotaOverview? {
        intelligence?.builtInQuota.overview
    }

    private var thankYouMessageKey: LocalizedStringKey {
        store.showsTestFlightThankYou(quotaOverview: quotaOverview)
            ? "developer_tips_thanks_testflight"
            : "developer_tips_thanks"
    }

    private var footnote: Text {
        if store.payment == .failed {
            return Text("developer_tips_failed")
        }
        return Text(
            store.showsTestFlightNotice(quotaOverview: quotaOverview)
                ? "developer_tips_terms_testflight"
                : "developer_tips_terms"
        )
    }

    @ViewBuilder private func offers(_ summary: DeveloperTipSummary) -> some View {
        if store.isAvailable {
            ForEach(store.products, id: \.id) { product in
                if let tier = DeveloperTip(rawValue: product.id) {
                    offer(product, tier: tier, stage: summary[tier.badge].stage)
                }
            }
            .disabled(store.payment != .idle && store.payment != .failed)
        } else if store.loading {
            ProgressView().frame(maxWidth: .infinity)
        } else {
            Text("developer_tips_unavailable").foregroundStyle(.secondary)
            Button("retry") { Task { await store.refresh() } }
        }
    }

    private func offer(_ product: Product, tier: DeveloperTip, stage: Int) -> some View {
        Button {
            Task { await store.purchase(product) { try await purchase($0) } }
        } label: {
            HStack {
                DeveloperTipBadgeMedallion(
                    badge: tier.badge,
                    stage: stage,
                    size: 40
                )
                Text(verbatim: product.displayName).foregroundStyle(Color.primary)
                Spacer(minLength: 12)
                if store.payment == .purchasing(tier) {
                    ProgressView().controlSize(.small)
                } else {
                    Text(verbatim: product.displayPrice).monospacedDigit().layoutPriority(1)
                }
            }
            .contentShape(Rectangle())
        }
        #if os(macOS)
        .buttonStyle(.plain)
        #endif
        .accessibilityIdentifier(product.id)
    }
}
