#if os(macOS)
import AppKit

/// Retains itself for the lifetime of a macOS `NSSharingServicePicker` menu and any chosen
/// `NSSharingService`, invoking `onComplete` only after sharing finishes, fails, or the
/// user dismisses the picker without choosing a service.
@MainActor
final class MacShareSheetCoordinator: NSObject, NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    private static var active: [ObjectIdentifier: MacShareSheetCoordinator] = [:]

    private let onComplete: (() -> Void)?
    private let fallbackDelay: Duration
    private var didFinish = false
    private var fallbackTask: Task<Void, Never>?

    init(fallbackDelay: Duration = .seconds(60), onComplete: (() -> Void)?) {
        self.fallbackDelay = fallbackDelay
        self.onComplete = onComplete
        super.init()
    }

    static func present(items: [Any], onComplete: (() -> Void)?) {
        guard let view = NSApp.keyWindow?.contentView ?? NSApp.mainWindow?.contentView else {
            onComplete?()
            return
        }
        let coordinator = MacShareSheetCoordinator(onComplete: onComplete)
        coordinator.registerActive()
        let picker = NSSharingServicePicker(items: items)
        picker.delegate = coordinator
        picker.show(relativeTo: .zero, of: view, preferredEdge: .minY)
    }

    func registerActive() {
        Self.active[ObjectIdentifier(self)] = self
    }

    nonisolated func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        delegateFor sharingService: NSSharingService
    ) -> (any NSSharingServiceDelegate)? {
        self
    }

    nonisolated func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        didChoose service: NSSharingService?
    ) {
        let choseService = service != nil
        MainActor.assumeIsolated {
            handleDidChoose(choseService: choseService)
        }
    }

    nonisolated func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        MainActor.assumeIsolated { finish() }
    }

    nonisolated func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
        MainActor.assumeIsolated { finish() }
    }

    private func handleDidChoose(choseService: Bool) {
        if !choseService {
            finish()
        } else {
            // Some macOS sharing actions hand off to another app without invoking
            // `didShareItems` / `didFailToShareItems`; schedule a fallback cleanup.
            let delay = fallbackDelay
            fallbackTask?.cancel()
            fallbackTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: delay)
                self?.finish()
            }
        }
    }

    private func finish() {
        guard !didFinish else { return }
        didFinish = true
        fallbackTask?.cancel()
        fallbackTask = nil
        Self.active.removeValue(forKey: ObjectIdentifier(self))
        onComplete?()
    }
}
#endif
