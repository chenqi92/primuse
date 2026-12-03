import PrimuseKit
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import XCTest
@testable import PrimuseTV

private final class TestPress: UIPress {
    private let pressType: UIPress.PressType
    private var currentPhase: UIPress.Phase
    private var currentTimestamp: TimeInterval
    private weak var targetWindow: UIWindow?
    private weak var targetResponder: UIResponder?
    private var attachedRecognizers: [UIGestureRecognizer]

    init(
        type: UIPress.PressType,
        phase: UIPress.Phase,
        timestamp: TimeInterval,
        window: UIWindow?,
        responder: UIResponder?,
        gestureRecognizers: [UIGestureRecognizer]
    ) {
        self.pressType = type
        self.currentPhase = phase
        self.currentTimestamp = timestamp
        self.targetWindow = window
        self.targetResponder = responder
        self.attachedRecognizers = gestureRecognizers
        super.init()
    }

    override var type: UIPress.PressType { pressType }
    override var phase: UIPress.Phase { currentPhase }
    override var timestamp: TimeInterval { currentTimestamp }
    override var force: CGFloat { currentPhase == .ended || currentPhase == .cancelled ? 0 : 1 }
    override var window: UIWindow? { targetWindow }
    override var responder: UIResponder? { targetResponder }
    override var gestureRecognizers: [UIGestureRecognizer]? { attachedRecognizers }

    func advance(to phase: UIPress.Phase, timestamp: TimeInterval) {
        currentPhase = phase
        currentTimestamp = timestamp
    }
}

private final class TestPressesEvent: UIPressesEvent {
    private let pressesSet: Set<UIPress>
    private let eventTimestamp: TimeInterval

    init(presses: Set<UIPress>, timestamp: TimeInterval) {
        self.pressesSet = presses
        self.eventTimestamp = timestamp
        super.init()
    }

    override var type: UIEvent.EventType { .presses }
    override var timestamp: TimeInterval { eventTimestamp }
    override var allPresses: Set<UIPress> { pressesSet }

    override func presses(for gesture: UIGestureRecognizer) -> Set<UIPress> {
        pressesSet.filter { press in
            press.gestureRecognizers?.contains(where: { $0 === gesture }) ?? false
        }
    }
}

private struct FailureEdge: Equatable {
    let dependent: ObjectIdentifier
    let requiredToFail: ObjectIdentifier

    init(_ dependent: UIGestureRecognizer, requiresFailureOf other: UIGestureRecognizer) {
        self.dependent = ObjectIdentifier(dependent)
        self.requiredToFail = ObjectIdentifier(other)
    }
}

private enum SyntheticRemoteInput {
    case tap
    case tapGapTimeout
    case hold(duration: TimeInterval)
}

@MainActor
final class TVRemoteAndKeyboardShortcutTests: XCTestCase {
    private func makeHostedController() throws -> (UIWindow, UIViewController, () -> Void) {
        let controller = UIViewController()
        controller.loadViewIfNeeded()
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let cleanup = {
            window.isHidden = true
            previousWindow?.makeKeyAndVisible()
        }
        return (window, controller, cleanup)
    }

    private func deliverTap(
        to gesture: UITapGestureRecognizer,
        in window: UIWindow,
        controller: UIViewController,
        timestamp: TimeInterval
    ) {
        let press = TestPress(
            type: .playPause,
            phase: .began,
            timestamp: timestamp,
            window: window,
            responder: controller.view,
            gestureRecognizers: [gesture]
        )
        let began = TestPressesEvent(presses: [press], timestamp: timestamp)
        gesture.pressesBegan([press], with: began)
        press.advance(to: .ended, timestamp: timestamp + 0.02)
        let ended = TestPressesEvent(presses: [press], timestamp: timestamp + 0.02)
        gesture.pressesEnded([press], with: ended)
    }

    private func flushRunLoop() async {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(25))
    }

    /// Evaluates a press sequence strictly against the coordinator's live attached recognizers,
    /// delegate gates (`shouldReceive`, `shouldRequireFailureOf`), and UIKit `require(toFail:)`
    /// edges, then delivers the winning tap/hold sequence to that actual UIKit recognizer so the
    /// coordinator's own action handler emits the resulting command.
    private func arbitrate(
        _ inputs: [SyntheticRemoteInput],
        on coordinator: TVRemoteTransportCoordinator,
        edges: [FailureEdge],
        in window: UIWindow,
        controller: UIViewController
    ) async -> (deferredSteps: Int, resolvedCount: Int) {
        let attached = controller.view.gestureRecognizers ?? []
        let probe = TestPress(
            type: .playPause,
            phase: .began,
            timestamp: ProcessInfo.processInfo.systemUptime,
            window: window,
            responder: controller.view,
            gestureRecognizers: attached
        )
        let eligible = attached.filter {
            $0.isEnabled && coordinator.gestureRecognizer($0, shouldReceive: probe)
        }
        let tapRecognizers = eligible.compactMap { $0 as? UITapGestureRecognizer }
        let longRecognizer = eligible.compactMap { $0 as? UILongPressGestureRecognizer }.first

        func requiresFailure(of other: UIGestureRecognizer, for gesture: UIGestureRecognizer) -> Bool {
            let edge = FailureEdge(gesture, requiresFailureOf: other)
            let wired = edges.contains(edge)
            let delegateAgrees = coordinator.gestureRecognizer(gesture, shouldRequireFailureOf: other)
            XCTAssertEqual(wired, delegateAgrees, "Static require(toFail:) must match shouldRequireFailureOf")
            return wired
        }

        var tapCount = 0
        var deferredSteps = 0
        var resolvedCount = 0

        func fireTapRecognizer(_ recognizer: UITapGestureRecognizer) async {
            let base = ProcessInfo.processInfo.systemUptime
            for index in 0..<recognizer.numberOfTapsRequired {
                deliverTap(
                    to: recognizer,
                    in: window,
                    controller: controller,
                    timestamp: base + Double(index) * 0.04
                )
            }
            await flushRunLoop()
            resolvedCount += 1
        }

        func fireLongRecognizer(_ recognizer: UILongPressGestureRecognizer, duration: TimeInterval) async {
            let base = ProcessInfo.processInfo.systemUptime
            let press = TestPress(
                type: .playPause,
                phase: .began,
                timestamp: base,
                window: window,
                responder: controller.view,
                gestureRecognizers: [recognizer]
            )
            recognizer.pressesBegan([press], with: TestPressesEvent(presses: [press], timestamp: base))
            try? await Task.sleep(for: .milliseconds(Int((duration + 0.08) * 1000)))
            press.advance(to: .ended, timestamp: base + duration + 0.08)
            recognizer.pressesEnded([press], with: TestPressesEvent(presses: [press], timestamp: base + duration + 0.08))
            await flushRunLoop()
            resolvedCount += 1
        }

        for input in inputs {
            switch input {
            case .tap:
                guard !tapRecognizers.isEmpty else { continue }
                tapCount += 1
                if let matched = tapRecognizers.first(where: { $0.numberOfTapsRequired == tapCount }) {
                    let blockedByHigherTap = tapRecognizers.contains { other in
                        other.numberOfTapsRequired > tapCount && requiresFailure(of: other, for: matched)
                    }
                    if blockedByHigherTap {
                        deferredSteps += 1
                    } else {
                        await fireTapRecognizer(matched)
                        tapCount = 0
                    }
                }
            case .tapGapTimeout:
                if tapCount > 0,
                   let matched = tapRecognizers.first(where: { $0.numberOfTapsRequired == tapCount }) {
                    await fireTapRecognizer(matched)
                }
                tapCount = 0
            case .hold(let duration):
                tapCount = 0
                if let longRecognizer, duration >= longRecognizer.minimumPressDuration {
                    for tap in tapRecognizers {
                        XCTAssertTrue(requiresFailure(of: longRecognizer, for: tap))
                    }
                    await fireLongRecognizer(longRecognizer, duration: duration)
                }
            }
        }
        return (deferredSteps, resolvedCount)
    }

    func testDefaultConfigurationOmitsTriplePressAndFailureDependency() throws {
        let (window, controller, cleanup) = try makeHostedController()
        defer { cleanup() }

        var recordedEdges: [FailureEdge] = []
        let coordinator = TVRemoteTransportCoordinator { dependent, required in
            dependent.require(toFail: required)
            recordedEdges.append(FailureEdge(dependent, requiresFailureOf: required))
        }
        coordinator.configure(enabled: true) { _ in }
        coordinator.attach(to: controller)
        defer { coordinator.detach() }

        let attached = try XCTUnwrap(controller.view.gestureRecognizers)
        XCTAssertEqual(attached.count, 3)
        XCTAssertTrue(attached.contains { $0 === coordinator.singlePress })
        XCTAssertTrue(attached.contains { $0 === coordinator.doublePress })
        XCTAssertTrue(attached.contains { $0 === coordinator.longPress })
        XCTAssertFalse(attached.contains { $0 === coordinator.triplePress })
        XCTAssertNil(coordinator.triplePress.view)
        XCTAssertFalse(coordinator.triplePress.isEnabled)

        XCTAssertEqual(recordedEdges.count, 3)
        XCTAssertTrue(recordedEdges.contains(FailureEdge(coordinator.singlePress, requiresFailureOf: coordinator.doublePress)))
        XCTAssertTrue(recordedEdges.contains(FailureEdge(coordinator.singlePress, requiresFailureOf: coordinator.longPress)))
        XCTAssertTrue(recordedEdges.contains(FailureEdge(coordinator.doublePress, requiresFailureOf: coordinator.longPress)))
        XCTAssertFalse(recordedEdges.contains(FailureEdge(coordinator.doublePress, requiresFailureOf: coordinator.triplePress)))
        XCTAssertFalse(recordedEdges.contains(FailureEdge(coordinator.singlePress, requiresFailureOf: coordinator.triplePress)))

        XCTAssertTrue(coordinator.gestureRecognizer(coordinator.singlePress, shouldRequireFailureOf: coordinator.doublePress))
        XCTAssertTrue(coordinator.gestureRecognizer(coordinator.singlePress, shouldRequireFailureOf: coordinator.longPress))
        XCTAssertFalse(coordinator.gestureRecognizer(coordinator.singlePress, shouldRequireFailureOf: coordinator.triplePress))
        XCTAssertTrue(coordinator.gestureRecognizer(coordinator.doublePress, shouldRequireFailureOf: coordinator.longPress))
        XCTAssertFalse(coordinator.gestureRecognizer(coordinator.doublePress, shouldRequireFailureOf: coordinator.triplePress))
        XCTAssertFalse(coordinator.gestureRecognizer(coordinator.triplePress, shouldRequireFailureOf: coordinator.longPress))

        let playPause = TestPress(
            type: .playPause, phase: .began, timestamp: 1,
            window: window, responder: controller.view, gestureRecognizers: attached
        )
        let menu = TestPress(
            type: .menu, phase: .began, timestamp: 1,
            window: window, responder: controller.view, gestureRecognizers: attached
        )
        XCTAssertTrue(coordinator.gestureRecognizer(coordinator.singlePress, shouldReceive: playPause))
        XCTAssertTrue(coordinator.gestureRecognizer(coordinator.doublePress, shouldReceive: playPause))
        XCTAssertTrue(coordinator.gestureRecognizer(coordinator.longPress, shouldReceive: playPause))
        XCTAssertFalse(coordinator.gestureRecognizer(coordinator.triplePress, shouldReceive: playPause))
        XCTAssertFalse(coordinator.gestureRecognizer(coordinator.singlePress, shouldReceive: menu))
    }

    func testOptInTriplePressTogglesRecognizerAndRebuildsFailureGraph() throws {
        let (window, controller, cleanup) = try makeHostedController()
        defer { cleanup() }

        var recordedEdges: [FailureEdge] = []
        let coordinator = TVRemoteTransportCoordinator { dependent, required in
            dependent.require(toFail: required)
            recordedEdges.append(FailureEdge(dependent, requiresFailureOf: required))
        }
        recordedEdges.removeAll()
        coordinator.configure(enabled: true, triplePressEnabled: true) { _ in }
        coordinator.attach(to: controller)
        defer { coordinator.detach() }

        let enabledDouble = coordinator.doublePress!
        let attached = try XCTUnwrap(controller.view.gestureRecognizers)
        XCTAssertEqual(attached.count, 4)
        XCTAssertTrue(coordinator.triplePress.view === controller.view)
        XCTAssertTrue(coordinator.triplePress.isEnabled)
        XCTAssertEqual(coordinator.triplePress.numberOfTapsRequired, 3)

        XCTAssertEqual(recordedEdges.count, 6)
        XCTAssertTrue(recordedEdges.contains(FailureEdge(coordinator.singlePress, requiresFailureOf: coordinator.triplePress)))
        XCTAssertTrue(recordedEdges.contains(FailureEdge(coordinator.doublePress, requiresFailureOf: coordinator.triplePress)))
        XCTAssertTrue(recordedEdges.contains(FailureEdge(coordinator.triplePress, requiresFailureOf: coordinator.longPress)))

        let playPause = TestPress(
            type: .playPause, phase: .began, timestamp: 1,
            window: window, responder: controller.view, gestureRecognizers: attached
        )
        XCTAssertTrue(coordinator.gestureRecognizer(coordinator.triplePress, shouldReceive: playPause))

        recordedEdges.removeAll()
        coordinator.configure(enabled: true, triplePressEnabled: false) { _ in }
        XCTAssertEqual(controller.view.gestureRecognizers?.count, 3)
        XCTAssertNil(coordinator.triplePress.view)
        XCTAssertFalse(coordinator.triplePress.isEnabled)
        XCTAssertFalse(coordinator.doublePress === enabledDouble)
        XCTAssertEqual(recordedEdges.count, 3)
        XCTAssertFalse(recordedEdges.contains(FailureEdge(coordinator.doublePress, requiresFailureOf: coordinator.triplePress)))
        XCTAssertFalse(coordinator.gestureRecognizer(coordinator.doublePress, shouldRequireFailureOf: coordinator.triplePress))
    }

    func testTapAndLongPressRecognizersEnforceRequiredPressCountsAndHoldDuration() async throws {
        let (window, controller, cleanup) = try makeHostedController()
        defer { cleanup() }

        let coordinator = TVRemoteTransportCoordinator()
        var commands: [TVRemoteTransportCommand] = []
        coordinator.configure(enabled: true, triplePressEnabled: true) { commands.append($0) }
        coordinator.attach(to: controller)
        defer { coordinator.detach() }

        let base = ProcessInfo.processInfo.systemUptime
        // Double-press must ignore a single tap and only trigger on the second tap.
        deliverTap(to: coordinator.doublePress, in: window, controller: controller, timestamp: base)
        await flushRunLoop()
        XCTAssertTrue(commands.isEmpty)
        deliverTap(to: coordinator.doublePress, in: window, controller: controller, timestamp: base + 0.05)
        await flushRunLoop()
        XCTAssertEqual(commands, [.nextTrack])

        // Triple-press must ignore 1 and 2 taps and only trigger on the third tap.
        commands.removeAll()
        let tripleBase = ProcessInfo.processInfo.systemUptime
        deliverTap(to: coordinator.triplePress, in: window, controller: controller, timestamp: tripleBase)
        await flushRunLoop()
        XCTAssertTrue(commands.isEmpty)
        deliverTap(to: coordinator.triplePress, in: window, controller: controller, timestamp: tripleBase + 0.05)
        await flushRunLoop()
        XCTAssertTrue(commands.isEmpty)
        deliverTap(to: coordinator.triplePress, in: window, controller: controller, timestamp: tripleBase + 0.10)
        await flushRunLoop()
        XCTAssertEqual(commands, [.previousTrack])

        // Single-press triggers togglePlayback on one tap.
        commands.removeAll()
        deliverTap(to: coordinator.singlePress, in: window, controller: controller, timestamp: ProcessInfo.processInfo.systemUptime)
        await flushRunLoop()
        XCTAssertEqual(commands, [.togglePlayback])

        // Long-press triggers seek once minimumPressDuration (0.7s) elapses.
        commands.removeAll()
        let holdBase = ProcessInfo.processInfo.systemUptime
        let holdPress = TestPress(
            type: .playPause, phase: .began, timestamp: holdBase,
            window: window, responder: controller.view, gestureRecognizers: [coordinator.longPress]
        )
        coordinator.longPress.pressesBegan([holdPress], with: TestPressesEvent(presses: [holdPress], timestamp: holdBase))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(commands.isEmpty)
        try await Task.sleep(for: .milliseconds(600))
        holdPress.advance(to: .ended, timestamp: holdBase + 0.8)
        coordinator.longPress.pressesEnded([holdPress], with: TestPressesEvent(presses: [holdPress], timestamp: holdBase + 0.8))
        await flushRunLoop()
        XCTAssertEqual(commands, [.seek])
    }

    func testPressArbitrationResolvesFourQuickPressesAsTwoSkipsWhenTripleOffAndPreviousWhenTripleOn() async throws {
        let (window, controller, cleanup) = try makeHostedController()
        defer { cleanup() }

        var recordedEdges: [FailureEdge] = []
        let coordinator = TVRemoteTransportCoordinator { dependent, required in
            dependent.require(toFail: required)
            recordedEdges.append(FailureEdge(dependent, requiresFailureOf: required))
        }
        var commands: [TVRemoteTransportCommand] = []
        coordinator.configure(enabled: true, triplePressEnabled: false) { commands.append($0) }
        coordinator.attach(to: controller)
        defer { coordinator.detach() }

        // With triple-press OFF: 2 quick presses resolve immediately without an extra tap-gap wait,
        // and 4 quick presses resolve as two skips (nextTrack, nextTrack).
        let fourOff = await arbitrate(
            [.tap, .tap, .tap, .tap],
            on: coordinator,
            edges: recordedEdges,
            in: window,
            controller: controller
        )
        XCTAssertEqual(commands, [.nextTrack, .nextTrack])
        // Only the 1st and 3rd taps wait on doublePress; the 2nd and 4th resolve immediately.
        XCTAssertEqual(fourOff.deferredSteps, 2)

        commands.removeAll()
        _ = await arbitrate(
            [.tap, .tapGapTimeout, .hold(duration: 0.72)],
            on: coordinator,
            edges: recordedEdges,
            in: window,
            controller: controller
        )
        XCTAssertEqual(commands, [.togglePlayback, .seek])

        // With triple-press ON: 2 quick presses must defer waiting for triplePress to fail,
        // 3 quick presses resolve to previousTrack, and 4 quick presses become previous + toggle.
        commands.removeAll()
        recordedEdges.removeAll()
        coordinator.configure(enabled: true, triplePressEnabled: true) { commands.append($0) }

        let doubleOnBeforeTimeout = await arbitrate(
            [.tap, .tap],
            on: coordinator,
            edges: recordedEdges,
            in: window,
            controller: controller
        )
        XCTAssertTrue(commands.isEmpty)
        XCTAssertEqual(doubleOnBeforeTimeout.deferredSteps, 2)

        let doubleOnWithTimeout = await arbitrate(
            [.tap, .tap, .tapGapTimeout],
            on: coordinator,
            edges: recordedEdges,
            in: window,
            controller: controller
        )
        XCTAssertEqual(commands, [.nextTrack])
        XCTAssertEqual(doubleOnWithTimeout.deferredSteps, 2)

        commands.removeAll()
        _ = await arbitrate(
            [.tap, .tap, .tap],
            on: coordinator,
            edges: recordedEdges,
            in: window,
            controller: controller
        )
        XCTAssertEqual(commands, [.previousTrack])

        commands.removeAll()
        _ = await arbitrate(
            [.tap, .tap, .tap, .tap, .tapGapTimeout],
            on: coordinator,
            edges: recordedEdges,
            in: window,
            controller: controller
        )
        XCTAssertEqual(commands, [.previousTrack, .togglePlayback])
    }

    func testModifierPreferencesDriveTriplePressAndMultiPressRecognizersLive() async throws {
        let defaultsName = "TVRemoteAndKeyboardShortcutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }

        let view = Color.clear
            .modifier(TVRemoteTransportModifier(shortcutsEnabled: true) { _ in })
            .environment(\.scenePhase, .active)
            .defaultAppStorage(defaults)
        let host = UIHostingController(rootView: view)
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKeyAndVisible()
        }

        func findCoordinator() -> TVRemoteTransportCoordinator? {
            host.view.gestureRecognizers?.compactMap {
                $0.delegate as? TVRemoteTransportCoordinator
            }.first
        }

        var coordinator: TVRemoteTransportCoordinator?
        for _ in 0..<60 {
            coordinator = findCoordinator()
            if coordinator?.enabled == true { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let liveCoordinator = try XCTUnwrap(coordinator)
        XCTAssertTrue(liveCoordinator.enabled)
        XCTAssertFalse(liveCoordinator.triplePressEnabled)
        XCTAssertNil(liveCoordinator.triplePress.view)
        XCTAssertEqual(
            host.view.gestureRecognizers?.filter { $0.delegate === liveCoordinator }.count,
            3
        )

        defaults.set(true, forKey: TVRemoteShortcutPreferences.triplePressEnabledKey)
        for _ in 0..<60 where !liveCoordinator.triplePressEnabled {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(liveCoordinator.triplePressEnabled)
        XCTAssertTrue(liveCoordinator.triplePress.view === host.view)
        XCTAssertEqual(
            host.view.gestureRecognizers?.filter { $0.delegate === liveCoordinator }.count,
            4
        )

        defaults.set(false, forKey: TVRemoteShortcutPreferences.multiPressEnabledKey)
        for _ in 0..<60 where liveCoordinator.enabled || liveCoordinator.triplePressEnabled {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(liveCoordinator.enabled)
        XCTAssertFalse(liveCoordinator.triplePressEnabled)
        XCTAssertNil(liveCoordinator.triplePress.view)
        XCTAssertFalse(liveCoordinator.singlePress.isEnabled)
        XCTAssertFalse(liveCoordinator.doublePress.isEnabled)
        XCTAssertFalse(liveCoordinator.longPress.isEnabled)
    }

    func testHardwareKeyboardIgnoresRootSpaceWhenNothingPlayingAndSkipsViewWalkForUnhandledKeys() throws {
        var commands: [TVRemoteTransportCommand] = []
        var textInputChecks = 0
        let countTextInput: () -> Bool = {
            textInputChecks += 1
            return false
        }

        let spaceIdle = TVRemoteTransportModifier.handleHardwareKeyPress(
            key: .space,
            characters: " ",
            modifiers: [],
            isVisible: true,
            isSceneActive: true,
            playbackKeyboardShortcutsEnabled: false,
            searchKeyboardShortcutEnabled: true,
            hasActiveTextInput: countTextInput,
            report: { commands.append($0) }
        )
        XCTAssertEqual(spaceIdle, .ignored)
        XCTAssertEqual(textInputChecks, 0)
        XCTAssertTrue(commands.isEmpty)

        for (key, chars) in [(KeyEquivalent.rightArrow, ""), (.leftArrow, ""), (.upArrow, ""), (.downArrow, ""), (KeyEquivalent("a"), "a")] {
            let result = TVRemoteTransportModifier.handleHardwareKeyPress(
                key: key,
                characters: chars,
                modifiers: [],
                isVisible: true,
                isSceneActive: true,
                playbackKeyboardShortcutsEnabled: true,
                searchKeyboardShortcutEnabled: true,
                hasActiveTextInput: countTextInput,
                report: { commands.append($0) }
            )
            XCTAssertEqual(result, .ignored)
        }
        XCTAssertEqual(textInputChecks, 0)
        XCTAssertTrue(commands.isEmpty)

        let searchResult = TVRemoteTransportModifier.handleHardwareKeyPress(
            key: KeyEquivalent("f"),
            characters: "f",
            modifiers: .command,
            isVisible: true,
            isSceneActive: true,
            playbackKeyboardShortcutsEnabled: false,
            searchKeyboardShortcutEnabled: true,
            hasActiveTextInput: countTextInput,
            report: { commands.append($0) }
        )
        XCTAssertEqual(searchResult, .handled)
        XCTAssertEqual(textInputChecks, 1)
        XCTAssertEqual(commands, [.focusSearch])

        let spacePlaying = TVRemoteTransportModifier.handleHardwareKeyPress(
            key: .space,
            characters: " ",
            modifiers: [],
            isVisible: true,
            isSceneActive: true,
            playbackKeyboardShortcutsEnabled: true,
            searchKeyboardShortcutEnabled: true,
            hasActiveTextInput: countTextInput,
            report: { commands.append($0) }
        )
        XCTAssertEqual(spacePlaying, .handled)
        XCTAssertEqual(textInputChecks, 2)
        XCTAssertEqual(commands, [.focusSearch, .togglePlayback])

        let (_, controller, cleanup) = try makeHostedController()
        defer { cleanup() }
        let textField = UITextField(frame: CGRect(x: 0, y: 0, width: 300, height: 60))
        controller.view.addSubview(textField)
        XCTAssertTrue(textField.becomeFirstResponder())
        XCTAssertTrue(TVRemoteTransportModifier.hasActiveTextInput())

        let spaceWhileTyping = TVRemoteTransportModifier.handleHardwareKeyPress(
            key: .space,
            characters: " ",
            modifiers: [],
            isVisible: true,
            isSceneActive: true,
            playbackKeyboardShortcutsEnabled: true,
            searchKeyboardShortcutEnabled: true,
            report: { commands.append($0) }
        )
        XCTAssertEqual(spaceWhileTyping, .ignored)
        XCTAssertEqual(commands, [.focusSearch, .togglePlayback])
        textField.resignFirstResponder()
    }
}
