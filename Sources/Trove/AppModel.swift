import AppKit
import Combine
import TroveCore

/// Stato condiviso tra monitor, pannello e impostazioni.
@MainActor
final class AppModel: ObservableObject {
    let store: Store
    @Published var query = "" { didSet { scheduleSearch() } }
    @Published var kindFilter: ClipKind? { didSet { scheduleSearch() } }
    @Published private(set) var results: [ClipItem] = []
    /// Falso finché la prima lettura dell'archivio non è finita (può aspettare la pulizia all'avvio): «vuoto» non è ancora vero.
    @Published private(set) var loaded = false
    @Published var selection = 0
    @Published var previewing = false
    @Published private(set) var semanticActive = false
    @Published private(set) var semanticLoading = false
    @Published private(set) var totalCount = 0
    /// Cambia ogni volta che il pannello si apre: la vista rifocalizza la ricerca.
    @Published var openToken = 0

    private var corpus: [ClipItem] = []
    private var searchTask: Task<Void, Never>?
    private var semanticTask: Task<Void, Never>?
    /// Sinonimi chiesti con «per significato»: restano finché non cambia la query.
    private var expansions: [String] = []
    private var reloadPending = false
    /// Eliminazione annullabile: l'elemento è già fuori dall'elenco ma resta nell'archivio finché la finestra non scade.
    private var pendingDelete: (item: ClipItem, index: Int, row: Int, timer: DispatchWorkItem)?
    static let undoWindow: TimeInterval = 5
    /// true quando un'eliminazione diventa annullabile (avviso «⌘Z annulla»), false quando non lo è più.
    var onPendingDelete: (Bool) -> Void = { _ in }

    init(store: Store) {
        self.store = store
        reload()
    }

    var selected: ClipItem? { results.indices.contains(selection) ? results[selection] : nil }

    /// Ricarica il corpus dal DB (dopo nuove copie o arricchimenti), coalescendo richieste ravvicinate.
    func reload() {
        guard !reloadPending else { return }
        reloadPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            reloadPending = false
            let store = store
            Task {
                var all = await Task.detached(priority: .userInitiated) { store.all() }.value
                // dopo la lettura, non prima: nel frattempo l'eliminazione può essere stata annullata
                if let hidden = self.pendingDelete?.item.id { all.removeAll { $0.id == hidden } }
                self.corpus = all
                self.totalCount = all.count
                self.loaded = true
                self.runSearch()
            }
        }
    }

    /// Il monitor ha registrato una copia (nuova o di un contenuto già in cronologia).
    func copied(_ id: Int64) {
        // ricopiato mentre era in attesa di eliminazione (`insert` riusa l'id): torna un elemento normale, in cima
        if let p = pendingDelete, p.item.id == id {
            p.timer.cancel()
            pendingDelete = nil
            onPendingDelete(false)
        }
        reload()
    }

    private func scheduleSearch() {
        selection = 0
        semanticTask?.cancel()
        semanticLoading = false
        expansions = []
        runSearch(keepSelection: false)
    }

    /// `keepSelection`: dopo un aggiornamento della stessa ricerca resta sull'elemento scelto; con una query nuova si riparte dal primo.
    private func runSearch(keepSelection: Bool = true) {
        var q = Query.parse(query)
        if let k = kindFilter { q.kinds.insert(k) }
        let corpus = corpus, store = store, expansions = expansions
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            // funzione nonisolated: gira fuori dal main thread ma eredita la cancellazione di questo task
            var r = await Self.search(q, store: store, corpus: corpus, expansions: expansions)
            guard !Task.isCancelled, let self else { return }
            // la ricerca è partita con il corpus di prima: un elemento eliminato nel frattempo non deve tornare in elenco
            if let hidden = self.pendingDelete?.item.id { r.removeAll { $0.id == hidden } }
            do {
                let keep = keepSelection ? self.selected?.id : nil
                self.results = r
                if let keep, let i = r.firstIndex(where: { $0.id == keep }) { self.selection = i }
                else { self.selection = min(self.selection, max(0, r.count - 1)) }
                self.semanticActive = !expansions.isEmpty
            }
        }
    }

    /// Il modello impiega circa un secondo: con una query lunga almeno 3 caratteri si può chiedere la ricerca per significato.
    var canSearchByMeaning: Bool { Query.parse(query).text.count >= 3 && SemanticTagger.isAvailable }
    nonisolated private static func search(_ q: Query, store: Store, corpus: [ClipItem], expansions: [String]) async -> [ClipItem] {
        Search.run(q, store: store, corpus: corpus, expansions: expansions, limit: 2000)
    }

    /// Aggiorna un solo elemento già nel corpus (dopo l'arricchimento) senza rileggere tutto il DB.
    func refresh(_ id: Int64) {
        let store = store
        Task {
            guard var it = await Task.detached(priority: .utility, operation: { store.get(id) }).value else { return }
            // dopo la lettura, non prima: nel frattempo l'elemento può essere stato eliminato (o l'eliminazione annullata)
            guard id != pendingDelete?.item.id else { return }
            it.rtf = nil; it.html = nil // il corpus resta leggero
            // solo se è ancora in elenco: quelli nuovi li porta `reload`, quelli eliminati non devono rientrare
            guard let i = corpus.firstIndex(where: { $0.id == id }) else { return }
            corpus[i] = it
            if !query.isEmpty || kindFilter != nil { runSearch() }
            else if let i = results.firstIndex(where: { $0.id == id }) { results[i] = it }
        }
    }

    /// Toglie l'elemento dall'elenco; dall'archivio sparisce quando scade `undoWindow`, si elimina un altro elemento,
    /// si chiude il pannello o si esce dall'app. Fino ad allora `undoDelete()` lo rimette al suo posto.
    func delete(_ item: ClipItem) {
        commitDelete()
        let index = corpus.firstIndex { $0.id == item.id } ?? 0
        let row = results.firstIndex { $0.id == item.id } ?? 0
        corpus.removeAll { $0.id == item.id }
        results.removeAll { $0.id == item.id }
        totalCount = corpus.count
        selection = min(selection, max(0, results.count - 1))
        let timer = DispatchWorkItem { [weak self] in self?.commitDelete() }
        pendingDelete = (item, index, row, timer)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.undoWindow, execute: timer)
        onPendingDelete(true)
    }

    /// true se c'era un'eliminazione da annullare.
    @discardableResult
    func undoDelete() -> Bool {
        guard let p = pendingDelete else { return false }
        p.timer.cancel()
        pendingDelete = nil
        onPendingDelete(false)
        corpus.insert(p.item, at: min(p.index, corpus.count))
        totalCount = corpus.count
        selection = min(p.row, results.count)
        results.insert(p.item, at: selection) // subito al suo posto e selezionato
        refresh(p.item.id) // rilegge l'elemento (arricchito nel frattempo?) e, con una ricerca attiva, la rilancia
        return true
    }

    /// Rende definitiva l'eliminazione in sospeso. `wait`: all'uscita dall'app, quando un task in background non farebbe in tempo.
    func commitDelete(wait: Bool = false) {
        guard let p = pendingDelete else { return }
        p.timer.cancel()
        pendingDelete = nil
        onPendingDelete(false)
        let store = store, id = p.item.id
        if wait { store.delete(id) } else { Task.detached(priority: .userInitiated) { store.delete(id) } }
        if let url = p.item.blobPath.flatMap({ AgentPaste.cachedImage($0, cacheDir: Paster.cacheDir) }) { try? FileManager.default.removeItem(at: url) }
    }

    /// Solo su richiesta: chiede al modello on-device sinonimi it/en e rilancia la ricerca, così i risultati non cambiano da soli.
    func searchByMeaning() {
        guard canSearchByMeaning, !semanticLoading else { return }
        let text = Query.parse(query).text
        semanticLoading = true
        semanticTask = Task { [weak self] in
            let exp = await SemanticTagger.expand(query: text)
            guard !Task.isCancelled, let self, Query.parse(self.query).text == text else { return }
            self.semanticLoading = false
            self.expansions = exp
            self.runSearch()
        }
    }

    func move(_ delta: Int) {
        guard !results.isEmpty else { return }
        selection = max(0, min(results.count - 1, selection + delta))
    }

    func resetForOpen() {
        query = ""
        kindFilter = nil
        selection = 0
        previewing = false
        openToken += 1
    }
}
