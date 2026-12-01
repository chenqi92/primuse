import Foundation
import Testing
@testable import PrimuseKit

@Suite("tvOS remote and Bluetooth keyboard shortcuts")
struct TVShortcutPolicyTests {
    @Test("Disabling multi-press preference bypasses recognizer capture for instant Play/Pause")
    func multiPressCaptureGate() {
        #expect(TVRemoteShortcutPreferences.multiPressEnabledDefault)
        #expect(TVRemoteShortcutPreferences.shouldCaptureMultiPress(
            shortcutsEnabled: true,
            multiPressPreferenceEnabled: true,
            isVisible: true,
            isSceneActive: true,
            assistiveNavigationActive: false
        ))
        #expect(!TVRemoteShortcutPreferences.shouldCaptureMultiPress(
            shortcutsEnabled: true,
            multiPressPreferenceEnabled: false,
            isVisible: true,
            isSceneActive: true,
            assistiveNavigationActive: false
        ))
        #expect(!TVRemoteShortcutPreferences.shouldCaptureMultiPress(
            shortcutsEnabled: true,
            multiPressPreferenceEnabled: true,
            isVisible: true,
            isSceneActive: true,
            assistiveNavigationActive: true
        ))
    }

    @Test("Bluetooth keyboard maps playback, seek, and search while preserving Focus Engine arrows and text input")
    func hardwareKeyboardMapping() {
        #expect(TVHardwareKeyboardPolicy.command(
            key: " ", hasCommandModifier: false, hasOptionModifier: false,
            hasControlModifier: false, hasShiftModifier: false, isEditingText: false
        ) == .togglePlayback)
        #expect(TVHardwareKeyboardPolicy.command(
            key: " ", hasCommandModifier: false, hasOptionModifier: false,
            hasControlModifier: false, hasShiftModifier: false, isEditingText: true
        ) == nil)
        // Bare arrows must never steal Focus Engine movement.
        #expect(TVHardwareKeyboardPolicy.command(
            key: "right", hasCommandModifier: false, hasOptionModifier: false,
            hasControlModifier: false, hasShiftModifier: false, isEditingText: false
        ) == nil)
        #expect(TVHardwareKeyboardPolicy.command(
            key: "right", hasCommandModifier: true, hasOptionModifier: false,
            hasControlModifier: false, hasShiftModifier: false, isEditingText: false
        ) == .nextTrack)
        #expect(TVHardwareKeyboardPolicy.command(
            key: "left", hasCommandModifier: true, hasOptionModifier: false,
            hasControlModifier: false, hasShiftModifier: false, isEditingText: false
        ) == .previousTrack)
        #expect(TVHardwareKeyboardPolicy.command(
            key: "right", hasCommandModifier: true, hasOptionModifier: true,
            hasControlModifier: false, hasShiftModifier: false, isEditingText: false
        ) == .seekForward)
        #expect(TVHardwareKeyboardPolicy.command(
            key: "left", hasCommandModifier: true, hasOptionModifier: true,
            hasControlModifier: false, hasShiftModifier: false, isEditingText: false
        ) == .seekBackward)
        #expect(TVHardwareKeyboardPolicy.command(
            key: "f", hasCommandModifier: true, hasOptionModifier: false,
            hasControlModifier: false, hasShiftModifier: false, isEditingText: false
        ) == .focusSearch)
    }

    @Test("tvOS keyboard seek target clamps within duration")
    func seekClamping() {
        #expect(TVHardwareKeyboardPolicy.seekTarget(currentTime: 20, duration: 100, delta: 10) == 30)
        #expect(TVHardwareKeyboardPolicy.seekTarget(currentTime: 5, duration: 100, delta: -10) == 0)
        #expect(TVHardwareKeyboardPolicy.seekTarget(currentTime: 95, duration: 100, delta: 10) == 100)
        #expect(TVHardwareKeyboardPolicy.seekTarget(currentTime: 0, duration: 0, delta: 10) == nil)
    }
}
