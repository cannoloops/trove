import Foundation
import Testing
@testable import TroveCore

func tempDir() -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("trove-test-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

/// Tempo lineare senza soglie in secondi, che dipendono dalla macchina: un input 4 volte più lungo deve costare
/// meno di 8 volte (lineare 4, quadratico 16). Si riprova perché gli altri test girano in parallelo.
func growsLinearly(from n: Int = 100_000, _ run: (Int) -> Void) -> Bool {
    func time(_ n: Int) -> Double { let t = Date(); run(n); return Date().timeIntervalSince(t) }
    for _ in 0..<3 {
        let small = time(n)
        if time(4 * n) < 8 * small + 0.05 { return true }
    }
    return false
}

func textItem(_ s: String, kind: ClipKind = .text, app: String? = nil, at: Date = Date()) -> ClipItem {
    ClipItem(kind: kind, text: s, sourceApp: app, createdAt: at, hash: Classifier.hash(Data(s.utf8)))
}

@Suite struct StoreTests {
    /// Un testo enorme non deve bloccare l'archivio: si indicizza solo l'inizio, il testo resta salvato per intero.
    @Test func hugeTextIsStoredWholeButIndexedOnlyAtTheStart() throws {
        let s = try Store(directory: tempDir())
        let n = Store.indexLimit
        let text = "iniziale " + String(repeating: "x ", count: n) + "codafinale"
        let id = try s.insert(textItem(text))
        s.update(ocr: nil, title: nil, tags: "etichettaunica", embedding: nil, lang: "", for: id)
        #expect(s.get(id)?.text == text) // incollabile per intero
        #expect(s.ftsSearch("iniziale", limit: 5) == [id])
        #expect(s.ftsSearch("etichettaunica", limit: 5) == [id]) // tag, OCR e titolo restano indicizzati
        #expect(s.ftsSearch("codafinale", limit: 5).isEmpty) // limite noto: oltre `indexLimit` la ricerca non arriva
    }

    /// Oltre il limite dell'indice il costo non segue più la lunghezza: un testo 4 volte più lungo costa meno di 2,5 volte
    /// (senza limite ne costava circa 5). Rapporto, non secondi; si riprova perché gli altri test girano in parallelo.
    @Test func hugeTextCostDoesNotGrowWithLength() throws {
        let s = try Store(directory: tempDir())
        func time(_ n: Int) throws -> Double {
            let text = (0..<n / 8).map { String($0 * 7919 % 9_999_991, radix: 36) }.joined(separator: " ") // trigrammi vari
            let t = Date()
            let id = try s.insert(textItem(text))
            s.update(ocr: nil, title: nil, tags: "uno, due", embedding: nil, lang: "", for: id)
            s.delete(id)
            return Date().timeIntervalSince(t)
        }
        var ok = false
        for _ in 0..<3 where !ok { ok = try time(8_000_000) < 2.5 * time(2_000_000) + 0.05 }
        #expect(ok)
    }

    @Test func dedupMovesToTop() throws {
        let s = try Store(directory: tempDir())
        let a = try s.insert(textItem("alpha", at: Date(timeIntervalSince1970: 100)))
        _ = try s.insert(textItem("beta", at: Date(timeIntervalSince1970: 200)))
        let a2 = try s.insert(textItem("alpha", at: Date(timeIntervalSince1970: 300)))
        #expect(a == a2)
        let r = s.all()
        #expect(r.map(\.text) == ["alpha", "beta"])
        #expect(s.count() == 2)
    }

    @Test func ftsMatchesOCRText() throws {
        let s = try Store(directory: tempDir())
        var img = textItem("", kind: .image)
        img.hash = "img1"
        let id = try s.insert(img)
        s.update(ocr: "Fattura Enel numero 4521", title: nil, embedding: nil, lang: nil, for: id)
        #expect(s.ftsSearch("enel", limit: 10) == [id])
    }

    @Test func shortQueryUsesLike() throws {
        let s = try Store(directory: tempDir())
        let id = try s.insert(textItem("ok va bene"))
        _ = try s.insert(textItem("niente"))
        #expect(s.ftsSearch("ok", limit: 10) == [id])
    }

    @Test func searchEscapesSpecialChars() throws {
        let s = try Store(directory: tempDir())
        let id = try s.insert(textItem("say \"hello\" (world) -x*"))
        for q in ["\"hello\"", "(world", "-x*", "\"", "AND OR NOT"] { _ = s.ftsSearch(q, limit: 10) }
        #expect(s.ftsSearch("\"hello\"", limit: 10) == [id])
    }

    @Test func deleteRemovesItemAndBlob() throws {
        let dir = tempDir()
        let s = try Store(directory: dir)
        let blob = s.blobsDir.appendingPathComponent("x.png")
        try Data([1, 2]).write(to: blob)
        var it = textItem("", kind: .image); it.hash = "h"; it.blobPath = "x.png"
        let id = try s.insert(it)
        s.delete(id)
        #expect(s.get(id) == nil)
        #expect(!FileManager.default.fileExists(atPath: blob.path))
    }

    @Test func embeddingRoundTrip() throws {
        let s = try Store(directory: tempDir())
        let id = try s.insert(textItem("v"))
        s.update(ocr: nil, title: "T", embedding: [0.5, -1, 2], lang: "it", for: id)
        let g = s.get(id)!
        #expect(g.embedding == [0.5, -1, 2])
        #expect(g.embeddingLang == "it")
        #expect(g.title == "T")
    }
}

@Suite struct StoreLookupTests {
    @Test func getByHash() throws {
        let s = try Store(directory: tempDir())
        let id = try s.insert(textItem("x"))
        #expect(s.get(byHash: Classifier.hash(Data("x".utf8)))?.id == id)
        #expect(s.get(byHash: "nope") == nil)
    }

    @Test func touchMovesToTop() throws {
        let s = try Store(directory: tempDir())
        let a = try s.insert(textItem("a", at: Date(timeIntervalSince1970: 1)))
        try s.insert(textItem("b", at: Date(timeIntervalSince1970: 2)))
        s.touch(a)
        #expect(s.all().first?.id == a)
    }

    /// Un carattere NUL nel testo copiato non deve troncare ciò che si salva né ciò che si cerca.
    @Test func textWithNulIsKeptWhole() throws {
        let s = try Store(directory: tempDir())
        let text = "abc\0def segreto"
        let id = try s.insert(textItem(text))
        #expect(s.get(id)?.text == text)
        #expect(s.all().first?.text == text)
        #expect(s.ftsSearch("segreto", limit: 5) == [id])
        #expect(Search.run(Query.parse("segreto"), store: s).map(\.id) == [id])
    }
}
