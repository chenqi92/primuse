#if os(tvOS)
import SwiftUI
import PrimuseKit

enum TVTransportStyle: String, CaseIterable {
    case glass, minimal, hifi, classic

    static let storageKey = "primuse.tv.transportStyle.v1"

    var title: String {
        switch self {
        case .glass: String(localized: "material_liquid_glass")
        case .minimal: String(localized: "library_icon_style_simple")
        case .hifi: "Hi-Fi"
        case .classic: String(localized: "material_classic")
        }
    }
}

struct TVTransportMetrics: Equatable {
    let count: Int
    let wide: Bool

    // The normal player shares its 720 pt column with the scrubber.
    var gap: CGFloat { wide ? 16 : (count >= 12 ? 8 : (count == 11 ? 10 : 12)) }
    var inset: CGFloat { wide ? 18 : 12 }
    var shrink: CGFloat { wide ? 0 : max(0, CGFloat(count - 9) * 3) }

    func size(_ base: CGFloat) -> CGFloat { base - shrink }
}

private struct TVTransportContext: EnvironmentKey {
    let style: TVTransportStyle
    let metrics: TVTransportMetrics
    static let defaultValue = TVTransportContext(style: .minimal, metrics: .init(count: 0, wide: true))
}

private extension EnvironmentValues {
    var transport: TVTransportContext {
        get { self[TVTransportContext.self] }
        set { self[TVTransportContext.self] = newValue }
    }
}

struct TVTransportPanel<Keys: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @AppStorage(TVTransportStyle.storageKey) private var selection = TVTransportStyle.glass
    let count: Int
    let immersive: Bool
    var preview: TVTransportStyle?
    private var style: TVTransportStyle { preview ?? selection }
    @ViewBuilder let keys: () -> Keys

    var body: some View {
        let metrics = TVTransportMetrics(count: count, wide: immersive)
        HStack(spacing: metrics.gap) { keys() }
            .environment(\.transport, .init(style: style, metrics: metrics))
            .environment(\.tvHasPhysicalKeys, style == .hifi || style == .classic)
            .padding(.horizontal, style == .minimal ? 0 : metrics.inset)
            .padding(.vertical, 10)
            .background { plate }
            .frame(maxWidth: .infinity, alignment: immersive ? .center : .leading)
            .focusSection()
    }

    @ViewBuilder private var plate: some View {
        switch style {
        case .minimal: EmptyView()
        case .glass:
            if opaque {
                Capsule().fill(TVColor.bgElev)
            } else if #available(tvOS 26.0, *) {
                Color.clear.glassEffect(.regular, in: Capsule())
            } else {
                Capsule().fill(.regularMaterial)
            }
        case .hifi, .classic:
            let shape = RoundedRectangle(cornerRadius: style == .hifi ? 32 : 20, style: .continuous)
            shape.fill(LinearGradient(colors: style == .hifi
                                      ? [Color(white: 0.21), Color(white: 0.09)]
                                      : [Color(white: 0.76), Color(white: 0.58)],
                                      startPoint: .top, endPoint: .bottom))
                .overlay(shape.strokeBorder(.white.opacity(0.32), lineWidth: 1))
                .shadow(color: .black.opacity(0.22), radius: 12, y: 6)
        }
    }
}

struct TVTransportKeyFace: View {
    @Environment(\.transport) private var panel
    let icon: String
    let size: CGFloat
    let primary: Bool
    var active = false
    let immersiveDark: Bool
    let focused: Bool

    var body: some View {
        let side = panel.metrics.size(size)
        let style = panel.style
        let light = style == .classic
        let physical = light || style == .hifi
        let radius = light ? 12 : side / 2
        let key = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let ink = immersiveDark ? Color.white : TVColor.text
        let accent = light ? Color(hex: "#8B3100") : (style == .hifi ? Color.orange : TVColor.brand)
        let foreground = physical ? (light ? Color.black : .white) : ink
        Image(systemName: icon)
            .font(.system(size: side * 0.41, weight: .semibold))
            .foregroundStyle(primary ? (immersiveDark ? .black : TVColor.onBrand) : (active ? accent : foreground))
            .frame(width: side, height: side)
            .background {
                if primary {
                    key.fill(immersiveDark ? .white : TVColor.brand)
                } else if physical {
                    key.fill(LinearGradient(colors: light
                                            ? [Color(white: 0.97), Color(white: 0.72)]
                                            : [Color(white: 0.27), Color(white: 0.14)],
                                            startPoint: .top, endPoint: .bottom))
                } else if style == .minimal || focused {
                    key.fill(immersiveDark ? .white.opacity(0.14) : TVColor.surfaceStrong)
                }
            }
            .overlay {
                if physical {
                    key.strokeBorder(.white.opacity(0.3), lineWidth: 1)
                    if active { Capsule().fill(accent).frame(width: 10, height: 3).offset(y: side * 0.35) }
                }
            }
            .shadow(color: .black.opacity(physical ? 0.38 : 0), radius: 2, y: 2)
            .tvFocusRing(focused, radius: radius,
                         accent: light ? .black : (immersiveDark || physical ? .white : TVColor.focusRing),
                         scale: 1.06, lift: 4)
    }
}

extension EnvironmentValues {
    @Entry var tvHasPhysicalKeys = false
}

struct TVTransportStylePicker: ViewModifier {
    @Binding var showing: Bool

    func body(content: Content) -> some View {
        content.tvFullScreenCover(isPresented: $showing) { TVTransportStyleChooser() }
    }
}

struct TVTransportStyleChooser: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(TVTransportStyle.storageKey) private var current = TVTransportStyle.glass
    @FocusState private var focused: String?

    var body: some View {
        ZStack {
            TVAmbientBackdrop(strength: 0.42)
            VStack(alignment: .leading, spacing: 48) {
                Text("keyboard_shortcuts_playback_section").tvFont(.pageTitle)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 40), count: 2), spacing: 40) {
                    ForEach(TVTransportStyle.allCases, id: \.self) { style in
                        TVFocusButton(radius: 30, scale: 1.025, lift: 4, action: {
                            current = style
                            dismiss()
                        }, focusBinding: $focused, focusID: style.rawValue) { active in
                            VStack(alignment: .leading, spacing: 32) {
                                HStack {
                                    Text(style.title).tvFont(.sectionTitle)
                                    Spacer()
                                    if current == style {
                                        Image(systemName: "checkmark.circle.fill").foregroundStyle(TVColor.brand)
                                    }
                                }
                                preview(style).allowsHitTesting(false).accessibilityHidden(true)
                            }
                            .padding(44)
                            .background(active ? TVColor.surfaceStrong : TVColor.card)
                        }
                        .accessibilityLabel(Text(style.title))
                        .accessibilityAddTraits(current == style ? .isSelected : [])
                        .accessibilityIdentifier("tv.transport.\(style.rawValue)")
                    }
                }
            }
            .foregroundStyle(TVColor.text)
            .padding(.horizontal, 85)
        }
        .task {
            await Task.yield()
            focused = current.rawValue
        }
        .onExitCommand { dismiss() }
    }

    private func preview(_ style: TVTransportStyle) -> some View {
        let icons = ["heart.fill", "shuffle", "backward.fill", "play.fill", "forward.fill", "repeat", "rectangle.stack", "ellipsis"]
        return TVTransportPanel(count: icons.count, immersive: false, preview: style) {
            ForEach(icons, id: \.self) { icon in
                let primary = icon == "play.fill"
                let skip = icon == "backward.fill" || icon == "forward.fill"
                TVTransportKeyFace(icon: icon, size: primary ? 76 : (skip ? 64 : 56), primary: primary,
                                   active: icon == "heart.fill", immersiveDark: false, focused: false)
            }
        }
    }
}
#endif
