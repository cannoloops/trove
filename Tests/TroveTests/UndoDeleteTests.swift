import Foundation
import Testing
import TroveCore
@testable import Trove

@MainActor @Suite struct UndoDeleteTests {
    private func fixture() throws -> (AppModel, ClipItem) {
        let store = try Store(directory: FileManager.default.temporaryDirectory.appendingPathComponent("trove-undo-\(UUID().uuidString)"))
        let id = try store.insert(ClipItem(kind: .text, text: "da ritrovare", hash: UUID().uuidString))
        return (AppModel(store: store), try #require(store.get(id)))
    }

    @Test func deleteIsUndoableUntilCommitted() throws {
        let (model, item) = try fixture()
        defer { try? FileManager.default.removeItem(at: model.store.blobsDir.deletingLastPathComponent()) }
        model.delete(item)
        #expect(model.store.get(item.id) != nil) // ancora nell'archivio
        #expect(model.undoDelete())
        #expect(model.totalCount == 1)
        #expect(model.selected?.id == item.id) // di nuovo in elenco e selezionato
        #expect(!model.undoDelete()) // niente più in sospeso
        model.commitDelete(wait: true)
        #expect(model.store.get(item.id) != nil) // annullata: commit non cancella nulla
    }

    @Test func commitRemovesFromStore() throws {
        let (model, item) = try fixture()
        defer { try? FileManager.default.removeItem(at: model.store.blobsDir.deletingLastPathComponent()) }
        model.delete(item)
        model.commitDelete(wait: true)
        #expect(model.store.get(item.id) == nil)
        #expect(!model.undoDelete())
    }

    private func wait(_ done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// «Archivio vuoto» si può dire solo dopo la prima lettura: prima il pannello mostra «Carico la cronologia…».
    @Test func loadedOnlyAfterFirstReload() async throws {
        let (model, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: model.store.blobsDir.deletingLastPathComponent()) }
        #expect(!model.loaded && model.totalCount == 0)
        try await wait { model.loaded }
        #expect(model.loaded && model.totalCount == 1)
    }

    /// Ricopiare lo stesso contenuto nei 5 secondi: `insert` restituisce lo stesso id, che non va più eliminato.
    @Test func recopyCancelsPendingDelete() async throws {
        let (model, item) = try fixture()
        defer { try? FileManager.default.removeItem(at: model.store.blobsDir.deletingLastPathComponent()) }
        try await wait { model.totalCount == 1 }
        model.delete(item)
        var toast = true
        model.onPendingDelete = { toast = $0 }
        let id = try model.store.insert(ClipItem(kind: .text, text: item.text, hash: item.hash))
        #expect(id == item.id)
        model.copied(id)
        #expect(!toast) // l'avviso «⌘Z annulla» si chiude
        model.commitDelete(wait: true)
        #expect(model.store.get(id) != nil)
        try await wait { model.results.first?.id == id }
        #expect(model.results.first?.id == id) // di nuovo in cima, come appena copiato
    }

    /// L'arricchimento finito mentre l'elemento era in sospeso si vede dopo l'annulla.
    @Test func undoShowsEnrichmentDoneMeanwhile() async throws {
        let (model, item) = try fixture()
        defer { try? FileManager.default.removeItem(at: model.store.blobsDir.deletingLastPathComponent()) }
        try await wait { model.totalCount == 1 }
        model.delete(item)
        model.store.update(ocr: "testo letto", title: nil, embedding: nil, lang: "", for: item.id)
        model.refresh(item.id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.results.isEmpty) // in sospeso: resta nascosto
        model.undoDelete()
        try await wait { model.results.first?.ocr != nil }
        #expect(model.results.first?.ocr == "testo letto")
    }

    /// ⌘⌫ mentre `refresh` sta leggendo: l'elemento non deve tornare in elenco.
    @Test func deleteDuringRefreshStaysHidden() async throws {
        let (model, item) = try fixture()
        defer { try? FileManager.default.removeItem(at: model.store.blobsDir.deletingLastPathComponent()) }
        try await wait { model.totalCount == 1 }
        model.refresh(item.id)
        model.delete(item)
        try await Task.sleep(for: .milliseconds(150))
        model.query = "ritrovare" // la ricerca legge il corpus
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.results.isEmpty)
    }

    /// ⌘⌫ mentre una ricerca è in corso: il risultato che arriva dopo non deve riportare l'elemento in elenco.
    @Test func searchInFlightDoesNotBringBackDeleted() async throws {
        let (model, item) = try fixture()
        defer { try? FileManager.default.removeItem(at: model.store.blobsDir.deletingLastPathComponent()) }
        try await wait { model.totalCount == 1 }
        model.query = "ritrovare" // parte la ricerca, con il corpus che contiene ancora l'elemento
        model.delete(item)
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.results.isEmpty)
    }

    /// `refresh` aggiorna ciò che è in elenco, non aggiunge: un elemento tolto dal corpus (eliminato in via definitiva
    /// mentre `refresh` leggeva) non deve rientrare.
    @Test func refreshDoesNotAddMissingItems() async throws {
        let (model, item) = try fixture()
        defer { try? FileManager.default.removeItem(at: model.store.blobsDir.deletingLastPathComponent()) }
        try await wait { model.totalCount == 1 }
        let other = try model.store.insert(ClipItem(kind: .text, text: "fuori dal corpus", hash: UUID().uuidString))
        model.refresh(other)
        try await Task.sleep(for: .milliseconds(150))
        model.query = "corpus"
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.results.isEmpty)
        model.refresh(item.id) // quello in elenco si aggiorna ancora
        model.query = "ritrovare"
        try await wait { model.results.first?.id == item.id }
        #expect(model.results.first?.id == item.id)
    }
}
