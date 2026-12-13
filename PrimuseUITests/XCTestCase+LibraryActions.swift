import Vision
import XCTest

@MainActor
extension XCTestCase {
    func assertRevealedAction(_ title: String, in frame: CGRect, app: XCUIApplication, visible: Bool = true) throws {
        if app.buttons[title].firstMatch.isHittable {
            XCTAssertTrue(visible)
            return
        }
        // The song row can combine its accessibility children, hiding the rendered action from XCTest.
        let shot = try XCTUnwrap(app.screenshot().image.cgImage)
        let scale = CGFloat(shot.width) / app.frame.width
        let crop = try XCTUnwrap(shot.cropping(to: frame.applying(.init(scaleX: scale, y: scale))))
        let proof = XCTAttachment(image: UIImage(cgImage: crop))
        proof.name = title
        add(proof)
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        try VNImageRequestHandler(cgImage: crop).perform([request])
        let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .joined().replacingOccurrences(of: " ", with: "")
        XCTAssertEqual(text.contains(title), visible, "Unexpected visibility of \(title)")
    }
}

@MainActor
func dismissStoredSourceAuthenticationAlerts(in app: XCUIApplication) {
    let alert = app.alerts["音乐源登录失败"]
    guard alert.waitForExistence(timeout: 8) else { return }
    for _ in 0..<8 where alert.exists {
        alert.buttons["稍后"].tap()
    }
}
