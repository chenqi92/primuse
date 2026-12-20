#if os(iOS) || os(tvOS)
import UIKit
import XCTest
#if os(tvOS)
@testable import PrimuseTV
#else
@testable import Primuse
#endif

@MainActor
final class AppIconServiceTests: XCTestCase {
    func testEasterEggRequiresSevenConsecutiveTapsAndResetsAfterOpening() {
        var trigger = AppIconEasterEggTrigger()
        for tap in 0..<6 { XCTAssertFalse(trigger.recordTap(at: Double(tap) * 0.2)) }
        XCTAssertTrue(trigger.recordTap(at: 1.2))
        XCTAssertFalse(trigger.recordTap(at: 1.4))
        for tap in 0..<5 { XCTAssertFalse(trigger.recordTap(at: 2 + Double(tap) * 0.2)) }
        XCTAssertFalse(trigger.recordTap(at: 5))
        for tap in 1..<6 { XCTAssertFalse(trigger.recordTap(at: 5 + Double(tap) * 0.2)) }
        XCTAssertTrue(trigger.recordTap(at: 6.2))
    }

    func testHiddenIconCanBeSelectedRestoredAndReplacedWithoutEnteringRegularCatalog() async throws {
        let system = IconSystem()
        let (service, defaults) = try fixture(system)
        let hidden = try XCTUnwrap(service.hiddenOptions.first)
        XCTAssertFalse(service.options.contains(hidden))
        XCTAssertTrue(hidden.supportsAppearance)
        let selected = await service.setIcon(hidden)
        XCTAssertTrue(selected)
        XCTAssertEqual(system.current, hidden.alternateName)
        let (restored, _) = try fixture(system, stored: try XCTUnwrap(defaults.string(forKey: AppIconService.storageKey)))
        XCTAssertEqual(restored.currentIconID, hidden.id)
        await restored.restorePrimaryIconIfNeeded()
        XCTAssertEqual(system.requested.count, 1)
        XCTAssertEqual(restored.currentIconID, hidden.id)
        XCTAssertFalse(restored.options.contains(hidden))
        let replaced = await restored.setIcon(restored.options[0])
        XCTAssertTrue(replaced)
        XCTAssertNil(system.current)
    }

    func testFailedHiddenIconChangeRetainsPreviousSelection() async throws {
        let system = IconSystem()
        system.current = "AppIcon19"
        system.failure = NSError(domain: NSCocoaErrorDomain, code: 1)
        let (service, defaults) = try fixture(system, stored: "AppIcon19")
        let selected = await service.setIcon(try XCTUnwrap(service.hiddenOptions.first))
        XCTAssertFalse(selected)
        XCTAssertEqual(service.currentIconID, "AppIcon19")
        XCTAssertEqual(defaults.string(forKey: AppIconService.storageKey), "AppIcon19")
    }
    @MainActor
    private final class IconSystem {
        var current: String?
        var requested: [String?] = []
        var failure: Error?

        func change(to name: String?) async throws {
            requested.append(name)
            if let failure { throw failure }
            current = name
        }
    }

    private func fixture(_ system: IconSystem, stored: String = "") throws -> (AppIconService, UserDefaults) {
        let suite = "AppIconServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(stored, forKey: AppIconService.storageKey)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let service = AppIconService(defaults: defaults, supportsIcons: { true },
                                     liveIconName: { system.current }, changeIcon: { try await system.change(to: $0) })
        return (service, defaults)
    }

    func testRetiredSelectionResetsTheSystemIconOnActivation() async throws {
        for retired in ["AppIcon21", "AppIcon14", "AppIcon16"] {
            let system = IconSystem()
            system.current = retired
            let (service, defaults) = try fixture(system, stored: retired)
            XCTAssertFalse(service.options.contains { $0.id == retired })
            XCTAssertEqual(service.currentIconID, "")
            await service.restorePrimaryIconIfNeeded()
            XCTAssertNil(system.current)
            XCTAssertEqual(system.requested.count, 1)
            XCTAssertEqual(defaults.string(forKey: AppIconService.storageKey), "")
        }
    }

    func testFailedChangeKeepsTheActualIconAndCanBeRetried() async throws {
        let system = IconSystem()
        system.current = "AppIcon19"
        system.failure = NSError(domain: NSCocoaErrorDomain, code: 1)
        let (service, defaults) = try fixture(system, stored: "AppIcon19")
        let target = try XCTUnwrap(service.options.first { $0.id == "AppIcon20" })
        let failed = await service.setIcon(target)
        XCTAssertFalse(failed)
        XCTAssertEqual(service.currentIconID, "AppIcon19")
        XCTAssertEqual(defaults.string(forKey: AppIconService.storageKey), "AppIcon19")
        XCTAssertNotNil(service.lastError)
        XCTAssertFalse(service.isChangingIcon)

        system.failure = nil
        let succeeded = await service.setIcon(target)
        XCTAssertTrue(succeeded)
        XCTAssertEqual(system.current, "AppIcon20")
        XCTAssertEqual(defaults.string(forKey: AppIconService.storageKey), "AppIcon20")
        XCTAssertNil(service.lastError)
    }

    func testActivationReconcilesWithSystemAndAvoidsRedundantChanges() async throws {
        let system = IconSystem()
        system.current = "AppIcon22"
        let (service, defaults) = try fixture(system, stored: "AppIcon19")
        await service.restorePrimaryIconIfNeeded()
        XCTAssertEqual(service.currentIconID, "AppIcon22")
        XCTAssertEqual(defaults.string(forKey: AppIconService.storageKey), "AppIcon22")
        let option = try XCTUnwrap(service.options.first { $0.id == "AppIcon22" })
        let succeeded = await service.setIcon(option)
        XCTAssertTrue(succeeded)
        XCTAssertTrue(system.requested.isEmpty)
        let restored = await service.setIcon(service.options[0])
        XCTAssertTrue(restored)
        XCTAssertNil(system.current)
        XCTAssertEqual(defaults.string(forKey: AppIconService.storageKey), "")
    }

    func testConcurrentChangesCannotOverwriteAnInFlightChoice() async throws {
        let defaults = try fixture(IconSystem()).1
        var finish: CheckedContinuation<Void, Never>?
        var current: String?
        let service = AppIconService(defaults: defaults, supportsIcons: { true }, liveIconName: { current }) { name in
            await withCheckedContinuation { finish = $0 }
            current = name
        }
        let first = Task { await service.setIcon(service.options[1]) }
        while finish == nil { await Task.yield() }
        XCTAssertTrue(service.isChangingIcon)
        XCTAssertEqual(defaults.string(forKey: AppIconService.storageKey), "")
        let second = await service.setIcon(service.options[2])
        XCTAssertFalse(second)
        finish?.resume()
        let succeeded = await first.value
        XCTAssertTrue(succeeded)
        XCTAssertEqual(service.currentIconID, service.options[1].id)
    }

    #if os(tvOS)
    func testTVGlobalAppearancePreservesEachDesignAcrossLaunches() async throws {
        let pairs: [(String?, String)] = [
            (nil, "AppIconLight"), ("AppIconMascotDark", "AppIconMascot"), ("AppIcon20Dark", "AppIcon20"),
            ("AppIcon19", "AppIcon19Light"), ("AppIcon22", "AppIcon22Light"), ("AppIcon23", "AppIcon23Light"),
            ("AppIcon15", "AppIcon15Light"), ("AppIcon12", "AppIcon12Light")
        ]
        let catalog = try fixture(IconSystem()).0
        let light = catalog.tvOptions(for: .light)
        let dark = catalog.tvOptions(for: .dark)
        XCTAssertEqual(light.map(\.alternateName), pairs.map { $0.1 })
        XCTAssertEqual(dark.map(\.alternateName), pairs.map { $0.0 })
        XCTAssertEqual(light.map(\.tvFocusID), dark.map(\.tvFocusID))
        XCTAssertEqual(Set(light.map(\.tvFocusID)).count, 8)
        for (night, day) in pairs {
            let system = IconSystem()
            system.current = night
            let (service, defaults) = try fixture(system, stored: "AppIcon20")
            await service.syncTVIcon(to: .light)
            XCTAssertEqual(system.current, day)
            XCTAssertEqual(defaults.string(forKey: AppIconService.storageKey), day)
            let (restored, _) = try fixture(system, stored: day)
            await restored.syncTVIcon(to: .light)
            XCTAssertEqual(restored.currentIconID, day)
            XCTAssertEqual(system.requested, [day])
            await restored.syncTVIcon(to: .dark)
            await restored.syncTVIcon(to: .dark)
            XCTAssertEqual(system.current, night)
            XCTAssertEqual(restored.currentIconID, night ?? "")
            XCTAssertEqual(system.requested, [day, night])
        }
    }

    func testTVGlobalAppearanceKeepsHiddenIconAndReplacesRetiredIcon() async throws {
        let system = IconSystem()
        let (service, _) = try fixture(system)
        system.current = "AppIconGroove"
        await service.syncTVIcon(to: .light)
        await service.syncTVIcon(to: .dark)
        XCTAssertEqual(service.currentIconID, "AppIconGroove")
        XCTAssertTrue(system.requested.isEmpty)
        system.current = "AppIcon21"
        await service.syncTVIcon(to: .light)
        XCTAssertEqual(system.requested, ["AppIconLight"])
        XCTAssertEqual(service.currentIconID, "AppIconLight")
    }

    func testTVFailedAppearanceChangeKeepsActualSelectionAndRetriesOnActivation() async throws {
        let system = IconSystem()
        system.current = "AppIcon12"
        let (service, defaults) = try fixture(system, stored: "AppIcon12")
        system.failure = NSError(domain: NSCocoaErrorDomain, code: 1)
        await service.syncTVIcon(to: .light)
        XCTAssertEqual(service.currentIconID, "AppIcon12")
        XCTAssertEqual(defaults.string(forKey: AppIconService.storageKey), "AppIcon12")
        system.failure = nil
        await service.syncTVIcon(to: .light)
        XCTAssertEqual(system.current, "AppIcon12Light")
        XCTAssertNil(service.lastError)
    }

    func testTVAppearanceChangeWhilePickingUsesTheNewDesign() async throws {
        let defaults = try fixture(IconSystem()).1
        weak var changingService: AppIconService?
        var current: String?
        let service = AppIconService(defaults: defaults, supportsIcons: { true }, liveIconName: { current }) { name in
            if name == "AppIcon20" { await changingService?.syncTVIcon(to: .dark) }
            current = name
        }
        changingService = service
        let choice = try XCTUnwrap(service.options.first { $0.id == "AppIcon20" })
        let selected = await service.setIcon(choice)
        XCTAssertTrue(selected)
        XCTAssertEqual(current, "AppIcon20Dark")
        XCTAssertEqual(service.currentIconID, "AppIcon20Dark")
        XCTAssertFalse(service.isChangingIcon)
    }
    #else
    func testPrimaryIconUsesNewResourceIdentityForBundledDeviceFamilies() throws {
        var keys = ["CFBundleIcons"]
        if Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons~ipad") != nil {
            keys.append("CFBundleIcons~ipad")
        }
        for key in keys {
            let icons = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: key) as? [String: Any])
            let primary = try XCTUnwrap(icons["CFBundlePrimaryIcon"] as? [String: Any])
            XCTAssertEqual(primary["CFBundleIconName"] as? String, "AppIconPrimary")
            let files = try XCTUnwrap(primary["CFBundleIconFiles"] as? [String])
            XCTAssertFalse(files.isEmpty)
            XCTAssertTrue(files.allSatisfy { $0.hasPrefix("AppIconPrimary") })
        }
    }
    #endif

    func testEverySelectableIconIsBundledAndRetiredIconsAreAbsent() throws {
        let service = try fixture(IconSystem()).0
        let bundleIcons = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any])
        #if os(tvOS)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "UIUserInterfaceStyle") as? String, "Automatic")
        let names = try XCTUnwrap(bundleIcons["CFBundleAlternateIcons"] as? [String])
        #else
        let names = Array(try XCTUnwrap(bundleIcons["CFBundleAlternateIcons"] as? [String: Any]).keys)
        #endif
        XCTAssertEqual(Set(names), Set(service.availableOptions.compactMap(\.alternateName)))
        XCTAssertFalse(names.contains("AppIcon21"))
        XCTAssertFalse(names.contains("AppIcon14"))
        XCTAssertFalse(names.contains("AppIcon16"))
        for option in service.availableOptions {
            XCTAssertNotNil(UIImage(named: option.previewAsset), option.id)
            #if os(tvOS)
            let name = option.id.isEmpty ? "AppIcon" : option.id
            let preview = try XCTUnwrap(UIImage(named: option.tvPreviewAsset), name)
            XCTAssertEqual(preview.size.width / preview.size.height, 5.0 / 3.0, accuracy: 0.01)
            if let alternate = option.alternateName {
                XCTAssertNotNil(UIImage(named: alternate), alternate)
            }
            XCTAssertNotNil(UIImage(named: name + "Mark"), name)
            #endif
        }
    }

}
#endif
