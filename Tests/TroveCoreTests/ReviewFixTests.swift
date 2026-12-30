import Foundation
import Testing
@testable import TroveCore

@Suite struct ReviewFixTests {
    @Test func failedRestoreKeepsLocalData() throws {
        let dataDir = tempDir(), bad = tempDir()
        let s = try Store(directory: dataDir)
        try s.insert(textItem("prezioso"))
        s.close()
        try Data("non un database".utf8).write(to: bad.appendingPathComponent("trove.sqlite"))
        #expect(throws: (any Error).self) { try Backup.restore(from: bad, dataDir: dataDir) }
        #expect(try Store(directory: dataDir).count() == 1)
    }

    /// Un file vuoto supera `quick_check` ma non è un backup: senza la tabella `items` il ripristino si rifiuta.
    @Test func emptyBackupFileIsRejected() throws {
        let dataDir = tempDir(), bad = tempDir()
        let s = try Store(directory: dataDir)
        try s.insert(textItem("prezioso"))
        s.close()
        try Data().write(to: bad.appendingPathComponent("trove.sqlite"))
        #expect(throws: BackupError.backupCorrupted) { try Backup.restore(from: bad, dataDir: dataDir) }
        #expect(try Store(directory: dataDir).count() == 1)
    }

    @Test func truncatedBlobIsRecopied() throws {
        let dataDir = tempDir(), dest = tempDir()
        let s = try Store(directory: dataDir)
        try Data(repeating: 7, count: 100).write(to: s.blobsDir.appendingPathComponent("a.png"))
        try FileManager.default.createDirectory(at: dest.appendingPathComponent("blobs"), withIntermediateDirectories: true)
        try Data([7]).write(to: dest.appendingPathComponent("blobs/a.png")) // copia interrotta
        try Backup.run(store: s, to: dest)
        #expect(try Data(contentsOf: dest.appendingPathComponent("blobs/a.png")).count == 100)
        #expect(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("trove.sqlite.tmp").path))
    }

    @Test func pendingEnrichmentIds() throws {
        let s = try Store(directory: tempDir())
        let a = try s.insert(textItem("a"))
        let b = try s.insert(textItem("b"))
        s.update(ocr: nil, title: nil, tags: "x", embedding: nil, lang: nil, for: a)
        #expect(s.pendingEnrichmentIds() == [b])
    }

    /// Un elemento che non produce né tag né embedding (testo cortissimo, immagine senza testo) si arricchisce una volta sola.
    @Test func unenrichableItemIsNotPendingForever() async throws {
        let s = try Store(directory: tempDir())
        let id = try s.insert(textItem("ok"))
        #expect(s.pendingEnrichmentIds() == [id])
        await Enricher.enrich(s.get(id)!, store: s)
        #expect(s.pendingEnrichmentIds().isEmpty)
        #expect(s.get(id)?.embedding == nil)
    }

    /// «Arricchito, senza embedding» (lang vuoto) solo se non c'era nulla da calcolare: dopo un errore si riprova al prossimo avvio.
    @Test func failedEnrichmentIsRetried() {
        #expect(Enricher.lang(embedded: "it", basis: "ciao mondo", ocrFailed: false) == "it")
        #expect(Enricher.lang(embedded: nil, basis: "ok", ocrFailed: false) == "")          // troppo corto: niente da calcolare
        #expect(Enricher.lang(embedded: nil, basis: "ciao mondo", ocrFailed: false) == nil) // modello non disponibile ora
        #expect(Enricher.lang(embedded: nil, basis: "", ocrFailed: true) == nil)            // OCR in errore
    }

    /// Il modello ripeteva le parole dell'istruzione («argomento, sinonimi, professioni, luoghi, oggetti, categoria») come tag:
    /// cercare «luoghi» trovava tutta la cronologia. Non sono mai tag, e quelli già salvati si ripuliscono.
    @Test func promptWordsAreNotTags() throws {
        #expect(SemanticTagger.clean(["argomento", "sinonimi", "professioni", "luoghi", "oggetti", "categoria del testo", "latte", "pane"]) == ["latte", "pane"])
        #expect(SemanticTagger.clean(["categoria", "fattura"]) == ["fattura"])
        // su testi cortissimi anche l'istruzione inglese viene ripetuta
        #expect(SemanticTagger.clean(["topic", "synonyms", "professions", "places", "objects", "category", "link"]) == ["link"])

        let s = try Store(directory: tempDir())
        let dirty = try s.insert(textItem("comprare il latte")), echo = try s.insert(textItem("200×100")), fine = try s.insert(textItem("gita a Roma"))
        s.update(ocr: nil, title: nil, tags: "argomento, sinonimi, professioni, luoghi, oggetti, categoria, spesa, milk", embedding: nil, lang: "it", for: dirty)
        s.update(ocr: nil, title: nil, tags: "argomento, sinonimi, professioni, luoghi, oggetti, categoria", embedding: nil, lang: "it", for: echo)
        s.update(ocr: nil, title: nil, tags: "viaggio, travel", embedding: nil, lang: "it", for: fine)
        #expect(Set(s.ftsSearch("luoghi", limit: 10)) == [dirty, echo])
        #expect(s.cleanTags() == 2)
        #expect(s.ftsSearch("luoghi", limit: 10).isEmpty)
        #expect(s.ftsSearch("spesa", limit: 10) == [dirty])
        #expect(s.get(dirty)?.tags == "spesa, milk")
        #expect(s.get(echo)?.tags == nil)
        #expect(s.get(fine)?.tags == "viaggio, travel")
        #expect(s.cleanTags() == 0) // la seconda volta non c'è più nulla da fare
    }

    /// Dalla risposta del modello si toglie solo un'etichetta iniziale («it:», «topic:»): orari, URL e `c#` restano interi.
    @Test func tagParsingKeepsColonsAndSymbols() {
        #expect(SemanticTagger.parse("topic: art, Canvas, canvas, - brush.") == ["art", "canvas", "brush"])
        #expect(SemanticTagger.parse("it: uno, due\nen:one, two") == ["uno", "due", "one", "two"])
        #expect(SemanticTagger.parse("Ecco le parole chiave: casa, mare") == ["casa", "mare"])
        #expect(SemanticTagger.parse("treno delle 8:05, binario 7, 9:30") == ["treno delle 8:05", "binario 7", "9:30"])
        #expect(SemanticTagger.parse("c++, c#, f#, https://example.com/a") == ["c++", "c#", "f#", "https://example.com/a"])
        #expect(SemanticTagger.parse("- **bold**, \"quoted\", fine.") == ["bold", "quoted", "fine"])
    }

    @Test func corpusOmitsHeavyFieldsButGetHasThem() throws {
        let s = try Store(directory: tempDir())
        var it = textItem("rich", kind: .richText); it.rtf = Data([1, 2, 3]); it.html = "<b>rich</b>"
        let id = try s.insert(it)
        #expect(s.all().first?.rtf == nil)
        #expect(s.get(id)?.rtf == Data([1, 2, 3]))
        #expect(s.get(id)?.html == "<b>rich</b>")
    }

    @Test func searchStopsWhenCancelled() async throws {
        let s = try Store(directory: tempDir())
        let corpus = (0..<3000).map { i -> ClipItem in var c = textItem("riga \(i) lorem ipsum"); c.id = Int64(i); return c }
        let t = Task { () -> [ClipItem] in
            withUnsafeCurrentTask { $0?.cancel() }
            return Search.run(Query.parse("lorem"), store: s, corpus: corpus)
        }
        #expect(await t.value.isEmpty)
    }
}
