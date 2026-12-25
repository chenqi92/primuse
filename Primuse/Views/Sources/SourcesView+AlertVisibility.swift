import SwiftUI

/// Coordinates `SourcesContentView` alerts with `AppAlertCoordinator` so `.sourceOperation`
/// alerts are never enqueued while covered by `SourceDetailPage`, a modal sheet, or an inactive tab.
///
/// Leaving an unpresentable `.sourceOperation` request active in `AppAlertCoordinator` would
/// permanently deadlock all app-wide coordinated alerts (including SSL/HTTP trust dialogs).
@MainActor
enum SourcesAlertVisibilityPolicy {
    static func canPresentAlert(
        isPageVisible: Bool,
        hasNavigationDestination: Bool,
        hasPresentedSheet: Bool
    ) -> Bool {
        isPageVisible && !hasNavigationDestination && !hasPresentedSheet
    }

    static func handleAlertIDChange(
        previousID: String?,
        currentID: String?,
        canPresent: Bool,
        coordinator: AppAlertCoordinator = .shared
    ) {
        if let previousID, previousID != currentID {
            coordinator.cancel(.sourceOperation(previousID))
        }
        if let currentID, previousID != currentID, canPresent {
            coordinator.enqueue(.sourceOperation(currentID))
        }
    }

    static func handleVisibilityChange(
        canPresent: Bool,
        alertID: String?,
        coordinator: AppAlertCoordinator = .shared
    ) {
        guard let alertID else { return }
        if canPresent {
            coordinator.enqueue(.sourceOperation(alertID))
        } else {
            coordinator.cancel(.sourceOperation(alertID))
        }
    }
}

struct SourcesAlertCoordinationModifier: ViewModifier {
    let canPresent: Bool
    let alertID: String?
    let onCanPresent: () -> Void
    let onAppear: () -> Void
    let onDisappear: () -> Void

    func body(content: Content) -> some View {
        content
            .onAppear {
                onAppear()
            }
            .onChange(of: canPresent) { _, active in
                SourcesAlertVisibilityPolicy.handleVisibilityChange(canPresent: active, alertID: alertID)
                if active { onCanPresent() }
            }
            .onDisappear {
                if let alertID { AppAlertCoordinator.shared.cancel(.sourceOperation(alertID)) }
                onDisappear()
            }
            .onChange(of: alertID, initial: true) { previousID, currentID in
                SourcesAlertVisibilityPolicy.handleAlertIDChange(
                    previousID: previousID,
                    currentID: currentID,
                    canPresent: canPresent
                )
            }
    }
}
