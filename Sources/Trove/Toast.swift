import AppKit
import SwiftUI

/// Avviso breve in basso al centro, senza rubare il focus.
@MainActor
enum Toast {
    private static var panel: NSPanel?

    static func view(_ title: String, detail: String, icon: String = "info.circle") -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: icon).font(Theme.ui(13, .semibold)).foregroundStyle(Color.trove)
            Text(detail).font(Theme.ui(11)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .padding(12) // spazio per l'ombra del vetro
    }

    /// `icon`: il lucchetto solo per gli avvisi sui segreti.
    @discardableResult
    static func show(_ title: String, detail: String, icon: String = "info.circle", duration: TimeInterval = 3) -> NSPanel {
        panel?.orderOut(nil)
        let host = NSHostingView(rootView: view(title, detail: detail, icon: icon))
        let size = host.fittingSize
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1) // sopra il pannello, che in basso lo coprirebbe
        p.isOpaque = false
        p.backgroundColor = .clear
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.contentView = host
        // sullo schermo del mouse, lo stesso su cui si apre il pannello
        let mouse = NSEvent.mouseLocation
        if let vf = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main)?.visibleFrame { p.setFrameOrigin(NSPoint(x: vf.midX - size.width / 2, y: vf.minY + 40)) }
        p.orderFrontRegardless()
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: "\(title). \(detail)", .priority: NSAccessibilityPriorityLevel.high.rawValue])
        panel = p
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { hide(p) }
        return p
    }

    /// Chiude quell'avviso, se è ancora quello a schermo (uno arrivato dopo resta).
    static func hide(_ p: NSPanel?) {
        guard let p, panel === p else { return }
        p.orderOut(nil); panel = nil
    }
}
