import Foundation

/// Pulizia deterministica del testo copiato da terminali e TUI di agenti (Claude Code, Codex…):
/// escape ANSI, cornici e simboli dei TUI, padding a fine riga, rientro comune, righe spezzate dal wrap.
/// Senza prove di impaginazione da terminale il testo non viene toccato: un falso positivo cambia ciò che si incolla.
public enum Cleaner {
    public static func needsCleaning(_ s: String, fromTerminal: Bool = false) -> Bool {
        clean(s, fromTerminal: fromTerminal) != s
    }

    /// `fromTerminal`: il testo è stato copiato da un'app terminale (vale come prova di impaginazione).
    public static func clean(_ raw: String, fromTerminal: Bool = false) -> String {
        let unix = raw.replacingOccurrences(of: "\r\n", with: "\n")
        var s = unix
        for p in ansiPatterns { s = s.replacingOccurrences(of: p, with: "", options: .regularExpression) }
        let original = s.components(separatedBy: "\n")
        let framed = original.contains { $0.range(of: #"^\s*[│┃║].*[│┃║]\s*$"#, options: .regularExpression) != nil }
            || original.contains { $0.contains(where: cornerChars.contains) && isBoxLine($0) }
        let marked = original.contains { $0.range(of: marker, options: .regularExpression) != nil }
        let padded = original.contains { $0.range(of: #"\S {3,}$"#, options: .regularExpression) != nil }
        guard fromTerminal || s != unix || framed || marked || padded else { return raw }

        var lines: [String] = []
        var fixed: [Bool] = [] // righe che non si uniscono alla precedente: quelle con un simbolo e l'output di uno strumento
        var tool = false       // dentro il risultato di uno strumento (da «⎿» alla riga vuota o al simbolo seguente)
        var hang = 0 // rientro delle righe di continuazione sotto un simbolo ⏺/⎿
        for var line in original {
            if framed, isBoxLine(line) { continue }
            if framed, line.range(of: #"^\s*[│┃║].*[│┃║]\s*$"#, options: .regularExpression) != nil {
                line = trimTrailingBar(line.replacingOccurrences(of: #"^\s*[│┃║]\s?"#, with: "", options: .regularExpression))
            }
            let symbol = line.range(of: marker, options: .regularExpression)
            if let r = symbol {
                tool = line[r].contains("⎿")
                hang = line.distance(from: line.startIndex, to: r.upperBound)
                line.removeSubrange(r)
            } else if hang > 0, line.hasPrefix(String(repeating: " ", count: hang)) {
                line.removeFirst(hang)
            } else if !line.hasPrefix(" ") {
                hang = 0
            }
            lines.append(String(dropTrailingSpaces(line.unicodeScalars[...])))
            if lines[lines.count - 1].isEmpty { tool = false }
            fixed.append(symbol != nil || tool)
        }
        while lines.first?.isEmpty == true { lines.removeFirst(); fixed.removeFirst() }
        while lines.last?.isEmpty == true { lines.removeLast() }
        // le righe si riuniscono solo con una prova di TUI: l'output di un comando (git log, ls -l, tabelle) non è prosa
        return (framed || marked ? unwrap(dedent(lines), fixed: fixed) : dedent(lines)).joined(separator: "\n")
    }

    static let ansiPatterns = [
        "\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)", // OSC (link, titoli)
        "\u{1B}\\[[0-?]*[ -/]*[@-~]",                    // CSI (colori, cursore)
        "\u{1B}[@-Z\\\\-_]",                             // altri escape a 2 byte
    ]
    static let marker = #"^\s*[⏺⎿✻⏵]\s*"#
    static let boxChars = Set("─━═╭╮╰╯┌┐└┘├┤┬┴┼│┃║╔╗╚╝")
    static let cornerChars = Set("╭╮╰╯┌┐└┘╔╗╚╝")

    // `\s+$` e `\s*[│┃║]\s*$` senza regex: ICU li ritenta a ogni spazio e "a" + N spazi + "b" costa O(N²) (CWE-1333).
    // Si scorre all'indietro sugli scalari Unicode, come ICU, con lo stesso insieme di `\s` (White_Space).
    static func dropTrailingSpaces(_ u: Substring.UnicodeScalarView) -> Substring.UnicodeScalarView {
        var end = u.endIndex
        while end > u.startIndex, u[u.index(before: end)].properties.isWhitespace { u.formIndex(before: &end) }
        return u[..<end]
    }

    /// Toglie la cornice destra con gli spazi attorno, se l'ultimo carattere non-spazio è una barra.
    static func trimTrailingBar(_ s: String) -> String {
        let u = dropTrailingSpaces(s.unicodeScalars[...])
        guard let bar = u.last, "│┃║".unicodeScalars.contains(bar) else { return s }
        return String(dropTrailingSpaces(u.dropLast()))
    }

    static func isBoxLine(_ l: String) -> Bool {
        let t = l.trimmingCharacters(in: .whitespaces)
        return !t.isEmpty && t.allSatisfy(boxChars.contains) && t.contains(where: cornerChars.contains)
    }

    static func dedent(_ lines: [String]) -> [String] {
        let indents = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map { $0.prefix { $0 == " " || $0 == "\t" }.count }
        guard let common = indents.min(), common > 0 else { return lines }
        return lines.map { $0.count >= common ? String($0.dropFirst(common)) : $0.trimmingCharacters(in: .whitespaces) }
    }

    static let commands: Set<String> = ["git", "npm", "npx", "pnpm", "yarn", "cd", "ls", "cat", "echo", "export", "sudo", "brew", "docker",
        "kubectl", "swift", "python", "python3", "pip", "uv", "uvx", "curl", "make", "cargo", "go", "node", "rm", "mv", "cp", "mkdir", "claude", "codex"]

    /// Righe che non vanno mai unite: log con data/ora, comandi, chiavi YAML, markdown strutturale.
    static func isStructural(_ l: String) -> Bool {
        if l.range(of: #"^(\d{2,4}[-/:.]|\$ |[#>|\[{]|[-*+•] |\d+[.)] |[\w.-]+:\s|```)"#, options: .regularExpression) != nil { return true }
        return commands.contains(String(l.split(separator: " ").first ?? ""))
    }

    /// Riunisce le righe di prosa spezzate da un TUI, che va a capo sugli spazi (un terminale, copiando una riga andata a capo da sola, non inserisce ritorni a capo).
    static func unwrap(_ lines: [String], fixed: [Bool]) -> [String] {
        let width = lines.map(\.count).max() ?? 0
        guard width >= 40 else { return lines }
        let full = { (l: String) in l.count >= width - 15 && l.contains(" ") && !isStructural(l) }
        var out: [String] = []
        var inFence = false
        for (i, line) in lines.enumerated() {
            if line.hasPrefix("```") { inFence.toggle(); out.append(line); continue }
            if !inFence, !fixed[i], let prev = out.last, full(prev), !prev.hasSuffix("\\"), !line.isEmpty,
               prev.last.map({ !".:;!?".contains($0) }) ?? false,
               !line.hasPrefix(" "), !line.hasPrefix("\t"), !isStructural(line), !prev.hasPrefix(" "), !prev.hasPrefix("\t"),
               let word = line.split(separator: " ").first, word != prev.split(separator: " ").first, // due comandi o due istruzioni uguali
               prev.count + 1 + word.count > width { // il terminale va a capo solo se la parola non entrava
                out[out.count - 1] = prev + " " + line
            } else {
                out.append(line)
            }
        }
        return out
    }
}
