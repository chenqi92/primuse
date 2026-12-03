import Foundation
import Testing
@testable import PrimuseKit

@Suite("tvOS remote and Bluetooth keyboard shortcuts")
struct TVShortcutPolicyTests {
    @Test("Multi-press defaults on while triple-press defaults off and follows parent gate")
    func multiPressAndTriplePressCaptureGates() {
        #expect(TVRemoteShortcutPreferences.multiPressEnabledDefault)
        #expect(!TVRemoteShortcutPreferences.triplePressEnabledDefault)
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
        #expect(!TVRemoteShortcutPreferences.shouldCaptureTriplePress(
            shortcutsEnabled: true,
            multiPressPreferenceEnabled: true,
            triplePressPreferenceEnabled: false,
            isVisible: true,
            isSceneActive: true,
            assistiveNavigationActive: false
        ))
        #expect(TVRemoteShortcutPreferences.shouldCaptureTriplePress(
            shortcutsEnabled: true,
            multiPressPreferenceEnabled: true,
            triplePressPreferenceEnabled: true,
            isVisible: true,
            isSceneActive: true,
            assistiveNavigationActive: false
        ))
        #expect(!TVRemoteShortcutPreferences.shouldCaptureTriplePress(
            shortcutsEnabled: true,
            multiPressPreferenceEnabled: false,
            triplePressPreferenceEnabled: true,
            isVisible: true,
            isSceneActive: true,
            assistiveNavigationActive: false
        ))
    }

    @Test("Remote hint localization key reflects multi-press and triple-press switches")
    func remoteHintLocalizationKey() {
        #expect(
            TVRemoteShortcutPreferences.transportShortcutsLocalizationKey(
                multiPressEnabled: true,
                triplePressEnabled: false
            ) == "ext.tv.remote.transportShortcuts"
        )
        #expect(
            TVRemoteShortcutPreferences.transportShortcutsLocalizationKey(
                multiPressEnabled: true,
                triplePressEnabled: true
            ) == "ext.tv.remote.transportShortcuts.triple"
        )
        #expect(
            TVRemoteShortcutPreferences.transportShortcutsLocalizationKey(
                multiPressEnabled: false,
                triplePressEnabled: true
            ) == "ext.tv.remote.transportShortcuts.instant"
        )
        #expect(
            TVRemoteShortcutPreferences.transportShortcutsLocalizationKey(
                multiPressEnabled: false,
                triplePressEnabled: false
            ) == "ext.tv.remote.transportShortcuts.instant"
        )
    }

    @Test("Play/Pause arbitration omits triple-press dependencies unless opted in")
    func playPauseArbitrationDependencies() {
        #expect(
            TVRemotePlayPauseArbitrationPolicy.activeGestures(triplePressEnabled: false)
                == [.singlePress, .doublePress, .longPress]
        )
        #expect(
            TVRemotePlayPauseArbitrationPolicy.activeGestures(triplePressEnabled: true)
                == [.singlePress, .doublePress, .triplePress, .longPress]
        )
        #expect(
            !TVRemotePlayPauseArbitrationPolicy.shouldRequireFailure(
                of: .triplePress, for: .doublePress, triplePressEnabled: false
            )
        )
        #expect(
            !TVRemotePlayPauseArbitrationPolicy.shouldRequireFailure(
                of: .triplePress, for: .singlePress, triplePressEnabled: false
            )
        )
        #expect(
            TVRemotePlayPauseArbitrationPolicy.shouldRequireFailure(
                of: .doublePress, for: .singlePress, triplePressEnabled: false
            )
        )
        #expect(
            TVRemotePlayPauseArbitrationPolicy.shouldRequireFailure(
                of: .longPress, for: .doublePress, triplePressEnabled: false
            )
        )
        #expect(
            TVRemotePlayPauseArbitrationPolicy.shouldRequireFailure(
                of: .triplePress, for: .doublePress, triplePressEnabled: true
            )
        )
        #expect(
            TVRemotePlayPauseArbitrationPolicy.shouldRequireFailure(
                of: .triplePress, for: .singlePress, triplePressEnabled: true
            )
        )
        #expect(
            TVRemotePlayPauseArbitrationPolicy.shouldRequireFailure(
                of: .longPress, for: .triplePress, triplePressEnabled: true
            )
        )
    }

    @Test("Bluetooth keyboard checks handled keys before consulting active text input")
    func hardwareKeyboardMappingAndLazyTextInputCheck() {
        var textInputChecks = 0
        let checkTextInput: (Bool) -> () -> Bool = { result in
            {
                textInputChecks += 1
                return result
            }
        }

        #expect(TVHardwareKeyboardPolicy.command(
            key: "right", hasCommandModifier: false, hasOptionModifier: false,
            hasControlModifier: false, hasShiftModifier: false,
            isEditingText: checkTextInput(false)
        ) == nil)
        #expect(TVHardwareKeyboardPolicy.command(
            key: "a", hasCommandModifier: false, hasOptionModifier: false,
            hasControlModifier: false, hasShiftModifier: false,
            isEditingText: checkTextInput(false)
        ) == nil)
        #expect(TVHardwareKeyboardPolicy.command(
            key: " ", hasCommandModifier: false, hasOptionModifier: false,
            hasControlModifier: false, hasShiftModifier: false,
            canControlPlayback: false,
            handlesSearchShortcut: true,
            isEditingText: checkTextInput(false)
        ) == nil)
        #expect(TVHardwareKeyboardPolicy.command(
            key: "f", hasCommandModifier: true, hasOptionModifier: false,
            hasControlModifier: false, hasShiftModifier: false,
            canControlPlayback: true,
            handlesSearchShortcut: false,
            isEditingText: checkTextInput(false)
        ) == nil)
        #expect(textInputChecks == 0)

        #expect(TVHardwareKeyboardPolicy.command(
            key: " ", hasCommandModifier: false, hasOptionModifier: false,
            hasControlModifier: false, hasShiftModifier: false,
            isEditingText: checkTextInput(false)
        ) == .togglePlayback)
        #expect(textInputChecks == 1)

        #expect(TVHardwareKeyboardPolicy.command(
            key: " ", hasCommandModifier: false, hasOptionModifier: false,
            hasControlModifier: false, hasShiftModifier: false,
            isEditingText: checkTextInput(true)
        ) == nil)
        #expect(textInputChecks == 2)

        #expect(TVHardwareKeyboardPolicy.command(
            key: "right", hasCommandModifier: true, hasOptionModifier: false,
            hasControlModifier: false, hasShiftModifier: false,
            isEditingText: checkTextInput(false)
        ) == .nextTrack)
        #expect(TVHardwareKeyboardPolicy.command(
            key: "left", hasCommandModifier: true, hasOptionModifier: false,
            hasControlModifier: false, hasShiftModifier: false,
            isEditingText: checkTextInput(false)
        ) == .previousTrack)
        #expect(TVHardwareKeyboardPolicy.command(
            key: "right", hasCommandModifier: true, hasOptionModifier: true,
            hasControlModifier: false, hasShiftModifier: false,
            isEditingText: checkTextInput(false)
        ) == .seekForward)
        #expect(TVHardwareKeyboardPolicy.command(
            key: "left", hasCommandModifier: true, hasOptionModifier: true,
            hasControlModifier: false, hasShiftModifier: false,
            isEditingText: checkTextInput(false)
        ) == .seekBackward)
        #expect(TVHardwareKeyboardPolicy.command(
            key: "f", hasCommandModifier: true, hasOptionModifier: false,
            hasControlModifier: false, hasShiftModifier: false,
            canControlPlayback: false,
            handlesSearchShortcut: true,
            isEditingText: checkTextInput(false)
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
