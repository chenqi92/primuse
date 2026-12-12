import Foundation
import Testing
@testable import PrimuseKit

/// `#expect` 会把被测的调用拆进闭包、按不可变值传进去,改栈的调用(`present` / `pop`)要先在外面做完再断言。
@Suite struct TVPlayerHostStackTests {
    private let root = UUID()
    private let album = UUID()
    private let artist = UUID()

    @Test func withOnlyTheRootTheRootPresents() {
        var stack = TVPlayerHostStack()
        stack.push(root)
        let result = stack.present()
        #expect(result == .presented)
        #expect(stack.isPresented)
        #expect(stack.shouldPresent(hostID: root))
        #expect(!stack.shouldPresent(hostID: album))
        #expect(stack.focusRequest == TVPlayerFocusRequest(serial: 1, focus: .primary))
    }

    @Test func presentingLocksTheTopmostPage() {
        var stack = TVPlayerHostStack()
        stack.push(root)
        stack.push(artist)
        stack.push(album)
        stack.present()
        #expect(stack.presenter == album)
        #expect(stack.shouldPresent(hostID: album))
        #expect(!stack.shouldPresent(hostID: root))
        #expect(!stack.shouldPresent(hostID: artist))
    }

    @Test func pagesOpenedFromThePlayerDoNotMoveIt() {
        var stack = TVPlayerHostStack()
        stack.push(root)
        stack.push(album)
        stack.present()
        let options = UUID()
        stack.push(options)
        #expect(stack.hosts.last == options)
        #expect(stack.shouldPresent(hostID: album))
        #expect(!stack.shouldPresent(hostID: options))
        // 那一页关掉:播放页还在原处。
        let poppedPresenter = stack.pop(options)
        #expect(!poppedPresenter)
        #expect(stack.isPresented)
        #expect(stack.shouldPresent(hostID: album))
    }

    @Test func presentingAgainOnlyRefocuses() {
        var stack = TVPlayerHostStack()
        stack.push(root)
        stack.push(album)
        stack.present()
        stack.push(UUID())
        let result = stack.present(focus: .scrubber)
        #expect(result == .refocused)
        #expect(stack.presenter == album)
        #expect(stack.focusRequest == TVPlayerFocusRequest(serial: 2, focus: .scrubber))
        // 同一种焦点再要一次,序号照样往上加,播放页认得出是新的请求。
        stack.present(focus: .scrubber)
        #expect(stack.focusRequest == TVPlayerFocusRequest(serial: 3, focus: .scrubber))
    }

    @Test func losingThePresenterResetsThePlayer() {
        var stack = TVPlayerHostStack()
        stack.push(root)
        stack.push(album)
        stack.present()
        let poppedPresenter = stack.pop(album)
        #expect(poppedPresenter)
        #expect(!stack.isPresented)
        #expect(stack.presenter == nil)
        #expect(!stack.shouldPresent(hostID: album))
        #expect(!stack.shouldPresent(hostID: root))
        // 下一次开播由此刻的栈顶(根)弹出。
        let next = stack.present()
        #expect(next == .presented)
        #expect(stack.presenter == root)
    }

    @Test func reappearingHostMovesToTheTop() {
        var stack = TVPlayerHostStack()
        stack.push(root)
        stack.push(album)
        stack.push(root)
        #expect(stack.hosts == [album, root])
        stack.pop(UUID())
        #expect(stack.hosts == [album, root])
    }

    @Test func nothingPresentsBeforeTheRootAppears() {
        var stack = TVPlayerHostStack()
        let result = stack.present()
        #expect(result == .ignored)
        #expect(!stack.isPresented)
        #expect(stack.focusRequest.serial == 0)
    }

    @Test func dismissKeepsTheFocusSerialGoing() {
        var stack = TVPlayerHostStack()
        stack.push(root)
        stack.present(focus: .scrubber)
        stack.dismiss()
        #expect(!stack.isPresented)
        #expect(!stack.shouldPresent(hostID: root))
        stack.present()
        #expect(stack.focusRequest == TVPlayerFocusRequest(serial: 2, focus: .primary))
    }
}
