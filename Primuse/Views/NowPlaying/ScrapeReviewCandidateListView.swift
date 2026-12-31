import SwiftUI
import PrimuseKit

struct ScrapeReviewCandidateListView<OriginalCover: View>: View {
    let draft: ScrapeReviewDraft
    let originalLyrics: ScrapeReviewLyrics?
    let currentContext: ScrapeReviewContext
    let activeCandidateID: String?
    let loadingCandidateID: String?
    let busyNote: (ScrapeField) -> LocalizedStringKey?
    let images: ScrapeReviewImages
    let onSelectCandidate: (ScrapeReviewCandidate) -> Void
    let onSelectOption: (String?, ScrapeField) -> Void
    let showLyrics: (ScrapeReviewLyrics) -> Void
    var onEditMetadata: (() -> Void)? = nil
    @ViewBuilder var originalCover: () -> OriginalCover

    @State private var showsAllCandidates = false
    private let collapsedLimit = 4

    var body: some View {
        let candidates = draft.candidateItems
        let matchedID = draft.matchingCandidateID()
        VStack(alignment: .leading, spacing: 20) {
            if !candidates.isEmpty { candidatesCard(candidates, matchedID: matchedID) }
            ScrapeReviewCompactFieldsCard(
                draft: draft, originalLyrics: originalLyrics, currentContext: currentContext,
                activeCandidateID: activeCandidateID ?? matchedID, busyNote: busyNote, images: images,
                onSelectOption: onSelectOption, showLyrics: showLyrics, onEditMetadata: onEditMetadata, originalCover: originalCover
            )
        }
    }

    private func visibleCandidates(_ all: [ScrapeReviewCandidateItem], matchedID: String?) -> [ScrapeReviewCandidateItem] {
        guard !showsAllCandidates, all.count > collapsedLimit else { return all }
        let head = Array(all.prefix(collapsedLimit))
        guard let matchedID, !head.contains(where: { $0.id == matchedID }),
              let matched = all.first(where: { $0.id == matchedID }) else { return head }
        return [matched] + Array(all.prefix(collapsedLimit - 1))
    }

    private func candidatesCard(_ candidates: [ScrapeReviewCandidateItem], matchedID: String?) -> some View {
        let shown = visibleCandidates(candidates, matchedID: matchedID)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("scrape_candidates").font(.headline)
                Text(verbatim: "\(candidates.count)").font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary).padding(.horizontal, 7).padding(.vertical, 2).background(Capsule().fill(.tertiary.opacity(0.24)))
                Spacer()
                if candidates.count > collapsedLimit {
                    Button { showsAllCandidates.toggle() } label: {
                        Text(showsAllCandidates ? "update_show_less" : "see_all").font(.caption.weight(.medium))
                    }.buttonStyle(.plain).foregroundStyle(.tint)
                }
            }
            LazyVStack(spacing: 0) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { Divider().padding(.leading, 64) }
                    candidateRow(item, isMatched: matchedID == item.id, isLoading: loadingCandidateID == item.id)
                }
            }
            .background(.tertiary.opacity(0.24))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5) }
        }
    }

    private func candidateRow(_ item: ScrapeReviewCandidateItem, isMatched: Bool, isLoading: Bool) -> some View {
        Button {
            onSelectCandidate(item.candidate)
            showsAllCandidates = false
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.secondary.opacity(0.12))
                    if let cover = item.cover {
                        ScrapeReviewCoverImage(cover: cover, images: images, fills: true, allowsRetry: false).id(cover.url ?? item.id)
                    } else {
                        Image(systemName: "music.note").font(.body).foregroundStyle(.tertiary)
                    }
                    if isLoading {
                        RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.black.opacity(0.45))
                        ProgressView().controlSize(.mini).tint(.white)
                    }
                }
                .frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(verbatim: item.title).font(.subheadline.weight(isMatched ? .semibold : .medium)).lineLimit(1)
                        Spacer(minLength: 4)
                        if let duration = item.durationText {
                            Text(verbatim: duration).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    if let subtitle = item.metadataSubtitle {
                        Text(verbatim: subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    ScrapeSourceBadge(kind: .source(item.sourceName))
                }
                if isMatched { Image(systemName: "checkmark.circle.fill").font(.body).foregroundStyle(.tint) }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(isMatched ? AnyShapeStyle(Color.accentColor.opacity(0.08)) : AnyShapeStyle(Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isMatched ? .isSelected : [])
        .accessibilityIdentifier("scrape.review.candidate." + item.id)
    }
}

private struct ScrapeReviewCompactFieldsCard<OriginalCover: View>: View {
    let draft: ScrapeReviewDraft
    let originalLyrics: ScrapeReviewLyrics?
    let currentContext: ScrapeReviewContext
    let activeCandidateID: String?
    let busyNote: (ScrapeField) -> LocalizedStringKey?
    let images: ScrapeReviewImages
    let onSelectOption: (String?, ScrapeField) -> Void
    let showLyrics: (ScrapeReviewLyrics) -> Void
    var onEditMetadata: (() -> Void)? = nil
    @ViewBuilder var originalCover: () -> OriginalCover

    @State private var coverMeta: [String: ScrapeReviewCoverMeta] = [:]
    @State private var showsAllCovers = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("metadata").font(.headline)
                Spacer(minLength: 8)
                if let onEditMetadata {
                    ScrapeReviewEditButton(hasManualEdits: !draft.activeManualFields.isEmpty, action: onEditMetadata)
                }
            }
            VStack(spacing: 0) {
                ForEach(Array(draft.fields.enumerated()), id: \.element) { index, field in
                    if index > 0 { Divider().padding(.leading, 12) }
                    row(for: field).padding(.horizontal, 12).padding(.vertical, 10)
                }
            }
            .background(shape.fill(.tertiary.opacity(0.24)))
            .overlay { shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5) }
        }
    }

    @ViewBuilder private func row(for field: ScrapeField) -> some View {
        let choices = draft.choices(for: field)
        let selected = draft.choice(for: field)
        let fallback = draft.defaultOption(for: field, preferringCandidate: activeCandidateID)
        switch field {
        case .cover: coverRow(choices: choices, selected: selected, fallback: fallback)
        case .lyrics: lyricsRow(choices: choices, selected: selected, fallback: fallback)
        default: textRow(field: field, choices: choices, selected: selected, fallback: fallback)
        }
    }

    private func fieldLabel(_ field: ScrapeField) -> some View {
        HStack(spacing: 6) {
            Text(field.label).font(.caption.weight(.medium))
            if let note = busyNote(field) {
                ProgressView().controlSize(.mini)
                Text(note).font(.caption2).lineLimit(1)
            }
        }
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private func fieldToggle(_ field: ScrapeField, isOn: Binding<Bool>?) -> some View {
        if let isOn {
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel(Text(field.label))
                .accessibilityIdentifier("scrape.review.apply." + field.rawValue)
        }
    }

    private func fieldHeader(_ field: ScrapeField, isOn: Binding<Bool>?) -> some View {
        HStack {
            fieldLabel(field)
            Spacer(minLength: 6)
            fieldToggle(field, isOn: isOn)
        }
    }

    private func toggleBinding(for field: ScrapeField, selected: ScrapeReviewOption?, fallback: ScrapeReviewOption?) -> Binding<Bool>? {
        guard let target = selected ?? fallback else { return nil }
        return Binding(get: { selected != nil }, set: { onSelectOption($0 ? target.id : nil, field) })
    }

    private func textRow(field: ScrapeField, choices: [ScrapeReviewOption], selected: ScrapeReviewOption?, fallback: ScrapeReviewOption?) -> some View {
        let original = field.text(in: draft.original.scrapeFields)
        let display = selected ?? fallback
        let isOn = selected != nil
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    fieldLabel(field)
                    if let display {
                        if display.isManual {
                            Text("scrape_badge_manual").font(.caption2.weight(.medium))
                                .foregroundStyle(.tint).lineLimit(1)
                        } else {
                            let item = activeCandidateID.flatMap { draft.candidateItem(id: $0) }
                            let source = item?.optionIDs[field] == display.id ? item?.sourceName : display.source
                            Text(verbatim: source ?? String(localized: "cat_local")).font(.caption2)
                                .foregroundStyle(source.map { ScrapeSourcePalette.color(for: $0) } ?? Color.secondary).lineLimit(1)
                        }
                    }
                }
                if let display, case .text(let value) = display.value {
                    HStack(spacing: 5) {
                        Text(verbatim: original ?? "—").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Image(systemName: "arrow.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                        Text(verbatim: value).font(.subheadline.weight(isOn ? .medium : .regular)).foregroundStyle(isOn ? .primary : .secondary).lineLimit(2)
                    }
                } else {
                    Text(verbatim: original ?? "—").font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if choices.count > 1 { choiceMenu(field: field, choices: choices, selected: selected) }
            fieldToggle(field, isOn: toggleBinding(for: field, selected: selected, fallback: fallback))
        }
    }

    private func choiceMenu(field: ScrapeField, choices: [ScrapeReviewOption], selected: ScrapeReviewOption?) -> some View {
        Menu {
            Button { onSelectOption(nil, field) } label: {
                Text("scrape_review_keep")
                if selected == nil { Image(systemName: "checkmark") }
            }
            Divider()
            ForEach(choices) { option in
                Button { onSelectOption(option.id, field) } label: {
                    if case .text(let value) = option.value { Text(verbatim: value) }
                    Text(verbatim: optionDetail(option, field: field))
                    if selected?.id == option.id { Image(systemName: "checkmark") }
                }
            }
        } label: {
            HStack(spacing: 2) {
                Text(verbatim: "\(choices.count)").font(.caption2.weight(.semibold).monospacedDigit())
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
            }.foregroundStyle(.secondary).padding(.horizontal, 6).padding(.vertical, 3).background(Capsule().fill(.secondary.opacity(0.12)))
        }.accessibilityIdentifier("scrape.review.compact." + field.rawValue + ".menu")
    }

    private func coverRow(choices: [ScrapeReviewOption], selected: ScrapeReviewOption?, fallback: ScrapeReviewOption?) -> some View {
        let display = selected ?? fallback
        let isOn = selected != nil
        let box = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            fieldHeader(.cover, isOn: toggleBinding(for: .cover, selected: selected, fallback: fallback))
            HStack(spacing: 10) {
                VStack(spacing: 3) {
                    originalCover().frame(width: 52, height: 52).clipShape(box)
                    Text("scrape_badge_current").font(.caption2).foregroundStyle(.secondary)
                }
                if let display, case .cover(let cover) = display.value {
                    Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.tertiary)
                    ScrapeReviewCoverImage(cover: cover, images: images, fills: true) { coverMeta[display.id] = $0 }
                        .id(display.id).frame(width: 52, height: 52).clipShape(box)
                        .overlay { box.strokeBorder(isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.primary.opacity(0.1)), lineWidth: isOn ? 1.5 : 0.5) }
                        .opacity(isOn ? 1 : 0.45)
                    VStack(alignment: .leading, spacing: 3) {
                        ScrapeSourceBadge(option: display)
                        if let meta = coverMeta[display.id] { Text(verbatim: meta.label).font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1) }
                        if let sub = scrapeReviewSubtitle(display, field: .cover, current: currentContext) { Text(verbatim: sub).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if choices.count > 1 { coverChoicePicker(choices: choices, selected: selected) }
        }
    }

    @ViewBuilder private func coverChoicePicker(choices: [ScrapeReviewOption], selected: ScrapeReviewOption?) -> some View {
        Button { showsAllCovers.toggle() } label: {
            HStack(spacing: 4) {
                Text(showsAllCovers ? "update_show_less" : "see_all")
                Text(verbatim: "(\(choices.count))").monospacedDigit()
                Image(systemName: showsAllCovers ? "chevron.up" : "chevron.down").font(.caption2)
            }.font(.caption.weight(.medium))
        }.buttonStyle(.plain).foregroundStyle(.tint)
        if showsAllCovers {
            LazyVStack(spacing: 6) {
                ForEach(choices) { option in
                    if case .cover(let cover) = option.value {
                        Button { onSelectOption(option.id, .cover) } label: {
                            HStack(spacing: 8) {
                                ScrapeReviewCoverImage(cover: cover, images: images, fills: true, allowsRetry: false) { coverMeta[option.id] = $0 }
                                    .id(option.id).frame(width: 38, height: 38).clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        ScrapeSourceBadge(option: option)
                                        if let meta = coverMeta[option.id] { Text(verbatim: meta.label).font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1) }
                                    }
                                    if let sub = scrapeReviewSubtitle(option, field: .cover, current: currentContext) { Text(verbatim: sub).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                                }
                                Spacer(minLength: 4)
                                if selected?.id == option.id { Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint) }
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func lyricsRow(choices: [ScrapeReviewOption], selected: ScrapeReviewOption?, fallback: ScrapeReviewOption?) -> some View {
        let display = selected ?? fallback
        let shownLyrics: ScrapeReviewLyrics? = {
            if let selected, case .lyrics(let value) = selected.value { return value }
            if let originalLyrics { return originalLyrics }
            if let fallback, case .lyrics(let value) = fallback.value { return value }
            return nil
        }()
        return VStack(alignment: .leading, spacing: 8) {
            fieldHeader(.lyrics, isOn: toggleBinding(for: .lyrics, selected: selected, fallback: fallback))
            HStack(spacing: 6) {
                Text(verbatim: originalLyrics.map(lyricsSummary) ?? String(localized: "no_lyrics")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let display, case .lyrics(let value) = display.value {
                    Image(systemName: "arrow.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                    Text(verbatim: lyricsSummary(value)).font(.caption.weight(selected != nil ? .medium : .regular)).foregroundStyle(selected != nil ? .primary : .secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if let shownLyrics {
                    Button("scrape_lyrics_preview") { showLyrics(shownLyrics) }.font(.caption.weight(.medium)).buttonStyle(.borderless)
                        .accessibilityIdentifier("scrape.review.lyrics.preview")
                }
            }
            if let shownLyrics {
                Text(verbatim: shownLyrics.lines.prefix(2).map(\.text).joined(separator: "\n"))
                    .font(.caption)
                    .lineLimit(2)
            }
            if choices.count > 1 {
                LazyVStack(spacing: 0) {
                    ForEach(choices) { option in
                        if case .lyrics(let value) = option.value {
                            HStack(spacing: 8) {
                                Button { onSelectOption(option.id, .lyrics) } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: selected?.id == option.id ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(selected?.id == option.id ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                                        ScrapeSourceBadge(option: option)
                                        Text(verbatim: lyricsSummary(value)).font(.caption).foregroundStyle(.primary).lineLimit(1)
                                        Spacer(minLength: 4)
                                    }
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                Button { showLyrics(value) } label: {
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                        .font(.caption)
                                        .frame(width: 44, height: 44)
                                        .contentShape(Rectangle())
                                }
                                    .buttonStyle(.borderless).accessibilityLabel(Text("scrape_lyrics_preview"))
                            }
                        }
                    }
                }
            }
        }
    }

    private func optionDetail(_ option: ScrapeReviewOption, field: ScrapeField) -> String {
        let source = option.isManual
            ? String(localized: "scrape_badge_manual")
            : (option.source ?? String(localized: "cat_local"))
        return scrapeReviewSubtitle(option, field: field, current: currentContext).map { "\(source) · \($0)" } ?? source
    }

    private func lyricsSummary(_ lyrics: ScrapeReviewLyrics) -> String {
        let count = lyrics.summary.lineCount
        let base = lyrics.summary.isWordLevel ? String(localized: "lyrics_sources_summary_word \(count)")
            : lyrics.summary.isSynchronized ? String(localized: "lyrics_sources_summary_line \(count)")
            : String(localized: "lyrics_sources_summary_plain \(count)")
        var parts = [base]
        if let format = lyrics.format { parts.append(format) }
        if lyrics.lines.contains(where: { $0.manualTranslation != nil }) { parts.append(String(localized: "lyrics_translation_section")) }
        return parts.joined(separator: " · ")
    }
}
