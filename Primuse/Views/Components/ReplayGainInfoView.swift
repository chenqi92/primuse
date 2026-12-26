import SwiftUI
import Observation
import PrimuseKit

@MainActor @Observable
final class ReplayGainAnalysisPresentation {
    private var songKey: String?
    private var status: PrimuseKit.ReplayGainAnalysisStatus = .unavailable

    init() {}
}

extension ReplayGainAnalysisPresentation {
    struct Identity: Equatable {
        let songKey: String?
        let needsAnalysis: Bool
        let isSceneActive: Bool
    }

    static func identity(song: Song?, info: ReplayGainPlaybackInfo, isSceneActive: Bool) -> Identity {
        Identity(
            songKey: song.map { ReplayGainAnalysisCache.key(for: $0) },
            needsAnalysis: info.showsBadge && !info.isActive,
            isSceneActive: isSceneActive
        )
    }

    func state(song: Song?, info: ReplayGainPlaybackInfo) -> ReplayGainDisplayState {
        let key = song.map { ReplayGainAnalysisCache.key(for: $0) }
        return info.displayState(analysis: songKey == key ? status : .unavailable)
    }

    /// 监听单曲分析状态：按服务的状态变更事件唤醒，不再按 1 秒定时轮询；不支持分析或进入后台即停止。
    func observe(
        song: Song?,
        info: ReplayGainPlaybackInfo,
        isSceneActive: Bool,
        statusProvider: @Sendable (Song) async -> (status: PrimuseKit.ReplayGainAnalysisStatus, revision: UInt64) = {
            await ReplayGainAnalysisService.shared.statusSnapshot(for: $0)
        },
        waitForChange: @Sendable (UInt64) async -> UInt64 = {
            await ReplayGainAnalysisService.shared.waitForStateChange(after: $0)
        },
        supportsAnalysis: @MainActor (Song) -> Bool = { ReplayGainAnalysisService.supports($0) }
    ) async {
        guard !Task.isCancelled else { return }
        songKey = song.map { ReplayGainAnalysisCache.key(for: $0) }
        status = .unavailable
        guard isSceneActive, info.showsBadge, !info.isActive, let song else { return }
        let supported = supportsAnalysis(song)
        while await AppBackgroundFlag.flag.waitUntilCleared() {
            let snapshot = await statusProvider(song)
            guard !Task.isCancelled else { return }
            if status != snapshot.status { status = snapshot.status }
            if snapshot.status == .cached { return }
            if snapshot.status == .unavailable && !supported { return }
            let nextRevision = await waitForChange(snapshot.revision)
            guard !Task.isCancelled, nextRevision != snapshot.revision else { return }
        }
    }
}

struct ReplayGainBadge: View {
    let info: ReplayGainPlaybackInfo
    let song: Song?
    let tint: Color
    @Environment(\.isRenderingSceneActive) private var isRenderingSceneActive
    @State private var analysis = ReplayGainAnalysisPresentation()

    var body: some View {
        let state = analysis.state(song: song, info: info)
        let shape = RoundedRectangle(cornerRadius: 4.5, style: .continuous)
        HStack(spacing: 4) {
            if state.isLoading {
                ProgressView().controlSize(.mini).tint(tint)
                    .frame(width: indicatorSize, height: indicatorSize)
            } else {
                Image(systemName: state.symbol).imageScale(.small)
                    .frame(width: indicatorSize, height: indicatorSize)
            }
            Text(verbatim: "RG").fontWeight(.semibold)
        }
        .font(.caption2.monospacedDigit())
        .lineLimit(1)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .foregroundStyle(tint)
        .background(tint.opacity(0.08), in: shape)
        .overlay { shape.strokeBorder(tint.opacity(0.5), lineWidth: 0.75) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("replay_gain"))
        .accessibilityValue(Text(LocalizedStringKey(state.localizationKey)))
        .task(id: ReplayGainAnalysisPresentation.identity(song: song, info: info, isSceneActive: isRenderingSceneActive)) {
            await analysis.observe(song: song, info: info, isSceneActive: isRenderingSceneActive)
        }
    }

    private var indicatorSize: CGFloat {
        #if os(tvOS)
        18
        #else
        12
        #endif
    }
}

/// The ReplayGain part of an audio-details card, with its leading divider.
/// Both sit in the parent stack, so its spacing applies; nothing is shown
/// while the setting is off.
struct ReplayGainDetailsSection: View {
    let info: ReplayGainPlaybackInfo
    let song: Song?
    var dividerPadding: CGFloat = 0

    var body: some View {
        if info.showsDetails {
            Divider().padding(.vertical, dividerPadding)
            ReplayGainInfoView(info: info, song: song)
        }
    }
}

struct ReplayGainInfoView: View {
    let info: ReplayGainPlaybackInfo
    let song: Song?

    @Environment(\.isRenderingSceneActive) private var isRenderingSceneActive
    @State private var analysis = ReplayGainAnalysisPresentation()

    var body: some View {
        let state = analysis.state(song: song, info: info)
        VStack(alignment: .leading, spacing: 10) {
            Label("replay_gain", systemImage: "waveform")
                .font(.headline)
            Text(LocalizedStringKey(state.localizationKey))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("replayGain.status")
            if info.isActive, let snapshot = info.snapshot {
                row("rg_mode", value: String(localized: String.LocalizationValue(snapshot.mode.localizationKey)))
                row("rg_info_source", value: String(localized: snapshot.origin == .tags ? "rg_info_tags" : "rg_info_cache"))
                if let gain = info.appliedGainDB {
                    row("rg_info_gain", value: String(format: "%+.1f dB", gain))
                }
                row("rg_preamp", value: String(format: "%+.1f dB", info.preampDB))
                if info.isPeakLimited {
                    Text("rg_info_peak_limited").foregroundStyle(.secondary)
                }
            } else if state.isLoading {
                Text("rg_analysis_pending_detail").foregroundStyle(.secondary)
            } else if state == .cached {
                Text("rg_analysis_cached_detail").foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: ReplayGainAnalysisPresentation.identity(song: song, info: info, isSceneActive: isRenderingSceneActive)) {
            await analysis.observe(song: song, info: info, isSceneActive: isRenderingSceneActive)
        }
    }

    private func row(_ key: LocalizedStringKey, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(key).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(verbatim: value).monospacedDigit().multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }
}
