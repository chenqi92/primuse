import PrimuseKit
import SwiftUI

enum LyricsEditorDismissDecision: Equatable, Sendable {
    case dismissImmediately
    case confirmDiscard
}

enum LyricsEditorDismissPolicy {
    static func hasUnsavedChanges(
        currentDocument: LyricsEditorDocument,
        originalDocument: LyricsEditorDocument,
        hasDirtyVersionDrafts: Bool = false,
        hasPendingPasteDraft: Bool = false,
        hasLiveWritingDraft: Bool = false
    ) -> Bool {
        if !currentDocument.hasSameContent(as: originalDocument) {
            return true
        }
        return hasDirtyVersionDrafts || hasPendingPasteDraft || hasLiveWritingDraft
    }

    static func decisionForCancel(hasUnsavedChanges: Bool) -> LyricsEditorDismissDecision {
        hasUnsavedChanges ? .confirmDiscard : .dismissImmediately
    }
}

#if os(macOS)
extension LyricsEditorView {
    var hasDirtyVersionDrafts: Bool {
        let activeID = openedVersion?.entry.id
        for (id, draft) in versionDrafts where id != activeID {
            let currentFingerprint = LyricsDocumentFingerprint(lines: draft.document.lyricLines())
            if let initial = initialVersionDraftFingerprints[id] {
                if currentFingerprint != initial { return true }
            } else if !draft.document.hasSameContent(as: draft.baseline) {
                return true
            }
        }
        return false
    }

    var hasUnsavedChanges: Bool {
        LyricsEditorDismissPolicy.hasUnsavedChanges(
            currentDocument: document,
            originalDocument: originalDocument,
            hasDirtyVersionDrafts: hasDirtyVersionDrafts,
            hasPendingPasteDraft: pasteDraft != nil,
            hasLiveWritingDraft: isLiveWriting && !liveDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
    }

    func requestMacCancel() {
        switch LyricsEditorDismissPolicy.decisionForCancel(hasUnsavedChanges: hasUnsavedChanges) {
        case .dismissImmediately:
            dismiss()
        case .confirmDiscard:
            showDiscardConfirm = true
        }
    }

    var macContainer: some View {
        VStack(spacing: 0) {
            macTitleBar
                .fixedSize(horizontal: false, vertical: true)
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
            HStack(spacing: 0) {
                macModeRail
                Rectangle().fill(PMColor.divider).frame(width: 0.5)
                editorStack
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxHeight: .infinity)
            .clipped()
            Rectangle().fill(PMColor.divider).frame(height: 0.5)
            macFooter
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 820, height: 680)
        .background(PMColor.bg)
        .foregroundStyle(PMColor.text)
        .interactiveDismissDisabled(hasUnsavedChanges)
        .confirmationDialog(
            String(localized: "lyrics_editor_unstamped_warning_title"),
            isPresented: $showUnstampedWarning,
            titleVisibility: .visible
        ) { unstampedWarningActions } message: { unstampedWarningMessage }
        .confirmationDialog(
            String(localized: "lyrics_editor_clear_confirm_title"),
            isPresented: $showClearConfirm,
            titleVisibility: .visible
        ) {
            Button(String(localized: "lyrics_editor_clear_all"), role: .destructive) {
                clearAllLyricsDocument()
            }
            Button(String(localized: "cancel"), role: .cancel) {}
        }
        .confirmationDialog(
            String(localized: "lyrics_sources_discard_title"),
            isPresented: $showDiscardConfirm,
            titleVisibility: .visible
        ) {
            Button(String(localized: "lyrics_sources_discard"), role: .destructive) {
                dismiss()
            }
            Button(String(localized: "cancel"), role: .cancel) {}
        }
        .sheet(isPresented: $showShiftPanel) { shiftPanel }
        .sheet(isPresented: $showSourceEditor) { sourceEditorSheet }
    }

    var macTitleBar: some View {
        HStack(spacing: PMSpace.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "lyrics_editor_title"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                Text(
                    "\(song.title) · \(library.artistDisplayName(for: song) ?? String(localized: "unknown_artist"))"
                )
                    .font(PMFont.caption)
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(1)
            }
            Spacer()
            if intelligence.canAlignLyrics(of: song), !document.lines.isEmpty {
                Button { alignmentDraft = LyricAlignmentDraft(document: document) } label: {
                    Label(String(localized: "lyric_alignment_title"), systemImage: "text.word.spacing")
                        .font(PMFont.bodyM)
                        .foregroundStyle(PMColor.textMuted)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(PMColor.glassBtn, in: .rect(cornerRadius: PMRadius.s))
                        .overlay {
                            RoundedRectangle(cornerRadius: PMRadius.s, style: .continuous)
                                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
                        }
                }
                .buttonStyle(.plain)
                .disabled(isTranscribingAudio)
                .accessibilityIdentifier("lyrics.editor.smartAlign")
            }
            if canTranscribeSongAudio {
                Button {
                    requestAudioTranscription()
                } label: {
                    HStack(spacing: 6) {
                        if isTranscribingAudio {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "waveform.badge.mic")
                        }
                        Text(String(localized: isTranscribingAudio
                                    ? "ai_audio_transcription_working"
                                    : "ai_audio_transcription_action"))
                    }
                    .font(PMFont.bodyM)
                    .foregroundStyle(PMColor.brand)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(PMColor.brand.opacity(0.12), in: .rect(cornerRadius: PMRadius.s))
                }
                .buttonStyle(.plain)
                .disabled(isTranscribingAudio)
            }
            Group {
                Button {
                    showLyricsSources()
                } label: {
                    Label(
                        String(localized: "lyrics_sources_title"),
                        systemImage: "doc.on.doc"
                    )
                    .font(PMFont.bodyM)
                    .foregroundStyle(PMColor.textMuted)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(PMColor.glassBtn, in: .rect(cornerRadius: PMRadius.s))
                }
                .buttonStyle(.plain)
                .disabled(isTranscribingAudio)
            }
            Button {
                openSourceEditor()
            } label: {
                Label(
                    String(localized: "lyrics_editor_mode_lrc_text"),
                    systemImage: "chevron.left.forwardslash.chevron.right"
                )
                .font(PMFont.bodyM)
                .foregroundStyle(document.canOpenDirectlyAsELRCSource ? PMColor.textMuted : PMColor.textFaint)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(PMColor.glassBtn, in: .rect(cornerRadius: PMRadius.s))
            }
            .buttonStyle(.plain)
            .disabled(isTranscribingAudio)

            editorActionsMenu
        }
        .padding(.horizontal, PMSpace.m16)
        .padding(.vertical, PMSpace.s10)
    }

    var macModeRail: some View {
        VStack(alignment: .leading, spacing: PMSpace.s) {
            macModeButton(.text, systemImage: "text.alignleft")
            macModeButton(.timing, systemImage: "stopwatch")

            Rectangle().fill(PMColor.divider).frame(height: 0.5)
                .padding(.vertical, PMSpace.s)

            Text(String(
                format: String(localized: "lyrics_editor_line_summary %lld %lld"),
                document.lines.count,
                document.stampedCount
            ))
            .font(PMFont.caption)
            .foregroundStyle(PMColor.textMuted)

            if skippedTimingLineCount > 0 {
                Text(String(
                    format: String(localized: "lyrics_editor_timing_skipped_info %lld"),
                    skippedTimingLineCount
                ))
                .font(PMFont.captionS)
                .foregroundStyle(PMColor.textFaint)
            }

            Spacer()
        }
        .padding(PMSpace.m14)
        .frame(width: 156)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(PMColor.bgElev.opacity(0.56))
    }

    func macModeButton(_ target: Mode, systemImage: String) -> some View {
        Button {
            modeBinding.wrappedValue = target
        } label: {
            Label(
                String(localized: target == .text ? "lyrics_editor_mode_text" : "lyrics_editor_mode_timing"),
                systemImage: systemImage
            )
            .font(PMFont.bodyM)
            .foregroundStyle(mode == target ? PMColor.text : PMColor.textMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(
                mode == target ? PMColor.brand.opacity(0.18) : Color.clear,
                in: .rect(cornerRadius: PMRadius.m)
            )
            .overlay {
                RoundedRectangle(cornerRadius: PMRadius.m, style: .continuous)
                    .strokeBorder(mode == target ? PMColor.brand.opacity(0.45) : Color.clear, lineWidth: 0.5)
            }
        }
        .buttonStyle(.plain)
    }

    var macFooter: some View {
        HStack(spacing: PMSpace.s10) {
            stampProgressLabel
            Spacer()
            Button(String(localized: "cancel"), action: requestMacCancel)
                .font(PMFont.bodyM)
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .padding(.horizontal, 14)
                .frame(height: 26)
                .accessibilityIdentifier("lyrics.editor.cancel")

            if offersNewVersion {
                Button {
                    requestNewVersionCommit()
                } label: {
                    Text(String(localized: "lyrics_version_save_as_new"))
                        .font(PMFont.bodyM)
                        .foregroundStyle(PMColor.text)
                        .padding(.horizontal, 12)
                        .frame(height: 26)
                        .background(PMColor.glassBtn, in: .rect(cornerRadius: PMRadius.s))
                }
                .buttonStyle(.plain)
                .disabled(isTranscribingAudio || versionBusy)
                .help(String(localized: "lyrics_version_save_as_new_hint"))
            }

            Button {
                requestReplacingCommit()
            } label: {
                Text(String(localized: "done"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(height: 26)
                    .padding(.horizontal, 16)
                    .background(PMColor.brand, in: .rect(cornerRadius: PMRadius.s))
            }
            .buttonStyle(.plain)
            .disabled(isTranscribingAudio || versionBusy)
            .opacity(isTranscribingAudio || versionBusy ? 0.5 : 1)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("lyrics.editor.done")
        }
        .padding(.horizontal, PMSpace.l24)
        .padding(.vertical, PMSpace.m)
    }
}
#endif
