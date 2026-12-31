import AppKit
import SwiftUI
import TroveCore
import Sparkle

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: Store!
    private var model: AppModel!
    private var monitor: ClipboardMonitor!
    private var panel: PanelController!
    private var hotKey: HotKey!
    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    private var tutorialWindow: NSWindow?
    private let settings = SettingsModel()
    private var enrichQueue: Task<Void, Never>?
    private let updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

    static let dataDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Trove")

    func applicationDidFinishLaunching(_ notification: Notification) {
        do { store = try Store(directory: Self.dataDir) } catch {
            let a = NSAlert()
            let detail = "\(error)"
            a.messageText = String(localized: "Impossibile aprire la cronologia di Trove")
            a.informativeText = String(localized: "\(detail)\n\nCartella: \(Self.dataDir.path)")
            a.runModal()
            NSApp.terminate(nil)
            return
        }
        model = AppModel(store: store)
        // l'avviso sparisce appena ⌘Z non vale più (pannello chiuso, annulla fatto): altrimenti ⌘Z finirebbe all'app sotto
        var undoToast: NSPanel?
        model.onPendingDelete = { on in
            Toast.hide(undoToast)
            undoToast = on ? Toast.show(String(localized: "Eliminato"), detail: String(localized: "⌘Z annulla"), icon: "trash", duration: AppModel.undoWindow) : nil
        }
        monitor = ClipboardMonitor(store: store) { [weak self] id, isNew in
            guard let self else { return }
            model.copied(id)
            if isNew { enrich([id]) }
        }
        monitor.onBlocked = { [weak self] in self?.askDiskAccess() }
        monitor.start()
        PasteGuard.start { [weak self] in self?.monitor.skipCurrent() }

        panel = PanelController(model: model)
        panel.onPaste = { [weak self] in self?.paste($0, mode: $1) }
        panel.onCopy = { [weak self] in self?.copy($0) }
        panel.onSettings = { [weak self] in self?.openSettings() }

        hotKey = HotKey { [weak self] in self?.panel.toggle() }
        if !hotKey.register(settings.combo) {
            settings.hotKeyError = String(localized: "Non è stato possibile registrare \(settings.combo.display).")
            Toast.show(settings.hotKeyError ?? "", detail: String(localized: "Scegline un’altra nelle Impostazioni, dall’icona di Trove nella barra dei menu."), duration: 6)
        }
        settings.onCombo = { [weak self] c in self?.hotKey.register(c) ?? false }
        settings.onBackup = { [weak self] in self?.backupNow(manual: true) }
        settings.onRestore = { [weak self] in self?.restore() }
        settings.onTutorial = { [weak self] in self?.showTutorial() }
        settings.onClear = { [weak self] in
            self?.model.commitDelete(wait: true)
            self?.store.deleteAll(); self?.model.reload()
            try? FileManager.default.removeItem(at: Paster.cacheDir)
            // chi usa il backup automatico si aspetta che sparisca anche la copia su Drive; senza, la cartella non si crea
            if self?.settings.autoBackup == true { self?.backupNow(manual: true, force: true) }
        }

        Theme.applyAppearance()
        setupStatusItem()
        setupEditMenu()
        // al primo avvio il tutorial chiede anche l'Accessibilità, nell'ultima schermata
        if !UserDefaults.standard.bool(forKey: "tutorialSeen") { showTutorial() }
        else if !Paster.isTrusted { Paster.promptForAccessibility() }

        // arricchisce ciò che non lo è ancora (es. dopo un ripristino o un aggiornamento)
        let store = store!
        Task {
            // tagsVersion 4: tag generati per lingua (it + en); gli elementi con tag vecchi si rigenerano una volta
            let retag = UserDefaults.standard.integer(forKey: "tagsVersion") < 4
            let (cleaned, pending) = await Task.detached(priority: .utility) {
                // toglie dai tag già salvati le parole del prompt (una volta: poi non trova più nulla)
                (store.cleanTags(), retag ? store.all().map(\.id) : store.pendingEnrichmentIds())
            }.value
            if cleaned > 0 { model.reload() }
            enrich(pending)
            await enrichQueue?.value
            if retag { UserDefaults.standard.set(4, forKey: "tagsVersion") } // solo a lavoro finito: un riavvio a metà riprende
        }

        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.backupIfDue() }
            AgentPaste.prune(cacheDir: Paster.cacheDir)
        }
        AgentPaste.prune(cacheDir: Paster.cacheDir)
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.backupIfDue() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        model?.commitDelete(wait: true) // un elemento eliminato non deve sopravvivere all'uscita
    }

    // MARK: azioni

    private func paste(_ item: ClipItem, mode: PasteMode) {
        let target = NSWorkspace.shared.frontmostApplication?.bundleIdentifier // il pannello non attiva Trove
        let item = store.get(item.id) ?? item
        if item.kind == .image, mode == .plain, (item.ocr ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Toast.show(String(localized: "Nessun testo riconosciuto nell’immagine"), detail: String(localized: "↩ incolla l’immagine.")); return
        }
        guard let (hidden, partial) = Paster.write(item, mode: mode, target: target, store: store) else { return imageMissing() }
        monitor.skipCurrent()
        touch(item.id)
        panel.hide()
        // senza Accessibilità il ⌘V non può partire: l'elemento resta negli appunti e lo si dice
        guard Paster.isTrusted else {
            Paster.promptForAccessibility()
            Toast.show(String(localized: "Copiato: premi ⌘V"),
                       detail: String(localized: "Per incollare direttamente, autorizza Trove in Impostazioni di Sistema › Privacy e sicurezza › Accessibilità."))
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            Paster.sendPaste()
            // in un browser non si sa se la pagina è una chat AI, quindi ↩ incolla l'originale e poi lo si controlla;
            // ⌥↩ ha già mascherato tutto
            if mode != .agent { PasteGuard.checkOwnPaste(target: target) }
        }
        if partial {
            Toast.show(String(localized: "Testo molto lungo: controllato solo il primo milione di caratteri"),
                       detail: String(localized: "Eventuali segreti oltre quel punto non sono stati nascosti."), icon: "lock.fill")
        } else if hidden > 0 {
            Toast.show(hidden == 1 ? String(localized: "1 segreto oscurato con un segnaposto") : String(localized: "\(hidden) segreti oscurati con segnaposto"),
                       detail: mode == .agent ? String(localized: "⌥↩ incolla sempre la versione senza segreti.")
                                              : String(localized: "Per incollare l’originale, disattiva l’opzione in Impostazioni › AI e agenti."), icon: "lock.fill")
        }
    }

    private func imageMissing() {
        Toast.show(String(localized: "Immagine non più disponibile"), detail: String(localized: "Il file non è più nella cronologia di Trove."))
    }

    private func copy(_ item: ClipItem) {
        guard Paster.write(store.get(item.id) ?? item, mode: .normal, target: nil, store: store) != nil else { return imageMissing() }
        monitor.skipCurrent()
        touch(item.id)
        panel.hide()
    }

    private func touch(_ id: Int64) {
        let store = store!
        Task {
            await Task.detached(priority: .userInitiated) { store.touch(id) }.value
            model.reload()
        }
    }

    /// Coda seriale: OCR, titolo link, tag semantici ed embedding uno alla volta, in background.
    private func enrich(_ ids: [Int64]) {
        guard !ids.isEmpty else { return }
        let prev = enrichQueue, store = store!
        enrichQueue = Task { [weak self] in
            await prev?.value
            for id in ids {
                await Task.detached(priority: .utility) {
                    if let item = store.get(id) { await Enricher.enrich(item, store: store) }
                }.value
                self?.model.refresh(id)
            }
        }
    }

    // MARK: backup

    private func backupIfDue() {
        guard settings.autoBackup, let dest = Backup.driveFolder() else { return }
        if let last = Backup.lastBackupDate(at: dest), Date().timeIntervalSince(last) < 86400 { return }
        backupNow(manual: false)
    }

    /// `force`: solo dopo «Cancella tutto», l'archivio vuoto sovrascrive anche un backup pieno. Nessuno stato salvato:
    /// se fallisce non si riprova da soli, perché più tardi un backup pieno potrebbe essere proprio quello da ripristinare.
    private func backupNow(manual: Bool, force: Bool = false) {
        let store = store!
        settings.backupStatus = String(localized: "Backup in corso…")
        let settings = settings
        Task {
            let r = await Task.detached(priority: .utility) { Result { try Backup.runToDrive(store: store, force: force) } }.value
            switch r {
            case .success(let dest):
                settings.lastBackup = Backup.lastBackupDate(at: dest)
                settings.backupStatus = String(localized: "Backup salvato in \(dest.path).")
            case .failure(let error):
                let known: String? = switch error as? BackupError {
                case .driveNotFound: String(localized: "Google Drive per desktop non trovato.")
                case .wouldEraseBackup: String(localized: "La cronologia su questo Mac è vuota: il backup su Drive non è stato sovrascritto.")
                default: nil
                }
                let detail = force ? String(localized: "Il backup su Google Drive non è stato svuotato. Riapri Google Drive e usa di nuovo «Cancella cronologia», oppure verrà sostituito al primo backup dopo la prossima copia.") : known ?? error.localizedDescription
                settings.backupStatus = force ? detail : known ?? String(localized: "Backup non riuscito: \(detail)")
                if manual { Toast.show(String(localized: "Backup non riuscito"), detail: detail, duration: force ? 10 : 5) }
            }
        }
    }

    private func restore() {
        guard let src = Backup.driveFolder() else { return }
        model.commitDelete(wait: true)
        store.close()
        do {
            try Backup.restore(from: src, dataDir: Self.dataDir)
            relaunch()
        } catch {
            // i dati locali non sono stati toccati: si riapre lo stesso DB
            let msg = error as? BackupError == .backupCorrupted
                ? String(localized: "Impossibile leggere il backup su Drive (forse non è ancora stato scaricato). La cronologia su questo Mac non è stata modificata.")
                : String(localized: "Ripristino non riuscito: \(error.localizedDescription). La cronologia su questo Mac non è stata modificata.")
            let a = NSAlert()
            a.messageText = String(localized: "Ripristino non riuscito")
            a.informativeText = msg
            NSApp.activate()
            a.runModal()
            relaunch() // riapre l'app sullo store locale intatto
        }
    }

    private func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // aspetta che questo processo sia davvero terminato prima di riaprire l'app
        p.arguments = Backup.relaunchArguments(pid: ProcessInfo.processInfo.processIdentifier, appPath: Bundle.main.bundlePath)
        try? p.run()
        NSApp.terminate(nil)
    }

    /// La prima volta lo chiede con una finestra; poi basta un avviso breve (resta la riga nelle Impostazioni).
    private func askDiskAccess() {
        let title = String(localized: "Foto dall’iPhone non salvata")
        guard !UserDefaults.standard.bool(forKey: "diskAccessAsked") else {
            Toast.show(title, detail: String(localized: "Concedi a Trove l’Accesso completo al disco, dalle Impostazioni."), duration: 6); return
        }
        UserDefaults.standard.set(true, forKey: "diskAccessAsked")
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = String(localized: "macOS tiene le foto copiate sull’iPhone in una cartella protetta. Per salvarle nella cronologia, aggiungi Trove in Impostazioni di Sistema › Privacy e sicurezza › Accesso completo al disco, poi riapri Trove. Senza questo permesso tutto il resto funziona come prima.")
        alert.addButton(withTitle: String(localized: "Apri Impostazioni di Sistema"))
        alert.addButton(withTitle: String(localized: "Non ora"))
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(DiskAccess.settingsURL) }
    }

    // MARK: UI

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "list.clipboard", accessibilityDescription: "Trove")
        let menu = NSMenu()
        let open = NSMenuItem(title: String(localized: "Apri Trove"), action: #selector(openPanel), keyEquivalent: "")
        menu.addItem(open)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: String(localized: "Esegui backup adesso"), action: #selector(menuBackup), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: String(localized: "Impostazioni…"), action: #selector(openSettingsAction), keyEquivalent: ","))
        let check = NSMenuItem(title: String(localized: "Controlla aggiornamenti…"), action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "")
        menu.addItem(check)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: String(localized: "Esci da Trove"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for (i, symbol) in [0: "list.clipboard", 2: "arrow.up.doc", 3: "gearshape", 4: "arrow.triangle.2.circlepath", 6: "power"] {
            menu.items[i].image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        menu.items.forEach { if $0.action != #selector(NSApplication.terminate(_:)) { $0.target = self } }
        check.target = updater
        statusItem.menu = menu
    }

    /// Le scorciatoie di modifica (⌘A, ⌘X, ⌘V, ⌘Z) passano dal menu principale: un'app accessoria non lo mostra,
    /// ma senza di esso i campi di testo non le ricevono.
    private func setupEditMenu() {
        let edit = NSMenu(title: "Edit")
        for (title, action, key) in [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"),
                                     ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.addItem(NSMenuItem(title: title, action: Selector(action), keyEquivalent: key))
        }
        let item = NSMenuItem()
        item.submenu = edit
        NSApp.mainMenu = NSMenu()
        NSApp.mainMenu?.addItem(item)
    }

    @objc private func openPanel() { panel.show() }
    @objc private func menuBackup() { backupNow(manual: true) }
    @objc private func openSettingsAction() { openSettings() }

    func showTutorial() {
        panel.hide()
        tutorialWindow?.close()
        let w = NSWindow(contentViewController: NSHostingController(rootView: TutorialView(combo: settings.combo.display) { [weak self] in
            self?.tutorialWindow?.close()
        }))
        w.title = String(localized: "Ti diamo il benvenuto in Trove")
        w.styleMask = [.titled, .closable, .fullSizeContentView]
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        place(w, key: "tutorialOrigin")
        w.delegate = self
        tutorialWindow = w
        UserDefaults.standard.set(true, forKey: "tutorialSeen")
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
    }

    func openSettings() {
        panel.hide()
        if settingsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(s: settings, app: model)))
            w.title = String(localized: "Impostazioni di Trove")
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            place(w, key: "settingsOrigin")
            w.delegate = self
            settingsWindow = w
        }
        settings.trusted = Paster.isTrusted
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}

extension AppDelegate: NSWindowDelegate {
    /// Le finestre sono ricreate a ogni apertura: si ricorda solo l'angolo in alto a sinistra (la dimensione dipende dal contenuto).
    private func place(_ w: NSWindow, key: String) {
        w.center()
        guard let p = UserDefaults.standard.string(forKey: key).map(NSPointFromString),
              NSScreen.screens.contains(where: { $0.visibleFrame.insetBy(dx: -1, dy: -1).contains(p) }) else { return }
        w.setFrameTopLeftPoint(p)
    }

    /// A finestra chiusa la vista viene rilasciata: i suoi timer (controllo del permesso ogni 2 s) si fermano.
    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow else { return }
        if let key = w === settingsWindow ? "settingsOrigin" : w === tutorialWindow ? "tutorialOrigin" : nil {
            UserDefaults.standard.set(NSStringFromPoint(NSPoint(x: w.frame.minX, y: w.frame.maxY)), forKey: key)
        }
        DispatchQueue.main.async { [self] in
            if settingsWindow === w { settings.stopRecording(); settingsWindow = nil }
            if tutorialWindow === w { tutorialWindow = nil }
        }
    }
}
