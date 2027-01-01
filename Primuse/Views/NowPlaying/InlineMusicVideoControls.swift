#if os(iOS)
import SwiftUI

struct InlineMusicVideoVisibility {
    private(set) var isShown = true
    private var generation = 0

    func countdown(pinned: Bool) -> Int? {
        isShown && !pinned ? generation : nil
    }

    mutating func reveal() {
        generation &+= 1
        isShown = true
    }

    mutating func toggle() {
        if isShown { isShown = false } else { reveal() }
    }

    mutating func expire(_ ticket: Int, pinned: Bool) {
        guard countdown(pinned: pinned) == ticket else { return }
        isShown = false
    }
}

struct InlineMusicVideoControls: ViewModifier {
    let songID: String?
    let autoHides: Bool
    let enterFullScreen: () -> Void

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var hovered = false
    @State private var visibility = InlineMusicVideoVisibility()

    private var pinned: Bool {
        !autoHides || voiceOver || switchControl || focused || hovered
    }

    func body(content: Content) -> some View {
        let visible = pinned || visibility.isShown
        let ticket = visibility.countdown(pinned: pinned)
        Group {
            if autoHides {
                content
                    .contentShape(Rectangle())
                    .onTapGesture { if !pinned { visibility.toggle() } }
            } else {
                content
            }
        }
        .overlay(alignment: .topTrailing) {
            Button(action: enterFullScreen) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(.black.opacity(0.44), in: Circle())
                    .overlay { Circle().strokeBorder(.white.opacity(0.18), lineWidth: 0.5) }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focused)
            .padding(5)
            .accessibilityLabel(Text("music_video_full_screen"))
            .accessibilityIdentifier("musicVideo.fullScreen")
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: visible)
        }
        .onHover { hovered = $0 }
        .onDisappear { hovered = false }
        .onChange(of: songID, initial: true) { visibility.reveal() }
        .task(id: ticket) {
            guard let ticket else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled else { return }
            visibility.expire(ticket, pinned: pinned)
        }
    }
}
#endif
