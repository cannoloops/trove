import Testing
@testable import Trove

@Suite struct PanelKeysTests {
    /// ⌘1…⌘9 dal codice fisico del tasto: con ⇧ premuto i caratteri dell'evento non sono più cifre.
    @Test func digitFromKeyCode() {
        #expect([18, 19, 20, 21, 23, 22, 26, 28, 25].map { PanelController.digit(keyCode: $0) } == Array(1...9))
        #expect([83, 84, 85, 86, 87, 88, 89, 91, 92].map { PanelController.digit(keyCode: $0) } == Array(1...9)) // tastierino
        #expect(PanelController.digit(keyCode: 29) == nil) // 0
        #expect(PanelController.digit(keyCode: 9) == nil) // V
    }
}
