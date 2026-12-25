#if os(macOS)
import SwiftUI
import PrimuseKit

/// 播放时间一变就回调。单独成一个视图，读 currentTime 的依赖只落在它身上，
/// 歌词视图本身不会跟着每次时间跳动整页重算。歌词岛也用它。
struct DesktopLyricsTimeObserver: View {
    @Environment(AudioPlayerService.self) private var player
    let onTimeChange: (TimeInterval) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: player.currentTime) { _, time in onTimeChange(time) }
    }
}

/// 开启点击穿透时在面板顶边短暂浮现的只读提示，防止主窗口隐藏时找不到关闭入口。
struct DesktopLyricsClickThroughNotice: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "cursorarrow")
                .font(.system(size: 11, weight: .semibold))
            Text("desktop_lyrics_click_through_hint")
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(0.48))
        }
        .padding(.top, 6)
        .allowsHitTesting(false)
    }
}

// MARK: - Layout enum

enum DesktopLyricsLayout: String, CaseIterable {
    case single, dual, vertical

    var next: DesktopLyricsLayout {
        switch self {
        case .single: return .dual
        case .dual: return .vertical
        case .vertical: return .single
        }
    }
}

// MARK: - Color hex helper

extension Color {
    /// 接收 #RRGGBB / #RRGGBBAA / RRGGBB 格式,失败返回 nil。
    /// 命名为 fromHexString 避开 SwiftUI 6 自带的 Color(hex:)。
    static func fromHexString(_ hex: String) -> Color? {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6 || s.count == 8, let v = UInt64(s, radix: 16) else { return nil }
        let r, g, b, a: Double
        if s.count == 6 {
            r = Double((v & 0xFF0000) >> 16) / 255
            g = Double((v & 0x00FF00) >> 8) / 255
            b = Double(v & 0x0000FF) / 255
            a = 1
        } else {
            r = Double((v & 0xFF000000) >> 24) / 255
            g = Double((v & 0x00FF0000) >> 16) / 255
            b = Double((v & 0x0000FF00) >> 8) / 255
            a = Double(v & 0x000000FF) / 255
        }
        return Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}

extension DesktopLyricsView {
    static let presetColors: [String] = [
        "#FFFFFF",
        "#FFD60A",
        "#FF453A",
        "#FF9F0A",
        "#30D158",
        "#64D2FF",
        "#0A84FF",
        "#BF5AF2",
        "#FF375F",
    ]

    static func resolveActiveStructuredBackgroundLines(
        in lyrics: [LyricLine],
        currentIndex: Int,
        at time: TimeInterval
    ) -> [LyricLine] {
        let partners = LyricConcurrentVoicePolicy.activeRows(in: lyrics, at: time)?.rows
            .filter { $0 != currentIndex && lyrics.indices.contains($0) }
            .map { lyrics[$0] } ?? []
        return partners + lyrics.flatMap { $0.background ?? [] }.filter {
            LyricVoiceTimelinePolicy.isActive($0, at: time)
        }
    }

    static func lockedHintText(
        shortcutDisplay: String?,
        localizedTemplate: String = String(localized: "desktop_lyrics_locked_hint"),
        localizedLockedTitle: String = String(localized: "desktop_lyrics_locked")
    ) -> String {
        guard let trimmed = shortcutDisplay?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return localizedLockedTitle
        }
        if localizedTemplate.contains("⌘⇧L") {
            return localizedTemplate.replacingOccurrences(of: "⌘⇧L", with: trimmed)
        }
        if localizedTemplate.contains("⇧⌘L") {
            return localizedTemplate.replacingOccurrences(of: "⇧⌘L", with: trimmed)
        }
        return "\(localizedLockedTitle) · \(trimmed)"
    }

    static func presetColorNameKey(for hex: String) -> LocalizedStringKey {
        switch hex.uppercased() {
        case "#FFFFFF": return "theme_color_white"
        case "#FFD60A": return "theme_color_amber"
        case "#FF453A": return "theme_color_red"
        case "#FF9F0A": return "theme_color_orange"
        case "#30D158": return "theme_color_forest"
        case "#64D2FF": return "theme_color_teal"
        case "#0A84FF": return "theme_color_blue"
        case "#BF5AF2": return "theme_color_purple"
        case "#FF375F": return "theme_color_rose"
        default: return "lyrics_color"
        }
    }
}

struct DesktopLyricsColorPalettePopover: View {
    let presetColors: [String]
    @Binding var usesArtworkColor: Bool
    @Binding var colorHex: String
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("lyrics_color").font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(28), spacing: 8), count: 5), spacing: 8) {
                ForEach(presetColors, id: \.self) { hex in
                    let isSelected = !usesArtworkColor && colorHex == hex
                    Button {
                        colorHex = hex
                        usesArtworkColor = false
                        isPresented = false
                    } label: {
                        Circle()
                            .fill(Color.fromHexString(hex) ?? .white)
                            .frame(width: 24, height: 24)
                            .overlay { Circle().stroke(.primary.opacity(0.2), lineWidth: 1) }
                            .overlay {
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(.black)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .pmPointingHand()
                    .accessibilityLabel(Text(DesktopLyricsView.presetColorNameKey(for: hex)))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
        .padding(12)
        .frame(width: 180)
    }
}
#endif
