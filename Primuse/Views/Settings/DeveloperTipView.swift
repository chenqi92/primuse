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

private extension DeveloperTip {
    var thankYou: LocalizedStringKey {
        switch self {
        case .small: "developer_tips_thanks_small"
        case .medium: "developer_tips_thanks_medium"
        case .large: "developer_tips_thanks_large"
        }
    }

    var symbol: String {
        switch self {
        case .small: "music.note"
        case .medium: "music.note.list"
        case .large: "music.quarternote.3"
        }
    }
}

struct DeveloperTipView: View {
    @Environment(\.purchase) private var purchase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animateThanks = false
    var store: DeveloperTipStore = .shared

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                #if os(tvOS)
                Text("developer_tips").font(.title2.bold())
                #endif
                switch store.payment {
                case .thanked(let tier):
                    feedback(tier.thankYou, icon: "heart.fill")
                case .pending:
                    feedback("developer_tips_pending", icon: "clock")
                case .unverified:
                    feedback("developer_tips_unverified", icon: "questionmark.circle")
                case .idle, .purchasing, .failed:
                    options
                }
            }
            .multilineTextAlignment(.center)
            .padding(.vertical, 28)
            .padding(.horizontal, 24)
            #if os(tvOS)
            .frame(maxWidth: 910)
            #else
            .frame(maxWidth: 480)
            #endif
            .frame(maxWidth: .infinity)
        }
        #if os(iOS)
        .navigationTitle("developer_tips")
        .navigationBarTitleDisplayMode(.inline)
        #elseif os(tvOS)
        .onExitCommand { dismiss() }
        #endif
        .loadDeveloperTips(store: store)
        .onDisappear { store.resetFeedback() }
    }

    private func feedback(_ message: LocalizedStringKey, icon: String) -> some View {
        VStack(spacing: 24) {
            Image(systemName: icon)
                .font(.largeTitle)
                .foregroundStyle(.tint)
                .symbolEffect(.bounce, value: animateThanks)
                .accessibilityHidden(true)
                .onAppear {
                    if case .thanked = store.payment, !reduceMotion { animateThanks = true }
                }
            Text(message).font(.title3.weight(.semibold))
            Button("done") { dismiss() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .padding(.vertical, 36)
    }

    @ViewBuilder private var options: some View {
        if store.loading {
            ProgressView()
        } else if store.isAvailable {
            VStack(spacing: 14) {
                Image(systemName: "heart")
                    .font(.largeTitle.weight(.medium))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("developer_tips_note")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 12) {
                ForEach(store.products, id: \.id) { product in
                    if let tier = DeveloperTip(rawValue: product.id) {
                        offer(product, tier: tier)
                    }
                }
            }
            .disabled(store.payment != .idle && store.payment != .failed)
            if store.payment == .failed {
                Text("developer_tips_failed").foregroundStyle(.secondary)
            }
        } else {
            Text("developer_tips_unavailable").foregroundStyle(.secondary)
            Button("retry") { Task { await store.refresh() } }
        }
    }

    private func offer(_ product: Product, tier: DeveloperTip) -> some View {
        Button {
            Task { await store.purchase(product) { try await purchase($0) } }
        } label: {
            HStack(spacing: 14) {
                Image(systemName: tier.symbol)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                Text(verbatim: product.displayName)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if store.payment == .purchasing(tier) {
                    ProgressView()
                } else {
                    Text(verbatim: product.displayPrice).bold().layoutPriority(1)
                }
            }
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier(product.id)
    }
}
