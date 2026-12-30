import Foundation
import Testing
@testable import TroveCore

@Suite struct CleanerTests {
    @Test func stripsAnsi() {
        #expect(Cleaner.clean("\u{1B}[31mred\u{1B}[0m text\u{1B}]8;;https://x\u{07}link\u{1B}]8;;\u{07}") == "red textlink")
    }
    @Test func trimsPaddingAndDedents() {
        #expect(Cleaner.clean("    foo   \n      bar  \n") == "foo\n  bar")
    }
    @Test func removesTuiFrameAndBullets() {
        #expect(Cleaner.clean("╭──────────╮\n│ hello    │\n╰──────────╯") == "hello")
        #expect(Cleaner.clean("⏺ Ho aggiornato il file.\n  ⎿  Updated Store.swift") == "Ho aggiornato il file.\nUpdated Store.swift")
    }
    @Test func unwrapsHardWrappedProse() {
        let joined = "Every visual line break becomes a hard newline in the clipboard and this is really annoying when you paste the answer into another document because it breaks."
        let lines = ["Every visual line break becomes a hard newline in the clipboard and this is", "really annoying when you paste the answer into another document because it", "breaks."]
        // la risposta di un agente in un TUI: simbolo in testa, righe di continuazione rientrate
        #expect(Cleaner.clean("⏺ " + lines.joined(separator: "\n  "), fromTerminal: true) == joined)
        #expect(Cleaner.clean("⏺ " + lines.joined(separator: "\n  ")) == joined)
        // senza cornici né simboli la provenienza da un terminale non basta: potrebbe essere l'output di un comando
        #expect(Cleaner.clean(lines.joined(separator: "\n"), fromTerminal: true) == lines.joined(separator: "\n"))
    }
    @Test func keepsBackslashContinuationsAndCode() {
        let cmd = "docker run --rm -it \\\n  -v $(pwd):/app \\\n  node:22 npm test"
        #expect(Cleaner.clean(cmd) == cmd)
        let py = "def f(x):\n    if x:\n        return 1\n    return 0"
        #expect(Cleaner.clean(py) == py)
    }
    @Test func unwrapsClaudeCodeBulletParagraph() {
        let raw = "\u{1B}[32m⏺\u{1B}[0m Ho aggiornato Store.swift e aggiunto i test per il ripristino: ora la history locale resta intatta anche se il   \n  backup è corrotto.   \n  ⎿  Updated Sources/TroveCore/Store.swift"
        #expect(Cleaner.clean(raw) == "Ho aggiornato Store.swift e aggiunto i test per il ripristino: ora la history locale resta intatta anche se il backup è corrotto.\nUpdated Sources/TroveCore/Store.swift")
    }

    @Test func doesNotJoinConfigLines() {
        let env = "OPENAI_API_KEY=sk-proj-abcDEF1234567890abcdef1234567890XYZ\nDATABASE_URL=postgres://admin:s3cr3t@db.local/app"
        #expect(Cleaner.clean(env) == env)
        #expect(!Cleaner.needsCleaning(env))
    }

    /// I ritorni a capo Windows non sono una prova di impaginazione da terminale.
    @Test func crlfAloneDoesNotTriggerCleaning() {
        let doc = "Prima riga di un testo copiato da un documento Windows senza punto\r\nseconda riga dello stesso testo che non va unita alla prima"
        #expect(Cleaner.clean(doc) == doc)
        #expect(!Cleaner.needsCleaning(doc))
        #expect(Cleaner.clean("\u{1B}[1mbold\u{1B}[0m\r\nriga") == "bold\nriga")
    }

    /// Due comandi o due righe di codice di lunghezza simile non sono una riga spezzata dal terminale.
    @Test func doesNotJoinSeparateCommandsOrCode() {
        let cmds = "terraform plan -out=tfplan -var-file=production.tfvars\nterraform apply -auto-approve tfplan -parallelism=20"
        #expect(Cleaner.clean(cmds, fromTerminal: true) == cmds)
        let code = "let result = transform(firstArgument, secondArgument)\nlet other = transform(thirdArgument, fourthArgument)"
        #expect(Cleaner.clean(code, fromTerminal: true) == code)
        // la prima parola della riga seguente («e») sarebbe entrata nella precedente: non è un a capo del terminale
        let list = String(repeating: "parola ", count: 8) + "fine.\nuna riga più corta ma non di molto rispetto alla prima\ne poi un'altra"
        #expect(Cleaner.clean(list, fromTerminal: true) == list)
    }

    /// L'output dei comandi non è prosa: da un terminale, senza cornici né simboli di un TUI, le righe non si uniscono.
    @Test func terminalOutputLinesAreNotJoined() {
        let samples = [
            // git log --oneline
            """
            4bea1c9 test: tabella di riferimento per la redazione dei segreti
            fcc1e5b fix: tra virgolette il backtick e un carattere qualunque del valore
            abea400 fix: tolto lo svuotamento del backup rimandato, l'avviso dice cosa fare
            34de844 fix: segreti tra piu backtick o con un backtick dentro le virgolette
            122502c fix: se lo svuotamento del backup fallisce lo completa il successivo
            """,
            // ls -l
            """
            total 48
            -rw-r--r--  1 dev  staff  11357 30 Dic 19:40 un-file-dal-nome-piuttosto-lungo.swift
            drwxr-xr-x  5 dev  staff    160 30 Dic 19:41 Sources
            -rw-r--r--  1 dev  staff   1204 30 Dic 19:42 Package.swift
            """,
            // tree
            """
            Trove
            ├── Package.swift
            ├── Sources/TroveCore/UnFileDalNomeMoltoLungoPerDavvero.swift
            └── Tests
            """,
            // errori del compilatore
            """
            Sources/TroveCore/Store.swift:83:13: warning: variable 'id' was never mutated
            Sources/TroveCore/Altro.swift:12:9: error: cannot find 'foo' in scope here
            """,
            // docker ps
            """
            CONTAINER ID   IMAGE          COMMAND                  CREATED        STATUS        NAMES
            3f2a9c1d7e5b   postgres:16    "docker-entrypoint.s…"   2 hours ago    Up 2 hours    db
            9b8c7d6e5f4a   redis:7        "docker-entrypoint.s…"   2 hours ago    Up 2 hours    cache
            """,
        ]
        for s in samples { #expect(Cleaner.clean(s, fromTerminal: true) == s, "\(s)") }
    }

    /// Il risultato di uno strumento (sotto «⎿») è output, non prosa: resta riga per riga fino alla riga vuota o al prossimo «⏺».
    @Test func toolOutputUnderMarkerIsNotJoined() {
        let raw = """
        ⏺ Bash(git log --oneline -3)
          ⎿  abea400 fix: tolto lo svuotamento del backup rimandato; se fallisce, l'avviso dice
             34de844 fix: segreti tra più backtick o con un backtick dentro le virgolette doppie
             122502c fix: se lo svuotamento del backup dopo «Cancella tutto» fallisce si completa
        ⏺ Ho controllato gli ultimi tre commit e non vedo nulla che tocchi il monitor degli
          appunti, quindi il difetto non viene da lì.
        """
        #expect(Cleaner.clean(raw) == """
        Bash(git log --oneline -3)
        abea400 fix: tolto lo svuotamento del backup rimandato; se fallisce, l'avviso dice
        34de844 fix: segreti tra più backtick o con un backtick dentro le virgolette doppie
        122502c fix: se lo svuotamento del backup dopo «Cancella tutto» fallisce si completa
        Ho controllato gli ultimi tre commit e non vedo nulla che tocchi il monitor degli appunti, quindi il difetto non viene da lì.
        """)
    }

    @Test func cleanTextIsUnchanged() {
        #expect(!Cleaner.needsCleaning("Ciao, a domani."))
        #expect(Cleaner.needsCleaning("\u{1B}[1mbold\u{1B}[0m"))
    }
}

@Suite struct SecretsTests {
    @Test func redactsCommonKeys() {
        let s = """
        OPENAI_API_KEY=sk-proj-abcDEF1234567890abcdef1234567890XYZ
        anthropic: sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_abcd
        token ghp_1234567890abcdefghijABCDEFGHIJ123456 e di nuovo ghp_1234567890abcdefghijABCDEFGHIJ123456
        aws AKIAIOSFODNN7EXAMPLE
        DB_PASSWORD="hunter2-super"
        postgres://admin:s3cr3t@db.example.com:5432/app
        """
        let r = Secrets.redact(s)
        #expect(!r.text.contains("sk-proj-abc"))
        #expect(!r.text.contains("sk-ant-api03"))
        #expect(!r.text.contains("ghp_1234"))
        #expect(!r.text.contains("AKIAIOSFODNN7EXAMPLE"))
        #expect(!r.text.contains("hunter2"))
        #expect(!r.text.contains("s3cr3t"))
        #expect(r.text.contains("DB_PASSWORD=\"<PASSWORD_1>\""))
        #expect(r.text.contains("postgres://admin:<PASSWORD_2>@db.example.com"))
        #expect(r.text.components(separatedBy: "<GITHUB_TOKEN_1>").count == 3) // stesso segreto → stesso segnaposto
        #expect(r.found.count == 6)
    }
    @Test func redactsJwtPrivateKeyCardAndIban() {
        let jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"
        let key = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAA\n-----END OPENSSH PRIVATE KEY-----"
        let r = Secrets.redact("bearer \(jwt)\n\(key)\ncarta 4111 1111 1111 1111\nIBAN IT60X0542811101000000123456")
        #expect(r.text == "bearer <JWT_1>\n<PRIVATE_KEY_1>\ncarta <CARD_1>\nIBAN <IBAN_1>")
    }
    @Test func noFalsePositives() {
        for s in ["Vado a sciare, sk-8 è il mio skate", "commit 3f9a2b1c4d5e6f708192a3b4c5d6e7f8091a2b3c",
                  "numero ordine 1234 5678 9012 3456", "password dimenticata? clicca qui", "ID 550e8400-e29b-41d4-a716-446655440000"] {
            #expect(Secrets.redact(s).found.isEmpty, "\(s)")
        }
    }
    @Test func redactsItalianPiiOnlyWhenAsked() {
        let s = "Mario, rssmra85h12f205y (omocodico RSSMRA85H12F20RT), P.IVA 01122334459, m.rossi@studio.it, tel. +39 333 123 4567, fisso 02-12345678"
        #expect(Secrets.redact(s).found.isEmpty)
        let r = Secrets.redact(s, pii: true)
        #expect(r.text == "Mario, <CF_1> (omocodico <CF_2>), P.IVA <PIVA_1>, <EMAIL_1>, tel. <PHONE_1>, fisso <PHONE_2>")
    }
    @Test func piiNeedsValidChecksumAndKeepsSecretsFirst() {
        for s in ["CF RSSMRA85H12F205A", "P.IVA 12345678901", "versione 1.0.3331234567", "CAP 00185, ordine 2024"] {
            #expect(Secrets.redact(s, pii: true).found.isEmpty, "\(s)")
        }
        #expect(Secrets.redact("postgres://admin:s3cr3t@db.example.com", pii: true).text == "postgres://admin:<PASSWORD_1>@db.example.com")
    }
}

@Suite struct AgentPasteTests {
    @Test func imageBecomesPathWithoutSpaces() throws {
        let dir = tempDir(), cache = tempDir().appendingPathComponent("NoSpaces")
        let blob = dir.appendingPathComponent("abc.png")
        try Data([1, 2, 3]).write(to: blob)
        let p = try AgentPaste.imagePath(blob: blob, cacheDir: cache)
        #expect(p.lastPathComponent == "trove-abc.png")
        #expect(try Data(contentsOf: p) == Data([1, 2, 3]))
    }
    @Test func textIsCleanedAndRedacted() {
        let r = AgentPaste.redact("\u{1B}[32m  export GITHUB_TOKEN=ghp_1234567890abcdefghijABCDEFGHIJ123456\u{1B}[0m  ").text
        #expect(r == "export GITHUB_TOKEN=<GITHUB_TOKEN_1>")
    }
}
