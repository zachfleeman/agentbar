import AppKit
import Foundation
import AgentBarCollectors
import AgentBarCore
import Observation
import SystemConfiguration

/// The panel's data and state (upstream Main.qml + Panel.qml state). All
/// decisions are in the pure files under Logic/; this wires them to files,
/// timers, the CLI and the view.
@MainActor @Observable
final class Store {
    // MARK: Data (§1)

    private(set) var records: [String: UsageRecord] = [:]
    @ObservationIgnored private var recordKeys: [String: String] = [:]
    @ObservationIgnored private var recordIds: [String] = []
    private(set) var settings = PanelSettings()
    private(set) var order: [String] = []
    private(set) var defaultAgent = ""
    private(set) var aggregate: SyncAggregate?
    private(set) var syncStatus = ""
    /// The panel clock (§6.9): countdowns read this, not the live time.
    var nowMs = Date().timeIntervalSince1970 * 1000

    private(set) var enabledProviders: [Line] = []
    private(set) var panelProviders: [Line] = []
    private(set) var summaryPhrases: [String] = []
    private(set) var alarming = false
    private(set) var nearLimit = false

    // MARK: Panel state (§4, §6)

    private(set) var isOpen = false
    var add = AddFlow()
    var addChecks: [String: String] = [:]
    @ObservationIgnored private var checkRunning = false
    var cursor = KeyCursor()
    var deleteTarget: Line?
    /// 0 = Cancel, 1 = Confirm.
    var dialogSelection = 1
    var renamingLineId: String?
    var renamedTo: [String: String] = [:]
    /// The line under the mouse (by index), while the pointer drives.
    var hoveredLine = -1
    var shownPhrase = ""
    @ObservationIgnored private var phraseIndex = 0
    var phraseOpacity = 1.0
    /// Bumped to ask the paste field for focus.
    var focusPasteToken = 0
    var scrollToTopToken = 0

    // Drag (§6.5).
    var dragIndex = -1
    var dragTarget = -1
    var dragOffset = 0.0
    @ObservationIgnored var dragPressY = 0.0
    @ObservationIgnored var pitches: [Double] = []
    var dragProviders: [Line]?
    /// Measured line heights (by line id), for pitches.
    @ObservationIgnored var sectionHeights: [String: Double] = [:]

    /// The panel controller hooks these.
    @ObservationIgnored var closePanel: () -> Void = {}
    @ObservationIgnored var onAlarmChange: (Bool) -> Void = { _ in }

    // MARK: Plumbing

    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var updateRunning = false
    @ObservationIgnored private var pendingKind = ""
    @ObservationIgnored private var mainTimer: Timer?
    @ObservationIgnored private var mainTimerInterval = 0.0
    @ObservationIgnored private var retryTimer: Timer?
    @ObservationIgnored private var openTimer: Timer?
    @ObservationIgnored private var clockTimer: Timer?
    @ObservationIgnored private var creepTimer: Timer?
    @ObservationIgnored private var phraseTimer: Timer?
    @ObservationIgnored private var minuteTimer: Timer?
    @ObservationIgnored private var holdTimer: Timer?
    @ObservationIgnored private var syncTimer: Timer?
    @ObservationIgnored private var syncRunning = false
    @ObservationIgnored private var syncAgain = false
    @ObservationIgnored private var follower: Actions.Follower?
    @ObservationIgnored private var desktopCache: [String: Actions.DesktopApp?] = [:]

    nonisolated static let hostName: String = {
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty { return name }
        return ProcessInfo.processInfo.hostName
    }()

    // MARK: - Start (§1.3 #5)

    func start() {
        Paths.ensure(Paths.settingsFile.deletingLastPathComponent())
        reloadSettings()
        loadOrder()
        rescan(force: true)
        rereadDefault()
        watcher = FileWatcher(paths: [Paths.usageDir.path, Paths.appSupport.path,
                                      Paths.settingsFile.deletingLastPathComponent().path,
                                      Actions.defaultAgentFile.deletingLastPathComponent().path]) { [weak self] paths in
            self?.filesChanged(paths)
        }
        if settings.syncConfigured { scheduleSync() }
        armMainTimer(fireNow: true)
        minuteTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reevaluateAlarm() }
        }
    }

    private func filesChanged(_ paths: [String]) {
        let usage = Paths.usageDir.standardizedFileURL.path
        let settingsPath = Paths.settingsFile.standardizedFileURL.path
        let orderPath = orderFile.standardizedFileURL.path
        let defaultPath = Actions.defaultAgentFile.standardizedFileURL.path
        var touchedUsage = false
        for raw in paths {
            let p = URL(fileURLWithPath: raw).standardizedFileURL.path
            if p.hasPrefix(usage) { touchedUsage = true }
            if p == settingsPath { reloadSettings() }
            if p == orderPath { loadOrder() }
            if p == defaultPath { rereadDefault() }
        }
        if touchedUsage { rescan(force: false) }
    }

    // MARK: - Records (§1.3)

    /// List the dir; reload each record, ignoring loads that change only
    /// `updatedAt`. `force` reloads every record (after an update run).
    func rescan(force: Bool) {
        let dir = Paths.usageDir
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let ids = names.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
        var changed = ids != recordIds
        recordIds = ids
        var next: [String: UsageRecord] = [:]
        for id in ids {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("\(id).json")) else {
                recordKeys[id] = nil
                continue
            }
            let text = String(decoding: data, as: UTF8.self)
            let key = recordDedupeKey(text)
            if !force, let held = records[id], recordKeys[id] == key { next[id] = held; continue }
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let rec = UsageRecord(json: json) else {
                NSLog("\(AppInfo.name): could not parse \(id).json")
                recordKeys[id] = nil
                changed = true
                continue
            }
            recordKeys[id] = key
            if records[id] != rec { changed = true }
            next[id] = rec
        }
        for id in recordKeys.keys where next[id] == nil { recordKeys[id] = nil }
        if next.count != records.count { changed = true }
        guard changed else { return }
        records = next
        dataChanged()
    }

    /// dataRevision++: recompute, then retry and sync scheduling (§1.3 #4).
    private func dataChanged() {
        recompute()
        scheduleLimitsRetry()
        scheduleSync()
    }

    func recompute() {
        let agg = settings.syncConfigured ? aggregate : nil
        var enabled: [Line] = []
        // Records in id order (a stable "original index" for ordering).
        for id in records.keys.sorted() {
            guard let r = records[id], settings.enabled(id) else { continue }
            let l = Line(record: r, synced: agg?.providers[id], aggregateDeviceCount: agg?.deviceCount ?? 0)
            if Agents.hasData(l) { enabled.append(l) }
        }
        if let agg {
            for id in agg.providers.keys.sorted() where records[id] == nil && settings.enabled(id) {
                let l = Line(syncedOnly: id, stats: agg.providers[id]!, aggregateDeviceCount: agg.deviceCount)
                if Agents.hasData(l) { enabled.append(l) }
            }
        }
        enabledProviders = Agents.ordered(enabled, order: order)
        let subscribed = enabledProviders.filter(Agents.hasSubscription)
        // [LOCAL PLUG-IN]: local-model lines join here before ordering.
        let lines = Agents.ordered(Agents.accountLines(subscribed), order: order)
        if lines != panelProviders {
            // A new record clears an optimistic rename (§6.6).
            for l in lines where renamedTo[l.lineId] != nil {
                if let old = panelProviders.first(where: { $0.lineId == l.lineId }), old.account != l.account {
                    renamedTo[l.lineId] = nil
                }
            }
            panelProviders = lines
        }
        nearLimit = Agents.nearLimit(records.values.filter { settings.enabled($0.id) })
        armMainTimer(fireNow: false)
        let phrases = Agents.summaryPhrases(enabledProviders)
        if phrases != summaryPhrases {
            summaryPhrases = phrases
            if shownPhrase.isEmpty || phrases.count <= 1 || !phrases.contains(shownPhrase) {
                shownPhrase = phrases.first ?? ""
                phraseIndex = 0
            }
            updatePhraseTimer()
        }
        reevaluateAlarm()
    }

    /// The bar icon's urgent state against the live time (§9.2 #7).
    func reevaluateAlarm() {
        let a = Agents.alarming(panelProviders, nowMs: Date().timeIntervalSince1970 * 1000)
        if a != alarming { alarming = a; onAlarmChange(a) }
    }

    // MARK: - Settings, order, default (§1.2, §1.7, §1.11)

    private func reloadSettings() {
        let raw = readJSON(Paths.settingsFile)
        let next = PanelSettings(raw: raw)
        guard next != settings else { return }
        let syncWas = settings.syncConfigured
        settings = next
        if syncWas && !next.syncConfigured {
            syncTimer?.invalidate()
            aggregate = nil
            syncStatus = ""
        }
        armMainTimer(fireNow: false)
        dataChanged()
    }

    /// `setProviderShown` (§1.2), on AgentBarCore's settings file.
    func setProviderShown(_ id: String, _ shown: Bool) {
        let raw = readJSON(Paths.settingsFile)
        let enabledFalse = ((raw["providers"] as? [String: Any])?[id] as? [String: Any])?["enabled"] as? Bool == false
        let hidden = (raw["hidden"] as? [Any] ?? []).contains { ($0 as? String) == id }
        if shown && !enabledFalse && !hidden { return }
        Settings.update { raw in
            var providers = raw["providers"] as? [String: Any] ?? [:]
            var entry = providers[id] as? [String: Any] ?? [:]
            entry["enabled"] = shown
            providers[id] = entry
            raw["providers"] = providers
            if shown { raw["hidden"] = (raw["hidden"] as? [Any] ?? []).filter { ($0 as? String) != id } }
        }
        reloadSettings()
    }

    private var orderFile: URL { Paths.appSupport.appendingPathComponent("order.json") }

    private func loadOrder() {
        guard let data = try? Data(contentsOf: orderFile) else { return }   // a read error keeps the order
        let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [Any] ?? []
        let next = parsed.map { $0 as? String ?? jsString($0) }
        guard next != order else { return }
        order = next
        recompute()
    }

    func moveProvider(_ id: String, to: Int) {
        guard let next = Agents.move(ids: panelProviders.map(\.lineId), id: id, to: to, oldOrder: order) else { return }
        order = next
        if var data = try? JSONSerialization.data(withJSONObject: next) {
            data.append(0x0A)
            try? writeAtomically(orderFile, data)
        }
        recompute()
    }

    func rereadDefault() {
        Task {
            let id = await Actions.readDefaultAgent()
            if id != defaultAgent { defaultAgent = id }
        }
    }

    // MARK: - Refresh (§1.8)

    enum UpdateKind: String { case normal, force, limits }

    func refreshAll() { runUpdate(.force) }
    func refreshLimits() { runUpdate(.limits) }

    func runUpdate(_ kind: UpdateKind, ids: [String] = []) {
        if updateRunning {
            if kind == .force || pendingKind.isEmpty { pendingKind = kind.rawValue }
            return
        }
        updateRunning = true
        let options = CollectOptions(force: kind == .force, limitsOnly: kind == .limits)
        // A long-lived app's process start isn't "this refresh" (AgentBarCore
        // reads AGENTBAR_REFRESH_AT for that).
        setenv("AGENTBAR_REFRESH_AT", String(Int64(Date().timeIntervalSince1970 * 1000)), 1)
        Task {
            let records = await Refresh.run(ids: ids, options: options, write: true)
            let written = Set(records.keys)
            await Task.detached { Store.runAccountAlerts(written) }.value
            finishUpdate()
        }
    }

    /// The limit alert after each usage update (as `agentbar collect` does):
    /// it may post a notification offering an account switch.
    private nonisolated static func runAccountAlerts(_ written: Set<String>) {
        for provider in AccountProvider.allCases where written.contains(provider.rawValue)
            && FileManager.default.fileExists(atPath: AccountState.registryPath(provider).path) {
            do { try AccountAlert.alert(provider) } catch { NSLog("\(AppInfo.name): limit alert for \(provider.rawValue): \(error)") }
        }
    }

    private func finishUpdate() {
        updateRunning = false
        rescan(force: true)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scheduleLimitsRetry()
                self.scheduleSync()
                if !self.pendingKind.isEmpty, let k = UpdateKind(rawValue: self.pendingKind) {
                    self.pendingKind = ""
                    self.runUpdate(k)
                }
            }
        }
    }

    private func armMainTimer(fireNow: Bool) {
        let interval = nearLimit ? min(180, settings.refreshIntervalSec) : settings.refreshIntervalSec
        if !fireNow && mainTimer != nil && interval == mainTimerInterval { return }
        mainTimer?.invalidate()
        mainTimerInterval = interval
        mainTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.runUpdate(self.nearLimit ? .limits : .normal)
            }
        }
        if fireNow { runUpdate(.normal) }
    }

    private func scheduleLimitsRetry() {
        let ids = records.values.filter { $0.retryAdvised && settings.enabled($0.id) }.map(\.id).sorted()
        retryTimer?.invalidate()
        retryTimer = nil
        guard !ids.isEmpty else { return }
        retryTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.runUpdate(.limits, ids: ids) }
        }
    }

    // MARK: - Sync (§1.10)

    func scheduleSync() {
        guard settings.syncConfigured else {
            if aggregate != nil || !syncStatus.isEmpty { aggregate = nil; syncStatus = ""; recompute() }
            return
        }
        syncTimer?.invalidate()
        syncTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.runSync() }
        }
    }

    private func runSync() {
        guard settings.syncConfigured else { return }
        if syncRunning { syncAgain = true; return }
        syncRunning = true
        let target = Sync.target(settings, home: Paths.home.path, hostName: { Store.hostName })
        let snapshot = Sync.localSnapshot(records.keys.sorted().compactMap { records[$0] }, enabled: settings.enabled,
                                          deviceId: target.deviceId, now: Date())
        var data = (try? JSONSerialization.data(withJSONObject: snapshot, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        data.append(0x0A)
        let payload = data
        Task.detached {
            let result = Store.syncFiles(target: target, snapshot: payload)
            await MainActor.run { self.finishSync(result) }
        }
    }

    private nonisolated static func syncFiles(target: Sync.Target, snapshot: Data) -> Result<SyncAggregate, SyncError> {
        let dir = URL(fileURLWithPath: target.path).deletingLastPathComponent()
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return .failure(.mkdir) }
        try? writeAtomically(URL(fileURLWithPath: target.path), snapshot)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return .failure(.scan) }
        var snaps: [[String: Any]] = []
        for name in names.sorted() where name.hasSuffix(".json") {
            let url = dir.appendingPathComponent(name)
            guard Paths.isFile(url), let d = try? Data(contentsOf: url),
                  let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], o["providers"] != nil else { continue }
            snaps.append(o)
        }
        return .success(Sync.aggregate(snaps, now: Date(), hostName: { Store.hostName }))
    }

    enum SyncError: Error { case mkdir, scan }

    private func finishSync(_ result: Result<SyncAggregate, SyncError>) {
        syncRunning = false
        switch result {
        case .success(let agg):
            syncStatus = ""
            if agg != aggregate { aggregate = agg; recompute() }
        case .failure(let e):
            syncStatus = e == .mkdir ? "Usage sync mkdir failed" : "Usage sync scan failed"
            recompute()
        }
        if syncAgain { syncAgain = false; scheduleSync() }
    }

    // MARK: - Derived panel predicates (§4.0)

    var anySignedIn: Bool { addChecks.values.contains { $0 != "first" } }
    // [LOCAL PLUG-IN]: && !hasIndexLocalModel.
    var blankSlate: Bool { enabledProviders.isEmpty && !anySignedIn }
    var indexShown: Bool { add.stage.isEmpty && !blankSlate }
    var picking: Bool { add.stage == "pick" || (blankSlate && add.stage.isEmpty) }
    var addButtonShown: Bool { !blankSlate || !picking }
    var instructionsShown: Bool { addButtonShown && add.stage.isEmpty }
    var addEntry: AddEntry? { add.provider.isEmpty ? nil : (Catalog.entry(add.provider) ?? AddEntry(providerId: add.provider, providerName: add.provider, group: "")) }
    var setupShown: Bool { ["name", "running", "error"].contains(add.stage) && addEntry != nil }
    var providers: [Line] { dragProviders ?? panelProviders }

    var heroTitle: String {
        if setupShown, let e = addEntry { return e.providerName }
        if picking || add.stage == "more" { return blankSlate ? "Set up your agent" : "Add an agent" }
        return AppInfo.heroTitle
    }

    var heroPhrase: String {
        if !indexShown {
            if setupShown { return add.reauth ? "Signing in again" : "Setting up" }
            return blankSlate ? "The first one is your default" : "Subscription or per use"
        }
        return shownPhrase.isEmpty ? "Let's make something cool" : shownPhrase
    }

    var footerText: String { Agents.footerText(syncStatus: syncStatus, enabled: enabledProviders) }

    func desktop(_ line: Line) -> Actions.DesktopApp? {
        if let cached = desktopCache[line.providerId] { return cached }
        let app = Actions.desktopApp(line.providerId)
        desktopCache[line.providerId] = app
        return app
    }

    // MARK: - Keys (§6.1–6.3)

    var keyRows: [[Stop]] {
        var s = KeyGridState()
        s.instructionsShown = instructionsShown
        s.addButtonShown = addButtonShown
        s.picking = picking
        s.addStage = add.stage
        s.addMore = add.more
        s.pasteLinkShown = add.pasteLinkShown
        s.reopenShown = add.reopenShown
        s.lines = providers
        s.defaultAgent = defaultAgent
        s.hasDesktop = { [unowned self] in self.desktop($0) != nil }
        return KeyGrid.rows(s)
    }

    var keyTarget: Stop? { cursor.target(keyRows) }
    func hasKey(_ stop: Stop) -> Bool { cursor.has(stop, keyRows) }
    var keyLine: Int { keyTarget?.line ?? -1 }

    /// Whether line `i` is engaged: under the mouse, or under the cursor.
    func engaged(_ i: Int) -> Bool { cursor.pointerActive ? hoveredLine == i : keyLine == i }

    func moveKey(dx: Int, dy: Int) {
        cursor.moveKey(dx: dx, dy: dy, rows: keyRows)
    }

    func pointAt(_ stop: Stop) {
        cursor.pointAt(stop, keyRows)
    }

    func pointAtProvider(_ i: Int) {
        guard i >= 0, i < providers.count else { return }
        pointAt(Stop(kind: KeyGrid.lineStop(providers[i]), index: i))
    }

    func pointerMoved() {
        if !cursor.pointerActive { cursor.pointerActive = true; cursor.cursorActive = false }
    }

    /// Buttons, links and tiles call this on mouse enter.
    func hoverAt(_ stop: Stop) {
        guard cursor.pointerActive else { return }
        cursor.pointAt(stop, keyRows)
        cursor.cursorActive = false
    }

    func setHoveredLine(_ i: Int, inside: Bool) {
        if inside { hoveredLine = i } else if hoveredLine == i { hoveredLine = -1 }
        if inside && cursor.pointerActive && keyLine != i {
            pointAtProvider(i)
            cursor.cursorActive = false
        }
    }

    func resetKeys() {
        cursor.reset()
        if picking, let first = (Catalog.group("subscription").first ?? Catalog.group("provider").first) {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.pointAt(Stop(kind: .choice, id: first.providerId)) } }
        }
    }

    /// True when the key was handled.
    func handleKey(_ e: NSEvent, textFocused: Bool) -> Bool {
        let code = e.keyCode
        let chars = e.charactersIgnoringModifiers ?? ""
        let ctrl = e.modifierFlags.contains(.control)
        if e.modifierFlags.contains(.command) { return false }
        if deleteTarget != nil { return dialogKey(code: code, chars: chars) }
        if code == 53 {   // Esc
            if renamingLineId != nil { renamingLineId = nil; return true }
            if dragIndex >= 0 { cancelDrag(); return true }
            if !add.stage.isEmpty { cancelAdd(); return true }
            closePanel()
            return true
        }
        if renamingLineId != nil || textFocused { return false }
        let scrollStage = add.stage == "name" || add.stage == "error"
        switch (code, chars) {
        case (125, _), (_, "j"):
            if ctrl { reorderProvider(1) } else if !scrollStage { moveKey(dx: 0, dy: 1) }
        case (126, _), (_, "k"):
            if ctrl { reorderProvider(-1) } else if !scrollStage { moveKey(dx: 0, dy: -1) }
        case (123, _), (_, "h"): moveKey(dx: -1, dy: 0)
        case (124, _), (_, "l"): moveKey(dx: 1, dy: 0)
        case (36, _), (76, _), (49, _): activate(keyTarget)
        case (51, _), (117, _), (_, "x"), (_, "X"): deleteSelected()
        case (_, "r"), (_, "R"): refreshAll()
        case (48, _): return true   // Tab: no neighboring panel on macOS (§9.3 #16)
        default:
            if let n = Int(chars), (1...9).contains(n), indexShown, n <= providers.count {
                cursor.pointerActive = false
                pointAtProvider(n - 1)
                return true
            }
            return false
        }
        return true
    }

    private func dialogKey(code: UInt16, chars: String) -> Bool {
        switch (code, chars) {
        case (53, _): deleteTarget = nil
        case (123, _), (124, _), (48, _), (_, "h"), (_, "l"): dialogSelection = 1 - dialogSelection
        case (36, _), (76, _): dialogSelection == 1 ? confirmDelete() : (deleteTarget = nil)
        default: break
        }
        return true
    }

    // MARK: - Activation (§6.4)

    func activate(_ stop: Stop?) {
        guard let stop else { refreshAll(); return }
        let line: Line? = stop.line >= 0 && stop.line < providers.count ? providers[stop.line] : nil
        switch stop.kind {
        case .add: add.stage.isEmpty ? addAccount() : cancelAdd()
        case .instructions: editInstructions()
        case .choice: chooseAddProvider(stop.id)
        case .pasteCode: openPasteField()
        case .reopenSignIn: Actions.openURL(add.url, isPrivate: add.isPrivate)
        case .providerLaunch: if let line { runLine(line) }
        case .providerStar: if let line { makeDefault(line) }
        case .providerRemove: deleteSelected()
        case .providerDesktop: if let line { launchDesktop(line) }
        case .providerSignin: if let line { signInAgain(line) }
        case .provider: break   // the reorder and drag stop
        }
    }

    func deleteSelected() {
        let i = keyLine
        guard i >= 0, i < providers.count, Agents.removable(providers[i]) else { return }
        deleteTarget = providers[i]
        dialogSelection = 1
    }

    // MARK: - Line actions (§6.6–6.8)

    func makeDefault(_ line: Line) {
        let id = Agents.defaultId(line)
        guard !id.isEmpty else { return }
        // [LOCAL PLUG-IN]: a local line pins its model instead.
        if let a = line.account, !a.active { Actions.run(Actions.Argv.use(line.providerId, account: a.id)) }
        if defaultAgent == id { return }
        defaultAgent = id   // optimistic: the star fills at once
        Task {
            _ = await Actions.capture(Actions.Argv.setDefault(id))
            rereadDefault()
        }
    }

    func runLine(_ line: Line) {
        guard Agents.launches(line) else { return }
        let inactive = line.account.flatMap { $0.active ? nil : $0.id }
        Actions.run(Agents.opensInAgent(line) ? Actions.Argv.launch(provider: line.providerId)
                                              : Actions.Argv.launch(agent: Agents.harness(line), account: inactive))
        closePanel()
    }

    func launchDesktop(_ line: Line) {
        closePanel()
        Actions.openDesktop(line.providerId)
    }

    func editInstructions() {
        closePanel()
        Actions.run(Actions.Argv.editInstructions)
    }

    func launchDefault() { Actions.run(Actions.Argv.launchDefault) }

    func finishRename(_ line: Line, value: String?) {
        defer { renamingLineId = nil }
        guard let value, let a = line.account else { return }
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = renamedTo[line.lineId] ?? (a.label.isEmpty ? a.id : a.label)
        guard !v.isEmpty, v != current else { return }
        renamedTo[line.lineId] = v
        Actions.run(Actions.Argv.rename(line.providerId, account: a.id, label: v))
    }

    func confirmDelete() {
        guard let target = deleteTarget else { return }
        deleteTarget = nil
        let args = Agents.signOutArgs(target)
        if !args.isEmpty {
            Actions.remove(args, title: "Couldn't remove \(target.name)", agent: target.providerId)
            // Copilot signs out in a terminal the CLI opens.
            if target.providerId == "copilot" { closePanel() }
            return
        }
        setProviderShown(target.providerId, false)
    }

    // MARK: - Reorder (§6.5)

    func reorderProvider(_ dy: Int) {
        guard indexShown, renamingLineId == nil, dragIndex < 0 else { return }
        let from = keyLine
        guard from >= 0 else { return }
        let to = min(max(from + dy, 0), providers.count - 1)
        guard to != from else { return }
        moveProvider(providers[from].lineId, to: to)
        DispatchQueue.main.async { MainActor.assumeIsolated { self.pointAtProvider(to) } }
    }

    func beginDrag(_ i: Int, y: Double) {
        guard dragIndex < 0, i >= 0, i < panelProviders.count else { return }
        pitches = panelProviders.map { (sectionHeights[$0.lineId] ?? 60) + 16 }
        dragProviders = panelProviders
        dragIndex = i
        dragTarget = i
        dragOffset = 0
        dragPressY = y
    }

    func moveDrag(y: Double) {
        guard dragIndex >= 0 else { return }
        dragOffset = y - dragPressY
        dragTarget = Drag.targetFor(from: dragIndex, offset: dragOffset, rowPitch: pitches[dragIndex],
                                    heldTarget: dragTarget, count: pitches.count, pitches: pitches)
    }

    func endDrag(cancel: Bool = false) {
        guard dragIndex >= 0 else { return }
        if cancel { dragTarget = dragIndex }
        let from = dragIndex, target = dragTarget
        let settle = Drag.dropOffset(from: from, target: target, rowPitch: pitches[from], pitches: pitches)
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduce { dragOffset = settle } else { withAnimationEaseOut(0.15) { self.dragOffset = settle } }
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduce ? 0 : 0.15)) {
            MainActor.assumeIsolated {
                let id = self.dragProviders?[from].lineId
                self.dragIndex = -1
                self.dragTarget = -1
                self.dragOffset = 0
                self.dragProviders = nil
                if target != from, let id { self.moveProvider(id, to: target) }
                DispatchQueue.main.async { MainActor.assumeIsolated { self.pointAtProvider(target) } }
            }
        }
    }

    func cancelDrag() { endDrag(cancel: true) }

    // MARK: - Adding (§4.6, §7.3)

    func addAccount() {
        add.stage = "pick"
        addChecks = [:]
        runCheck()
        resetKeys()
    }

    func runCheck() {
        guard !checkRunning else { return }
        checkRunning = true
        Task {
            let out = await Actions.capture(Actions.Argv.check)
            checkRunning = false
            guard let out, out.status == 0 else { return }
            addChecks.merge(AddFlow.parseCheck(out.out)) { $1 }
        }
    }

    func cancelAdd() {
        if add.stage == "more" { add.stage = "pick"; resetKeys(); return }
        follower?.terminate()
        holdTimer?.invalidate()
        add.checkingCode = false
        add.provider = ""
        add.reauth = false
        add.stage = ""
        updateCreepTimer()
        resetKeys()
    }

    func chooseAddProvider(_ id: String) {
        guard let tile = Catalog.choice(id) else { return }
        if let more = tile.more { add.more = more; add.stage = "more"; resetKeys(); return }
        if tile.opencode { closePanel(); Actions.run(Actions.Argv.otherOpenCodeProvider); return }
        if tile.terminalLogin { return }   // Kimi: China only, dropped (§9.3 #17)
        let pid = tile.signsInAs ?? id
        let state = addChecks[pid] ?? ""
        guard !state.isEmpty else { return }
        add.provider = pid
        if state == "additional" { add.stage = "name"; resetKeys() } else { startAdd("") }
    }

    func choiceAvailable(_ e: AddEntry) -> Bool {
        e.more != nil || e.terminalLogin || e.opencode || ["first", "additional"].contains(addChecks[e.signsInAs ?? e.providerId] ?? "")
    }

    func startAdd(_ label: String) {
        let p = add.provider
        beginAdd(p, isPrivate: addChecks[p] == "additional", isReauth: false, argv: Actions.Argv.add(p, label: label))
    }

    func signInAgain(_ line: Line) {
        guard Agents.supportsSignIn(line), !(follower?.running ?? false) else { return }
        let account = line.account
        let nonPrimary = account.map { !$0.primary } ?? false
        beginAdd(line.providerId, isPrivate: nonPrimary, isReauth: true,
                 argv: Actions.Argv.reauth(line.providerId, account: nonPrimary ? account!.id : ":primary"))
    }

    private func beginAdd(_ provider: String, isPrivate: Bool, isReauth: Bool, argv: [String]) {
        add.begin(provider: provider, isPrivate: isPrivate, isReauth: isReauth)
        resetKeys()
        let printsPage = Catalog.entry(provider)?.printsPage ?? false
        follower = Actions.Follower(argv, onLine: { [weak self] text in
            guard let self, self.add.stage == "running" else { return }
            self.nowMs = Date().timeIntervalSince1970 * 1000
            let effects = self.add.handle(line: text, nowMs: self.nowMs, printsPage: printsPage)
            self.apply(effects)
        }, onExit: { [weak self] in
            guard let self else { return }
            self.add.exited()
            self.updateCreepTimer()
        })
        if follower == nil { add.exited() }
        updateCreepTimer()
    }

    private func apply(_ effects: [AddFlow.Effect]) {
        for e in effects {
            switch e {
            case .openURL(let u): Actions.openURL(u, isPrivate: add.isPrivate)
            case .startHoldTimer:
                holdTimer?.invalidate()
                holdTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.add.beginSignIn(self.add.heldStatus)
                        self.updateCreepTimer()
                    }
                }
            case .stopHoldTimer: holdTimer?.invalidate()
            case .done(let provider):
                setProviderShown(provider, true)
                refreshLimits()
                if enabledProviders.isEmpty && !checkRunning { addChecks = [:]; runCheck() }
            case .finished: resetKeys()
            }
        }
        if add.needsPaste { focusPasteToken += 1 }
        updateCreepTimer()
    }

    func submitPaste(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let f = follower, f.running, !t.isEmpty else { return }
        f.write(t + "\n")
        add.pasted()
    }

    func openPasteField() {
        add.checkingCode = false
        add.needsPaste = true
        cursor.cursorActive = false
        focusPasteToken += 1
    }

    // MARK: - Open and close (§6.9)

    func panelOpened() {
        isOpen = true
        deleteTarget = nil
        if add.stage != "running" { add.stage = ""; add.provider = ""; add.reauth = false }
        renamingLineId = nil
        resetKeys()
        if enabledProviders.isEmpty && !checkRunning { runCheck() }
        nowMs = Date().timeIntervalSince1970 * 1000
        scrollToTopToken += 1
        rereadDefault()
        desktopCache = [:]
        openTimer?.invalidate()
        openTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { if self?.isOpen == true { self?.refreshLimits() } }
        }
        clockTimer?.invalidate()
        clockTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.nowMs = Date().timeIntervalSince1970 * 1000 }
        }
        updateCreepTimer()
        updatePhraseTimer()
        if add.needsPaste { focusPasteToken += 1 }
    }

    func panelClosed() {
        isOpen = false
        openTimer?.invalidate()
        clockTimer?.invalidate()
        if dragIndex >= 0 { dragIndex = -1; dragTarget = -1; dragOffset = 0; dragProviders = nil }
        hoveredLine = -1
        renamingLineId = nil
        updateCreepTimer()
        updatePhraseTimer()
    }

    private func updateCreepTimer() {
        let want = isOpen && add.creeping
        if want == (creepTimer != nil) { return }
        creepTimer?.invalidate()
        creepTimer = nil
        guard want else { return }
        creepTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.nowMs = Date().timeIntervalSince1970 * 1000
                self.add.creep(nowMs: self.nowMs)
                if !self.add.creeping { self.updateCreepTimer() }
            }
        }
    }

    // MARK: - Phrase rotation (§4.1)

    func updatePhraseTimer() {
        let want = isOpen && summaryPhrases.count > 1 && indexShown
        if want == (phraseTimer != nil) { return }
        phraseTimer?.invalidate()
        phraseTimer = nil
        phraseOpacity = 1
        guard want else { return }
        phraseTimer = Timer.scheduledTimer(withTimeInterval: 2.8, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.rotatePhrase() }
        }
    }

    private func rotatePhrase() {
        guard indexShown, summaryPhrases.count > 1 else { updatePhraseTimer(); return }
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimationEaseOut(reduce ? 0 : 0.15) { self.phraseOpacity = 0 }
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduce ? 0 : 0.15)) {
            MainActor.assumeIsolated {
                let n = max(1, self.summaryPhrases.count)
                self.phraseIndex = (self.phraseIndex + 1) % n
                self.shownPhrase = self.summaryPhrases.isEmpty ? "" : self.summaryPhrases[self.phraseIndex % n]
                withAnimationEaseOut(reduce ? 0 : 0.2) { self.phraseOpacity = 1 }
            }
        }
    }
}
