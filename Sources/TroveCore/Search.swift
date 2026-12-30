import Foundation

public struct Query: Equatable {
    public var text: String
    public var kinds: Set<ClipKind>
    public var app: String?
    public var since: Date?
    /// Limite superiore escluso (`ieri` finisce a mezzanotte).
    public var until: Date?
    /// Le parole della query con i filtri di data lasciati come testo (`riunione mese`): `Search.run` cerca anche così.
    var literal: String?

    public init(text: String = "", kinds: Set<ClipKind> = [], app: String? = nil, since: Date? = nil, until: Date? = nil) {
        self.text = text; self.kinds = kinds; self.app = app; self.since = since; self.until = until
    }

    static let kindWords: [String: ClipKind] = [
        "text": .text, "testo": .text, "rich": .richText, "richtext": .richText, "link": .link, "url": .link,
        "image": .image, "immagine": .image, "img": .image, "file": .file, "color": .color, "colore": .color,
    ]

    /// Filtri inline: `type:`/`tipo:`, `app:`, `oggi`/`today`, `ieri`/`yesterday`, `settimana`/`week`, `mese`/`month`.
    /// Tra virgolette restano testo: `"meet today at noon"`.
    public static func parse(_ raw: String, now: Date = Date()) -> Query {
        var q = Query()
        var words: [String] = [], literal: [String] = []
        let cal = Calendar.current
        var quoted = false // dentro "…" le parole dei filtri sono testo
        for w in raw.split(whereSeparator: \.isWhitespace).map(String.init) {
            let l = w.lowercased()
            if quoted || w.hasPrefix("\"") {
                quoted = !(w.hasSuffix("\"") && (quoted || w.count > 1))
                words.append(w); literal.append(w)
                continue
            }
            if let v = l.split(separator: ":", maxSplits: 1).last, l.hasPrefix("type:") || l.hasPrefix("tipo:"),
               let k = kindWords[String(v)] {
                q.kinds.insert(k)
                continue
            } else if l.hasPrefix("app:"), l.count > 4 {
                q.app = String(l.dropFirst(4))
                continue
            }
            literal.append(w)
            if ["oggi", "today"].contains(l) {
                q.since = cal.startOfDay(for: now); q.until = nil
            } else if ["ieri", "yesterday"].contains(l) {
                q.since = cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: now)); q.until = cal.startOfDay(for: now)
            } else if ["settimana", "week"].contains(l) {
                q.since = now.addingTimeInterval(-7 * 86400); q.until = nil
            } else if ["mese", "month"].contains(l) {
                q.since = now.addingTimeInterval(-30 * 86400); q.until = nil
            } else {
                words.append(w)
            }
        }
        // una parola di data accanto ad altre può essere testo («riunione del mese»); da sola è solo un filtro
        if !words.isEmpty, words.count < literal.count { q.literal = literal.joined(separator: " ") }
        q.text = words.joined(separator: " ")
        return q
    }
}

/// Ricerca ibrida: FTS trigram + fuzzy (typo) + espansione semantica + embedding.
// ponytail: scansione lineare del corpus, ok fino a ~50k elementi; oltre servirebbe un indice ANN.
public enum Search {
    public static func run(_ q: Query, store: Store, corpus: [ClipItem]? = nil, expansions: [String] = [],
                           limit: Int = 300) -> [ClipItem] {
        let all = corpus ?? store.all()
        func passes(_ it: ClipItem, dates: Bool) -> Bool {
            (q.kinds.isEmpty || q.kinds.contains(it.kind))
                && (q.app.map { (it.sourceApp ?? "").localizedCaseInsensitiveContains($0) } ?? true)
                && (!dates || (q.since.map { it.createdAt >= $0 } ?? true) && (q.until.map { it.createdAt < $0 } ?? true))
        }
        if let literal = q.literal {
            // prima i risultati con il filtro di data; poi, senza filtro di data, solo gli elementi che contengono davvero
            // tutte le parole, intere (niente refusi né assonanze: «oggi» non è «ogni» né «alloggio»). L'FTS sceglie i
            // candidati, così il corpus non si scandisce una seconda volta.
            var filtered = q; filtered.literal = nil
            let a = run(filtered, store: store, corpus: all, expansions: expansions, limit: limit)
            let seen = Set(a.map(\.id)), hits = Set(store.ftsSearch(literal.replacingOccurrences(of: "\"", with: ""), limit: 5000))
            let words = normalize(literal).split(separator: " ").map { Array(" \($0) ".utf8) }
            let b = all.filter { it in
                guard hits.contains(it.id), !seen.contains(it.id), passes(it, dates: false) else { return false }
                return ([0x20] + normalized(it) + [0x20]).withUnsafeBufferPointer { text in words.allSatisfy { contains(text, $0) } }
            }
            return Array((a + b.sorted { $0.createdAt > $1.createdAt }).prefix(limit))
        }
        let items = all.filter { passes($0, dates: true) }
        if Task.isCancelled { return [] }
        var text = q.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // "tra virgolette": solo la frase esatta
        let exactOnly = text.count > 2 && text.hasPrefix("\"") && text.hasSuffix("\"")
        if exactOnly { text = String(text.dropFirst().dropLast()) }
        guard !text.isEmpty else { return Array(items.sorted { $0.createdAt > $1.createdAt }.prefix(limit)) }

        let fts = Set(store.ftsSearch(text, limit: 5000))
        var expanded: [Int64: Int] = [:] // quanti termini di espansione colpiscono ogni elemento
        for term in Set(exactOnly ? [] : expansions) where term.count >= 3 {
            for id in store.ftsSearch(term, limit: 500) { expanded[id, default: 0] += 1 }
        }
        let phrase = Array(normalize(text).utf8)
        let tokens = phrase.split(separator: 0x20).map(Array.init)
        let qvec = exactOnly ? nil : Embedder.embed(text)
        // `c++`, `c#`: tolti i simboli resta una lettera, che per assonanza troverebbe tutto. Si cerca alla lettera (FTS).
        // Solo per una parola sola: in «fatura n.» i refusi devono restare.
        let literalOnly = !text.contains(where: \.isWhitespace) && text.contains { !$0.isLetter && !$0.isNumber } && normalize(text).count < 2

        // livello: 0 frase esatta, 1 tutte le parole presenti, 2 assonanza (typo, sinonimi, significato)
        var scored: [(ClipItem, tier: Int, score: Double)] = []
        for (n, it) in items.enumerated() {
            if n % 256 == 0, Task.isCancelled { return [] } // una nuova digitazione ha superato questa ricerca
            if literalOnly, !fts.contains(it.id) { continue }
            // ponytail: refusi e frase cercati nei primi `normLimit` caratteri; oltre, la parola esatta la trova l'FTS (livello 1), fino a `Store.indexLimit`
            let (inNorm, fz) = normalized(it).withUnsafeBufferPointer { norm in
                (contains(norm, phrase), exactOnly ? 0 : fuzzyScore(tokens, in: norm))
            }
            var hasPhrase = inNorm
            if exactOnly {
                // testo più lungo del limite: l'FTS dice se le parole ci sono, e solo allora si normalizza tutto
                if !hasPhrase, fts.contains(it.id), it.searchableText.utf8.count > normLimit {
                    hasPhrase = normalize(it.searchableText).contains(normalize(text))
                }
                if hasPhrase { scored.append((it, 0, 0)) }
                continue
            }
            var s = 0.0
            if fts.contains(it.id) { s += 1 }
            s += fz * 0.8
            if let n = expanded[it.id] { s += min(0.9, 0.3 * Double(n)) }
            if let qv = qvec, let e = it.embedding, it.embeddingLang == qv.lang {
                let c = Double(Embedder.cosine(qv.vec, e))
                if c >= 0.68 { s += c - 0.6 }
            }
            guard s > 0 else { continue }
            let tier = hasPhrase ? 0 : fts.contains(it.id) || fz == 1 ? 1 : 2
            scored.append((it, tier, s))
        }
        scored.sort { $0.tier != $1.tier ? $0.tier < $1.tier : $0.score != $1.score ? $0.score > $1.score : $0.0.createdAt > $1.0.createdAt }
        return scored.prefix(limit).map(\.0)
    }

    static func normalize(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    // Il testo normalizzato (UTF-8, parole separate da uno spazio) si calcola una volta per elemento, non a ogni tasto.
    // ponytail: cache in memoria per id, fino a `normLimit` caratteri a elemento. Tetto di 64 MB: oltre, le voci nuove non
    // entrano e quegli elementi si normalizzano a ogni ricerca (svuotare tutto farebbe ricostruire la cache ogni volta); LRU se servisse.
    nonisolated(unsafe) private static var cache: [Int64: (key: Int, norm: ContiguousArray<UInt8>)] = [:]
    nonisolated(unsafe) private static var cacheBytes = 0
    private static let cacheLock = NSLock()
    static let normLimit = 20_000
    static let cacheByteLimit = 64 << 20

    static func normalized(_ it: ClipItem) -> ContiguousArray<UInt8> {
        var h = Hasher()
        h.combine(it.hash); h.combine(it.ocr); h.combine(it.title); h.combine(it.tags); h.combine(it.filePaths); h.combine(it.sourceApp)
        let key = h.finalize()
        if let c = cacheLock.withLock({ cache[it.id] }), c.key == key { return c.norm }
        let norm = ContiguousArray(normalize(String(it.searchableText.prefix(normLimit)) + " " + (it.sourceApp ?? "")).utf8)
        remember(it.id, key: key, norm: norm)
        return norm
    }

    static func remember(_ id: Int64, key: Int, norm: ContiguousArray<UInt8>, byteLimit: Int = cacheByteLimit) {
        cacheLock.withLock {
            cacheBytes -= cache.removeValue(forKey: id)?.norm.count ?? 0
            guard cacheBytes + norm.count <= byteLimit else { return }
            cache[id] = (key, norm)
            cacheBytes += norm.count
        }
    }

    /// Toglie dalla cache un elemento cancellato (`nil`: tutti): il testo eliminato non deve restare in memoria.
    static func forget(_ id: Int64?) {
        cacheLock.withLock {
            guard let id else { cache.removeAll(); cacheBytes = 0; return }
            cacheBytes -= cache.removeValue(forKey: id)?.norm.count ?? 0
        }
    }

    static func isCached(_ id: Int64) -> Bool { cacheLock.withLock { cache[id] != nil } }

    static func contains(_ hay: UnsafeBufferPointer<UInt8>, _ needle: [UInt8]) -> Bool {
        needle.isEmpty || hay.count >= needle.count && memmem(hay.baseAddress, hay.count, needle, needle.count) != nil
    }

    /// Media sui token della query: 1 se sottostringa di una parola, 0.8 se entro 1–2 errori; 0 se un token non trova nulla.
    /// `text` è il testo normalizzato. Le distanze si contano sui byte UTF-8: dopo il folding, per italiano e inglese coincidono con i caratteri.
    static func fuzzyScore(_ tokens: [[UInt8]], in text: UnsafeBufferPointer<UInt8>) -> Double {
        guard !tokens.isEmpty else { return 0 }
        var total = 0.0
        for t in tokens {
            if contains(text, t) { total += 1; continue }
            let chars = t.count { $0 & 0xC0 != 0x80 }
            guard chars >= 4 else { return 0 }
            let maxEdits = chars <= 5 ? 1 : 2
            var found = false
            var i = 0
            t.withUnsafeBufferPointer { t in
                while i < text.count, !found {
                    var j = i
                    while j < text.count, text[j] != 0x20 { j += 1 }
                    let n = j - i
                    if abs(n - t.count) <= maxEdits, osa(t, UnsafeBufferPointer(rebasing: text[i..<j]), max: maxEdits) <= maxEdits { found = true }
                    else if n > t.count, osa(t, UnsafeBufferPointer(rebasing: text[i..<i + t.count]), max: 1) <= 1 { found = true } // refuso nel prefisso di una parola più lunga
                    i = j + 1
                }
            }
            guard found else { return 0 }
            total += 0.8
        }
        return total / Double(tokens.count)
    }

    /// Distanza Damerau-Levenshtein (optimal string alignment), con uscita anticipata oltre `max`.
    /// Tre righe sullo stack al posto della matrice: viene chiamata per ogni coppia token/parola.
    static func osa(_ a: UnsafeBufferPointer<UInt8>, _ b: UnsafeBufferPointer<UInt8>, max: Int) -> Int {
        if a.isEmpty || b.isEmpty { return Swift.max(a.count, b.count) }
        let w = b.count + 1
        return withUnsafeTemporaryAllocation(of: Int.self, capacity: 3 * w) { d in
            var prev2 = 0, prev = w, cur = 2 * w // inizio di ciascuna riga in `d`
            for j in 0..<w { d[prev + j] = j; d[prev2 + j] = 0; d[cur + j] = 0 }
            for i in 1...a.count {
                d[cur] = i
                var rowMin = i
                for j in 1...b.count {
                    let cost = a[i - 1] == b[j - 1] ? 0 : 1
                    var v = Swift.min(d[prev + j] + 1, d[cur + j - 1] + 1, d[prev + j - 1] + cost)
                    if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { v = Swift.min(v, d[prev2 + j - 2] + 1) }
                    d[cur + j] = v
                    rowMin = Swift.min(rowMin, v)
                }
                if rowMin > max { return rowMin }
                (prev2, prev, cur) = (prev, cur, prev2)
            }
            return d[prev + b.count]
        }
    }
}
