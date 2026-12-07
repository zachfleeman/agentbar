import AppKit
import ServiceManagement
import AgentBarCore
import UserNotifications

/// The status item, the panel, and the IPC channel.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = Store()
    private var statusItem: NSStatusItem!
    private var panel: PanelController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        panel = PanelController(store: store)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp, .otherMouseUp])
            button.toolTip = AppInfo.name
        }
        updateIcon(alarming: false)
        store.onAlarmChange = { [weak self] a in self?.updateIcon(alarming: a) }
        store.start()

        if let path = Env.get("AGENTBAR_UI_SNAPSHOT") { snapshot(to: path) }
        if Bundle.main.bundleIdentifier != nil {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            center.setNotificationCategories([UNNotificationCategory(identifier: SystemNotifier.actionCategory, actions: [],
                                                                     intentIdentifiers: [])])
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(ipc(_:)),
                                                            name: Notification.Name(AppInfo.ipcNotification), object: nil,
                                                            suspensionBehavior: .deliverImmediately)
    }

    /// The robot glyph: a template normally, systemRed when alarming.
    private func updateIcon(alarming: Bool) {
        guard let button = statusItem?.button else { return }
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        var image = NSImage(systemSymbolName: Glyph.robot, accessibilityDescription: AppInfo.name)?.withSymbolConfiguration(config)
        if alarming {
            image = image?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.systemRed]))
            image?.isTemplate = false
        } else {
            image?.isTemplate = true
        }
        button.image = image
    }

    private var anchor: () -> NSRect? {
        { [weak self] in
            guard let button = self?.statusItem.button, let window = button.window else { return nil }
            return window.convertToScreen(button.convert(button.bounds, to: nil))
        }
    }

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        switch NSApp.currentEvent?.type {
        case .rightMouseUp: showMenu()
        case .otherMouseUp: store.refreshAll()
        default:
            // The click that took key from the panel already closed it.
            if !panel.isOpen && Date().timeIntervalSince(panel.lastClosed) < 0.25 { return }
            panel.toggle(anchor: anchor)
        }
    }

    // MARK: - Right-click menu

    private func showMenu() {
        panel.close()
        let menu = NSMenu()
        menu.addItem(item("Launch Default Agent") { [weak self] in self?.store.launchDefault() })
        let launchable = store.panelProviders.filter(Agents.launches)
        if !launchable.isEmpty {
            menu.addItem(.separator())
            for line in launchable {
                let mi = item("Start \(line.name)") { [weak self] in self?.store.runLine(line) }
                if let img = Marks.image(line.providerId, light: !isDark)?.copy() as? NSImage {
                    img.size = NSSize(width: 16, height: 16)
                    mi.image = img
                }
                menu.addItem(mi)
            }
        }
        menu.addItem(.separator())
        menu.addItem(item("Refresh") { [weak self] in self?.store.refreshAll() })
        menu.addItem(item("Settings…") { Self.openSettings() })
        let login = item("Open at Login") { Self.toggleOpenAtLogin() }
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(item("Quit \(AppInfo.name)", key: "q") { NSApp.terminate(nil) })
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private var isDark: Bool { statusItem.button?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    private func item(_ title: String, key: String = "", _ action: @escaping () -> Void) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: #selector(MenuAction.fire(_:)), keyEquivalent: key)
        let target = MenuAction(action)
        mi.target = target
        mi.representedObject = target   // keeps the target alive
        return mi
    }

    /// Register or unregister the app as a login item (System Settings ›
    /// General › Login Items lists it either way the user changes it).
    static func toggleOpenAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            NSLog("\(AppInfo.name): login item change failed: \(error.localizedDescription)")
        }
    }

    /// Open the settings file, writing the defaults first if it's missing.
    static func openSettings() {
        let url = Paths.settingsFile
        if !Paths.exists(url) {
            Paths.ensure(url.deletingLastPathComponent())
            try? Data("{\n  \"refreshIntervalSec\": 900\n}\n".utf8).write(to: url)
        }
        NSWorkspace.shared.open(url)
    }

    /// Test hook: open the panel, render only its own window to a PNG
    /// after the records load, then quit. No screen capture.
    private func snapshot(to path: String) {
        panel.open(anchor: anchor)
        if Env.get("AGENTBAR_UI_SNAPSHOT_ADD") != nil { store.addAccount() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            MainActor.assumeIsolated {
                let data = self?.panel.renderPNG()
                NSLog("\(AppInfo.name): snapshot open=\(self?.panel.isOpen ?? false) bytes=\(data?.count ?? 0)")
                if let data { try? data.write(to: URL(fileURLWithPath: path)) }
                NSApp.terminate(nil)
            }
        }
    }

    // MARK: - IPC

    /// `dev.agentbar.panel` with userInfo `action`: open, close, toggle,
    /// refresh, show (with `agent`: showAgent, `shown` "true"/"false"),
    /// hide. Without `agent`, show = open and hide = close.
    @objc private func ipc(_ note: Notification) {
        let info = note.userInfo ?? [:]
        let action = info["action"] as? String ?? ""
        let agent = (info["agent"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        switch action {
        case "open": panel.open(anchor: anchor)
        case "close": panel.close()
        case "toggle": panel.toggle(anchor: anchor)
        case "refresh": store.refreshAll()
        case "show" where !agent.isEmpty:
            let shown = (info["shown"] as? String).map { $0 != "false" } ?? (info["shown"] as? Bool ?? true)
            store.setProviderShown(agent, shown)
        case "show": panel.open(anchor: anchor)
        case "hide" where !agent.isEmpty: store.setProviderShown(agent, false)
        case "hide": panel.close()
        default: NSLog("\(AppInfo.name): unknown IPC action \(action)")
        }
    }
}

// MARK: - Notifications with an action

extension AppDelegate: UNUserNotificationCenterDelegate {
    /// A click on a `agentbar.action` notification runs its agentbar argv (the
    /// limit alert's "switch new sessions to …").
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        let argv = (content.userInfo["action"] as? [String]) ?? []
        if content.categoryIdentifier == SystemNotifier.actionCategory,
           response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           argv.first == "agentbar", argv.count > 1 {
            let rest = Array(argv.dropFirst())
            DispatchQueue.main.async { Actions.run(rest) }
        }
        completionHandler()
    }

    /// Show banners even while the panel is up.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}

final class MenuAction: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func fire(_ sender: Any?) { action() }
}
