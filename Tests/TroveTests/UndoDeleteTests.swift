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
}
