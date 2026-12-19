import Foundation
import PrimuseKit

extension AppServices {
    private static var scheduledStartupDeferralLibraries: Set<ObjectIdentifier> = []

    static func enablePostLaunchStartupDeferrals(for library: MusicLibrary) {
        library.setStartupPlaylistResolutionDeferred(true)
        AlbumRecommendationService.shared.setStartupStabilizationDeferred(true)
    }

    static func schedulePostLaunchHeavyWorkRelease(for library: MusicLibrary) {
        let libraryID = ObjectIdentifier(library)
        guard scheduledStartupDeferralLibraries.insert(libraryID).inserted else { return }
        Task { @MainActor [weak library] in
            defer { scheduledStartupDeferralLibraries.remove(libraryID) }
            try? await Task.sleep(for: .milliseconds(2600))
            #if os(iOS) || os(macOS)
            await UserScrollActivityMonitor.shared.waitUntilSettled(maximumHold: 3)
            #endif
            if let library {
                library.setStartupPlaylistResolutionDeferred(false)
                library.schedulePlaylistPendingResolution(after: .milliseconds(200))
                library.scheduleCarriedMarksResolution(after: .milliseconds(900))
            }
            try? await Task.sleep(for: .seconds(1))
            #if os(iOS) || os(macOS)
            await UserScrollActivityMonitor.shared.waitUntilSettled(maximumHold: 3)
            #endif
            AlbumRecommendationService.shared.setStartupStabilizationDeferred(false)
        }
    }
}
