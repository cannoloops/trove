import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Persistenza su SQLite con indice FTS5 trigram (substring, case-insensitive).
// ponytail: un solo lock globale; basta per un utente, connection pool se servisse concorrenza vera.
public final class Store: @unchecked Sendable {
    public let directory: URL
    public let blobsDir: URL
    public var dbURL: URL { directory.appendingPathComponent("trove.sqlite") }
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()

    public init(directory: URL) throws {
        self.directory = directory
        blobsDir = directory.appendingPathComponent("blobs")
        try FileManager.default.createDirectory(at: blobsDir, withIntermediateDirectories: true)
        guard sqlite3_open(directory.appendingPathComponent("trove.sqlite").path, &db) == SQLITE_OK else {
            throw StoreError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        try exec("""
        PRAGMA journal_mode=WAL;
        PRAGMA secure_delete=ON;
        CREATE TABLE IF NOT EXISTS items(
          id INTEGER PRIMARY KEY, kind TEXT NOT NULL, text TEXT NOT NULL, rtf BLOB, html TEXT, blob TEXT,
          files TEXT, app TEXT, bundle TEXT, created REAL NOT NULL, hash TEXT NOT NULL UNIQUE,
          ocr TEXT, title TEXT, emb BLOB, lang TEXT, tags TEXT);
        CREATE INDEX IF NOT EXISTS items_created ON items(created DESC);
        CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(body, tokenize='trigram');
        INSERT INTO fts(fts, rank) VALUES('secure-delete', 1);
        """)
        // secure_delete azzera le pagine liberate da qui in poi; un VACUUM una tantum toglie i residui di prima
        if scalar("PRAGMA user_version") < 1 { try exec("VACUUM; PRAGMA user_version=1;") }
    }

    /// URL di un blob, solo se il nome è un file dentro `blobs/`: un DB ripristinato non deve puntare altrove (`../`).
    public func blobURL(_ name: String) -> URL? {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
        return blobsDir.appendingPathComponent(name)
    }

    deinit { sqlite3_close(db) }

    public func close() { lock.withLock { sqlite3_close(db); db = nil } }

    // MARK: write

    @discardableResult
    public func insert(_ it: ClipItem) throws -> Int64 {
        try lock.withLock {
            let sql = """
            INSERT INTO items(kind,text,rtf,html,blob,files,app,bundle,created,hash)
            VALUES(?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(hash) DO UPDATE SET created=excluded.created, app=excluded.app, bundle=excluded.bundle
            RETURNING id
            """
            let st = try prepare(sql)
            defer { sqlite3_finalize(st) }
            bind(st, 1, it.kind.rawValue); bind(st, 2, it.text); bind(st, 3, it.rtf); bind(st, 4, it.html)
            bind(st, 5, it.blobPath); bind(st, 6, it.filePaths.isEmpty ? nil : it.filePaths.joined(separator: "\n"))
            bind(st, 7, it.sourceApp); bind(st, 8, it.sourceBundle)
            sqlite3_bind_double(st, 9, it.createdAt.timeIntervalSince1970); bind(st, 10, it.hash)
            guard sqlite3_step(st) == SQLITE_ROW else { throw StoreError.sqlite(String(cString: sqlite3_errmsg(db))) }
            let id = sqlite3_column_int64(st, 0)
            reindex(id)
            return id
        }
    }

    public func update(ocr: String?, title: String?, tags: String? = nil, embedding: [Float]?, lang: String?, for id: Int64) {
        lock.withLock {
            guard let st = try? prepare("""
            UPDATE items SET ocr=coalesce(?,ocr), title=coalesce(?,title), emb=coalesce(?,emb), lang=coalesce(?,lang), tags=coalesce(?,tags) WHERE id=?
            """) else { return }
            defer { sqlite3_finalize(st) }
            bind(st, 1, ocr); bind(st, 2, title)
            bind(st, 3, embedding.map { $0.withUnsafeBufferPointer { Data(buffer: $0) } }); bind(st, 4, lang); bind(st, 5, tags)
            sqlite3_bind_int64(st, 6, id)
            sqlite3_step(st)
            // solo se cambia il testo cercabile: riscrivere una voce dell'indice costa 10 volte un inserimento (cancellazione sicura)
            if ocr != nil || title != nil || tags != nil { reindex(id) }
        }
    }

    /// Riporta in cima un elemento (es. dopo averlo incollato).
    public func touch(_ id: Int64) {
        lock.withLock { run("UPDATE items SET created=? WHERE id=?", Date().timeIntervalSince1970, id) }
    }

    public func delete(_ id: Int64) {
        lock.withLock {
            if let url = get(id)?.blobPath.flatMap(blobURL) { try? FileManager.default.removeItem(at: url) }
            run("DELETE FROM items WHERE id=?", id)
            Search.forget(id)
            run("DELETE FROM fts WHERE rowid=?", id)
            checkpoint(attempts: 1) // sotto il lock non si aspetta
        }
    }

    /// Una volta sola per archivio (un backup vecchio ripristinato la rifà): toglie dai tag le parole dell'istruzione
    /// (`SemanticTagger.promptWords`) e toglie tag ed embedding agli elementi con un segreto, perché i tag nati dal testo in
    /// chiaro possono contenerne dei pezzi: quelli tornano in coda di arricchimento (`pendingEnrichmentIds`).
    /// Ritorna quanti elementi ha corretto. Da chiamare fuori dal thread principale.
    ///
    /// Riscrivere una voce dell'indice con la cancellazione sicura costa fino a 20 ms (minuti, se le voci sono migliaia).
    /// Quindi le righe si correggono a blocchi di circa `budget` secondi, tra i quali passano le altre operazioni, con la
    /// cancellazione sicura sospesa per la durata del blocco; alla fine un solo `rebuild` rifà l'indice da capo, così delle
    /// voci vecchie non resta nulla (`optimize` e `merge` non bastano). Il `rebuild` tiene il lock per qualche secondo.
    ///
    /// `user_version`: 1 da fare; 2 fatta solo la parte dei segreti (versioni di sviluppo); 3 righe in corso, indice da
    /// rifare (un'uscita a metà riprende da qui); 4 finita.
    @discardableResult
    public func cleanTags(budget: TimeInterval = 0.3, chunks: Int = .max) -> Int {
        // fino all'ultimo elemento di adesso: chi arriva durante la pulizia nasce già con i tag giusti
        let (version, top) = lock.withLock { (scalar("PRAGMA user_version"), Int64(scalar("SELECT max(id) FROM items"))) }
        guard version < 4 else { return 0 }
        var last: Int64 = 0, count = 0, more = true, chunk = 0
        while more {
            guard chunk < chunks else { return count } // `chunks`: solo nei test, per fermarsi a metà come un'uscita dall'app
            chunk += 1
            let ok: Bool = lock.withLock {
                let start = Date()
                guard let st = try? prepare("SELECT id, tags, substr(text, 1, 2000), ocr, title FROM items WHERE tags IS NOT NULL AND id > ? AND id <= ? ORDER BY id") else { return false }
                sqlite3_bind_int64(st, 1, last); sqlite3_bind_int64(st, 2, top)
                var dirty: [(id: Int64, tags: String?, again: Bool)] = []
                // leggere è veloce, correggere meno: ci si ferma a poche voci da correggere
                repeat {
                    guard sqlite3_step(st) == SQLITE_ROW else { more = false; break }
                    last = sqlite3_column_int64(st, 0)
                    // il modello ha visto solo l'inizio (1.500 caratteri di testo, OCR e titolo in fila): oltre non serve guardare
                    if version != 2, Secrets.contains(String([str(st, 2), str(st, 3), str(st, 4)].compactMap { $0 }.joined(separator: "\n").prefix(2000))) {
                        dirty.append((last, nil, true)); continue
                    }
                    let old = (str(st, 1) ?? "").components(separatedBy: ", "), new = SemanticTagger.clean(old)
                    if new.count != old.count { dirty.append((last, new.isEmpty ? nil : new.joined(separator: ", "), false)) }
                } while dirty.count < 500 && Date().timeIntervalSince(start) < budget / 3
                sqlite3_finalize(st)
                guard !dirty.isEmpty else { return true }
                do {
                    try exec("BEGIN; PRAGMA user_version=3; INSERT INTO fts(fts, rank) VALUES('secure-delete', 0);")
                    var done = 0
                    for d in dirty where done == 0 || Date().timeIntervalSince(start) < budget {
                        let up = try prepare(d.again ? "UPDATE items SET tags=?, emb=NULL, lang=NULL WHERE id=?" : "UPDATE items SET tags=? WHERE id=?")
                        bind(up, 1, d.tags); sqlite3_bind_int64(up, 2, d.id)
                        sqlite3_step(up); sqlite3_finalize(up)
                        reindex(d.id)
                        done += 1
                    }
                    try exec("INSERT INTO fts(fts, rank) VALUES('secure-delete', 1); COMMIT;")
                    if done < dirty.count { last = dirty[done - 1].id; more = true } // il resto al prossimo blocco
                    count += done
                    return true
                } catch { try? exec("ROLLBACK"); return false } // es. disco pieno o archivio chiuso: si riprova al prossimo avvio
            }
            guard ok else { return count }
            Thread.sleep(forTimeInterval: 0.002) // il lock non è equo: senza una pausa lo riprenderebbe sempre questo thread
        }
        // niente da ripulire: nessun `rebuild`
        guard count > 0 || version == 3 else { lock.withLock { run("PRAGMA user_version=4") }; return 0 }
        let rebuilt: Bool = lock.withLock {
            do {
                try exec("""
                BEGIN; INSERT INTO fts(fts, rank) VALUES('secure-delete', 0); INSERT INTO fts(fts) VALUES('rebuild');
                INSERT INTO fts(fts, rank) VALUES('secure-delete', 1); PRAGMA user_version=4; COMMIT;
                """)
                return true
            } catch { try? exec("ROLLBACK"); return false }
        }
        if rebuilt { checkpoint() } // l'app può restare aperta per giorni
        return count
    }

    /// Ciò che è stato tolto non deve restare nei frame del WAL. Con un lettore su un'altra connessione (il backup) SQLite
    /// risponde subito «occupato»: fuori dal lock si riprova qualche volta, e `vacuum(into:)` lo rifà comunque quando ha finito.
    private func checkpoint(attempts: Int = 4) {
        for attempt in 0..<attempts {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.05) }
            if lock.withLock({ scalar("PRAGMA wal_checkpoint(TRUNCATE)") }) == 0 { return }
        }
    }

    public func deleteAll() {
        lock.withLock {
            run("DELETE FROM items"); run("DELETE FROM fts")
            Search.forget(nil)
            run("VACUUM"); checkpoint(attempts: 1)
            try? FileManager.default.removeItem(at: blobsDir)
            try? FileManager.default.createDirectory(at: blobsDir, withIntermediateDirectories: true)
        }
    }

    // MARK: read

    public func count() -> Int {
        lock.withLock {
            guard let st = try? prepare("SELECT count(*) FROM items") else { return 0 }
            defer { sqlite3_finalize(st) }
            return sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int64(st, 0)) : 0
        }
    }

    public func get(_ id: Int64) -> ClipItem? { query("SELECT \(Self.cols) FROM items WHERE id=?", id).first }

    public func get(byHash h: String) -> ClipItem? {
        lock.withLock {
            guard let st = try? prepare("SELECT id FROM items WHERE hash=?") else { return nil }
            defer { sqlite3_finalize(st) }
            bind(st, 1, h)
            return sqlite3_step(st) == SQLITE_ROW ? get(sqlite3_column_int64(st, 0)) : nil
        }
    }

    /// Elementi mai arricchiti (niente tag, embedding né lingua), dal più recente.
    /// `Enricher` scrive `lang` vuoto quando non c'è nulla da calcolare: senza, OCR e tag si rifarebbero a ogni avvio.
    public func pendingEnrichmentIds() -> [Int64] {
        lock.withLock {
            guard let st = try? prepare("SELECT id FROM items WHERE emb IS NULL AND tags IS NULL AND lang IS NULL ORDER BY created DESC") else { return [] }
            defer { sqlite3_finalize(st) }
            var ids: [Int64] = []
            while sqlite3_step(st) == SQLITE_ROW { ids.append(sqlite3_column_int64(st, 0)) }
            return ids
        }
    }

    /// Corpus per la ricerca: senza rtf/html (pesanti); `get` li restituisce per anteprima e incolla.
    public func all() -> [ClipItem] { query("SELECT \(Self.lightCols) FROM items ORDER BY created DESC") }

    /// Ricerca full-text. Token ≥3 caratteri passano da FTS5 trigram; query più corte usano LIKE.
    public func ftsSearch(_ q: String, limit: Int) -> [Int64] {
        let tokens = q.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return [] }
        return lock.withLock {
            let sql: String
            let args: [String]
            if tokens.allSatisfy({ $0.count >= 3 }) {
                // ogni token tra virgolette: neutralizza la sintassi FTS (AND/OR/NOT, *, -, parentesi)
                sql = "SELECT rowid FROM fts WHERE fts MATCH ? ORDER BY rank LIMIT ?"
                args = [tokens.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " ")]
            } else {
                sql = "SELECT rowid FROM fts WHERE " + tokens.map { _ in "body LIKE ? ESCAPE '\\'" }.joined(separator: " AND ") + " LIMIT ?"
                args = tokens.map { "%" + $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%" }
            }
            guard let st = try? prepare(sql) else { return [] }
            defer { sqlite3_finalize(st) }
            for (i, a) in args.enumerated() { bind(st, Int32(i + 1), a) }
            sqlite3_bind_int64(st, Int32(args.count + 1), Int64(limit))
            var ids: [Int64] = []
            while sqlite3_step(st) == SQLITE_ROW { ids.append(sqlite3_column_int64(st, 0)) }
            return ids
        }
    }

    // MARK: backup

    /// Copia consistente del DB (anche con WAL attivo).
    public func vacuum(into url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        var ro: OpaquePointer?
        defer { sqlite3_close(ro); checkpoint() } // i checkpoint falliti mentre questa connessione leggeva
        guard sqlite3_open_v2(dbURL.path, &ro, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw StoreError.sqlite(String(cString: sqlite3_errmsg(ro)))
        }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(ro, "VACUUM INTO ?", -1, &st, nil) == SQLITE_OK else { throw StoreError.sqlite(String(cString: sqlite3_errmsg(ro))) }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, url.path, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(st) == SQLITE_DONE else { throw StoreError.sqlite(String(cString: sqlite3_errmsg(ro))) }
    }

    /// true se `url` è un database SQLite integro con la tabella `items`: un file vuoto supera `quick_check` ma non è un backup.
    public static func isValidDatabase(_ url: URL) -> Bool {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return false }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA quick_check", -1, &st, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(st) }
        guard sqlite3_step(st) == SQLITE_ROW, let r = sqlite3_column_text(st, 0), String(cString: r) == "ok" else { return false }
        return itemCount(at: url) != nil
    }

    /// Numero di elementi nel database a `url`, `nil` se non si apre o non ha la tabella `items`.
    public static func itemCount(at url: URL) -> Int? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(db, "SELECT count(*) FROM items", -1, &st, nil) == SQLITE_OK, sqlite3_step(st) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(st, 0))
    }

    /// Nomi dei blob usati dagli elementi del database a `url`, `nil` se non si legge.
    public static func blobNames(at url: URL) -> Set<String>? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(db, "SELECT blob FROM items WHERE blob IS NOT NULL", -1, &st, nil) == SQLITE_OK else { return nil }
        var names: Set<String> = []
        while sqlite3_step(st) == SQLITE_ROW { if let p = sqlite3_column_text(st, 0) { names.insert(String(cString: p)) } }
        return names
    }

    // MARK: private

    private static let cols = "id,kind,text,rtf,html,blob,files,app,bundle,created,hash,ocr,title,emb,lang,tags"
    private static let lightCols = "id,kind,text,NULL,NULL,blob,files,app,bundle,created,hash,ocr,title,emb,lang,tags"

    /// Del testo si indicizzano solo i primi `indexLimit` caratteri (OCR, titolo e tag per intero): l'indice a trigrammi con
    /// cancellazione sicura si riscrive a ogni modifica, e su un testo di decine di MB terrebbe il lock per decine di secondi.
    /// 200.000 caratteri costano circa 0,15 s a operazione; il testo resta salvato e incollabile per intero.
    static let indexLimit = 200_000

    private func reindex(_ id: Int64) {
        run("DELETE FROM fts WHERE rowid=?", id)
        guard var it = get(id) else { return }
        it.text = String(it.text.prefix(Self.indexLimit))
        guard let st = try? prepare("INSERT INTO fts(rowid, body) VALUES(?,?)") else { return }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, id)
        bind(st, 2, it.searchableText + "\n" + (it.sourceApp ?? ""))
        sqlite3_step(st)
    }

    private func query(_ sql: String, _ args: Int64...) -> [ClipItem] {
        lock.withLock {
            guard let st = try? prepare(sql) else { return [] }
            defer { sqlite3_finalize(st) }
            for (i, a) in args.enumerated() { sqlite3_bind_int64(st, Int32(i + 1), a) }
            var out: [ClipItem] = []
            while sqlite3_step(st) == SQLITE_ROW {
                var it = ClipItem(kind: ClipKind(rawValue: str(st, 1) ?? "") ?? .text, text: str(st, 2) ?? "",
                                  rtf: data(st, 3), html: str(st, 4), blobPath: str(st, 5),
                                  filePaths: str(st, 6)?.split(separator: "\n").map(String.init) ?? [],
                                  sourceApp: str(st, 7), sourceBundle: str(st, 8),
                                  createdAt: Date(timeIntervalSince1970: sqlite3_column_double(st, 9)), hash: str(st, 10) ?? "")
                it.id = sqlite3_column_int64(st, 0)
                it.ocr = str(st, 11); it.title = str(st, 12)
                it.embedding = data(st, 13).map { d in d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
                it.embeddingLang = str(st, 14); it.tags = str(st, 15)
                out.append(it)
            }
            return out
        }
    }

    private func run(_ sql: String, _ args: Any...) {
        guard let st = try? prepare(sql) else { return }
        defer { sqlite3_finalize(st) }
        for (i, a) in args.enumerated() {
            switch a {
            case let v as Int64: sqlite3_bind_int64(st, Int32(i + 1), v)
            case let v as Double: sqlite3_bind_double(st, Int32(i + 1), v)
            default: bind(st, Int32(i + 1), "\(a)")
            }
        }
        sqlite3_step(st)
    }

    private func scalar(_ sql: String) -> Int {
        guard let st = try? prepare(sql) else { return 0 }
        defer { sqlite3_finalize(st) }
        return sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int64(st, 0)) : 0
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw StoreError.sqlite(String(cString: sqlite3_errmsg(db))) }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { throw StoreError.sqlite(String(cString: sqlite3_errmsg(db))) }
        return st
    }

    private func bind(_ st: OpaquePointer?, _ i: Int32, _ v: String?) {
        // lunghezza esplicita: con -1 SQLite si ferma al primo NUL e tronca il testo
        if let v { sqlite3_bind_text(st, i, v, Int32(v.utf8.count), SQLITE_TRANSIENT) } else { sqlite3_bind_null(st, i) }
    }

    private func bind(_ st: OpaquePointer?, _ i: Int32, _ v: Data?) {
        if let v { _ = v.withUnsafeBytes { sqlite3_bind_blob(st, i, $0.baseAddress, Int32(v.count), SQLITE_TRANSIENT) } }
        else { sqlite3_bind_null(st, i) }
    }

    private func str(_ st: OpaquePointer?, _ i: Int32) -> String? {
        sqlite3_column_text(st, i).map { String(decoding: UnsafeBufferPointer(start: $0, count: Int(sqlite3_column_bytes(st, i))), as: UTF8.self) }
    }

    private func data(_ st: OpaquePointer?, _ i: Int32) -> Data? {
        guard let p = sqlite3_column_blob(st, i) else { return nil }
        return Data(bytes: p, count: Int(sqlite3_column_bytes(st, i)))
    }
}

public enum StoreError: Error { case sqlite(String) }
