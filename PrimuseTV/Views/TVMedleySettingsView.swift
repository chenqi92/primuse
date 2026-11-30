#if os(tvOS)
import SwiftUI
import Network
import PrimuseKit

@MainActor
@Observable
final class TVMedleyNetworkState {
    static let shared = TVMedleyNetworkState()
    private let monitor = NWPathMonitor()
    var isMetered = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let metered = path.isExpensive || path.isConstrained
            Task { @MainActor [weak self] in self?.isMetered = metered }
        }
        monitor.start(queue: DispatchQueue(label: "primuse.tv.medley.network"))
    }
}

struct TVMedleySettingsView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage(MedleyDataUsagePolicy.promptDisabledKey) private var promptDisabled = false

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 28) {
                Text("medley_title").tvFont(.pageTitle)
                Text("medley_segment_length").tvFont(.rowTitle)
                TVButtonFlow(spacing: 22, lineSpacing: 22) {
                    ForEach(MedleySegmentPolicy.segmentChoices, id: \.self) { choice in
                        let isSelected = store.medleySegmentChoice == choice
                        TVPillButton(title: choice == MedleySegmentPolicy.automaticSegmentChoice
                                        ? String(localized: "medley_segment_automatic")
                                        : String(format: String(localized: "seconds_value_format"), choice),
                                     systemImage: isSelected ? "checkmark.circle.fill" : "circle") {
                            store.setMedleySegmentChoice(choice)
                        }
                        .accessibilityIdentifier(choice == MedleySegmentPolicy.automaticSegmentChoice
                                                    ? "tv.medley.seconds.auto" : "tv.medley.seconds.\(choice)")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .accessibilityHint(Text("medley_settings_footer"))
                    }
                }
                Toggle("medley_prefers_playback_range", isOn: Binding(
                    get: { store.medleyPrefersPlaybackRange },
                    set: { store.setMedleyPrefersPlaybackRange($0) }
                ))
                .accessibilityIdentifier("tv.medley.prefersPlaybackRange")
                .accessibilityHint(Text("medley_prefers_playback_range_hint"))
                .padding(.top, 24)
                Toggle("medley_data_prompt_toggle", isOn: Binding(get: { !promptDisabled }, set: { promptDisabled = !$0 }))
            }
            .foregroundStyle(TVColor.text)
            .frame(maxWidth: 1400, alignment: .leading)
            .padding(70)
        }
        .onExitCommand { dismiss() }
    }
}

struct TVMedleyButton: View {
    @Environment(TVStore.self) private var store
    // crash-pattern: allow song-id-collection-property 单张专辑/歌单/流派详情页触发串烧的有界 ID
    private let staticSongIDs: [String]?
    private let resolveSongIDs: (() -> [String])?
    private let explicitAvailability: Bool?
    var onStarted: () -> Void = {}
    @State private var pendingIDs: [String]?

    init(songIDs: [String], onStarted: @escaping () -> Void = {}) {
        self.staticSongIDs = songIDs
        self.resolveSongIDs = nil
        self.explicitAvailability = nil
        self.onStarted = onStarted
    }

    init(isAvailable: Bool, resolveSongIDs: @escaping () -> [String], onStarted: @escaping () -> Void = {}) {
        self.staticSongIDs = nil
        self.resolveSongIDs = resolveSongIDs
        self.explicitAvailability = isAvailable
        self.onStarted = onStarted
    }

    private var canStart: Bool {
        if let explicitAvailability { return explicitAvailability }
        return store.canPlayMedley(songIDs: staticSongIDs ?? [])
    }

    var body: some View {
        TVPillButton(title: String(localized: "medley_play_selection"), systemImage: "rectangle.stack.badge.play") {
            pendingIDs = resolveSongIDs?() ?? staticSongIDs ?? []
        }
        .disabled(!canStart)
        .accessibilityIdentifier("tv.medley.start")
        .modifier(TVMedleyConfirmation(pendingIDs: $pendingIDs, onStarted: onStarted))
    }
}

struct TVMedleyConfirmation: ViewModifier {
    @Environment(TVStore.self) private var store
    @Binding var pendingIDs: [String]?
    var onStarted: () -> Void = {}
    @State private var showsConfirmation = false

    func body(content: Content) -> some View {
        content
            .onAppear { _ = TVMedleyNetworkState.shared }
            .onChange(of: pendingIDs) { _, ids in
                guard let ids else { return }
                if store.medleyNeedsDataUsageConfirmation(songIDs: ids) { showsConfirmation = true }
                else { start() }
            }
            .confirmationDialog("medley_data_title", isPresented: $showsConfirmation, titleVisibility: .visible) {
                Button("medley_data_continue") { start() }
                Button("medley_data_dont_ask") {
                    UserDefaults.standard.set(true, forKey: MedleyDataUsagePolicy.promptDisabledKey)
                    start()
                }
                Button("cancel", role: .cancel) { pendingIDs = nil }
            } message: { Text("medley_data_message") }
    }

    private func start() {
        guard let ids = pendingIDs else { return }
        pendingIDs = nil
        if store.playMedley(songIDs: ids) { onStarted() }
    }
}
#endif
