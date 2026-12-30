import SwiftUI
import TroveCore

/// Anteprima grande (spazio), con testo OCR e tag semantici quando presenti.
struct PreviewView: View {
    /// Versione leggera dell'elenco: mostrata subito, poi sostituita da quella completa (RTF, HTML) letta fuori dal main thread.
    let light: ClipItem
    let store: Store
    @State private var full: ClipItem?
    private var item: ClipItem { full ?? light }

    init(item: ClipItem, store: Store) { light = item; self.store = store }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if let icon = AppIcons.icon(for: item.sourceBundle) { Image(nsImage: icon).resizable().frame(width: 18, height: 18) }
                Text(item.kind.label).font(Theme.ui(13, .semibold))
                if let app = item.sourceApp { Text("da \(app)").font(Theme.ui(13)).foregroundStyle(.secondary) }
                Spacer()
                Text(item.createdAt.formatted(date: .abbreviated, time: .shortened)).font(Theme.ui(12)).foregroundStyle(.secondary).monospacedDigit()
            }
            ItemBody(item: item, store: store, compact: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if let ocr = item.ocr, !ocr.isEmpty {
                Divider()
                Text("Testo riconosciuto").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ScrollView { Text(ocr).font(Theme.ui(12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 90)
            }
            if let tags = item.tags {
                Text(tags).font(.caption).foregroundStyle(.tertiary).lineLimit(2)
            }
            HStack(spacing: 14) {
                ForEach([("↩", String(localized: "incolla")), ("⇧↩", String(localized: "testo semplice")), ("⌥↩", String(localized: "per agenti, senza segreti")), ("esc", String(localized: "chiudi"))], id: \.0) { k, v in
                    HStack(spacing: 5) { KeyCap(k); Text(v) }
                }
            }
            .font(Theme.ui(11)).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 640, height: 460)
        .task(id: [String(light.id), light.ocr ?? "", light.title ?? "", light.tags ?? ""]) { // anche quando arrivano OCR, titolo o tag
            let store = store, id = light.id
            full = await Task.detached(priority: .userInitiated) { store.get(id) }.value
        }
    }
}
