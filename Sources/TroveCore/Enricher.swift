import CoreGraphics
import Foundation
import ImageIO
import LinkPresentation
import Vision

/// Arricchimento in background: OCR immagini, titolo link, tag semantici, embedding.
public enum Enricher {
    public static func enrich(_ item: ClipItem, store: Store) async {
        var ocr: String?
        var title: String?
        var ocrFailed = false
        if item.kind == .image, let url = item.blobPath.flatMap(store.blobURL),
           let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            do { ocr = try await self.ocr(cg) } catch { ocrFailed = true }
        }
        // solo se manca: un ri-arricchimento (aggiornamento, ripristino) non riapre tutta la history
        if item.kind == .link, item.title == nil, let url = titleURL(for: item.text, enabled: UserDefaults.standard.bool(forKey: "fetchLinkTitles")) {
            title = await linkTitle(url)
        }
        var full = item
        full.ocr = ocr ?? item.ocr
        full.title = title ?? item.title
        let basis = basis(for: full)
        let tags = basis.count >= 3 ? await SemanticTagger.keywords(for: basis) : []
        let emb = Embedder.embed(basis)
        store.update(ocr: ocr, title: title, tags: tags.isEmpty ? nil : tags.joined(separator: ", "),
                     embedding: emb?.vec, lang: lang(embedded: emb?.lang, basis: basis, ocrFailed: ocrFailed), for: item.id)
    }

    /// Testo da cui nascono tag ed embedding, con i segreti mascherati: i tag si vedono in chiaro nel pannello e finiscono
    /// nell'indice di ricerca e nel backup (da `https://bob:hunter22@example.com` il modello tirava fuori «hunter»).
    static func basis(for item: ClipItem) -> String {
        Secrets.redact([item.text, item.ocr ?? "", item.title ?? ""].joined(separator: "\n")).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Lingua da salvare. Vuota = arricchito, senza embedding: l'elemento non torna in coda. `nil` = da riprovare al prossimo
    /// avvio: l'OCR ha dato errore, o il testo c'era ma il modello di embedding non era disponibile in quel momento.
    static func lang(embedded: String?, basis: String, ocrFailed: Bool) -> String? {
        embedded ?? (ocrFailed || basis.count >= 3 ? nil : "")
    }

    public static func ocr(_ image: CGImage) async throws -> String {
        var req = RecognizeTextRequest()
        req.recognitionLanguages = [Locale.Language(identifier: "it-IT"), Locale.Language(identifier: "en-US")]
        req.usesLanguageCorrection = true
        let obs = try await req.perform(on: image)
        return obs.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    /// Aprire un link copiato rivela l'IP al sito e può consumare link monouso: solo su richiesta dell'utente,
    /// e mai per URL con credenziali o query (token, firme, reset password), con un token nel percorso
    /// o verso la rete locale (router, NAS, servizi su localhost).
    static func titleURL(for text: String, enabled: Bool, resolve: (String) -> [[UInt8]] = Enricher.resolve) -> URL? {
        // il frammento non arriva al server ma lo leggono gli script della pagina (#access_token=…): si apre l'URL senza
        var parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
        parts?.fragment = nil
        guard enabled, let u = parts?.url,
              ["http", "https"].contains(u.scheme?.lowercased() ?? ""), let host = u.host?.lowercased(),
              u.user == nil, u.password == nil, u.query == nil, !isLocal(host, resolve: resolve) else { return nil }
        // Token nel percorso, nel dubbio non si apre: un UUID, oppure 16+ lettere e cifre di fila con almeno una cifra
        // (/reset/8f3a9c1e2b7d4a6f, un JWT).
        if u.path.range(of: #"(?i:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-)|(?=[A-Za-z0-9]*\d)[A-Za-z0-9]{16,}"#, options: .regularExpression) != nil { return nil }
        // Oppure 16+ caratteri con «-» e «_» in cui almeno metà dei pezzi mescola lettere e cifre (base64url: aB3_dE5-gH7…).
        // In un titolo i pezzi misti sono pochi: un id in coda (Medium, dev.to), «utf8», «k8s», «s24».
        let runs = u.path.components(separatedBy: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_").inverted)
        if runs.contains(where: { run in
            let pieces = run.split(whereSeparator: { $0 == "-" || $0 == "_" })
            return run.count >= 16 && 2 * pieces.count(where: { $0.contains(where: \.isNumber) && $0.contains(where: \.isLetter) }) >= pieces.count
        }) { return nil }
        return u
    }

    /// Locale se lo è uno degli indirizzi a cui il sistema collegherebbe `host`, o se non si risolve.
    /// Si classifica l'indirizzo, non il modo in cui è scritto: `127.1`, `0x7f.0.0.1`, `[0:0:0:0:0:0:0:1]` sono tutti loopback.
    // ponytail: la risoluzione è bloccante (una ricerca DNS, in background) e non copre redirect né DNS che cambia risposta:
    // servirebbe scaricare il titolo con una URLSession che controlla ogni salto.
    static func isLocal(_ host: String, resolve: (String) -> [[UInt8]] = Enricher.resolve) -> Bool {
        var h = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        while h.hasSuffix(".") { h.removeLast() }
        // nomi della rete interna: nemmeno una richiesta DNS
        if !h.contains(":"), !h.contains(".") && !h.allSatisfy(\.isNumber) { return true }
        if [".local", ".localhost", ".internal", ".lan", ".home.arpa"].contains(where: h.hasSuffix) { return true }
        let addresses = resolve(h)
        return addresses.isEmpty || addresses.contains(where: isLocalAddress)
    }

    /// Indirizzi (4 o 16 byte) di `host` secondo il sistema; `getaddrinfo` accetta le stesse forme della rete (`127.1`, `2130706433`).
    static func resolve(_ host: String) -> [[UInt8]] {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0 else { return [] }
        defer { freeaddrinfo(res) }
        var out: [[UInt8]] = []
        var p = res
        while let ai = p?.pointee {
            if ai.ai_family == AF_INET {
                out.append(ai.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } })
            } else if ai.ai_family == AF_INET6 {
                out.append(ai.ai_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } })
            }
            p = ai.ai_next
        }
        return out
    }

    /// Loopback, reti private, link-local, CGNAT, multicast e non specificato; un IPv6 che incapsula un IPv4 vale come quell'IPv4.
    static func isLocalAddress(_ a: [UInt8]) -> Bool {
        if a.count == 16 {
            if a[..<10].allSatisfy({ $0 == 0 }), a[10] == 0xff, a[11] == 0xff { return isLocalAddress(Array(a[12...])) }
            return a[..<15].allSatisfy { $0 == 0 } || a[0] & 0xfe == 0xfc || (a[0] == 0xfe && a[1] & 0xc0 == 0x80) || a[0] == 0xff
        }
        guard a.count == 4 else { return true }
        return a[0] == 0 || a[0] == 10 || a[0] == 127 || a[0] >= 224 || (a[0] == 169 && a[1] == 254) || (a[0] == 192 && a[1] == 168)
            || (a[0] == 172 && (16...31).contains(a[1])) || (a[0] == 100 && (64...127).contains(a[1]))
    }

    @MainActor
    static func linkTitle(_ url: URL) async -> String? {
        let p = LPMetadataProvider()
        p.timeout = 6
        return try? await p.startFetchingMetadata(for: url).title
    }
}
