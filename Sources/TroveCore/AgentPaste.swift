import Foundation

/// "Incolla per agenti": testo pulito e senza segreti, immagini come percorso file.
public enum AgentPaste {
    public static func text(_ s: String, fromTerminal: Bool = false) -> String {
        redact(s, fromTerminal: fromTerminal).text
    }

    public static func redact(_ s: String, fromTerminal: Bool = false) -> Secrets.Result {
        Secrets.redact(Cleaner.clean(s, fromTerminal: fromTerminal), pii: true)
    }

    /// Copia il blob in una cartella senza spazi nel percorso (comoda da incollare in un terminale).
    public static func imagePath(blob: URL, cacheDir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        guard let dest = cachedImage(blob.lastPathComponent, cacheDir: cacheDir) else { throw CocoaError(.fileReadInvalidFileName) }
        if !FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.copyItem(at: blob, to: dest) }
        else { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dest.path) } // rinvia `prune`
        return dest
    }

    /// Copia in cache di un blob, solo se il nome è un file singolo: un DB ripristinato non deve uscire da `cacheDir` (`x/../`).
    public static func cachedImage(_ blobName: String, cacheDir: URL) -> URL? {
        guard !blobName.isEmpty, !blobName.contains("/"), !blobName.contains("\0"), blobName != ".", blobName != ".." else { return nil }
        return cacheDir.appendingPathComponent("trove-" + blobName)
    }

    /// Le copie per i terminali servono solo il tempo dell'incolla: dopo `maxAge` si cancellano.
    public static func prune(cacheDir: URL, maxAge: TimeInterval = 86400, now: Date = Date()) {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(m) > maxAge { try? fm.removeItem(at: f) }
        }
    }
}
