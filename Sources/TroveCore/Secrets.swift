import Foundation

/// Rileva chiavi, token, password e dati di pagamento e li sostituisce con segnaposto stabili (`<OPENAI_KEY_1>`).
public enum Secrets {
    public struct Result: Equatable {
        public var text: String
        public var found: [(kind: String, value: String)]
        /// Il testo supera `limit`: oltre quel punto non è stato analizzato.
        public var truncated = false
        public static func == (a: Result, b: Result) -> Bool { a.text == b.text && a.found.map(\.value) == b.found.map(\.value) }
    }

    /// (tipo, regex, gruppo da sostituire). L'ordine è la priorità quando due regole coprono lo stesso testo.
    /// Regole strette apposta: un falso positivo cambia ciò che l'utente incolla.
    static let rules: [(String, NSRegularExpression, Int)] = [
        // corpo possessivo, fino al primo `-----`: con `[\s\S]*?` ogni BEGIN senza END riesaminava tutto il resto del testo (O(n²))
        ("PRIVATE_KEY", #"-----BEGIN [A-Z ]*PRIVATE KEY(?: BLOCK)?-----(?>[^-]+|-(?!----))*+-----END [A-Z ]*PRIVATE KEY(?: BLOCK)?-----"#, 0),
        // copiata a metà, senza la riga END: le righe base64 che seguono BEGIN
        ("PRIVATE_KEY", #"-----BEGIN [A-Z ]*PRIVATE KEY(?: BLOCK)?-----\s*[A-Za-z0-9+/=]{16,}+(?:\s+[A-Za-z0-9+/=]{16,}+)*+"#, 0),
        ("ANTHROPIC_KEY", #"\bsk-ant-[A-Za-z0-9_\-]{20,}"#, 0),
        ("OPENAI_KEY", #"\bsk-(?:proj-|svcacct-)?[A-Za-z0-9_\-]{20,}"#, 0),
        ("GITHUB_TOKEN", #"\b(?:gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{22,})"#, 0),
        ("GITLAB_TOKEN", #"\bglpat-[A-Za-z0-9_\-]{20,}"#, 0),
        ("HF_TOKEN", #"\bhf_[A-Za-z0-9]{30,}"#, 0),
        ("NPM_TOKEN", #"\bnpm_[A-Za-z0-9]{36}"#, 0),
        ("AWS_KEY", #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#, 0),
        ("SLACK_TOKEN", #"\bxox[abprs]-[A-Za-z0-9-]{10,}"#, 0),
        ("GOOGLE_KEY", #"\bAIza[0-9A-Za-z_\-]{35}|\bya29\.[A-Za-z0-9_\-]{20,}|\bGOCSPX-[A-Za-z0-9_\-]{28}"#, 0),
        ("SENDGRID_KEY", #"\bSG\.[A-Za-z0-9_\-]{22}\.[A-Za-z0-9_\-]{43}"#, 0),
        ("WEBHOOK", #"https://hooks\.slack\.com/services/[A-Za-z0-9/_\-]{20,}|https://(?:ptb\.|canary\.)?discord(?:app)?\.com/api/webhooks/\d+/[A-Za-z0-9_\-]{20,}"#, 0),
        ("AZURE_KEY", #"\b(?:AccountKey|SharedAccessKey)=([A-Za-z0-9+/]{30,}=*)"#, 1),
        ("STRIPE_KEY", #"\b(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{16,}"#, 0),
        ("JWT", #"\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#, 0),
        ("TOKEN", #"\bBearer\s+([A-Za-z0-9._~+/\-]{16,}=*)"#, 1),
        ("TOKEN", #"(?i)\bAuthorization:[ \t]*(?:Basic|Token|ApiKey)[ \t]+([A-Za-z0-9._~+/\-]{8,}=*)"#, 1),
        // header HTTP: X-API-Key, x-auth-token, X-Vault-Token… e i cookie, che sono credenziali per intero
        // il valore non è codice: `process.env.KEY`, `authToken,`, `cacheKey(for: url)`
        ("TOKEN", #"(?i)\b(?:x-[a-z\-]{0,30}(?:key|token|secret|auth)|api-key)[ \t]*:[ \t]*(?![a-z_$]+(?:(?:\.[a-z_$]+)+[!?,;]?|[,;)])(?:[\s"']|$))(?![^\s"']{0,200}[()\[\]{}])([^\s"']{8,})"#, 1),
        ("TOKEN", #"(?i)\b(?:Set-)?Cookie:[ \t]*([\w.\-]{1,64}=[^\s;"']{8,}[^\n"']*)"#, 1),
        ("AWS_KEY", #"(?i)\baws_?secret_?access_?key["']?[ \t]*[:=][ \t]*["']?([A-Za-z0-9/+]{40})(?![A-Za-z0-9/+])"#, 1),
        // variabili d'ambiente in maiuscolo che *finiscono* con la parola chiave: DB_PASSWORD=…, GITHUB_TOKEN=…, PGPASSWORD=…
        // (nessun prefisso nella regex: provarlo a ogni posizione costa 40 passi per carattere)
        // tra virgolette il valore arriva alla virgoletta di chiusura (spazi e simboli compresi)…
        ("PASSWORD", #"(?:\#(envKeys))["']?[ \t]*[=:][ \t]*(["'])((?:(?!\1)[^\n]){4,})\1"#, 2),
        // …senza virgolette arriva allo spazio, meno la punteggiatura che lo chiude (parentesi, virgola, punto, backtick)
        ("PASSWORD", #"(?:\#(envKeys))["']?[ \t]*[=:][ \t]*([^\s"']{3,}[^\s"'),;\]}>`.])"#, 1),
        // chiavi JSON/YAML in qualsiasi forma (`"db_password"`, `apiKey`, `$config['password']`) con valore senza spazi tra virgolette,
        // anche tipografiche, o tra backtick (codice in linea del markdown)
        ("PASSWORD", #"(?i)(?:\#(keys))["']?\]?[ \t]*[:=][ \t]*["'“‘]([^"'“”‘’\s]{4,})["'”’]"#, 1),
        ("PASSWORD", #"(?i)(?:\#(keys))["']?\]?[ \t]*[:=][ \t]*`([^`\s]{4,})`"#, 1),
        // `chiave=valore` senza spazi né virgolette (.env, query string): il valore deve avere una cifra e non sembrare codice.
        // Prima della regola a riga intera, che altrimenti prenderebbe anche `&x=1`. Quantificatori limitati: una fila di `password=` senza spazi non deve costare O(n²)
        ("PASSWORD", #"(?i)(?:\#(keys))=((?=[^\s"'&]{0,200}\d)[^\s"'&()\[\]{}<>,;]{4,200})(?=[\s"'&),;\]}>]|$)"#, 1),
        // YAML senza virgolette, riga intera: `password: hunter22`. Il valore deve avere una cifra o un simbolo (non prosa)
        // e non essere codice (`password: string;`). Vale anche per i file INI: `password = hunter22`.
        // `[ \t]` e non `\s`: con `(?m)` un `\s*` attraversa le righe e una fila di ritorni a capo costa O(n²)
        ("PASSWORD", #"(?im)^[ \t]*["']?[\w.\-]{0,40}(?:pwd["']?[ \t]*:|(?:\#(keys))["']?[ \t]*[:=])[ \t]*((?=[^\s"'#]*[^A-Za-z\s"'#])\#(notCode)[^\s"'#]{3,}[^\s"'#,;{])[ \t]*$"#, 1),
        // riga di comando: --password x, --token=x; mysql -pSEGRETO
        ("PASSWORD", #"(?<!\S)--(?:password|passwd|token|api-key|secret)(?:=|\s+)([^\s"'\-][^\s"']{3,})"#, 1),
        // .netrc: `machine <host> login <utente> password <segreto>`, anche su più righe
        ("PASSWORD", #"(?i)\b(?:machine\s+\S{1,200}|default)\s+login\s+\S{1,200}\s+password\s+([^\s"'`]{4,})"#, 1),
        ("PASSWORD", #"\b(?:sshpass|docker[ \t]+login)\b[^\n]{0,200}?\s-p[ \t]*([^\s"']{4,})"#, 1),
        ("PASSWORD", #"\b(?:mysql|mysqldump|mariadb)\b[^\n]{0,200}?\s-p([^\s"']{4,})"#, 1),
        ("PASSWORD", #"\bcurl\b[^\n]{0,200}?\s(?:-u|--user)\s+(?!\w+://)[^\s:"']{1,64}:([^\s"']{4,})"#, 1),
        ("PASSWORD", #"://[^\s:/@]{0,64}:([^\s/]{1,128})@[^\s@/]+"#, 1),
        ("CARD", #"\b\d{4}(?:[ -]\d{4}){3}(?:\d{1,3})?\b|\b3[47]\d{2}[ -]\d{6}[ -]\d{5}\b"#, 0),
        // senza separatori il solo Luhn non basta (lo supera un numero su dieci): prefisso e lunghezza di Visa, Mastercard, Amex
        ("CARD", #"(?<![\w.])(?:4\d{15}|5[1-5]\d{14}|2(?:2[2-9]\d|[3-6]\d\d|7[01]\d|720)\d{12}|3[47]\d{13})(?!\w)"#, 0),
        ("IBAN", #"\b[A-Z]{2}\d{2}(?: ?[A-Z0-9]{4}){2,7}(?: ?[A-Z0-9]{1,4})?\b"#, 0),
    ].map { ($0.0, try! NSRegularExpression(pattern: $0.1), $0.2) }

    /// Il valore non è codice: niente chiamate (`z.string().min(8)`), catene di identificatori (`process.env.SECRET!`),
    /// tipi (`String?`, `string[]`). Vale solo per la regola YAML, dove `chiave: valore` è anche un campo tipizzato.
    static let notCode = #"(?![^\s"'#]*[()\[\]])(?![A-Za-z_$][\w$]*(?:\.[A-Za-z_$][\w$]*)+[!?]?[ \t]*$)(?![A-Za-z]+(?:\[\]|[?!])[ \t]*$)"#
    static let envKeys = "PASSWORD|PASSWD|PASSPHRASE|SECRET_KEY|PRIVATE_KEY|SECRET|TOKEN|API_?KEY|ACCESS_KEY"
    static let keys = "password|passwd|passphrase|secret_?key|private_?key|client_secret|secret|api_?key|access_?key|token"

    /// Valori che non sono segreti, ma solo se lo sono per intero: booleani, riferimenti a variabili (`$API_KEY`), segnaposto
    /// (`changeme`, `example`, `YOUR_API_KEY`, `your-api-key`, `xxxx`, un solo simbolo ripetuto: `....`, `****`).
    /// Nel dubbio è un segreto: `prod_example_9f8a`, `your-9f8a7b6c` e `!@#$%^&*` si mascherano.
    static func isPlaceholder(_ v: String) -> Bool {
        ["true", "false", "null", "none", "nil", "undefined", "changeme", "example"].contains(v.lowercased())
            || v.range(of: #"^(?:\$[{(]?\w+[})]?|(?i:your[_\-][a-z_\-]+)|[xX]+|([^\p{L}\p{N}])\1*)$"#, options: .regularExpression) != nil
    }

    /// `<your-key>` e `[REDACTED]`: il valore si apre e si chiude con il delimitatore (la chiusura può restare subito fuori dal valore).
    static func isDelimited(_ ns: NSString, value r: NSRange) -> Bool {
        let open = ns.character(at: r.location), end = NSMaxRange(r)
        guard open == 60 || open == 91 else { return false } // < [
        let close: unichar = open == 60 ? 62 : 93
        return ns.character(at: end - 1) == close || (end < ns.length && ns.character(at: end) == close)
    }

    /// Il valore inizia con un backtick: è un comando (`cat /run/secret`) solo se dentro c'è uno spazio, cioè il valore si ferma
    /// a uno spazio e il backtick si richiude più avanti sulla riga. Senza spazi è codice in linea del markdown: un segreto.
    static func isCommand(_ ns: NSString, value r: NSRange) -> Bool {
        let end = NSMaxRange(r)
        guard end < ns.length, [32, 9].contains(ns.character(at: end)), !ns.substring(with: r).dropFirst().contains("`") else { return false }
        return ns.substring(with: NSRange(location: end, length: min(200, ns.length - end))).prefix { $0 != "\n" }.contains("`")
    }

    /// Dati personali italiani (regole e checksum dalla rete regex di rizzo-pii), solo con `pii: true`.
    /// Dopo i segreti: `admin:pass@host` resta PASSWORD, non EMAIL.
    static let piiRules: [(String, NSRegularExpression, Int)] = [
        // il lookbehind fa partire il match solo all'inizio di una sequenza: senza, un testo lungo senza @ costa O(n²)
        ("EMAIL", #"(?<![A-Za-z0-9._%+\-])[A-Za-z0-9._%+\-]{1,64}@[A-Za-z0-9.\-]{1,253}\.[A-Za-z]{2,24}\b"#, 0),
        // forma con omocodia (cifre sostituite da LMNPQRSTUV): il checksum decide
        ("CF", #"\b[A-Za-z]{6}[\dLMNPQRSTUVlmnpqrstuv]{2}[A-Za-z][\dLMNPQRSTUVlmnpqrstuv]{2}[A-Za-z][\dLMNPQRSTUVlmnpqrstuv]{3}[A-Za-z]\b"#, 0),
        ("PIVA", #"(?<!\d)\d{11}(?!\d)"#, 0),
        // cellulare: 10 cifre (3xx + 7); fisso: prefisso che non inizia per 00. `350 000 000` e `0012345678` non sono telefoni
        ("PHONE", #"(?<![\w.])(?:\+39[\s.\-]?)?(?:3\d{2}[\s.\-]?\d{3}[\s.\-]?\d{4}|0[1-9]\d{0,2}[\s.\-]?\d{5,8})(?!\w)"#, 0),
    ].map { ($0.0, try! NSRegularExpression(pattern: $0.1), $0.2) }

    /// Oltre questo numero di caratteri il testo non viene analizzato (`Result.truncated`): le regex sono lineari, il tetto evita sorprese.
    public static let limit = 1_000_000

    public static func redact(_ s: String, pii: Bool = false) -> Result {
        let ns = s as NSString
        let scan = NSRange(location: 0, length: min(ns.length, limit))
        var taken: [(NSRange, String)] = []
        // posizioni già coperte da un segreto: il controllo di sovrapposizione resta lineare anche con centomila match
        var covered = [Bool](repeating: false, count: scan.length)
        for (kind, re, group) in pii ? rules + piiRules : rules {
            for m in re.matches(in: s, range: scan) {
                var r = m.range(at: group)
                guard r.location != NSNotFound, !covered[r.location..<NSMaxRange(r)].contains(true) else { continue }
                // valore aperto da un backtick; tra virgolette il backtick è un carattere qualunque
                if kind == "PASSWORD" || kind == "TOKEN", ns.character(at: r.location) == 96,
                   r.location == 0 || ![34, 39].contains(ns.character(at: r.location - 1)) {
                    if isCommand(ns, value: r) { continue }
                    // si maschera il contenuto, non i backtick
                    while r.length > 0, ns.character(at: r.location) == 96 { r = NSRange(location: r.location + 1, length: r.length - 1) }
                    while r.length > 0, ns.character(at: NSMaxRange(r) - 1) == 96 { r.length -= 1 }
                    // un altro backtick in mezzo: sono più frammenti di codice in fila (`…_TOKEN=`/`…_API_KEY=`), non un valore
                    guard r.length > 0, !ns.substring(with: r).contains("`") else { continue }
                }
                let v = ns.substring(with: r)
                if kind == "CARD", !luhn(v) { continue }
                if kind == "IBAN", !iban(v.replacingOccurrences(of: " ", with: "")) { continue }
                if kind == "OPENAI_KEY", !v.contains(where: \.isNumber) { continue } // es. .sk-loading-spinner-container
                if kind == "PASSWORD", v.allSatisfy(\.isNumber) { continue } // TTL, porte; un token di sole cifre resta un token
                if kind == "PASSWORD" || kind == "TOKEN", isPlaceholder(v) || isDelimited(ns, value: r) { continue }
                if kind == "CF", !cf(v.uppercased()) { continue }
                if kind == "PIVA", !piva(v) { continue }
                taken.append((r, kind))
                for i in r.location..<NSMaxRange(r) { covered[i] = true }
            }
        }
        taken.sort { $0.0.location < $1.0.location }
        var counters: [String: Int] = [:], names: [String: String] = [:]
        var found: [(String, String)] = []
        var out = "", pos = 0
        for (r, kind) in taken {
            let v = ns.substring(with: r)
            if names[v] == nil {
                counters[kind, default: 0] += 1
                names[v] = "<\(kind)_\(counters[kind]!)>"
                found.append((kind, v))
            }
            out += ns.substring(with: NSRange(location: pos, length: r.location - pos)) + names[v]!
            pos = NSMaxRange(r)
        }
        return Result(text: out + ns.substring(from: pos), found: found, truncated: ns.length > limit)
    }

    public static func contains(_ s: String) -> Bool { !redact(String(s.prefix(20000))).found.isEmpty }

    static func luhn(_ s: String) -> Bool {
        let d = s.compactMap(\.wholeNumberValue)
        guard (13...19).contains(d.count) else { return false }
        let sum = d.reversed().enumerated().reduce(0) { acc, e in
            let x = e.offset % 2 == 1 ? e.element * 2 : e.element
            return acc + (x > 9 ? x - 9 : x)
        }
        return sum % 10 == 0
    }

    static func piva(_ s: String) -> Bool {
        let d = s.compactMap(\.wholeNumberValue)
        guard d.count == 11 else { return false }
        let t = (0..<10).reduce(0) { acc, i in
            let x = i % 2 == 0 ? d[i] : d[i] * 2
            return acc + (x > 9 ? x - 9 : x)
        }
        return (10 - t % 10) % 10 == d[10]
    }

    /// Carattere di controllo del codice fiscale: valori tabellari per le posizioni dispari, A=0…Z=25 / 0…9 per le pari.
    static func cf(_ s: String) -> Bool {
        let odd = [1, 0, 5, 7, 9, 13, 15, 17, 19, 21, 2, 4, 18, 20, 11, 3, 6, 8, 12, 14, 16, 10, 22, 25, 24, 23] // A…Z (0…9 come A…J)
        let c = Array(s.utf8)
        guard c.count == 16 else { return false }
        var t = 0
        for (i, ch) in c.prefix(15).enumerated() {
            let v = ch >= 65 ? Int(ch) - 65 : Int(ch) - 48 // lettera o cifra → 0…25 / 0…9
            t += i % 2 == 0 ? odd[v] : v
        }
        return Int(c[15]) - 65 == t % 26
    }

    static func iban(_ s: String) -> Bool {
        let r = String(s.dropFirst(4) + s.prefix(4))
        var rem = 0
        for ch in r {
            let v = ch.isNumber ? String(ch) : String(Int(ch.asciiValue!) - 55)
            for digit in v { rem = (rem * 10 + digit.wholeNumberValue!) % 97 }
        }
        return rem == 1
    }
}
