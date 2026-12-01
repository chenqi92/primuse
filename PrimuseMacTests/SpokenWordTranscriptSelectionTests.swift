import AppKit
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class SpokenWordTranscriptSelectionTests: XCTestCase {
    func testCopyUsesOnlyTheSelectedRangeAcrossParagraphs() throws {
        let policy = SpokenWordTranscriptReadingPolicy.self
        let cues = [
            policy.Cue(text: "雾散后，灯塔亮了。", start: 2, translation: "The lighthouse lit up."),
            policy.Cue(text: "船继续向北。🌊", start: 14),
        ]
        let document = SpokenWordTranscriptSelectionSheet.Document(
            title: "潮水往北",
            paragraphs: policy.paragraphs(from: cues, mode: .perCue)
        )
        let scrollView = SpokenWordSelectableTranscript(text: document.plainText()).makeScrollView()
        let textView = try XCTUnwrap(scrollView.documentView as? NSTextView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 420),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        defer { window.close() }
        XCTAssertTrue(window.makeFirstResponder(textView))
        window.layoutIfNeeded()
        textView.textLayoutManager?.textViewportLayoutController.layoutViewport()

        XCTAssertFalse(textView.isEditable)
        XCTAssertTrue(textView.isSelectable)
        XCTAssertNotNil(textView.textLayoutManager)
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertEqual(textView.string, "雾散后，灯塔亮了。\nThe lighthouse lit up.\n\n船继续向北。🌊")

        let expected = "灯塔亮了。\nThe lighthouse lit up.\n\n船继续"
        let range = (textView.string as NSString).range(of: expected)
        XCTAssertNotEqual(range.location, NSNotFound)
        textView.setSelectedRange(range)
        XCTAssertEqual(textView.selectedRange(), range)

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(textView.writeSelection(to: pasteboard, types: textView.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), expected)
    }
}
