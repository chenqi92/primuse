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
    var playbackKeyboardShortcutsEnabled: Bool? = nil
    var searchKeyboardShortcutEnabled: Bool = false
    var onCommand: (TVRemoteTransportCommand) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(TVRemoteShortcutPreferences.multiPressEnabledKey)
    private var multiPressShortcutsEnabled = TVRemoteShortcutPreferences.multiPressEnabledDefault
    @AppStorage(TVRemoteShortcutPreferences.triplePressEnabledKey)
    private var triplePressShortcutEnabled = TVRemoteShortcutPreferences.triplePressEnabledDefault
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

    private var installsTriplePressRecognizer: Bool {
        multiPressShortcutsEnabled && triplePressShortcutEnabled
    }

    private var effectivePlaybackKeyboardShortcutsEnabled: Bool {
        playbackKeyboardShortcutsEnabled ?? shortcutsEnabled
    }

    func body(content: Content) -> some View {
        // 播放键、快进这些不挪焦点的按键也算一次操作（播放时屏幕常亮的计时从这里重算）。
        let reportingCommand: (TVRemoteTransportCommand) -> Void = { [onCommand] command in
            ScreenIdleHoldController.shared.noteUserInteraction()
            onCommand(command)
        }
        return content
            .background {
                TVRemoteTransportBridge(
                    enabled: capturesPresses,
                    triplePressEnabled: installsTriplePressRecognizer,
                    onCommand: reportingCommand
                )
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
            .onPlayPauseCommand {
                if !capturesPresses { reportingCommand(.togglePlayback) }
            }
            .onKeyPress(phases: .down) { press in
                Self.handleHardwareKeyPress(
                    key: press.key,
                    characters: press.characters,
                    modifiers: press.modifiers,
                    isVisible: isVisible,
                    isSceneActive: scenePhase == .active,
                    playbackKeyboardShortcutsEnabled: effectivePlaybackKeyboardShortcutsEnabled,
                    searchKeyboardShortcutEnabled: searchKeyboardShortcutEnabled,
                    report: reportingCommand
                )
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

    static func handleHardwareKeyPress(
        key: KeyEquivalent,
        characters: String,
        modifiers: EventModifiers,
        isVisible: Bool,
        isSceneActive: Bool,
        playbackKeyboardShortcutsEnabled: Bool,
        searchKeyboardShortcutEnabled: Bool,
        hasActiveTextInput: @MainActor () -> Bool = { Self.hasActiveTextInput() },
        report: (TVRemoteTransportCommand) -> Void
    ) -> KeyPress.Result {
        guard isVisible, isSceneActive,
              playbackKeyboardShortcutsEnabled || searchKeyboardShortcutEnabled else {
            return .ignored
        }
        let mappedKey: String
        switch key {
        case .space: mappedKey = " "
        case .rightArrow: mappedKey = "right"
        case .leftArrow: mappedKey = "left"
        default: mappedKey = characters
        }
        guard let command = TVHardwareKeyboardPolicy.matchedCommand(
            key: mappedKey,
            hasCommandModifier: modifiers.contains(.command),
            hasOptionModifier: modifiers.contains(.option),
            hasControlModifier: modifiers.contains(.control),
            hasShiftModifier: modifiers.contains(.shift),
            canControlPlayback: playbackKeyboardShortcutsEnabled,
            handlesSearchShortcut: searchKeyboardShortcutEnabled
        ) else {
            return .ignored
        }
        guard !hasActiveTextInput() else {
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

    static func hasActiveTextInput() -> Bool {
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
    let triplePressEnabled: Bool
    let onCommand: (TVRemoteTransportCommand) -> Void

    func makeCoordinator() -> TVRemoteTransportCoordinator { TVRemoteTransportCoordinator() }

    func makeUIView(context: Context) -> TVRemoteTransportAnchor {
        let view = TVRemoteTransportAnchor()
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ view: TVRemoteTransportAnchor, context: Context) {
        context.coordinator.configure(
            enabled: enabled,
            triplePressEnabled: triplePressEnabled,
            onCommand: onCommand
        )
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
    private(set) var triplePressEnabled = false
    private weak var controller: UIViewController?
    private var onCommand: (TVRemoteTransportCommand) -> Void = { _ in }
    private let registerFailureRequirement: (UIGestureRecognizer, UIGestureRecognizer) -> Void
    private(set) var singlePress: UITapGestureRecognizer!
    private(set) var doublePress: UITapGestureRecognizer!
    private(set) var triplePress: UITapGestureRecognizer!
    private(set) var longPress: UILongPressGestureRecognizer!

    init(
        registerFailureRequirement: @escaping (UIGestureRecognizer, UIGestureRecognizer) -> Void = {
            $0.require(toFail: $1)
        }
    ) {
        self.registerFailureRequirement = registerFailureRequirement
        super.init()
        rebuildRecognizers()
    }

    private var allRecognizers: [UIGestureRecognizer] {
        [singlePress, doublePress, triplePress, longPress].compactMap { $0 }
    }

    private func recognizer(for kind: TVRemotePlayPauseGestureKind) -> UIGestureRecognizer {
        switch kind {
        case .singlePress: singlePress
        case .doublePress: doublePress
        case .triplePress: triplePress
        case .longPress: longPress
        }
    }

    private func gestureKind(for gesture: UIGestureRecognizer) -> TVRemotePlayPauseGestureKind? {
        if gesture === singlePress { return .singlePress }
        if gesture === doublePress { return .doublePress }
        if gesture === triplePress { return .triplePress }
        if gesture === longPress { return .longPress }
        return nil
    }

    private var activeRecognizers: [UIGestureRecognizer] {
        TVRemotePlayPauseArbitrationPolicy
            .activeGestures(triplePressEnabled: triplePressEnabled)
            .map(recognizer(for:))
    }

    private func rebuildRecognizers() {
        let attachedController = controller
        detach()

        let single = UITapGestureRecognizer(target: self, action: #selector(singlePressed))
        let double = UITapGestureRecognizer(target: self, action: #selector(doublePressed))
        double.numberOfTapsRequired = 2
        let triple = UITapGestureRecognizer(target: self, action: #selector(triplePressed))
        triple.numberOfTapsRequired = 3
        let long = UILongPressGestureRecognizer(target: self, action: #selector(longPressed))
        long.minimumPressDuration = 0.7

        for gesture in [single, double, triple, long] as [UIGestureRecognizer] {
            gesture.allowedPressTypes = [NSNumber(value: UIPress.PressType.playPause.rawValue)]
            gesture.allowedTouchTypes = []
            gesture.delaysTouchesBegan = true
            gesture.cancelsTouchesInView = true
            gesture.delegate = self
            gesture.isEnabled = false
        }

        singlePress = single
        doublePress = double
        triplePress = triple
        longPress = long

        let active = activeRecognizers
        for gesture in active {
            for other in active where gesture !== other {
                if gestureRecognizer(gesture, shouldRequireFailureOf: other) {
                    registerFailureRequirement(gesture, other)
                }
            }
        }

        if let attachedController {
            attach(to: attachedController)
        }
    }

    func configure(
        enabled: Bool,
        triplePressEnabled: Bool = false,
        onCommand: @escaping (TVRemoteTransportCommand) -> Void
    ) {
        self.onCommand = onCommand
        self.enabled = enabled
        let tripleChanged = self.triplePressEnabled != triplePressEnabled
        self.triplePressEnabled = triplePressEnabled
        if tripleChanged {
            rebuildRecognizers()
        } else {
            for gesture in activeRecognizers { gesture.isEnabled = enabled && controller != nil }
            if !triplePressEnabled { triplePress.isEnabled = false }
        }
    }

    func attach(to controller: UIViewController) {
        guard self.controller !== controller else { return }
        detach()
        self.controller = controller
        for gesture in activeRecognizers {
            controller.view.addGestureRecognizer(gesture)
            gesture.isEnabled = enabled
        }
    }

    func detach() {
        for gesture in allRecognizers {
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
        guard canHandleCommand, press.type == .playPause else { return false }
        if gestureRecognizer === triplePress && !triplePressEnabled { return false }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let gesture = gestureKind(for: gestureRecognizer),
              let other = gestureKind(for: otherGestureRecognizer) else {
            return false
        }
        return TVRemotePlayPauseArbitrationPolicy.shouldRequireFailure(
            of: other,
            for: gesture,
            triplePressEnabled: triplePressEnabled
        )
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
    @AppStorage(TVRemoteShortcutPreferences.triplePressEnabledKey)
    private var triplePressShortcutEnabled = TVRemoteShortcutPreferences.triplePressEnabledDefault

    var body: some View {
        let scale = TVSettingsLayout.remoteScale
        let transportShortcutsKey = TVRemoteShortcutPreferences.transportShortcutsLocalizationKey(
            multiPressEnabled: multiPressShortcutsEnabled,
            triplePressEnabled: triplePressShortcutEnabled
        )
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

extension PlaybackGlyph.Action {
    /// 播放键的读屏文字,和图标取自同一个动作。
    var tvLabel: String {
        switch self {
        case .play: PMString("ext.control.play")
        case .pause: PMString("ext.control.pause")
        case .stop: PMString("ext.tv.radio.stop")
        }
    }
}

extension TVStore {
    /// 播放键点下去会发生的事,界面上的播放键都从它取图标和名字。
    /// `togglePlayPause` 在加载时也是停下,所以加载中不画三角。
    var playPauseAction: PlaybackGlyph.Action {
        PlaybackGlyph.Action(isPlaying: isPlaying || isLoading, isLive: isLiveRadio)
    }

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
