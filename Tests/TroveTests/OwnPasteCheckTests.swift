import Testing
@testable import Trove

/// Il ⌘V che Trove invia non passa dal monitor globale di `PasteGuard` (provato dal vivo): dopo un incolla in un
/// browser il controllo dei segreti va chiamato direttamente.
@MainActor
@Test func ownPasteIntoABrowserIsChecked() {
    #expect(PasteGuard.checksOwnPaste(target: "com.google.Chrome", redact: true))
    #expect(PasteGuard.checksOwnPaste(target: "com.apple.Safari", redact: true))
    #expect(!PasteGuard.checksOwnPaste(target: "com.google.Chrome", redact: false)) // opzione spenta
    #expect(!PasteGuard.checksOwnPaste(target: "com.apple.TextEdit", redact: true)) // non è un browser
    #expect(!PasteGuard.checksOwnPaste(target: nil, redact: true))
}
