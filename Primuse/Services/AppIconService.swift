import Foundation

struct AppIconEasterEggTrigger {
    private var tapCount = 0
    private var lastTap: TimeInterval?

    mutating func recordTap(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        if let lastTap, time - lastTap > 1.5 || time < lastTap {
            tapCount = 0
        }
        lastTap = time
        tapCount += 1
        guard tapCount == 7 else { return false }
        self = Self()
        return true
    }
}

#if os(iOS) || os(tvOS)
import SwiftUI
import UIKit
import PrimuseKit

@MainActor
@Observable
final class AppIconService {
    let options = AppIconService.makeOptions()
    let hiddenOptions = [IconOption(
        id: "AppIconGroove",
        alternateName: "AppIconGroove",
        previewAsset: "AppIconGroovePreview",
        displayName: "咸鱼吃Sushi",
        supportsAppearance: true
    )]

    /// Persisted user choice — the option's `id`. Survives launches.
    @ObservationIgnored
    private let defaults: UserDefaults
    @ObservationIgnored private let supportsIcons: () -> Bool
    @ObservationIgnored private let liveIconName: () -> String?
    @ObservationIgnored private let changeIcon: @MainActor (String?) async throws -> Void
    private(set) var currentIconID: String
    private(set) var isChangingIcon = false
    private(set) var lastError: String?
    #if os(tvOS)
    @ObservationIgnored private var pendingTVScheme: ColorScheme?
    #endif

    init(
        defaults: UserDefaults = .standard,
        supportsIcons: @escaping () -> Bool = { UIApplication.shared.supportsAlternateIcons },
        liveIconName: @escaping () -> String? = { UIApplication.shared.alternateIconName },
        changeIcon: @escaping @MainActor (String?) async throws -> Void = {
            try await UIApplication.shared.setAlternateIconName($0)
        }
    ) {
        self.defaults = defaults
        self.supportsIcons = supportsIcons
        self.liveIconName = liveIconName
        self.changeIcon = changeIcon
        self.currentIconID = ""
        let persistedID = defaults.string(forKey: Self.storageKey) ?? ""
        if availableOptions.contains(where: { $0.id == persistedID }) {
            self.currentIconID = persistedID
        } else {
            // Normalize a stored selection that no longer exists in the
            // current icon catalog so UI and tint fall back together.
            defaults.removeObject(forKey: Self.storageKey)
        }
        // Make sure the widget extension sees the right brand color on first
        // launch — without this, fresh installs render the widget with
        // whatever fallback the design system picks.
        publishTintToWidget()
    }
}

extension AppIconService {
    static let shared = AppIconService()
    static let storageKey = "primuse.appIconChoice"

    struct IconOption: Identifiable, Equatable {
        let id: String
        let alternateName: String?
        let previewAsset: String
        let displayName: String
        let supportsAppearance: Bool

        #if os(tvOS)
        var tvDesign: String?
        var tvAppearance: ColorScheme?

        var tvPreviewAsset: String { (alternateName ?? "AppIcon") + "TVPreview" }
        var tvFocusID: String { tvDesign ?? id }
        #endif
    }

    private static func makeOptions() -> [IconOption] {
        let designs = [("AppIcon", "icon_default"), (MascotIconPolicy.iconName, "icon_mascot")]
            + [20, 19, 22, 23, 15, 12].map { ("AppIcon\($0)", "icon_theme_\($0)") }
        #if os(tvOS)
        // 已分发的清新音符是绿底白标，其余常规图标是深色。原名要继续指向同一张图。
        return designs.flatMap { design, key in
            let original: ColorScheme = (design == "AppIcon20" || design == MascotIconPolicy.iconName)
                ? .light : .dark
            return [original, original == .dark ? .light : .dark].map { appearance in
                let suffix = appearance == .light ? "Light" : "Dark"
                let name = design == "AppIcon" && appearance == .dark ? nil
                    : design + (appearance == original ? "" : suffix)
                return IconOption(id: name ?? "", alternateName: name, previewAsset: design + "Preview",
                                  displayName: NSLocalizedString(key, comment: ""), supportsAppearance: false,
                                  tvDesign: design, tvAppearance: appearance)
            }
        }
        #else
        return designs.map { design, key in
            let name = design == "AppIcon" ? nil : design
            return IconOption(id: name ?? "", alternateName: name, previewAsset: design + "Preview",
                              displayName: NSLocalizedString(key, comment: ""), supportsAppearance: true)
        }
        #endif
    }

    #if os(tvOS)
    func tvOptions(for appearance: ColorScheme) -> [IconOption] {
        options.filter { $0.tvAppearance == appearance }
    }

    /// 以系统正在用的图案为准，只切换同一图案的明暗版本。彩蛋只有一个版本。
    func syncTVIcon(to scheme: ColorScheme) async {
        guard supportsAlternateIcons else { return }
        guard !isChangingIcon else {
            pendingTVScheme = scheme
            return
        }
        let live = liveIconName()
        let current = availableOptions.first { $0.alternateName == live } ?? options[0]
        let target = tvOptions(for: scheme).first { $0.tvDesign == current.tvDesign } ?? current
        if target.alternateName == live {
            if currentIconID != target.id { persist(target.id) }
            return
        }
        await setIcon(target)
    }
    #endif

    var availableOptions: [IconOption] { options + hiddenOptions }

    var supportsAlternateIcons: Bool {
        supportsIcons()
    }

    /// An icon selected by an older build can remain active after its asset is
    /// retired. Restore the primary icon once the app becomes active so the
    /// Home Screen and the in-app selection stay in sync after an upgrade.
    func restorePrimaryIconIfNeeded() async {
        guard supportsAlternateIcons, !isChangingIcon else { return }
        let live = liveIconName()
        if let option = availableOptions.first(where: { $0.alternateName == live }) {
            persist(option.id)
        } else {
            await setIcon(options[0])
        }
    }

    @discardableResult
    func setIcon(_ option: IconOption) async -> Bool {
        guard supportsAlternateIcons, !isChangingIcon, availableOptions.contains(option) else { return false }
        lastError = nil
        guard option.alternateName != liveIconName() else {
            persist(option.id)
            return true
        }
        isChangingIcon = true
        let succeeded: Bool
        do {
            try await changeIcon(option.alternateName)
            persist(option.id)
            succeeded = true
        } catch {
            // Reconcile with whatever the system actually has, in case the
            // call partially applied.
            let live = liveIconName()
            persist(availableOptions.first { $0.alternateName == live }?.id ?? "")
            lastError = error.localizedDescription
            succeeded = false
        }
        isChangingIcon = false
        #if os(tvOS)
        if let scheme = pendingTVScheme {
            pendingTVScheme = nil
            if succeeded || scheme != option.tvAppearance { await syncTVIcon(to: scheme) }
        }
        #endif
        return succeeded
    }

    private func persist(_ id: String) {
        currentIconID = id
        defaults.set(id, forKey: Self.storageKey)
        publishTintToWidget()
    }

    /// 图标选择和应用主题色相互独立。切换图标时仍刷新 widget，确保它立即
    /// 读取当前固定主题色，而不是把图标自身配色误写回主题。
    private func publishTintToWidget() {
        #if os(iOS)
        ThemeColorSettings.publishBaseAccentToWidget(
            ThemeColorSettings.shared.baseAccent
        )
        #endif
    }
}

#endif
