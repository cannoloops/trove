import Carbon.HIToolbox
import Testing
@testable import Trove

/// I layout si caricano per nome dall'elenco di quelli installati: il layout del sistema non cambia.
@MainActor @Suite struct KeyCodeTests {
    private func layout(_ id: String) -> TISInputSource? {
        (TISCreateInputSourceList([kTISPropertyInputSourceID as String: "com.apple.keylayout." + id] as CFDictionary, true)?
            .takeRetainedValue() as? [TISInputSource])?.first
    }

    @Test(arguments: [("US", 9, 6), ("French", 9, 13), ("German", 9, 16), ("Dvorak", 47, 44)])
    func pasteAndUndoFollowTheLayout(id: String, v: Int, z: Int) throws {
        let l = try #require(layout(id), "layout \(id) non disponibile")
        #expect(HotKey.keyCode(for: "v", layout: l, fallback: 9) == CGKeyCode(v))
        #expect(HotKey.keyCode(for: "z", layout: l, fallback: 6) == CGKeyCode(z))
    }

    @Test func fallsBackWithoutLayout() {
        #expect(HotKey.keyCode(for: "v", layout: nil, fallback: 9) == 9)
    }
}
