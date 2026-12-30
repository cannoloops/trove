import AppKit
import Testing
@testable import Trove

@Suite struct PanelKeysTests {
    @Test func digitFromKeyCode() {
        #expect([18, 19, 20, 21, 23, 22, 26, 28, 25].map { PanelController.digit(keyCode: $0) } == Array(1...9))
        #expect(PanelController.digit(keyCode: 29) == nil) // 0
        #expect(PanelController.digit(keyCode: 9) == nil) // V
    }

    /// Il motivo del keyCode: con ⇧ premuto i caratteri dell'evento non sono più cifre.
    @Test func shiftDoesNotChangeDigit() throws {
        let e = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 18, keyDown: true))
        e.flags = [.maskCommand, .maskShift]
        let ns = try #require(NSEvent(cgEvent: e))
        #expect(Int(ns.charactersIgnoringModifiers ?? "") == nil)
        #expect(PanelController.digit(keyCode: ns.keyCode) == 1)
    }
}
