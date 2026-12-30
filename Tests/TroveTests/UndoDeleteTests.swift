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
}
