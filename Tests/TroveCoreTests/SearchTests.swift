import AppKit
import Foundation
import Testing
@testable import TroveCore

@Suite struct SearchTests {
    @Test func parseFilters() {
        let q = Query.parse("type:image app:Safari fattura oggi", now: Date(timeIntervalSince1970: 1_000_000))
        #expect(q.kinds == [.image])
        #expect(q.app == "safari")
        #expect(q.text == "fattura")
        #expect(q.since == Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_000_000)))
        #expect(Query.parse("tipo:link settimana").kinds == [.link])
        #expect(Query.parse("tipo:link settimana").since != nil)
        #expect(Query.parse("type:nonsense ciao").text == "type:nonsense ciao")
    }

    @Test func fuzzyTypoFinds() throws {
        let s = try Store(directory: tempDir())
        try s.insert(textItem("apple pie recipe"))
        try s.insert(textItem("banana bread"))
        for typo in ["aple", "appel", "recpie", "APPLE"] {
            let r = Search.run(Query.parse(typo), store: s)
            #expect(r.first?.text == "apple pie recipe", "query \(typo)")
            #expect(!r.contains { $0.text == "banana bread" }, "query \(typo)")
        }
    }

    @Test func exactBeforeWordsBeforeFuzzy() throws {
        let s = try Store(directory: tempDir())
        let now = Date()
        try s.insert(textItem("Fattura Enel di ottobre", at: now.addingTimeInterval(-300)))
        try s.insert(textItem("enel: la fattura arriva domani", at: now.addingTimeInterval(-200)))
        try s.insert(textItem("fatura enell", at: now.addingTimeInterval(-100))) // più recente, ma solo per assonanza
        try s.insert(textItem("banana bread", at: now))
        #expect(Search.run(Query.parse("fattura enel"), store: s).map(\.text)
                == ["Fattura Enel di ottobre", "enel: la fattura arriva domani", "fatura enell"])
        #expect(Search.run(Query.parse("\"fattura enel\""), store: s).map(\.text) == ["Fattura Enel di ottobre"])
    }

    /// Più parole su 2000 elementi da ~1000 caratteri. Nessuna soglia di tempo: dipenderebbe dalla macchina;
    /// che il testo normalizzato resti in cache lo verifica `cacheForgetsDeletedItemsAndIsBounded`.
    @Test func wordsAreFoundAcrossALargeCorpus() throws {
        let s = try Store(directory: tempDir())
        let words = (0..<400).map { "parola\($0)" }
        let corpus = (0..<2000).map { i -> ClipItem in
            var c = textItem((0..<120).map { words[($0 * 7 + i) % 400] }.joined(separator: " ") + " \(i)"); c.id = Int64(i); return c
        }
        #expect(Search.run(Query.parse("parola39x"), store: s, corpus: corpus).count == 300) // refuso: tutti per assonanza, fino al limite
        for q in ["parola39 parola40", "parola41 parola42 parola43", "parola7 parola8"] {
            #expect(Search.run(Query.parse(q), store: s, corpus: corpus).count == 300)
        }
    }

    /// Frase tra virgolette, refusi e accenti si trovano anche in fondo a un testo lungo.
    @Test func findsMatchesDeepInLongText() throws {
        let s = try Store(directory: tempDir())
        try s.insert(textItem(String(repeating: "lorem ipsum dolor ", count: 300) + "ago nel pagliaio perché")) // ~5400 caratteri
        try s.insert(textItem(String(repeating: "lorem ipsum dolor ", count: 2000) + "tesoro in soffitta"))     // ~36000 caratteri
        for q in ["\"ago nel pagliaio\"", "pagliaio", "pagliao", "perche", "\"tesoro in soffitta\"", "soffitta"] {
            #expect(Search.run(Query.parse(q), store: s).count == 1, "query \(q)")
        }
        #expect(Search.run(Query.parse("\"ago nel fienile\""), store: s).isEmpty)
    }

    /// `c++` non è la lettera «c»: una parola fatta quasi solo di simboli si cerca alla lettera.
    @Test func symbolQueriesMatchLiterally() throws {
        let s = try Store(directory: tempDir())
        for t in ["corso di c++ avanzato", "esempi in C# e F#", "una nota qualsiasi con la lettera c", "node_modules/.bin"] { try s.insert(textItem(t)) }
        #expect(Search.run(Query.parse("c++"), store: s).map(\.text) == ["corso di c++ avanzato"])
        #expect(Search.run(Query.parse("c#"), store: s).map(\.text) == ["esempi in C# e F#"])
        #expect(Search.run(Query.parse("corso c++"), store: s).map(\.text) == ["corso di c++ avanzato"])
        #expect(Search.run(Query.parse("node_modlues"), store: s).map(\.text) == ["node_modules/.bin"]) // i refusi restano tollerati
    }

    /// La ricerca alla lettera vale solo per una parola sola ridotta a una lettera (`c++`): un simbolo in una query più lunga
    /// non deve spegnere i refusi.
    @Test func symbolsDoNotDisableTypos() throws {
        let s = try Store(directory: tempDir())
        for t in ["fattura n. 12 enel", "costo $5 al mese", "tutto ok per domani", "banana bread"] { try s.insert(textItem(t)) }
        #expect(Search.run(Query.parse("fatura n."), store: s).map(\.text) == ["fattura n. 12 enel"])
        #expect(Search.run(Query.parse("costto $5"), store: s).map(\.text) == ["costo $5 al mese"])
        #expect(Search.run(Query.parse("ok!"), store: s).map(\.text) == ["tutto ok per domani"])
    }

    /// Un elemento cancellato non resta nella cache della ricerca; la cache ha un tetto in byte.
    @Test func cacheForgetsDeletedItemsAndIsBounded() throws {
        let s = try Store(directory: tempDir())
        var c = textItem("segreto da dimenticare"); c.id = 987_654_321
        _ = Search.run(Query.parse("segreto"), store: s, corpus: [c])
        #expect(Search.isCached(c.id))
        s.delete(c.id)
        #expect(!Search.isCached(c.id))
        _ = Search.run(Query.parse("segreto"), store: s, corpus: [c])
        s.deleteAll()
        #expect(!Search.isCached(c.id))

        // oltre il tetto la voce nuova non entra e le altre restano: svuotare tutto farebbe rinormalizzare il corpus a ogni ricerca.
        // Si riprova perché la cache è condivisa e un altro test può svuotarla nel mezzo.
        let blob = ContiguousArray(repeating: UInt8(97), count: 100)
        #expect((0..<3).contains { _ in
            Search.remember(-1, key: 0, norm: blob, byteLimit: .max)
            Search.remember(-2, key: 0, norm: blob, byteLimit: 0)
            return Search.isCached(-1) && !Search.isCached(-2)
        })
        Search.forget(-1)
    }

    /// `mese`, `oggi`… restano filtri, ma accanto ad altre parole si cercano anche come testo: prima i risultati filtrati.
    @Test func dateWordsAreAlsoSearchedAsText() throws {
        let s = try Store(directory: tempDir())
        let now = Date()
        try s.insert(textItem("riunione del mese prossimo", at: now.addingTimeInterval(-90 * 86400)))
        try s.insert(textItem("riunione con il cliente", at: now.addingTimeInterval(-3600)))
        try s.insert(textItem("bolletta vecchia", at: now.addingTimeInterval(-200 * 86400)))
        #expect(Search.run(Query.parse("riunione mese"), store: s).map(\.text) == ["riunione con il cliente", "riunione del mese prossimo"])
        #expect(Search.run(Query.parse("mese"), store: s).map(\.text) == ["riunione con il cliente"]) // da sola è solo un filtro
        #expect(Query.parse("riunione mese").since != nil)
    }

    /// Come testo la parola di data deve esserci davvero: niente refusi («oggi»/«ogni») né prefissi («mese»/«messaggio»).
    @Test func dateWordAsTextMatchesOnlyLiterally() throws {
        let s = try Store(directory: tempDir())
        let now = Date(), old = now.addingTimeInterval(-40 * 86400)
        try s.insert(textItem("ogni fattura va pagata", at: old))
        try s.insert(textItem("messaggio sulla riunione", at: old))
        try s.insert(textItem("fattura di oggi pomeriggio", at: old)) // vecchio, ma la parola c'è
        try s.insert(textItem("alloggio e fattura", at: old))            // «oggi» solo dentro un'altra parola
        try s.insert(textItem("alla riunione vengo volentieri", at: old)) // «ieri» dentro «volentieri»
        try s.insert(textItem("fattura enel", at: now))
        #expect(Search.run(Query.parse("fattura oggi"), store: s).map(\.text) == ["fattura enel", "fattura di oggi pomeriggio"])
        #expect(Search.run(Query.parse("riunione mese"), store: s).isEmpty)
        #expect(Search.run(Query.parse("riunione ieri"), store: s).isEmpty)
        #expect(Search.run(Query.parse("type:link fattura oggi"), store: s).isEmpty) // gli altri filtri valgono anche per il testo
        // le virgolette della frase esatta non devono arrivare alla ricerca letterale
        #expect(Search.run(Query.parse("\"fattura\" oggi"), store: s).map(\.text) == ["fattura enel", "fattura di oggi pomeriggio"])
    }

    /// `ieri` è solo ieri: gli elementi di oggi restano fuori.
    @Test func yesterdayHasAnUpperBound() throws {
        let s = try Store(directory: tempDir())
        let now = Date(), today = Calendar.current.startOfDay(for: now)
        try s.insert(textItem("copiato oggi", at: now))
        try s.insert(textItem("copiato ieri", at: today.addingTimeInterval(-3600)))
        try s.insert(textItem("copiato l'altro ieri", at: today.addingTimeInterval(-30 * 3600)))
        #expect(Search.run(Query.parse("ieri", now: now), store: s).map(\.text) == ["copiato ieri"])
        #expect(Search.run(Query.parse("copiato yesterday", now: now), store: s).map(\.text) == ["copiato ieri"])
        #expect(Search.run(Query.parse("oggi", now: now), store: s).map(\.text) == ["copiato oggi"])
    }

    /// Tra virgolette le parole dei filtri sono testo: si cerca la frase esatta.
    @Test func quotesProtectFilterWords() throws {
        let q = Query.parse("\"meet today at noon\"")
        #expect(q.text == "\"meet today at noon\"")
        #expect(q.since == nil)
        let mixed = Query.parse("type:link \"app: oggi\" ieri")
        #expect(mixed.kinds == [.link] && mixed.app == nil && mixed.text == "\"app: oggi\"" && mixed.until != nil)
        let s = try Store(directory: tempDir())
        try s.insert(textItem("let's meet today at noon", at: Date().addingTimeInterval(-40 * 86400)))
        try s.insert(textItem("meet me at noon"))
        #expect(Search.run(Query.parse("\"meet today at noon\""), store: s).map(\.text) == ["let's meet today at noon"])
    }

    @Test func accentInsensitive() throws {
        let s = try Store(directory: tempDir())
        try s.insert(textItem("perché è così"))
        #expect(Search.run(Query.parse("perche"), store: s).count == 1)
    }

    @Test func filtersByKindAppAndDate() throws {
        let s = try Store(directory: tempDir())
        let old = Date().addingTimeInterval(-86400 * 30)
        try s.insert(textItem("https://apple.com", kind: .link, app: "Safari"))
        try s.insert(textItem("apple notes", app: "Notes"))
        try s.insert(textItem("apple old", app: "Notes", at: old))
        #expect(Search.run(Query.parse("type:link"), store: s).map(\.text) == ["https://apple.com"])
        #expect(Search.run(Query.parse("app:notes apple"), store: s).map(\.text) == ["apple notes", "apple old"])
        #expect(Search.run(Query.parse("apple oggi"), store: s).count == 2)
        #expect(Search.run(Query(text: "", kinds: [.text]), store: s).count == 2)
    }

    @Test func emptyQueryReturnsRecent() throws {
        let s = try Store(directory: tempDir())
        try s.insert(textItem("a", at: Date(timeIntervalSince1970: 1)))
        try s.insert(textItem("b", at: Date(timeIntervalSince1970: 2)))
        #expect(Search.run(Query.parse(""), store: s).map(\.text) == ["b", "a"])
    }

    @Test func expansionTermsMatch() throws {
        let s = try Store(directory: tempDir())
        try s.insert(textItem("visita odontoiatrica martedì"))
        try s.insert(textItem("pizza margherita"))
        let r = Search.run(Query.parse("dentista"), store: s, expansions: ["odontoiatra", "odontoiatrica", "denti"])
        #expect(r.map(\.text) == ["visita odontoiatrica martedì"])
    }

    @Test func ocrReadsImageText() async throws {
        let img = NSImage(size: NSSize(width: 600, height: 120), flipped: false) { r in
            NSColor.white.setFill(); r.fill()
            ("Fattura Enel 4521" as NSString).draw(at: NSPoint(x: 20, y: 40),
                withAttributes: [.font: NSFont.systemFont(ofSize: 44), .foregroundColor: NSColor.black])
            return true
        }
        let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil)!
        let text = try await Enricher.ocr(cg)
        #expect(text.localizedCaseInsensitiveContains("Fattura"))
        #expect(text.contains("4521"))
    }

    @Test(.enabled(if: SemanticTagger.isAvailable))
    func semanticFindsByMeaning() async throws {
        let s = try Store(directory: tempDir())
        for t in ["Ricordati la visita odontoiatrica martedì alle 15", "Ricetta della pizza margherita con mozzarella",
                  "git push origin main --force", "Meeting with the sales team tomorrow at 10",
                  "Bolletta Enel scadenza 12 novembre"] {
            let id = try s.insert(textItem(t))
            await Enricher.enrich(s.get(id)!, store: s)
        }
        for (q, want) in [("dentista", "odontoiatrica"), ("dentist appointment", "odontoiatrica"),
                          ("riunione commerciale", "sales team"), ("cucina", "pizza"), ("elettricità", "Enel")] {
            let exp = await SemanticTagger.expand(query: q)
            let r = Search.run(Query.parse(q), store: s, expansions: exp)
            let tags = s.all().first { $0.text.contains(want) }?.tags ?? "-"
            #expect(r.first?.text.contains(want) == true, "\(q) → \(r.map(\.text)) exp=\(exp) tags=\(tags)")
        }
    }
}

@Suite struct SemanticImageTests {
    @Test(.enabled(if: SemanticTagger.isAvailable))
    func meaningFindsImageByOCR() async throws {
        let s = try Store(directory: tempDir())
        var img = textItem("700×160", kind: .image); img.hash = "img"
        let id = try s.insert(img)
        s.update(ocr: "Bolletta Enel scadenza 12 novembre", title: nil, embedding: nil, lang: nil, for: id)
        await Enricher.enrich(s.get(id)!, store: s)
        try s.insert(textItem("Ricetta della pizza margherita"))
        let exp = await SemanticTagger.expand(query: "elettricità")
        let r = Search.run(Query.parse("elettricità"), store: s, corpus: s.all(), expansions: exp)
        #expect(r.first?.id == id, "exp=\(exp) tags=\(s.get(id)?.tags ?? "-") r=\(r.map(\.text))")
    }
}
