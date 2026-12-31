import Foundation
import Testing
@testable import TroveCore

/// DNS finto per i test: i nomi vanno a un indirizzo pubblico, gli indirizzi scritti in cifre passano dal sistema (senza rete).
func testDNS(_ host: String) -> [[UInt8]] {
    host.first?.isNumber == true || host.contains(":") ? Enricher.resolve(host) : [[93, 184, 216, 34]]
}

@Suite struct LinkTitleTests {
    private func fetches(_ s: String, dns: (String) -> [[UInt8]] = testDNS) -> Bool { Enricher.titleURL(for: s, enabled: true, resolve: dns) != nil }

    /// Conta l'indirizzo a cui ci si collegherebbe, non come è scritto.
    @Test func classifiesTheResolvedAddress() {
        for u in ["http://127.1:8080/admin", "http://0x7f.0.0.1/", "http://2130706433/", "http://017700000001/", "http://0.0.0.0/",
                  "http://[0:0:0:0:0:0:0:1]/", "http://[::ffff:127.0.0.1]/", "http://[::ffff:c0a8:101]/", "http://[::]/", "http://[fe80::1]/",
                  "http://localhost./", "http://nas.local./", "http://224.0.0.251/"] {
            #expect(!fetches(u), "\(u)")
        }
        #expect(!fetches("https://intranet.example.com/wiki") { _ in [[10, 0, 0, 5]] })                    // nome pubblico, indirizzo privato
        #expect(!fetches("https://doppio.example.com/") { _ in [[93, 184, 216, 34], [192, 168, 1, 1]] }) // basta un indirizzo locale
        #expect(!fetches("https://non-esiste.example.com/") { _ in [] })                                  // non si risolve: non si apre
        #expect(fetches("https://example.com/pagina"))
        #expect(fetches("https://[2606:4700:4700::1111]/"))
    }

    @Test func neverOpensLocalNetwork() {
        for u in ["http://localhost:8080/", "http://127.0.0.1/admin", "http://192.168.1.1/", "http://10.0.0.5/x", "http://172.20.3.4/",
                  "http://169.254.169.254/latest/meta-data", "http://[::1]/", "http://[fd00::1]/", "http://router/", "http://nas.local/",
                  "http://100.64.0.1/", "file:///etc/passwd", "ftp://example.com/"] {
            #expect(!fetches(u), "\(u)")
        }
    }

    @Test func skipsTokensInPath() {
        #expect(!fetches("https://example.com/reset/8f3a9c1e2b7d4a6f0c11"))
        #expect(!fetches("https://app.example.com/magic/eyJhbGciOiJIUzI1NiJ9abc"))
        // UUID, base64url con «-» e «_» (anche in minuscolo), sole cifre, 19 caratteri
        for u in ["https://example.com/reset/550e8400-e29b-41d4-a716-446655440000", "https://example.com/invite/aB3_dE5-gH7_jK9-mN1_pQ3",
                  "https://example.com/invite/ab3-de5-gh7-jk9-mn1-pq3", "https://example.com/reset/ffffffff-aaaa-bbbb-cccc-dddddddddddd",
                  "https://example.com/unsubscribe/12345678901234567890", "https://example.com/v/aB3dE5gH7jK9mN1pQ3s",
                  "https://example.com/join/ab3-de5-gh7-parola-mn1", "https://example.com/reset/token-8f3a-9c1e-2b7d-4a6f"] {
            #expect(!fetches(u), "\(u)")
        }
    }

    /// Il frammento non arriva al server ma lo leggono gli script della pagina: il titolo si scarica dall'URL senza frammento.
    @Test func fragmentIsDroppedNotFetched() {
        func url(_ s: String) -> String? { Enricher.titleURL(for: s, enabled: true, resolve: testDNS)?.absoluteString }
        #expect(url("https://developer.apple.com/documentation/swift/array#topics") == "https://developer.apple.com/documentation/swift/array")
        #expect(url("https://example.com/#access_token=abc123def456ghi789") == "https://example.com/")
        #expect(url("https://example.com/reset/8f3a9c1e2b7d4a6f0c11#x") == nil) // il resto dei controlli vale lo stesso
    }

    @Test func stillFetchesOrdinaryPages() {
        for u in ["https://developer.apple.com/documentation/foundationmodels", "https://www.youtube.com/watch/dQw4w9WgXcQ",
                  "https://it.wikipedia.org/wiki/Bolletta_elettrica", "https://172.217.0.1/", "https://example.com/blog/my-2024-post-title",
                  // trattini, «_», cifre e maiuscole, ma ogni pezzo è di sole lettere o di sole cifre
                  "https://it.wikipedia.org/wiki/Campionato_mondiale_di_calcio_2022", "https://en.wikipedia.org/wiki/Windows_11_version_history",
                  "https://www.amazon.it/Nome-Prodotto-Edizione-2024/dp/B08N5WRWNW", "https://example.com/Blog/My-2024-Post-Title",
                  // una parola mista in un titolo (un id in coda, «utf8», «k8s») non ne fa un token: lo è se lo sono almeno metà dei pezzi
                  "https://medium.com/@user/some-title-here-3f2b8c1e9a7d", "https://dev.to/user/how-to-write-a-good-commit-message-4k2m",
                  "https://stackoverflow.com/questions/12345678/how-to-use-utf8-in-python3", "https://example.com/2024/12/iphone-16-vs-galaxy-s24-ultra",
                  "https://example.com/blog/top-10-mp3-players-2024", "https://example.com/guide/kubernetes-k8s-for-beginners",
                  "https://example.com/news/covid19-vaccine-update-today", "https://example.com/docs/ipv6-migration-guide#step-2"] {
            #expect(fetches(u), "\(u)")
        }
    }
}
