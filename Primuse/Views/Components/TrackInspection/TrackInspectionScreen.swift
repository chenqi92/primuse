import SwiftUI
import PrimuseKit

struct TrackInspectionRequest: Identifiable {
    let id = UUID()
    let song: Song

    @MainActor static func supports(_ song: Song) -> Bool {
        !song.isStreamDescriptor && !song.isDiscImageTrack && !song.isStandaloneMusicVideo
            && ReplayGainAnalysisService.supports(song)
    }

    func matches(_ current: Song?) -> Bool {
        guard let current else { return false }
        return current.id == song.id && current.sourceID == song.sourceID && current.filePath == song.filePath
            && current.cueStartTime == song.cueStartTime && current.cueEndTime == song.cueEndTime
    }
}

@MainActor @Observable
final class TrackInspectionRun {
    var result: TrackInspection?
    var failure: String?
    var progress: Double?
    var isComputingPrecision = false
    var precisionProgress: Double?
    var transcoded = false
    @ObservationIgnored var resolvedURL: URL?
    @ObservationIgnored var budget: SongScriptWorkBudget?
    @ObservationIgnored var stopped = false
}

extension TrackInspectionRun {
    func stop() {
        stopped = true
        isComputingPrecision = false
        precisionProgress = nil
        budget?.cancel()
        budget = nil
    }

    func analyze(_ song: Song, url: URL, mode: TrackInspection.Mode = .fastOverview) async {
        budget?.cancel()
        let work = SongScriptWorkBudget(dutyCycle: mode == .fastOverview ? 0.65 : 0.25)
        budget = work
        if mode == .fullPrecision {
            isComputingPrecision = true
            precisionProgress = 0
        }
        defer {
            if budget === work {
                budget = nil
                if mode == .fullPrecision {
                    isComputingPrecision = false
                    precisionProgress = nil
                }
            }
        }
        do {
            let value = try await TrackInspectionReader.inspect(
                url: url,
                song: song,
                mode: mode,
                budget: work
            ) { [weak self] value in
                Task { @MainActor in
                    guard let self, self.budget === work else { return }
                    if mode == .fullPrecision {
                        self.precisionProgress = value
                    } else {
                        self.progress = value
                    }
                }
            }
            guard !Task.isCancelled, budget === work else { return }
            result = value
        } catch {
            guard !Task.isCancelled, budget === work else { return }
            if mode == .fullPrecision, result != nil { return }
            switch error {
            case TrackInspection.Failure.incomplete: failure = "inspection_local"
            case TrackInspection.Failure.tooLong: failure = "inspection_length"
            default: failure = "inspection_unavailable"
            }
        }
    }
}

struct TrackInspectionScreen: View {
    let request: TrackInspectionRequest
    @State var run = TrackInspectionRun()
    let close: () -> Void
    @State private var attempt = UUID()
    @Environment(\.scenePhase) private var scenePhase
    #if os(tvOS)
    @Environment(TVStore.self) private var store
    #else
    @Environment(AudioPlayerService.self) private var player
    #endif

    private var isCurrent: Bool {
        #if os(tvOS)
        return store.currentSongID == request.song.id && !store.isLiveRadio && !store.isMusicVideoPlaybackActive
            && !store.currentItemIsSpokenWord && !store.isMedleyActive
        #else
        return request.matches(player.currentSong) && !player.isLiveRadio && !player.currentItemIsSpokenWord
            && !player.isMusicVideoPlaybackActive
        #endif
    }

    private var memoryPressure: Bool { PlaybackResourcePriorityController.shared.isUnderMemoryPressure }

    var body: some View {
        presentation
            .accessibilityIdentifier("trackInspection.panel")
            .task(id: attempt) { await start(attempt) }
            .onChange(of: isCurrent) { _, current in if !current { dismiss() } }
            .onChange(of: memoryPressure) { _, pressured in
                if pressured, run.result == nil {
                    run.stop()
                    run.failure = "status_unavailable"
                }
            }
            #if !os(macOS)
            .onChange(of: scenePhase) { _, phase in if phase == .background { dismiss() } }
            #endif
            .onDisappear { run.stop() }
    }

    private func dismiss() {
        run.stop()
        close()
    }

    private func start(_ token: UUID) async {
        guard isCurrent else { dismiss(); return }
        guard !Task.isCancelled else { return }
        run.stopped = false
        run.failure = nil
        run.progress = nil
        run.transcoded = false
        let song = request.song
        guard TrackInspectionRequest.supports(song) else { run.failure = "inspection_unavailable"; return }
        guard !memoryPressure else { run.failure = "status_unavailable"; return }
        let resolved: URL?
        #if os(tvOS)
        resolved = store.engine.status == .loading ? nil : store.songScriptSource(for: song)?.url
        #else
        if player.activeTranscodePlan.isTranscode {
            resolved = player.completedFullDownloadURL(for: song)
            run.transcoded = true
        } else {
            resolved = await player.songScriptSource(for: song)?.url
            if let resolved, resolved.isFileURL {
                run.transcoded = await Task.detached(priority: .background) {
                    OfflineCompactArtifact.isCompactURL(resolved)
                }.value
            }
        }
        #endif
        guard !Task.isCancelled, !run.stopped, isCurrent, token == attempt, run.failure == nil else { return }
        guard let resolved, resolved.isFileURL else { run.failure = "inspection_local"; return }
        run.resolvedURL = resolved
        await run.analyze(song, url: resolved, mode: .fastOverview)
    }

    @ViewBuilder private var presentation: some View {
        #if os(tvOS)
        ZStack {
            TVModalDimScrim()
            VStack(alignment: .leading, spacing: 32) {
                HStack(spacing: 30) {
                    Text("inspection_title").tvFont(.sectionTitle)
                    Text(verbatim: request.song.title).tvFont(.body).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    TVPillButton(title: String(localized: "close"), systemImage: "xmark", action: dismiss)
                }
                Divider()
                content
            }
            .padding(48)
            .frame(maxWidth: 1560)
            .modifier(TVSpeakerGlass(radius: 42))
        }
        .onExitCommand(perform: dismiss)
        #elseif os(macOS)
        scrollContent
            .frame(minWidth: 430, minHeight: 380)
        #else
        NavigationStack {
            scrollContent
                .navigationTitle("inspection_title")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("done", action: dismiss) } }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .playerPresentationColorScheme()
        #endif
    }

    #if !os(tvOS)
    private var scrollContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(verbatim: request.song.title)
                    .font(.title3.bold()).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                content
            }
            .frame(maxWidth: 760)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }
    #endif

    @ViewBuilder private var content: some View {
        if let result = run.result {
            TrackInspectionDashboard(
                result: result,
                transcoded: run.transcoded,
                isComputingPrecision: run.isComputingPrecision,
                precisionProgress: run.precisionProgress,
                onRequestPrecision: {
                    guard let url = run.resolvedURL, !run.isComputingPrecision else { return }
                    Task { await run.analyze(request.song, url: url, mode: .fullPrecision) }
                }
            )
        } else if let failure = run.failure {
            VStack(spacing: 18) {
                Image(systemName: "waveform.slash").font(.largeTitle).foregroundStyle(.secondary)
                Text(LocalizedStringKey(failure)).multilineTextAlignment(.center)
                Button("retry") { attempt = UUID() }
                    .disabled(memoryPressure)
            }
            .frame(maxWidth: .infinity, minHeight: 220)
        } else {
            VStack(spacing: 16) {
                if let progress = run.progress {
                    ProgressView(value: progress)
                    Text(progress.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
                } else {
                    ProgressView()
                }
                Text("inspection_analyzing").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 220)
        }
    }
}
