import Foundation
import SQLite3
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

    /// Tag ed embedding nascono dal testo mascherato: finiscono in chiaro nel pannello, nell'indice e nel backup.
    @Test func tagsAndEmbeddingNeverSeeSecrets() {
        var it = textItem("https://bob:hunter22@example.com")
        it.ocr = "export DB_PASSWORD=Tramonto-Viola-42"
        it.title = "Pannello di amministrazione"
        let basis = Enricher.basis(for: it)
        #expect(!basis.contains("hunter22") && !basis.contains("Tramonto"))
        #expect(basis.contains("example.com") && basis.contains("Pannello di amministrazione")) // il resto serve alla ricerca
        #expect(Enricher.basis(for: textItem("  lista della spesa\n")) == "lista della spesa")
    }

    /// I tag salvati prima che il testo venisse mascherato possono contenere pezzi di segreti: una volta sola, gli elementi
    /// con un segreto e dei tag li perdono e tornano in coda di arricchimento. Gli altri non si toccano.
    @Test func secretItemsLoseOldTagsOnce() throws {
        let dir = tempDir(), s = try Store(directory: dir)
        let secret = try s.insert(textItem("https://bob:hunter22@example.com"))
        let plain = try s.insert(textItem("lista della spesa per sabato"))
        var shot = textItem("1200×800", kind: .image); shot.hash = "img"
        let image = try s.insert(shot)
        s.update(ocr: nil, title: nil, tags: "hunter, tagsegretoqq, link", embedding: [1, 2], lang: "it", for: secret)
        s.update(ocr: nil, title: nil, tags: "spesa, sabato", embedding: [1, 2], lang: "it", for: plain)
        s.update(ocr: "export DB_PASSWORD=Tramonto-Viola-42", title: nil, tags: "tramonto, viola, spiaqq", embedding: [1, 2], lang: "it", for: image)
        #expect(s.pendingEnrichmentIds().isEmpty)
        #expect(s.cleanTags() == 2)
        #expect(Set(s.pendingEnrichmentIds()) == [secret, image])
        #expect(s.get(secret)?.tags == nil && s.get(image)?.tags == nil)
        #expect(s.ftsSearch("hunter", limit: 5) == [secret]) // il testo resta cercabile, il tag no
        #expect(s.ftsSearch("tramonto", limit: 5) == [image]) // (qui è l'OCR)
        #expect(s.ftsSearch("viola", limit: 5) == [image])
        #expect(s.get(plain)?.tags == "spesa, sabato")
        // ad archivio aperto: i tag vecchi non restano nemmeno nei file (pagine liberate, WAL)
        for name in ["trove.sqlite", "trove.sqlite-wal"] {
            let bytes = (try? Data(contentsOf: dir.appendingPathComponent(name))) ?? Data()
            for word in ["tagsegretoqq", "spiaqq"] { #expect(bytes.range(of: Data(word.utf8)) == nil, "\(word) in \(name)") }
        }
        // una volta sola: i tag nuovi, nati dal testo mascherato, restano (anche riaprendo l'archivio)
        s.update(ocr: nil, title: nil, tags: "sito, link", embedding: [1, 2], lang: "it", for: secret)
        #expect(s.cleanTags() == 0)
        s.close()
        let again = try Store(directory: dir)
        #expect(again.cleanTags() == 0)
        #expect(again.get(secret)?.tags == "sito, link")
    }

    /// La pulizia lavora a blocchi e tra uno e l'altro lascia l'archivio: chi legge nel frattempo non aspetta la fine
    /// (con `budget` 0 ogni blocco corregge un solo elemento, così il test non dipende dalla velocità della macchina).
    @Test func cleanTagsReleasesTheStoreBetweenChunks() throws {
        final class Seen: @unchecked Sendable { let lock = NSLock(); var counts = Set<Int>(); var stop = false }
        let s = try Store(directory: tempDir()), seen = Seen()
        let ids = try (0..<60).map { try s.insert(textItem("https://bob:hunter\($0)x9@example.com/\($0)")) }
        for id in ids { s.update(ocr: nil, title: nil, tags: "hunter, sito", embedding: [1, 2], lang: "it", for: id) }
        let reader = Thread {
            while !seen.lock.withLock({ seen.stop }) { let n = s.pendingEnrichmentIds().count; seen.lock.withLock { _ = seen.counts.insert(n) } }
        }
        reader.start()
        #expect(s.cleanTags(budget: 0) == 60)
        seen.lock.withLock { seen.stop = true }
        #expect(seen.lock.withLock { seen.counts.contains { $0 > 0 && $0 < 60 } }) // stati intermedi: l'archivio non era bloccato
        #expect(s.pendingEnrichmentIds().count == 60 && s.cleanTags() == 0)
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

    /// Dopo un aggiornamento la ricerca trova ciò che è cambiato e non ciò che è stato tolto; la pulizia dei tag, che sospende
    /// la cancellazione sicura dell'indice, la riattiva e non lascia nell'indice nulla degli elementi poi cancellati.
    @Test func updatesKeepTheIndexAlignedAndLeaveNoResidue() throws {
        let dir = tempDir(), s = try Store(directory: dir)
        func sql(_ q: String) -> Int {
            var db: OpaquePointer?, st: OpaquePointer?
            sqlite3_open(dir.appendingPathComponent("trove.sqlite").path, &db); defer { sqlite3_close(db) }
            sqlite3_prepare_v2(db, q, -1, &st, nil); defer { sqlite3_finalize(st) }
            return sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int64(st, 0)) : -1
        }
        let ids = try (0..<200).map { try s.insert(textItem("appunto numero \($0) con parole diverse quarzo\($0)x")) }
        for id in ids { s.update(ocr: "scontrino\(id)x", title: "titolo\(id)x", tags: "luoghi, categoria, spesa\(id)x", embedding: nil, lang: "it", for: id) }
        for word in ["quarzo7x", "scontrino\(ids[7])x", "titolo\(ids[7])x", "spesa\(ids[7])x"] { #expect(s.ftsSearch(word, limit: 5) == [ids[7]], "\(word)") }
        s.update(ocr: nil, title: nil, embedding: [1, 2], lang: "it", for: ids[7]) // nulla di cercabile: l'indice resta com'è
        #expect(s.ftsSearch("scontrino\(ids[7])x", limit: 5) == [ids[7]])
        s.update(ocr: "ricevuta", title: nil, embedding: nil, lang: nil, for: ids[7])
        #expect(s.ftsSearch("scontrino\(ids[7])x", limit: 5).isEmpty)
        #expect(s.ftsSearch("ricevuta", limit: 5) == [ids[7]])

        #expect(s.cleanTags() == 200)
        #expect(s.ftsSearch("categoria", limit: 5).isEmpty)
        #expect(s.ftsSearch("spesa\(ids[9])x", limit: 5) == [ids[9]])
        #expect(sql("SELECT v FROM fts_config WHERE k='secure-delete'") == 1)
        for id in ids { s.delete(id) }
        #expect(sql("SELECT sum(length(block)) FROM fts_data") < 2000) // con le voci vecchie ancora nell'indice sarebbero decine di migliaia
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
