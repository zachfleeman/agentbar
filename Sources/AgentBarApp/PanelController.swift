import AppKit
import SwiftUI
import AgentBarCore

/// A borderless panel that can take the keyboard without activating the
/// app (so the frontmost app keeps its place).
final class PanelWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// The panel under the status item (§4.0): material background, fitted
/// height capped at 860, closes on Esc, a click outside, or losing key.
@MainActor
final class PanelController: NSObject, NSWindowDelegate {
    let store: Store
    private let panel: PanelWindow
    private let hosting: NSHostingView<PanelView>
    private let effect = NSVisualEffectView()
    private var contentHeight: CGFloat = 200
    private var anchor: () -> NSRect? = { nil }
    private var monitors: [Any] = []
    private var lastMouse = NSPoint.zero
    private(set) var lastClosed = Date.distantPast

    init(store: Store) {
        self.store = store
        panel = PanelWindow(contentRect: NSRect(x: 0, y: 0, width: 408, height: 200),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        hosting = NSHostingView(rootView: PanelView(store: store, onHeight: { _ in }))
        super.init()
        hosting.rootView = PanelView(store: store, onHeight: { [weak self] h in self?.contentChanged(h) })
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.delegate = self

        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = Theme.radius
        effect.layer?.masksToBounds = true
        hosting.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: effect.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        panel.contentView = effect
        store.closePanel = { [weak self] in self?.close() }
    }

    var isOpen: Bool { panel.isVisible }

    func toggle(anchor: @escaping () -> NSRect?) {
        if isOpen { close() } else { open(anchor: anchor) }
    }

    func open(anchor: @escaping () -> NSRect?) {
        self.anchor = anchor
        if isOpen { panel.makeKey(); return }
        store.panelOpened()
        layout()
        panel.makeKeyAndOrderFront(nil)
        installMonitors()
    }

    func close() {
        guard isOpen else { return }
        panel.orderOut(nil)
        removeMonitors()
        Tooltip.shared.hide()
        store.panelClosed()
        lastClosed = Date()
    }

    /// The panel's own content as a PNG (the snapshot test hook).
    func renderPNG() -> Data? {
        let dark = panel.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let view = PanelContent(store: store)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, dark ? .dark : .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let cg = renderer.cgImage else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    }

    func windowDidResignKey(_ notification: Notification) {
        // The snapshot hook keeps the panel up whatever takes focus.
        if Env.get("AGENTBAR_UI_SNAPSHOT") == nil { close() }
    }

    private func contentChanged(_ h: CGFloat) {
        guard abs(h - contentHeight) > 0.5 else { return }
        contentHeight = h
        if isOpen { layout() }
    }

    /// Top edge under the status item, centered on it, kept on screen.
    private func layout() {
        let width = Theme.contentWidth + 2 * Theme.padding
        let height = min(contentHeight, Theme.maxContentHeight + 2 * Theme.padding)
        let a = anchor() ?? NSRect(x: (NSScreen.main?.frame.midX ?? 600), y: (NSScreen.main?.visibleFrame.maxY ?? 800), width: 0, height: 0)
        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: a.midX, y: a.midY)) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var x = a.midX - width / 2
        x = min(max(x, visible.minX + 6), visible.maxX - width - 6)
        let top = min(a.minY - 4, visible.maxY)
        let h = min(height, top - visible.minY - 6)
        panel.setFrame(NSRect(x: x, y: top - h, width: width, height: h), display: true)
    }

    private func installMonitors() {
        removeMonitors()
        // A click in another app closes the panel.
        if Env.get("AGENTBAR_UI_SNAPSHOT") == nil, let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .mouseMoved], handler: { [weak self] e in
            nonisolated(unsafe) let event = e
            let consumed = MainActor.assumeIsolated { self?.consumes(event) ?? false }
            return consumed ? nil : e
        }) { monitors.append(m) }
    }

    private func removeMonitors() {
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors = []
    }

    private func consumes(_ e: NSEvent) -> Bool {
        guard e.window === panel || e.type == .keyDown && panel.isKeyWindow else { return false }
        if e.type == .mouseMoved {
            // Only real pointer movement counts as hovering (§6.2).
            let p = NSEvent.mouseLocation
            if p != lastMouse { lastMouse = p; store.pointerMoved() }
            return false
        }
        let textFocused = panel.firstResponder is NSTextView
        // No main menu in an accessory app: route the edit keys by hand.
        if e.modifierFlags.contains(.command), textFocused, let c = e.charactersIgnoringModifiers?.lowercased() {
            let actions: [String: Selector] = ["v": #selector(NSText.paste(_:)), "c": #selector(NSText.copy(_:)),
                                               "x": #selector(NSText.cut(_:)), "a": #selector(NSText.selectAll(_:)),
                                               "z": Selector(("undo:"))]
            if let sel = actions[c], NSApp.sendAction(sel, to: nil, from: panel) { return true }
        }
        return store.handleKey(e, textFocused: textFocused)
    }
}
