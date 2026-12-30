import Foundation
import Testing
@testable import TroveCore

@Suite struct RedactionGapTests {
    private func kinds(_ s: String, pii: Bool = false) -> [String] { Secrets.redact(s, pii: pii).found.map(\.kind) }

    @Test func formatsThatUsedToSlipThrough() {
        #expect(Secrets.redact("password: hunter22").text == "password: <PASSWORD_1>")
        #expect(Secrets.redact("PGPASSWORD=s3cretpw psql").text == "PGPASSWORD=<PASSWORD_1> psql")
        #expect(Secrets.redact("pg_dump --password s3cretpw db").text == "pg_dump --password <PASSWORD_1> db")
        #expect(Secrets.redact("cli --token=abcd1234").text == "cli --token=<PASSWORD_1>")
        #expect(Secrets.redact("mysql -u root -ps3cretpw app").text == "mysql -u root -p<PASSWORD_1> app")
        #expect(kinds("-----BEGIN PGP PRIVATE KEY BLOCK-----\nlQOYBF\n-----END PGP PRIVATE KEY BLOCK-----") == ["PRIVATE_KEY"])
        #expect(kinds("https://hooks.slack.com/services/T0000/B0000/XXXXXXXXXXXXXXXXXXXXXXXX") == ["WEBHOOK"])
        #expect(kinds("https://discord.com/api/webhooks/123456789/abcdefghijklmnopqrstuvwxyz012345") == ["WEBHOOK"])
        // costruita a runtime: scritta per intero, la push protection di GitHub la blocca come chiave vera
        #expect(kinds(["SG", String(repeating: "a", count: 22), String(repeating: "b", count: 43)].joined(separator: ".")) == ["SENDGRID_KEY"])
        #expect(kinds("GOCSPX-abcdefghijklmnopqrstuvwxyz12") == ["GOOGLE_KEY"])
        #expect(Secrets.redact("DefaultEndpointsProtocol=https;AccountKey=abcdEFGHijklMNOPqrstUVWXyz0123456789+/ab==;").text
                == "DefaultEndpointsProtocol=https;AccountKey=<AZURE_KEY_1>;")
        #expect(Secrets.redact("Authorization: Basic dXNlcjpwYXNzd29yZA==").text == "Authorization: Basic <TOKEN_1>")
    }

    @Test func assignmentsInAnyCaseAndWithSymbols() {
        for (s, want) in [
            ("password=hunter22", "password=<PASSWORD_1>"),
            (#""db_password": "s3cret!x""#, #""db_password": "<PASSWORD_1>""#),
            ("db_password: s3cret!x", "db_password: <PASSWORD_1>"),
            ("client_secret=abc123def456&x=1", "client_secret=<PASSWORD_1>&x=1"),
            ("SECRET_KEY = 'abc12345'", "SECRET_KEY = '<PASSWORD_1>'"),
            ("aws_secret_access_key = wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", "aws_secret_access_key = <AWS_KEY_1>"),
            // simboli nel valore: prima restava in chiaro, o redatto a metà
            ("DB_PASSWORD=Xk9;mP2(qR7{w", "DB_PASSWORD=<PASSWORD_1>"),
            (#"DB_PASSWORD="Xk9;mP2 (qR7{w""#, #"DB_PASSWORD="<PASSWORD_1>""#),
            ("DB_PASSWORD=p@ss(word)1", "DB_PASSWORD=<PASSWORD_1>"),
            ("export FOO_TOKEN=abc123; echo ok", "export FOO_TOKEN=<PASSWORD_1>; echo ok"),
            ("curl -u admin:s3cretpw https://x.io", "curl -u admin:<PASSWORD_1> https://x.io"),
            ("redis://:s3cretpw@host:6379", "redis://:<PASSWORD_1>@host:6379"),
        ] {
            #expect(Secrets.redact(s).text == want)
        }
    }

    @Test func placeholdersAndCodeAreNotSecrets() {
        for s in ["TOKEN: true", "API_KEY=$API_KEY", "API_KEY=${API_KEY}", "PASSWORD=<your-password>", "PASSWORD: [REDACTED]",
                  #"password=os.getenv("DB_PASS")"#, "connect(user=u, password=password, port=5432)",
                  #""forgot_password": "Forgot your password?""#, "secret_key_base: vedi il wiki", "curl -u https://x.io",
                  // l'output di `env`: PWD è la cartella corrente, non una password
                  "PWD=/private/tmp/build2/x", "OLDPWD=/home/me/app2", #"declare -x PWD="/home/me/app""#, #""pwd": "/home/me/app""#] {
            #expect(kinds(s) == [], "\(s)")
        }
    }

    /// Le regole nuove restano lineari: nessun input grande quanto il limite deve bloccare la redazione.
    @Test func assignmentRulesAreLinear() {
        for unit in ["TOKEN=)", "password=", "password=a", "a.b-", "PASSWORD=\"", "curl -u ", "db_password: ", "x:y@", "password:\n", "API_KEY = '"] {
            #expect(growsLinearly { _ = Secrets.redact(String(repeating: unit, count: $0 / unit.count), pii: true) }, "\(unit.debugDescription) non lineare")
        }
    }

    /// Carte scritte senza separatori: prefisso e lunghezza del circuito (Visa, Mastercard, Amex) più Luhn.
    @Test func cardsWithoutSeparators() {
        for n in ["4111111111111111", "5555555555554444", "2223003122003222", "378282246310005"] {
            #expect(Secrets.redact("carta \(n), scad. 12/29").text == "carta <CARD_1>, scad. 12/29", "\(n)")
        }
        for s in ["carta 4111111111111112",            // Luhn sbagliato
                  "ordine 9111111111111119", "ordine 1234567890123452", // prefisso di nessun circuito
                  "timestamp 1700000000000", "id 44111111111111111", "x4111111111111111", "0.4111111111111111"] {
            #expect(kinds(s) == [], "\(s)")
        }
    }

    /// Un cellulare ha 10 cifre e un prefisso fisso non inizia per 00: grandezze e identificativi non sono telefoni.
    @Test func phoneNeedsPlausibleShape() {
        for s in ["file di 350 000 000 byte", "totale 350.000.000", "id 0012345678", "codice 00123-45678"] {
            #expect(kinds(s, pii: true) == [], "\(s)")
        }
        for s in ["cell 339 1234567", "cell 3391234567", "tel +39 02 1234567", "ufficio 06 12345678", "+39 333 123 4567"] {
            #expect(kinds(s, pii: true) == ["PHONE"], "\(s)")
        }
    }

    /// `chiave: valore` a riga intera è YAML solo se il valore non ha la forma di un tipo o di un'espressione.
    @Test func typedFieldsAndExpressionsAreNotYamlSecrets() {
        for s in ["  password: string;", "    password: String,", "password: String?", "password: z.string().min(8)", "secret: process.env.SECRET!",
                  "secret: config.secret", "password: string[]", "api_key: Optional[str] = None", "password: {"] {
            #expect(kinds(s) == [], "\(s)")
        }
        for s in ["password: hunter22", "db_password: s3cret!x", "secret: my-value", "api_key: abc.def-123", "  pwd: Tr0ub4dor&3  "] {
            #expect(kinds(s) == ["PASSWORD"], "\(s)")
        }
    }

    @Test func headersTokensAndDashP() {
        for (s, want) in [
            ("X-API-Key: 9f8e7d6c5b4a39281716", "X-API-Key: <TOKEN_1>"),
            (#"curl -H "x-auth-token: 9f8e7d6c5b4a39281716" https://x.io"#, #"curl -H "x-auth-token: <TOKEN_1>" https://x.io"#),
            ("Authorization: Token 9f8e7d6c5b4a39281716", "Authorization: Token <TOKEN_1>"),
            ("Cookie: sessionid=9f8e7d6c5b4a39281716abcd; theme=dark", "Cookie: <TOKEN_1>"),
            (#"{"token": "abc123def456ghi789"}"#, #"{"token": "<PASSWORD_1>"}"#),
            ("https://x.io/cb?token=abcd1234efgh5678&x=1", "https://x.io/cb?token=<PASSWORD_1>&x=1"),
            ("sshpass -p s3cretpw ssh host", "sshpass -p <PASSWORD_1> ssh host"),
            ("docker login -u me -p s3cretpw registry.io", "docker login -u me -p <PASSWORD_1> registry.io"),
        ] {
            #expect(Secrets.redact(s).text == want)
        }
    }

    @Test func headerAndTokenRulesSpareCodeAndProse() {
        for s in ["Cookie: accetta tutti i cookie del sito", "Il token: scade domani", "max_tokens: 1024", "token: string;",
                  #"token = request.headers.get("x")"#, "tokenizer = AutoTokenizer.from_pretrained(name)", #"if token == "else" { }"#,
                  "x-requested-with: XMLHttpRequest", "X-Frame-Options: DENY", "docker run -p 8080:8080 nginx", "mkdir -p build/release",
                  "ssh -p 2222 host", "Authorization: richiesta per tutte le chiamate", "connect(token=token, retries=3)"] {
            #expect(kinds(s) == [], "\(s)")
        }
    }

    @Test func headerRulesAreLinear() {
        for unit in ["x-a-", "X-API-Key: ", "X-API-Key:", "Cookie: a=", "Cookie:\n", "Authorization: Token ", "sshpass -p ", "docker login ", "token=", "token: a.b\n", "password: a.b.c"] {
            #expect(growsLinearly { _ = Secrets.redact(String(repeating: unit, count: $0 / unit.count), pii: true) }, "\(unit.debugDescription) non lineare")
        }
    }

    @Test func iniNetrcAndMoreKeyNames() {
        for (s, want) in [
            ("password = hunter22", "password = <PASSWORD_1>"),
            ("[client]\nuser = root\npassword = s3cretpw\nport = 3306", "[client]\nuser = root\npassword = <PASSWORD_1>\nport = 3306"),
            ("machine api.x.io login me password s3cretpw", "machine api.x.io login me password <PASSWORD_1>"),
            ("machine api.x.io\n  login me\n  password s3cretpw", "machine api.x.io\n  login me\n  password <PASSWORD_1>"),
            ("default login anon password s3cretpw", "default login anon password <PASSWORD_1>"),
            (#"curl -H "Api-Key: 9f8e7d6c5b4a39281716" https://x.io"#, #"curl -H "Api-Key: <TOKEN_1>" https://x.io"#),
            ("passphrase: correct-horse-9", "passphrase: <PASSWORD_1>"),
            ("SSH_PASSPHRASE=correct-horse", "SSH_PASSPHRASE=<PASSWORD_1>"),
            ("private_key: MIIEvQIBADANBgkqhkiG9w0BAQEFAAS", "private_key: <PASSWORD_1>"),
        ] {
            #expect(Secrets.redact(s).text == want)
        }
    }

    @Test func iniRuleSparesCodeAndProse() {
        for s in ["password = getpass.getpass()", "self.password = password", "password = args.password", #"password = os.environ["DB_PASS"]"#,
                  "password = None", "token = tokens[0]", "secret = 42", "const password = hunter22", "password = a + b2", "password = hunter22;",
                  "login e password dimenticati", "inserisci login utente password segreta", "the machine needs a login and a password reset",
                  "passphrase = richiesta", "Api-Key: vedi sotto", "private key: conservala bene"] {
            #expect(kinds(s) == [], "\(s)")
        }
    }

    @Test func iniAndNetrcRulesAreLinear() {
        for unit in ["password = ", "password = a.b\n", "machine ", "machine a login ", "machine\n", "default login a password ", "Api-Key: ", "api-", "passphrase=", "private_key = "] {
            #expect(growsLinearly { _ = Secrets.redact(String(repeating: unit, count: $0 / unit.count), pii: true) }, "\(unit.debugDescription) non lineare")
        }
    }

    /// Una chiave privata copiata a metà (senza la riga END) è comunque una chiave privata.
    @Test func partialPrivateKeyIsRedacted() {
        let body = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7\nVJTUt9Us8cKjMzEfYyjiWA4R4/M2bS1GB4t7NXp98C3SC6dVMvDu"
        #expect(Secrets.redact("-----BEGIN RSA PRIVATE KEY-----\n\(body)\n(troncato)").text == "<PRIVATE_KEY_1>\n(troncato)")
        #expect(Secrets.redact("chiave:\n-----BEGIN OPENSSH PRIVATE KEY-----\n\(body)").text == "chiave:\n<PRIVATE_KEY_1>")
        // intera: un solo segnaposto, come prima
        #expect(Secrets.redact("-----BEGIN PRIVATE KEY-----\n\(body)\n-----END PRIVATE KEY-----\nfine").text == "<PRIVATE_KEY_1>\nfine")
        #expect(kinds("la riga -----BEGIN PRIVATE KEY----- apre il file") == [])
        #expect(growsLinearly { _ = Secrets.redact(String(repeating: "-----BEGIN PRIVATE KEY-----\n", count: $0 / 28)) })
        #expect(growsLinearly { _ = Secrets.redact("-----BEGIN PRIVATE KEY-----\n" + String(repeating: "A\n", count: $0 / 2)) })
    }

    /// Falsi positivi misurati sul codice del progetto: dopo un header, segnaposto e codice non sono token.
    @Test func headersSparePlaceholdersAndCode() {
        for s in ["X-API-Key: ${API_KEY}", "x-api-key: YOUR_API_KEY", "x-goog-api-key: process.env.KEY", "let x-cache-key: cacheKey(for: url)",
                  "X-API-Key: <TOKEN_1>", "'X-Auth-Token': authToken,", "X-Api-Key: xxxxxxxxxxxx", "Api-Key: CHANGEME", "x-api-key: your-api-key-here",
                  #"curl -H "x-api-key: settings.apiKey" x.io"#] {
            #expect(kinds(s) == [], "\(s)")
        }
        #expect(Secrets.redact("X-API-Key: 9f8e7d6c5b4a39281716").text == "X-API-Key: <TOKEN_1>")
        #expect(Secrets.redact("X-Auth-Token: user.name.9f8e7d6c").text == "X-Auth-Token: <TOKEN_1>") // i punti da soli non fanno codice
        // «your» o «xxx» dentro un token vero non ne fanno un segnaposto
        #expect(Secrets.redact("X-API-Key: 9f8eyour7d6c5b4a3928").text == "X-API-Key: <TOKEN_1>")
        #expect(Secrets.redact("Bearer 9f8e7d6cXxX5b4a39281716abcd").text == "Bearer <TOKEN_1>")
        #expect(Secrets.redact("DB_PASSWORD=myexample99").text == "DB_PASSWORD=<PASSWORD_1>")
    }

    /// Una virgoletta subito dopo `=` apre sempre un valore, anche con virgolette annidate: nel dubbio si maschera.
    /// (`"TOKEN=" + token` torna un falso positivo: accettato.)
    @Test func quotedValuesAreAlwaysRedacted() {
        for s in [#""DB_PASSWORD="Xk9;mP2 (qR7{w"""#, #""password: "S3cret!"""#, #""api_key: "your_real_k3y_9f8a"""#] {
            #expect(kinds(s) == ["PASSWORD"], "\(s)")
        }
        #expect(Secrets.redact(#"export DB_PASSWORD="Xk9 mP2""#).text == #"export DB_PASSWORD="<PASSWORD_1>""#)
        #expect(Secrets.redact(#"{"API_KEY": "abc 12345"}"#).text == #"{"API_KEY": "<PASSWORD_1>"}"#)
        #expect(Secrets.redact(#"{"token": "abc123def456"}"#).text == #"{"token": "<PASSWORD_1>"}"#)
        #expect(Secrets.redact(#"docker run -e A="1" -e TOKEN="x y z" img"#).text == #"docker run -e A="1" -e TOKEN="<PASSWORD_1>" img"#)
        // virgolette diverse: il valore è annidato nella stringa
        #expect(Secrets.redact(#"sh -c "SECRET_KEY='abc 12345' ./run""#).text == #"sh -c "SECRET_KEY='<PASSWORD_1>' ./run""#)
        #expect(Secrets.redact(#"echo 'token="abc123def456"'"#).text == #"echo 'token="<PASSWORD_1>"'"#)
        #expect(Secrets.redact(#"curl -d "password=hunter22" x.io"#).text == #"curl -d "password=<PASSWORD_1>" x.io"#)
    }

    /// Puntini e segnaposto non sono valori; il valore si ferma prima della punteggiatura che lo chiude.
    @Test func ellipsisAndTrailingPunctuation() {
        for s in ["(for example `export API_KEY=…`).", "export API_KEY=...", "API_KEY=YOUR_API_KEY", "TOKEN=xxxxxxxx", "PASSWORD=`cat pw.txt`", "DB_PASSWORD=changeme"] {
            #expect(kinds(s) == [], "\(s)")
        }
        #expect(Secrets.redact("`f(TOKEN=abc123);`").text == "`f(TOKEN=<PASSWORD_1>);`")
        #expect(Secrets.redact("usa TOKEN=abc123.").text == "usa TOKEN=<PASSWORD_1>.")
        #expect(Secrets.redact("TOKEN=abc123))))))))))").text == "TOKEN=<PASSWORD_1>))))))))))")
        #expect(Secrets.redact("`machine host login utente password segreto9`, poi").text == "`machine host login utente password <PASSWORD_1>`, poi")
    }

    /// Nel dubbio si maschera: un apostrofo prima sulla riga non deve lasciare la password in chiaro.
    @Test func apostrophesDoNotUnmaskPasswords() {
        for s in ["Don't forget, password: 'hunter22'", "Here's the login. password = 'hunter22'", #"echo "don't"; export DB_PASSWORD='hunter22'"#,
                  #"const s = "it's"; const password = 'hunter22';"#, #"{"msg": "say \"hi", "password": "hunter22"}"#,
                  #"const note = 'x' + "y\""; const apiKey = "k3y-9f8a7b6c";"#, #"he said "hi and PASSWORD="hunter22""#,
                  "echo 'don't'; export DB_PASSWORD='hunter22'", "const s = 'it's'; const password = 'hunter22';",
                  #"{'msg': 'say \'hi', 'password': 'hunter22'}"#, "he said 'hi and PASSWORD='hunter22'",
                  "l'utente c'è, password: 'hunter22'", "it's TOKEN='abc def'",
                  "l'API_KEY='9f8a7b6c5d4e'", "il valore dell'API_KEY='9f8a7b6c5d4e'"] {
            #expect(kinds(s) == ["PASSWORD"], "\(s)")
        }
    }

    /// Un token di sole cifre in un header è una credenziale; lo scarto dei numeri vale solo per le password (TTL, porte).
    @Test func numericTokensAreRedacted() {
        for s in ["X-API-Key: 1234567890123456", "Authorization: Token 12345678901234", "Authorization: Bearer 1234567890123456789012"] {
            #expect(kinds(s) == ["TOKEN"], "\(s)")
        }
        #expect(kinds("PASSWORD_TTL=3600") == [])
    }

    /// Un valore è un segnaposto solo se lo è per intero, non se contiene quelle parole o inizia con quei caratteri.
    @Test func placeholdersMustBeTheWholeValue() {
        for s in ["password='my-example-pw1'", "SECRET=prod_example_9f8a7b6c", "API_KEY=your-9f8a7b6c5d4e3f2a", "PASSWORD=example-Pa55w0rd",
                  #"api_key: "your_real_k3y_9f8a""#, "PASSWORD=...hidden123real", #"password: "...S3cret!""#,
                  "PASSWORD=!@#$%^&*", #"password: "*&^%$#@!""#, "PASSWORD=<3mylove99", "PASSWORD=[abc123",
                  "PASSWORD=<3mylove99 > log", "PASSWORD=[abc123 (vedi [2])"] {
            #expect(kinds(s) == ["PASSWORD"], "\(s)")
        }
        for s in ["Authorization: Bearer your-9f8a7b6c5d4e3f2a1b0c", "Authorization: Bearer abc-example-9f8a7b6c5d4e3f"] {
            #expect(kinds(s) == ["TOKEN"], "\(s)")
        }
        for s in ["DB_PASSWORD=changeme", "PASSWORD=example", "API_KEY=your-api-key", "API_KEY=YOUR_API_KEY", "PASSWORD=xxxxxxxx", #"password: "....""#,
                  #"password: "…………""#, "PASSWORD=********", "DB_PASSWORD=`cat /run/secret`", "TOKEN=<your-token>", "password: [REDACTED]", "TOKEN=${TOKEN}"] {
            #expect(kinds(s) == [], "\(s)")
        }
    }

    /// Il codice in linea del markdown è il modo normale di scrivere una password in una chat: si maschera il contenuto dei backtick.
    /// Resta in chiaro solo un comando (`cat /run/secret`), che ha uno spazio dentro.
    @Test func inlineCodeValuesAreRedacted() {
        for (s, v) in [("password: `hunter22`", "hunter22"), ("PASSWORD=`hunter22`", "hunter22"), ("API_KEY=`k3y-9f8a7b6c`, poi riavvia", "k3y-9f8a7b6c"),
                       ("X-API-Key: `abc123def456`", "abc123def456"), ("la password è password: `hunter22`", "hunter22"),
                       ("token: `ghx_9f8a7b6c5d` (non condividerlo)", "ghx_9f8a7b6c5d"), ("PASSWORD=`tick-pw-12345", "tick-pw-12345")] {
            #expect(Secrets.redact(s).found.map(\.value) == [v], "\(s)")
        }
        #expect(Secrets.redact("PASSWORD=`hunter22`").text == "PASSWORD=`<PASSWORD_1>`")
        // due o tre backtick, e backtick dentro un valore tra virgolette
        #expect(Secrets.redact("password: ``hunter22``").text == "password: ``<PASSWORD_1>``")
        #expect(Secrets.redact("password: ```hunter22```").text == "password: ```<PASSWORD_1>```")
        #expect(Secrets.redact("password: 'hun`ter22'").text == "password: '<PASSWORD_1>'")
        #expect(kinds("password: '`tick-pw-12345'") == ["PASSWORD"])
        // tra virgolette il backtick è un carattere qualunque del valore
        #expect(Secrets.redact("api_key: '`k3y`9f8a7b6c'").text == "api_key: '<PASSWORD_1>'")
        for s in ["DB_PASSWORD=`cat /run/secret`", "PASSWORD=`cat pw.txt`", "API_KEY=`changeme`", "le variabili `…_PASSWORD=`/`…_TOKEN=`/`…_API_KEY=`"] { #expect(kinds(s) == [], "\(s)") }
    }

    /// Chiave tra parentesi quadre (`$config['password'] = '…'`) e virgolette tipografiche, anche a metà frase.
    @Test func bracketKeysAndCurlyQuotes() {
        for (s, v) in [("$config['password'] = 'hunter22';", "hunter22"), (#"os.environ["API_KEY"] = "k3y-9f8a7b6c""#, "k3y-9f8a7b6c"),
                       ("usa password: “hunter22” per entrare", "hunter22"), ("password: ‘hunter22’", "hunter22")] {
            #expect(Secrets.redact(s).found.map(\.value) == [v], "\(s)")
        }
    }

    @Test func closingPunctuationIsLinear() {
        for unit in ["TOKEN=", ")", "TOKEN=a)", "`", "\"TOKEN\"", "\"token=", "TOKEN=\"abcd\" ", "\"token=\"+token+"] {
            #expect(growsLinearly { _ = Secrets.redact("TOKEN=abc" + String(repeating: unit, count: $0 / unit.count), pii: true) }, "\(unit.debugDescription) non lineare")
        }
        // molte chiavi in una sequenza senza spazi e un finale che le fa fallire tutte: ogni chiave non deve rileggere il resto
        #expect(growsLinearly { _ = Secrets.redact(String(repeating: "TOKEN=a", count: $0 / 7) + ")))))))))") })
        #expect(growsLinearly { _ = Secrets.redact(String(repeating: "x-a-key:abcdefg1,", count: $0 / 17) + "(") })
    }

    @Test func proseAndCommandsStayUntouched() {
        #expect(kinds("Password: required") == [])          // prosa: solo lettere
        #expect(kinds("mkdir -p build/release") == [])      // -p fuori da mysql
        #expect(kinds("git push --force-with-lease") == [])
        #expect(kinds("TOKENS=5") == [])
        #expect(kinds("scrivimi a mario.rossi@example.com", pii: true) == ["EMAIL"])
    }

    /// Le regex devono restare lineari: il tempo su input patologici cresce come la lunghezza (prima: minuti).
    @Test func pathologicalInputIsFast() {
        for unit in ["a", "a.", "1", "A_", "a@"] {
            #expect(growsLinearly { _ = Secrets.redact(String(repeating: unit, count: $0 / unit.count), pii: true) }, "\(unit) non lineare")
        }
    }

    /// Una fila di ritorni a capo non deve costare O(n²) (regola YAML con `^\s*` multilinea).
    @Test func newlineRunsAreFast() {
        for unit in ["\n", "\r\n"] {
            #expect(growsLinearly { _ = Secrets.redact("Hello" + String(repeating: unit, count: $0 / unit.count), pii: true) }, "\(unit.debugDescription) non lineare")
        }
        #expect(Secrets.redact("a:\n  password: hunter22  \nb").text == "a:\n  password: <PASSWORD_1>  \nb")
    }

    @Test func reportsTruncation() {
        #expect(!Secrets.redact("x").truncated)
        #expect(Secrets.redact(String(repeating: "a", count: Secrets.limit + 1)).truncated)
    }
}
