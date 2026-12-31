import SwiftUI
import PrimuseKit

/// 智能歌单页上讲这张歌单怎么来的那几样:编辑页、没有匹配时的说明、规则或描述的一行摘要。
extension SmartPlaylistDetailView {
    @ViewBuilder
    func editor(for smart: SmartPlaylist) -> some View {
        if smart.effectiveKind == .ai {
            AIPlaylistEditorView(existing: smart)
        } else {
            SmartPlaylistEditorView(existing: smart)
        }
    }

    func emptyDescriptionKey(for smart: SmartPlaylist) -> LocalizedStringKey {
        smart.effectiveKind == .ai
            ? "ai_playlist_no_suggestions"
            : "smart_playlist_no_matches_desc"
    }

    func playlistSummary(_ smart: SmartPlaylist) -> String {
        if let description = smart.descriptionText, !description.isEmpty { return description }
        if smart.effectiveKind == .ai {
            if smart.descriptionText == "" { return String(localized: "ai_smart_playlists_section") }
            guard let prompt = smart.aiConfiguration?.lastPrompt, !prompt.isEmpty else {
                return String(localized: "ai_smart_playlists_section")
            }
            return String(
                format: String(localized: "ai_playlist_prompt_summary_format"),
                prompt
            )
        }
        return rulesSummary(smart)
    }

    private func rulesSummary(_ smart: SmartPlaylist) -> String {
        let groups = smart.effectiveRuleGroups
        if groups.isEmpty {
            return String(localized: "smart_playlist_no_rules")
        }
        return groups.map { group in
            let join = group.combinator == .and
                ? String(localized: "smart_playlist_combinator_and")
                : String(localized: "smart_playlist_combinator_or")
            let body = group.rules
                .map { ruleLabel($0) }
                .joined(separator: " \(join) ")
            if group.isExcluded {
                return "\(String(localized: "smart_rule_group_excluded")): \(body)"
            }
            return body
        }
        .joined(separator: " · ")
    }

    private func ruleLabel(_ rule: SmartPlaylistRule) -> String {
        let field = fieldLabel(rule.field)
        let op = opLabel(rule.op)
        return "\(field) \(op) \(rule.field == .rating ? SmartRatingText.summary(of: rule) : rule.value)"
    }

    private func fieldLabel(_ field: SmartPlaylistField) -> String {
        String(localized: LocalizedStringResource(stringLiteral: "smart_field_\(field.rawValue)"))
    }

    private func opLabel(_ op: SmartPlaylistOperator) -> String {
        switch op {
        case .equals: return "="
        case .notEquals: return "≠"
        case .contains: return "⊇"
        case .notContains: return "⊉"
        case .greaterThan: return ">"
        case .lessThan: return "<"
        case .between: return "∈"
        }
    }

    // MARK: - Playback

    func playAll(shuffled: Bool = false) {
        guard NavigationTransitionPlaybackGate.allowsPlayback(for: .smartPlaylist, id: smartPlaylistID) else { return }
        let playable = matched.filteredPlayable().skippingDisliked(library.dislikedSongIDs)
        let queue = shuffled ? player.shufflePlayOrder(playable) : playable
        guard !queue.isEmpty else {
            if matchedCache.showsFailure { LibraryReadFailureNotice.show() }
            return
        }
        if shuffled { player.shuffleEnabled = true }
        SiriMediaInteractionDonor.donate(.playlist(id: smartPlaylistID), shuffled: shuffled)
        Task { await player.play(queue: queue, startingAt: 0, recentItem: .init(kind: .playlist, entityID: smartPlaylistID)) }
    }

    func playSong(_ song: Song) {
        guard NavigationTransitionPlaybackGate.allowsPlayback(for: .smartPlaylist, id: smartPlaylistID) else { return }
        let queue = matched.filteredPlayable().skippingDisliked(library.dislikedSongIDs, keeping: song.id)
        guard let index = queue.firstIndex(where: { $0.id == song.id }) else { return }
        SiriMediaInteractionDonor.donate(.playlist(id: smartPlaylistID), shuffled: false)
        Task { await player.play(queue: queue, startingAt: index, startsAtChosenSong: true, recentItem: .init(kind: .playlist, entityID: smartPlaylistID)) }
    }
}
