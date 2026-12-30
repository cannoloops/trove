import AppKit
import SwiftUI
import TroveCore

/// `Trove --snapshot <dir>`: renderizza la barra con dati d'esempio in PNG, fuori schermo.
// ponytail: strumento di sviluppo per rivedere la UI senza screen recording né tasti simulati.
@MainActor
enum Snapshot {
    static func run(_ dir: URL) {
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("trove-snap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: data) }
        let store = try! Store(directory: data)
        seed(store)
        let model = AppModel(store: store)
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        let actions = PanelActions(paste: { _, _ in }, copy: { _ in }, settings: {})
        // lato del pannello nel dominio volatile degli argomenti: le preferenze salvate non vengono toccate
        func setEdge(_ e: PanelEdge) {
            var d = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            d["panelEdge"] = e.rawValue
            UserDefaults.standard.setVolatileDomain(d, forName: UserDefaults.argumentDomain)
        }
        setEdge(.bottom)
        // stato fisso, non quello di questo Mac: cartella Drive finta senza backup, permesso concesso
        let settings = SettingsModel(driveFolder: data.appendingPathComponent("My Drive/Trove"))
        settings.trusted = true
        settings.launchAtLogin = false
        let looks = [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)]
        for (mode, look) in looks {
            func save(_ view: some View, _ size: NSSize, _ name: String) {
                Snapshot.save(view, size: size, appearance: look, to: dir.appendingPathComponent("\(name)-\(mode).png"))
            }
            model.query = ""
            model.selection = 1
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            save(PanelView(model: model, actions: actions), NSSize(width: 1500, height: PanelController.height), "panel")
            setEdge(.right) // il lato predefinito; a sinistra il pannello è identico
            save(PanelView(model: model, actions: actions), NSSize(width: PanelController.sideWidth, height: 900), "panel-side")
            setEdge(.bottom)
            model.query = "dentista"
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            save(PanelView(model: model, actions: actions), NSSize(width: 1500, height: PanelController.height), "panel-search")
            model.query = "zzzqqq"
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            save(PanelView(model: model, actions: actions), NSSize(width: 1500, height: PanelController.height), "panel-empty")
            if let it = store.all().first(where: { $0.kind == .image }) {
                save(PreviewView(item: it, store: store), NSSize(width: 640, height: 460), "preview")
            }
            save(SettingsView(s: settings, app: model), NSSize(width: 560, height: 1040), "settings")
            let toast = Toast.view(String(localized: "1 segreto oscurato con un segnaposto"), detail: String(localized: "⌥↩ incolla sempre la versione senza segreti."), icon: "lock.fill")
            save(toast, NSSize(width: 420, height: 90), "toast")
            let copied = Toast.view(String(localized: "Copiato: premi ⌘V"), detail: String(localized: "Per incollare direttamente, autorizza Trove in Impostazioni di Sistema › Privacy e sicurezza › Accessibilità."))
            save(copied, NSSize(width: 680, height: 90), "toast-copied")
            save(Toast.view(String(localized: "Eliminato"), detail: String(localized: "⌘Z annulla"), icon: "trash"), NSSize(width: 420, height: 90), "toast-deleted")
            save(Toast.view(String(localized: "Backup non riuscito"), detail: String(localized: "La cronologia su questo Mac è vuota: il backup su Drive non è stato sovrascritto.")), NSSize(width: 620, height: 90), "toast-backup")
            for p in 0..<6 { save(TutorialView(combo: "⇧⌘V", page: p, onDone: {}, fixedTrust: true), NSSize(width: 680, height: 500), "tutorial-\(p)") }
            for p in 1..<6 { save(TutorialView(combo: "⇧⌘V", page: p, onDone: {}, frozen: true, fixedTrust: true), NSSize(width: 680, height: 500), "scene-\(p)") }
            setEdge(.right) // il lato predefinito
            save(TutorialView(combo: "⇧⌘V", page: 1) {}, NSSize(width: 680, height: 500), "tutorial-1-side")
            save(TutorialView(combo: "⇧⌘V", page: 1, onDone: {}, frozen: true), NSSize(width: 680, height: 500), "scene-1-side")
            setEdge(.bottom)
        }
        // filtro senza elementi e campo vuoto: via l'unico colore dei dati d'esempio
        if let c = store.all().first(where: { $0.kind == .color }) { model.delete(c) }
        model.query = ""
        model.kindFilter = .color
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        for (mode, look) in looks {
            Snapshot.save(PanelView(model: model, actions: actions), size: NSSize(width: 1500, height: PanelController.height),
                          appearance: look, to: dir.appendingPathComponent("panel-empty-filter-\(mode).png"))
        }
    }

    /// `Trove --record <dir>`: fotogrammi PNG a 30 fps delle scene animate del tutorial, per le GIF demo.
    static func record(_ dir: URL) {
        for (p, name) in [(2, "search"), (3, "clean"), (4, "agents")] {
            let out = dir.appendingPathComponent(name)
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let size = NSSize(width: 680, height: 500)
            let host = NSHostingView(rootView: TutorialView(combo: "⇧⌘V", page: p) {}
                .frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor)))
            host.frame = NSRect(origin: .zero, size: size)
            let win = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            win.appearance = NSAppearance(named: .aqua)
            win.contentView = host
            // la cattura non sempre sta al passo con le animazioni: ogni fotogramma tiene il suo istante reale,
            // e frames.txt (concat di ffmpeg) li riproduce con le durate vere. PNG scritti dopo, fuori dal tempo misurato.
            var frames: [(NSBitmapImageRep, TimeInterval)] = []
            let start = Date()
            while Date().timeIntervalSince(start) < 7 {
                RunLoop.main.run(until: Date().addingTimeInterval(1.0 / 60))
                host.layoutSubtreeIfNeeded()
                let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
                host.cacheDisplay(in: host.bounds, to: rep)
                frames.append((rep, Date().timeIntervalSince(start)))
            }
            var list = ""
            for (f, (rep, t)) in frames.enumerated() {
                let file = String(format: "%04d.png", f)
                try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent(file))
                let next = f + 1 < frames.count ? frames[f + 1].1 : t + 1.0 / 30
                list += "file '\(file)'\nduration \(String(format: "%.4f", next - t))\n"
            }
            try? list.write(to: out.appendingPathComponent("frames.txt"), atomically: true, encoding: .utf8)
        }
    }

    static func save(_ view: some View, size: NSSize, appearance: NSAppearance.Name, to url: URL) {
        // fondo neutro tipo scrivania: il vetro vero non si renderizza fuori schermo
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.frame = NSRect(origin: .zero, size: size)
        let win = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: appearance)
        win.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        host.layoutSubtreeIfNeeded()
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    static func seed(_ s: Store) {
        let now = Date()
        func add(_ kind: ClipKind, _ text: String, app: String, bundle: String, ago: TimeInterval, title: String? = nil,
                 rtf: Data? = nil, blob: String? = nil, files: [String] = [], tags: String? = nil, ocr: String? = nil) {
            var it = ClipItem(kind: kind, text: text, rtf: rtf, blobPath: blob, filePaths: files, sourceApp: app, sourceBundle: bundle,
                              createdAt: now.addingTimeInterval(-ago), hash: UUID().uuidString)
            it.title = title
            let id = try! s.insert(it)
            s.update(ocr: ocr, title: title, tags: tags, embedding: nil, lang: nil, for: id)
        }
        let img = NSImage(size: NSSize(width: 800, height: 500), flipped: false) { r in
            NSGradient(colors: [.systemTeal, .systemIndigo])!.draw(in: r, angle: 35)
            ("Bolletta Enel · scadenza 12 novembre" as NSString).draw(at: NSPoint(x: 40, y: 220),
                withAttributes: [.font: NSFont.boldSystemFont(ofSize: 38), .foregroundColor: NSColor.white])
            return true
        }
        let png = NSBitmapImageRep(data: img.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        try! png.write(to: s.blobsDir.appendingPathComponent("snap.png"))
        let rich = NSAttributedString(string: "Nota importante: consegna entro venerdì, poi revisione con il cliente.",
                                      attributes: [.font: NSFont.boldSystemFont(ofSize: 13)])
        add(.text, "Ricordati la visita odontoiatrica martedì alle 15, portare la tessera sanitaria.", app: "Notes", bundle: "com.apple.Notes", ago: 30, tags: "dentista, dentist")
        add(.text, "func greet(_ name: String) -> String {\n    let msg = \"Ciao, \\(name)!\"\n    return msg\n}\n\nprint(greet(\"World\"))", app: "Xcode", bundle: "com.apple.dt.Xcode", ago: 300)
        add(.link, "https://developer.apple.com/documentation/foundationmodels", app: "Safari", bundle: "com.apple.Safari", ago: 1800, title: "Foundation Models | Apple Developer Documentation")
        add(.image, "800×500", app: "Screenshot", bundle: "com.apple.screenshot.launcher", ago: 3600, blob: "snap.png", ocr: "Bolletta Enel scadenza 12 novembre")
        add(.color, "#E8B44A", app: "Figma", bundle: "com.figma.Desktop", ago: 7200)
        add(.richText, rich.string, app: "Mail", bundle: "com.apple.mail", ago: 90000,
            rtf: try! rich.data(from: NSRange(location: 0, length: rich.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]))
        add(.file, "Contratto.pdf\nPreventivo.xlsx", app: "Finder", bundle: "com.apple.finder", ago: 100000,
            files: ["/System/Library/CoreServices/Finder.app", "/Applications/Safari.app"])
        add(.text, "\u{1B}[32m⏺\u{1B}[0m Ho aggiornato Store.swift e aggiunto i test per il ripristino: ora la history locale resta intatta anche se il   \n  backup è corrotto.   \n  ⎿  Updated Sources/TroveCore/Store.swift", app: "Terminal", bundle: "com.apple.Terminal", ago: 60)
        add(.text, "OPENAI_API_KEY=sk-proj-abcDEF1234567890abcdef1234567890XYZ\nDATABASE_URL=postgres://admin:s3cr3t@db.local/app", app: "Visual Studio Code", bundle: "com.microsoft.VSCode", ago: 120)
        add(.text, "git commit -m \"fix: ripristino sicuro\" && git push origin trove-v1", app: "Terminal", bundle: "com.apple.Terminal", ago: 200000)
    }
}
