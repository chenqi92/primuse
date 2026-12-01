import PrimuseKit
import SwiftUI
import UIKit

enum TVRemoteTransportCommand: Equatable {
    case togglePlayback
    case nextTrack
    case previousTrack
    case seek
    case seekForward
    case seekBackward
    case focusSearch
}

struct TVRemoteTransportModifier: ViewModifier {
    var shortcutsEnabled: Bool
    var keyboardShortcutsEnabled: Bool? = nil
    var handlesSearchShortcut: Bool = false
    var onCommand: (TVRemoteTransportCommand) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(TVRemoteShortcutPreferences.multiPressEnabledKey)
    private var multiPressShortcutsEnabled = TVRemoteShortcutPreferences.multiPressEnabledDefault
    @State private var isVisible = false
    @State private var assistiveNavigation = UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning

    private var capturesPresses: Bool {
        TVRemoteShortcutPreferences.shouldCaptureMultiPress(
            shortcutsEnabled: shortcutsEnabled,
            multiPressPreferenceEnabled: multiPressShortcutsEnabled,
            isVisible: isVisible,
            isSceneActive: scenePhase == .active,
            assistiveNavigationActive: assistiveNavigation
        )
    }

    func body(content: Content) -> some View {
        // 播放键、快进这些不挪焦点的按键也算一次操作（播放时屏幕常亮的计时从这里重算）。
        let reportingCommand: (TVRemoteTransportCommand) -> Void = { [onCommand] command in
            ScreenIdleHoldController.shared.noteUserInteraction()
            onCommand(command)
        }
        return content
            .background {
                TVRemoteTransportBridge(enabled: capturesPresses, onCommand: reportingCommand)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
            .onPlayPauseCommand {
                // The UIKit recognizers arbitrate single/double/triple/long presses.
                // Keep the native zero-delay single-press route when multi-press shortcuts are disabled
                // or temporarily unavailable.
                if !capturesPresses { reportingCommand(.togglePlayback) }
            }
            .onKeyPress(phases: .down) { press in
                handleHardwareKeyPress(press, report: reportingCommand)
            }
            .onAppear { isVisible = true }
            .onDisappear { isVisible = false }
            .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.voiceOverStatusDidChangeNotification)) { _ in
                refreshAssistiveNavigation()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.switchControlStatusDidChangeNotification)) { _ in
                refreshAssistiveNavigation()
            }
    }

    private func handleHardwareKeyPress(
        _ press: KeyPress,
        report: (TVRemoteTransportCommand) -> Void
    ) -> KeyPress.Result {
        guard isVisible, scenePhase == .active, (keyboardShortcutsEnabled ?? shortcutsEnabled) else { return .ignored }
        let key: String
        switch press.key {
        case .space: key = " "
        case .rightArrow: key = "right"
        case .leftArrow: key = "left"
        default: key = press.characters
        }
        guard let command = TVHardwareKeyboardPolicy.command(
            key: key,
            hasCommandModifier: press.modifiers.contains(.command),
            hasOptionModifier: press.modifiers.contains(.option),
            hasControlModifier: press.modifiers.contains(.control),
            hasShiftModifier: press.modifiers.contains(.shift),
            isEditingText: Self.hasActiveTextInput()
        ) else {
            return .ignored
        }
        if command == .focusSearch && !handlesSearchShortcut {
            return .ignored
        }
        switch command {
        case .togglePlayback: report(.togglePlayback)
        case .nextTrack: report(.nextTrack)
        case .previousTrack: report(.previousTrack)
        case .seekForward: report(.seekForward)
        case .seekBackward: report(.seekBackward)
        case .focusSearch: report(.focusSearch)
        }
        return .handled
    }

    private static func hasActiveTextInput() -> Bool {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        for window in windows where window.isKeyWindow {
            if let responder = findFirstResponder(in: window), responder is UITextInput {
                return true
            }
        }
        return false
    }

    private static func findFirstResponder(in view: UIView) -> UIResponder? {
        if view.isFirstResponder { return view }
        for subview in view.subviews {
            if let responder = findFirstResponder(in: subview) {
                return responder
            }
        }
        return nil
    }

    private func refreshAssistiveNavigation() {
        assistiveNavigation = UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
    }
}

private struct TVRemoteTransportBridge: UIViewRepresentable {
    let enabled: Bool
    let onCommand: (TVRemoteTransportCommand) -> Void

    func makeCoordinator() -> TVRemoteTransportCoordinator { TVRemoteTransportCoordinator() }

    func makeUIView(context: Context) -> TVRemoteTransportAnchor {
        let view = TVRemoteTransportAnchor()
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ view: TVRemoteTransportAnchor, context: Context) {
        context.coordinator.configure(enabled: enabled, onCommand: onCommand)
        view.attachToHostingView()
    }

    static func dismantleUIView(_ view: TVRemoteTransportAnchor, coordinator: TVRemoteTransportCoordinator) {
        coordinator.detach()
    }
}

private final class TVRemoteTransportAnchor: UIView {
    weak var coordinator: TVRemoteTransportCoordinator?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        attachToHostingView()
    }

    func attachToHostingView() {
        guard window != nil else { coordinator?.detach(); return }
        var responder: UIResponder? = next
        while let current = responder {
            if let controller = current as? UIViewController {
                // The hosting view contains the focused controls. An invisible
                // background view does not receive their remote presses.
                coordinator?.attach(to: controller)
                return
            }
            responder = current.next
        }
    }
}

@MainActor
final class TVRemoteTransportCoordinator: NSObject, UIGestureRecognizerDelegate {
    private(set) var enabled = false
    private weak var controller: UIViewController?
    private var onCommand: (TVRemoteTransportCommand) -> Void = { _ in }
    private(set) lazy var singlePress = UITapGestureRecognizer(target: self, action: #selector(singlePressed))
    private(set) lazy var doublePress = UITapGestureRecognizer(target: self, action: #selector(doublePressed))
    private(set) lazy var triplePress = UITapGestureRecognizer(target: self, action: #selector(triplePressed))
    private(set) lazy var longPress = UILongPressGestureRecognizer(target: self, action: #selector(longPressed))

    override init() {
        super.init()
        doublePress.numberOfTapsRequired = 2
        triplePress.numberOfTapsRequired = 3
        longPress.minimumPressDuration = 0.7
        for gesture in recognizers {
            gesture.allowedPressTypes = [NSNumber(value: UIPress.PressType.playPause.rawValue)]
            gesture.allowedTouchTypes = []
            gesture.delaysTouchesBegan = true
            gesture.cancelsTouchesInView = true
            gesture.delegate = self
            gesture.isEnabled = false
        }
        singlePress.require(toFail: doublePress)
        singlePress.require(toFail: triplePress)
        singlePress.require(toFail: longPress)
        doublePress.require(toFail: triplePress)
        doublePress.require(toFail: longPress)
        triplePress.require(toFail: longPress)
    }

    private var recognizers: [UIGestureRecognizer] { [singlePress, doublePress, triplePress, longPress] }

    func configure(enabled: Bool, onCommand: @escaping (TVRemoteTransportCommand) -> Void) {
        self.onCommand = onCommand
        self.enabled = enabled
        for gesture in recognizers { gesture.isEnabled = enabled && controller != nil }
    }

    func attach(to controller: UIViewController) {
        guard self.controller !== controller else { return }
        detach()
        self.controller = controller
        for gesture in recognizers {
            controller.view.addGestureRecognizer(gesture)
            gesture.isEnabled = enabled
        }
    }

    func detach() {
        for gesture in recognizers {
            gesture.isEnabled = false
            gesture.view?.removeGestureRecognizer(gesture)
        }
        controller = nil
    }

    private var canHandleCommand: Bool {
        guard enabled, let controller,
              controller.isViewLoaded, controller.view.window != nil,
              !controller.isBeingDismissed, controller.presentedViewController == nil,
              !UIAccessibility.isVoiceOverRunning, !UIAccessibility.isSwitchControlRunning else { return false }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive press: UIPress) -> Bool {
        canHandleCommand && press.type == .playPause
    }

    func perform(_ command: TVRemoteTransportCommand) {
        guard canHandleCommand else { return }
        onCommand(command)
    }

    @objc private func singlePressed(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        perform(.togglePlayback)
    }

    @objc private func doublePressed(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        perform(.nextTrack)
    }

    @objc private func triplePressed(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        perform(.previousTrack)
    }

    @objc private func longPressed(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        perform(.seek)
    }
}

struct TVSettingsRemoteTips: View {
    @AppStorage(TVRemoteShortcutPreferences.multiPressEnabledKey)
    private var multiPressShortcutsEnabled = TVRemoteShortcutPreferences.multiPressEnabledDefault

    var body: some View {
        let scale = TVSettingsLayout.remoteScale
        let transportShortcutsKey = multiPressShortcutsEnabled
            ? "ext.tv.remote.transportShortcuts"
            : "ext.tv.remote.transportShortcuts.instant"
        VStack(alignment: .leading, spacing: 14) {
            Text(PMString("ext.tv.settings.remoteTips"))
                .tvFont(.rowTitle, weight: .bold)
                .foregroundStyle(TVColor.text)
            HStack(alignment: .top, spacing: 18) {
                // 缩小后只占左边一窄条,提示文字排在旁边。
                TVSiriRemote()
                    .scaleEffect(scale, anchor: .topLeading)
                    .frame(
                        width: TVSiriRemote.size.width * scale,
                        height: TVSiriRemote.size.height * scale,
                        alignment: .topLeading
                    )
                VStack(alignment: .leading, spacing: 12) {
                    TVRemoteHint(PMString("ext.tv.settings.tip.touch.title"), PMString("ext.tv.settings.tip.touch.body"))
                    TVRemoteHint(PMString("ext.tv.remote.transportButton"), PMString(transportShortcutsKey))
                    TVRemoteHint(PMString("ext.tv.settings.tip.menu.title"), PMString("ext.tv.settings.tip.menu.body"))
                    TVRemoteHint(PMString("ext.tv.settings.tip.search.title"), PMString("ext.tv.settings.tip.search.body"))
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tvPanel(radius: 20)
    }
}

extension TVStore {
    @discardableResult
    func performCommonTransportCommand(_ command: TVRemoteTransportCommand) -> Bool {
        switch command {
        case .togglePlayback:
            togglePlayPause()
            return true
        case .nextTrack:
            transportForward()
            return true
        case .previousTrack:
            transportBackward()
            return true
        case .seekForward:
            seekFromKeyboardShortcut(by: TVHardwareKeyboardPolicy.seekStepSeconds)
            return true
        case .seekBackward:
            seekFromKeyboardShortcut(by: -TVHardwareKeyboardPolicy.seekStepSeconds)
            return true
        case .seek, .focusSearch:
            return false
        }
    }

    func seekFromKeyboardShortcut(by delta: TimeInterval) {
        guard !isLiveRadio,
              duration > 0,
              let target = TVHardwareKeyboardPolicy.seekTarget(
                  currentTime: currentTime,
                  duration: duration,
                  delta: delta
              ) else { return }
        seek(toFraction: target / duration)
    }
}
