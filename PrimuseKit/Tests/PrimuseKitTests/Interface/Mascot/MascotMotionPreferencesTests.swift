import Foundation
import Testing
@testable import PrimuseKit

@Suite("Mascot motion preferences")
struct MascotMotionPreferencesTests {
    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "MascotMotionPreferencesTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (defaults, suite)
    }

    @Test("The switch is on until the user turns it off, and the choice is stored")
    func storesTheSwitch() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(MascotMotionPreferences.isEnabled(in: defaults))
        #expect(defaults.object(forKey: MascotMotionPreferences.storageKey) == nil)

        MascotMotionPreferences.setEnabled(false, in: defaults)
        #expect(!MascotMotionPreferences.isEnabled(in: defaults))
        #expect(defaults.object(forKey: MascotMotionPreferences.storageKey) as? Bool == false)

        MascotMotionPreferences.setEnabled(true, in: defaults)
        #expect(MascotMotionPreferences.isEnabled(in: defaults))
    }

    @Test("A value written by @AppStorage reads back the same")
    func readsAppStorageValue() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "mascotAnimationsEnabled")
        #expect(!MascotMotionPreferences.isEnabled(in: defaults))
        #expect(!MascotMotionPreferences.storageKey.contains("."))
    }

    @Test("Only the mascot icon counts: the primary icon (nil), other alternates and the Mac default do not")
    func recognisesTheMascotIcon() {
        #expect(MascotIconPolicy.iconName == "AppIconMascot")
        #expect(MascotIconPolicy.isMascotIcon("AppIconMascot"))
        #expect(!MascotIconPolicy.isMascotIcon(nil))
        #expect(!MascotIconPolicy.isMascotIcon(""))
        for other in ["AppIcon12", "AppIcon19", "AppIcon20", "AppIconGroove", "appiconmascot"] {
            #expect(!MascotIconPolicy.isMascotIcon(other), "\(other)")
        }
    }

    @Test("Loading mascot is off by default: nothing changes there until the mascot icon is chosen")
    func offByDefault() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let selected = MascotIconPolicy.isMascotIcon(nil)
        let mode = MascotMotionMode.resolve(isMascotIconSelected: selected,
                                            isEnabled: MascotMotionPreferences.isEnabled(in: defaults),
                                            reduceMotion: false)
        #expect(mode == .off)
    }

    @Test("The loading mascot needs the mascot icon and the switch on; switching back turns it off")
    func needsIconAndSwitch() {
        for icon in [nil, "AppIcon20", "AppIconMascot", "AppIconGroove"] as [String?] {
            for enabled in [false, true] {
                let mode = MascotMotionMode.resolve(isMascotIconSelected: MascotIconPolicy.isMascotIcon(icon),
                                                    isEnabled: enabled, reduceMotion: false)
                let expected: MascotMotionMode = icon == "AppIconMascot" && enabled ? .animated : .off
                #expect(mode == expected, "\(icon ?? "primary") enabled=\(enabled)")
            }
        }
    }

    @Test("Reduce Motion keeps the loading mascot still, and only with the mascot icon")
    func reduceMotionDegrades() {
        #expect(MascotMotionMode.resolve(isMascotIconSelected: true, isEnabled: true, reduceMotion: true) == .still)
        #expect(MascotMotionMode.resolve(isMascotIconSelected: true, isEnabled: false, reduceMotion: true) == .off)
        #expect(MascotMotionMode.resolve(isMascotIconSelected: false, isEnabled: true, reduceMotion: true) == .off)
    }

    @Test("Loading shorter than 0.3 seconds never shows the mascot")
    func revealsAfterDelay() {
        let reveal = MascotLoadingReveal.standard
        #expect(reveal.delay == 0.3)
        #expect(!reveal.isVisible(after: 0))
        #expect(!reveal.isVisible(after: 0.29))
        #expect(reveal.isVisible(after: 0.3))
        #expect(reveal.isVisible(after: 5))
        #expect(abs(reveal.remainingDelay(after: 0.1) - 0.2) < 0.0001)
        #expect(reveal.remainingDelay(after: 1) == 0)
        #expect(reveal.remainingDelay(after: -1) == 0.3)
    }

    @Test("A place that already waited keeps its own delay")
    func keepsExistingDelay() {
        let reveal = MascotLoadingReveal(delay: 0.18)
        #expect(!reveal.isVisible(after: 0.17))
        #expect(reveal.isVisible(after: 0.18))
        #expect(MascotLoadingReveal(delay: -1).delay == 0)
    }
}
