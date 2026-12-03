#if os(iOS)
@preconcurrency import CarPlay
import PrimuseKit
import UIKit

/// CarPlay remembered podcast queue parity: lets drivers resume a saved podcast Up Next queue
/// after switching to music, audiobooks, or live radio.
extension CarPlaySceneDelegate {
    func podcastRememberedQueueSections(budget: inout Int) -> [CPListSection] {
        let player = AppServices.shared.playerService
        guard budget > 0, let summary = player.rememberedPodcastQueueSummary else { return [] }
        let detail = "\(String(localized: "up_next")) · \(summary.remainingCount)"
        let item = CPListItem(
            text: summary.lead.title,
            detailText: detail,
            image: Self.symbolImage("text.line.first.and.arrowtriangle.forward")
        )
        item.handler = { [weak self] _, completion in
            Task { @MainActor in
                let resumed = await AppServices.shared.playerService.resumeRememberedPodcastQueue()
                if resumed { self?.pushNowPlayingIfNeeded() }
                completion()
            }
        }
        budget -= 1
        return [CPListSection(
            items: [item],
            header: String(localized: "podcast_continue"),
            sectionIndexTitle: nil
        )]
    }
}
#endif
