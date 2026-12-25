#if os(iOS)
@preconcurrency import CarPlay
import Foundation
import PrimuseKit

extension CarPlaySceneDelegate {
    /// Plays a folder (including descendants) by passing only catalog-ordered song IDs
    /// to `AudioPlayerService.play(queueIDs:)` instead of materializing a whole-library `[Song]`
    /// array. Uses a generation/cancellation token + `queueRequestToken` + connection guard so a
    /// slow folder load can never hijack playback after the user selects another track, leaves
    /// the folder, or disconnects CarPlay.
    func playFolder(nodeID: LibraryFolderNodeID, title: String, shuffled: Bool = false) {
        let library = AppServices.shared.musicLibrary
        let player = AppServices.shared.playerService
        let coordinator = CarPlayFolderPlaybackCoordinator.shared
        let requestGeneration = coordinator.beginRequest()
        let expectedConnection = connectionGeneration
        player.queueRequestToken &+= 1
        let expectedQueueToken = player.queueRequestToken

        let task = Task { @MainActor [weak self] in
            defer { coordinator.finishIfCurrent(requestGeneration) }
            guard let ids = await CarPlayFolderLibrary.shared.catalogSongIDs(in: nodeID, library: library) else {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  coordinator.isCurrent(requestGeneration),
                  self.interfaceController != nil,
                  self.connectionGeneration == expectedConnection,
                  player.queueRequestToken == expectedQueueToken else {
                return
            }
            guard !ids.isEmpty else {
                self.presentPlayFailureAlert(songTitle: title)
                return
            }
            let spokenWordIDs = library.spokenWordSongIDs
            let spokenWordOnly = !spokenWordIDs.isEmpty && ids.allSatisfy { spokenWordIDs.contains($0) }
            let effectiveShuffled = spokenWordOnly ? false : shuffled
            if !spokenWordOnly {
                player.shuffleEnabled = effectiveShuffled
            }
            self.presentPlayback(failureTitle: title) { player in
                await player.play(
                    queueIDs: ids,
                    order: effectiveShuffled ? .shuffled : .asGiven,
                    caller: "CarPlay"
                )
            }
        }
        coordinator.attach(task, generation: requestGeneration)
    }

    /// Cancels an in-flight folder playback load when the user pops out of a folder browser template.
    func handleFolderTemplateDisappeared(_ aTemplate: CPTemplate) {
        guard case .folder? = aTemplate.userInfo as? DetailContext else { return }
        let stillInStack = interfaceController?.templates.contains { $0 === aTemplate } ?? false
        if !stillInStack {
            CarPlayFolderLibrary.shared.cancelPendingFolderPlayback()
        }
    }
}
#endif
