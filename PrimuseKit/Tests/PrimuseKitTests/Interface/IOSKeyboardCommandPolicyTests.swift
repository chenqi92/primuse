import Foundation
import Testing
@testable import PrimuseKit

@Suite("iOS and iPadOS external keyboard commands")
struct IOSKeyboardCommandPolicyTests {
    @Test("Seek target clamps within track duration and ignores live or empty duration")
    func seekTargetClamping() {
        #expect(IOSKeyboardCommandPolicy.seekTarget(currentTime: 30, duration: 200, delta: 10) == 40)
        #expect(IOSKeyboardCommandPolicy.seekTarget(currentTime: 195, duration: 200, delta: 10) == 200)
        #expect(IOSKeyboardCommandPolicy.seekTarget(currentTime: 4, duration: 200, delta: -10) == 0)
        #expect(IOSKeyboardCommandPolicy.seekTarget(currentTime: 10, duration: 0, delta: 10) == nil)
    }

    @Test("Repeat mode cycles off -> all -> one -> off")
    func repeatModeCycling() {
        #expect(IOSKeyboardCommandPolicy.nextRepeatMode(from: .off) == .all)
        #expect(IOSKeyboardCommandPolicy.nextRepeatMode(from: .all) == .one)
        #expect(IOSKeyboardCommandPolicy.nextRepeatMode(from: .one) == .off)
    }

    @Test("App volume adjustment requires applicationVolumeEnabled and clamps to 0...1")
    func appVolumeAdjustment() {
        #expect(IOSKeyboardCommandPolicy.adjustedVolume(
            current: 0.5, delta: 0.05, applicationVolumeEnabled: false
        ) == nil)
        #expect(IOSKeyboardCommandPolicy.adjustedVolume(
            current: 0.5, delta: 0.05, applicationVolumeEnabled: true
        ) == 0.55)
        #expect(IOSKeyboardCommandPolicy.adjustedVolume(
            current: 0.98, delta: 0.05, applicationVolumeEnabled: true
        ) == 1.0)
        #expect(IOSKeyboardCommandPolicy.adjustedVolume(
            current: 1.0, delta: 0.05, applicationVolumeEnabled: true
        ) == nil)
        #expect(IOSKeyboardCommandPolicy.adjustedVolume(
            current: 0.02, delta: -0.05, applicationVolumeEnabled: true
        ) == 0.0)
    }

    @Test("Shortcut digits 1...4 map to tab indices 0...3")
    func tabShortcutResolution() {
        #expect(IOSKeyboardCommandPolicy.tabIndex(forShortcutDigit: 1) == 0)
        #expect(IOSKeyboardCommandPolicy.tabIndex(forShortcutDigit: 4) == 3)
        #expect(IOSKeyboardCommandPolicy.tabIndex(forShortcutDigit: 0) == nil)
        #expect(IOSKeyboardCommandPolicy.tabIndex(forShortcutDigit: 5) == nil)
    }

    @Test("Like shortcut requires a non-live current item")
    func likeAvailability() {
        #expect(IOSKeyboardCommandPolicy.canToggleLike(hasCurrentSong: true, isLiveRadio: false))
        #expect(!IOSKeyboardCommandPolicy.canToggleLike(hasCurrentSong: false, isLiveRadio: false))
        #expect(!IOSKeyboardCommandPolicy.canToggleLike(hasCurrentSong: true, isLiveRadio: true))
    }
}
