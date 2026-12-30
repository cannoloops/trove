import Foundation
import Testing
@testable import TroveCore

@Suite struct BackupTests {
    @Test func backupWithoutDriveThrows() throws {
        let s = try Store(directory: tempDir())
        #expect(Backup.driveFolder(home: tempDir()) == nil)
        #expect(throws: BackupError.driveNotFound) { try Backup.runToDrive(store: s, home: tempDir()) }
    }

    @Test func findsLocalizedDriveFolder() throws {
        let home = tempDir()
        let mine = home.appendingPathComponent("Library/CloudStorage/GoogleDrive-a@b.com/Il mio Drive")
        try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
        #expect(Backup.driveFolder(home: home)?.standardizedFileURL == mine.appendingPathComponent("Trove").standardizedFileURL)
    }

    /// Con più account Google vince quello che ha già la cartella `Trove`; senza, il primo in ordine alfabetico.
    @Test func prefersAccountThatAlreadyHasBackup() throws {
        let home = tempDir(), fm = FileManager.default
        let work = home.appendingPathComponent("Library/CloudStorage/GoogleDrive-lavoro@azienda.com/My Drive")
        let mine = home.appendingPathComponent("Library/CloudStorage/GoogleDrive-personale@gmail.com/Il mio Drive")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.createDirectory(at: mine, withIntermediateDirectories: true)
        #expect(Backup.driveFolder(home: home)?.standardizedFileURL == work.appendingPathComponent("Trove").standardizedFileURL)
        try fm.createDirectory(at: mine.appendingPathComponent("Trove"), withIntermediateDirectories: true)
        #expect(Backup.driveFolder(home: home)?.standardizedFileURL == mine.appendingPathComponent("Trove").standardizedFileURL)
    }

    /// Se la cartella locale dei blob non si legge, dal backup non si cancella nulla.
    @Test func pruneKeepsBackupWhenLocalBlobsAreUnreadable() throws {
        let blobs = tempDir()
        try Data([1]).write(to: blobs.appendingPathComponent("a.png"))
        Backup.pruneBlobs(at: blobs, keeping: tempDir().appendingPathComponent("non-esiste"))
        #expect(FileManager.default.fileExists(atPath: blobs.appendingPathComponent("a.png").path))
        Backup.pruneBlobs(at: blobs, keeping: tempDir()) // cartella locale leggibile e vuota: il blob non serve più
        #expect(!FileManager.default.fileExists(atPath: blobs.appendingPathComponent("a.png").path))
    }

    @Test func backupRoundTrip() throws {
        let dataDir = tempDir(), dest = tempDir()
        let s = try Store(directory: dataDir)
        try Data([9, 9]).write(to: s.blobsDir.appendingPathComponent("a.png"))
        var img = textItem("", kind: .image); img.hash = "img"; img.blobPath = "a.png"
        try s.insert(img)
        try s.insert(textItem("ricordami"))
        try Backup.run(store: s, to: dest)
        #expect(FileManager.default.fileExists(atPath: dest.appendingPathComponent("trove.sqlite").path))
        #expect(FileManager.default.fileExists(atPath: dest.appendingPathComponent("blobs/a.png").path))

        s.deleteAll()
        #expect(s.count() == 0)
        s.close()
        try Backup.restore(from: dest, dataDir: dataDir)
        let r = try Store(directory: dataDir)
        #expect(r.count() == 2)
        #expect(r.ftsSearch("ricordami", limit: 5).count == 1)
        #expect(FileManager.default.fileExists(atPath: r.blobsDir.appendingPathComponent("a.png").path))
        #expect(Backup.lastBackupDate(at: dest) != nil)
    }

    /// Mac nuovo, backup prima del ripristino: un archivio vuoto non deve cancellare un backup pieno.
    @Test func emptyStoreDoesNotEraseBackup() throws {
        let dest = tempDir()
        let s = try Store(directory: tempDir())
        try Data([9]).write(to: s.blobsDir.appendingPathComponent("a.png"))
        try s.insert(textItem("ricordami"))
        try Backup.run(store: s, to: dest)
        let fresh = try Store(directory: tempDir())
        #expect(throws: BackupError.wouldEraseBackup) { try Backup.run(store: fresh, to: dest) }
        #expect(Store.itemCount(at: dest.appendingPathComponent("trove.sqlite")) == 1)
        #expect(FileManager.default.fileExists(atPath: dest.appendingPathComponent("blobs/a.png").path))
        // un archivio vuoto su una cartella senza backup, o con un backup vuoto, resta lecito
        let empty = tempDir()
        try Backup.run(store: fresh, to: empty)
        try Backup.run(store: fresh, to: empty)
    }

    /// «Cancella tutto» deve svuotare anche il backup: con `force` la protezione dell'archivio vuoto non scatta.
    @Test func forcedBackupOfEmptyStoreErasesBackup() throws {
        let dest = tempDir()
        let s = try Store(directory: tempDir())
        try Data([9]).write(to: s.blobsDir.appendingPathComponent("a.png"))
        try s.insert(textItem("segreto da dimenticare"))
        try Backup.run(store: s, to: dest)
        s.deleteAll()
        #expect(throws: BackupError.wouldEraseBackup) { try Backup.run(store: s, to: dest) }
        try Backup.run(store: s, to: dest, force: true)
        #expect(Store.itemCount(at: dest.appendingPathComponent("trove.sqlite")) == 0)
        #expect(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("blobs/a.png").path))
        try Backup.run(store: s, to: dest) // backup vuoto su archivio vuoto: quello automatico riprende senza errori
    }

    /// Dopo il ripristino restano solo i blob che la cronologia ripristinata usa.
    @Test func restoreRemovesOrphanBlobs() throws {
        let dataDir = tempDir(), dest = tempDir()
        let s = try Store(directory: dataDir)
        try Data([9]).write(to: s.blobsDir.appendingPathComponent("a.png"))
        var img = textItem("", kind: .image); img.hash = "img"; img.blobPath = "a.png"
        try s.insert(img)
        try Backup.run(store: s, to: dest)
        try Data([1]).write(to: s.blobsDir.appendingPathComponent("orfano.png")) // copiata dopo il backup
        s.close()
        try Backup.restore(from: dest, dataDir: dataDir)
        let blobs = try FileManager.default.contentsOfDirectory(atPath: dataDir.appendingPathComponent("blobs").path)
        #expect(blobs == ["a.png"])
    }
}
