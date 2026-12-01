#if os(iOS) || os(macOS)
import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct SpokenWordTranscriptSelectionButton: View {
    let title: String
    let paragraphs: [SpokenWordTranscriptReadingPolicy.Paragraph]
    let palette: SpokenWordTranscriptPalette

    @State private var selection: SpokenWordTranscriptSelectionSheet.Document?

    var body: some View {
        Button {
            selection = .init(title: title, paragraphs: paragraphs)
        } label: {
            Image(systemName: "selection.pin.in.out")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(palette.text)
                .frame(width: 38, height: 38)
                .background(palette.controlFill, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(paragraphs.isEmpty)
        .opacity(paragraphs.isEmpty ? 0 : 1)
        .accessibilityHidden(paragraphs.isEmpty)
        .accessibilityLabel(Text("transcript_select_text"))
        #if os(macOS)
        .help(Text("transcript_select_text"))
        #endif
        .sheet(item: $selection) { document in
            SpokenWordTranscriptSelectionSheet(document: document)
        }
    }
}

struct SpokenWordTranscriptSelectionSheet: View {
    struct Document: Identifiable, Sendable {
        let id = UUID()
        let title: String
        let paragraphs: [SpokenWordTranscriptReadingPolicy.Paragraph]

        nonisolated func plainText() -> String {
            paragraphs.map { paragraph in
                guard let translation = paragraph.translation else { return paragraph.text }
                return paragraph.text + "\n" + translation
            }.joined(separator: "\n\n")
        }
    }

    let document: Document

    @Environment(\.dismiss) private var dismiss
    @State private var text: String?

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            MacSheetHeader(
                Text("transcript_select_text"),
                subtitle: Text(verbatim: document.title),
                onClose: { dismiss() }
            )
            documentView
        }
        .background(PMColor.bg)
        .frame(minWidth: 500, idealWidth: 620, minHeight: 420, idealHeight: 520)
        #else
        NavigationStack {
            documentView
                .navigationTitle(Text("transcript_select_text"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("done") { dismiss() }
                    }
                }
        }
        #endif
    }

    @ViewBuilder
    private var documentView: some View {
        Group {
            if let text {
                SpokenWordSelectableTranscript(text: text)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            guard text == nil else { return }
            let document = document
            let prepared = await Task.detached(priority: .userInitiated) { document.plainText() }.value
            guard !Task.isCancelled else { return }
            text = prepared
        }
    }
}

// The text stays fixed while the sheet is open, including when playback advances to the next chapter.
#if os(macOS)
struct SpokenWordSelectableTranscript: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        makeScrollView()
    }

    func updateNSView(_ view: NSScrollView, context: Context) {}

    func makeScrollView() -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        let textView = NSTextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = .width
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 20, height: 16)
        textView.font = .systemFont(ofSize: 15)
        textView.textColor = .labelColor
        textView.string = text
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        scrollView.documentView = textView
        return scrollView
    }
}
#else
private struct SpokenWordSelectableTranscript: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.isSelectable = true
        textView.backgroundColor = .clear
        textView.textContainerInset = UIEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        textView.font = .preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.textColor = .label
        textView.text = text
        textView.selectedRange = NSRange(location: 0, length: 0)
        return textView
    }

    func updateUIView(_ view: UITextView, context: Context) {}
}
#endif
#endif
