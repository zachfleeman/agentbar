import XCTest
@testable import AgentBarApp

private func rec(_ json: [String: Any]) -> UsageRecord { UsageRecord(json: json)! }
private func line(_ json: [String: Any]) -> Line { Line(record: rec(json), synced: nil, aggregateDeviceCount: 0) }
private func entry(_ label: String, _ percent: Double, title: String = "", resetsAt: String = "") -> LimitEntry {
    LimitEntry(label: label, title: title, percent: percent, resetsAt: resetsAt)
}

final class LimitsTests: XCTestCase {
    func testWindowTitles() {
        XCTAssertEqual(Limits.title("Session (5-hour)"), "Session")
        XCTAssertEqual(Limits.title("5h window"), "Session")
        XCTAssertEqual(Limits.title("30m window"), "Session")
        XCTAssertEqual(Limits.title("7-day"), "Weekly")
        XCTAssertEqual(Limits.title("Monthly included"), "Monthly")
        XCTAssertEqual(Limits.title("Spend limit"), "Spend limit")
        XCTAssertEqual(Limits.title(""), "Limit")
        XCTAssertEqual(Limits.title("Credits (beta) left"), "Creditsleft")
        let w = Limits.window(label: "Opus 5 (1M context)", percent: 0.4, resetAt: "", title: "Fable Weekly", nowMs: 0)
        XCTAssertEqual(w.title, "Fable Weekly")
    }

    func testSpan() {
        XCTAssertEqual(Limits.spanMs("5-hour"), 5 * 3_600_000)
        XCTAssertEqual(Limits.spanMs("30 min"), 30 * 60_000)
        XCTAssertEqual(Limits.spanMs("1M"), 60_000)
        XCTAssertEqual(Limits.spanMs("30-day"), 30 * 86_400_000)
        XCTAssertEqual(Limits.spanMs("plan"), 0)
    }

    func testExpiredWindowReadsZero() {
        let past = "2020-01-01T00:00:00Z"
        let w = Limits.window(label: "Session", percent: 0.95, resetAt: past, title: "", nowMs: 2e12)
        XCTAssertEqual(w.percent, 0)
        XCTAssertEqual(w.resetAt, "")
    }

    func testScopedTicks() {
        XCTAssertNil(Limits.scopedPart("Weekly"))
        XCTAssertEqual(Limits.scopedPart("Claude/GPT Weekly")?.model, "Claude/GPT")
        let ws = Limits.displayWindows([
            entry("Session", 0.2), entry("Weekly", 0.5, title: "Weekly"),
            entry("x", 0.4, title: "Fable Weekly"), entry("y", 0.95, title: "Opus Monthly"),
            entry("bad", .nan), entry("neg", -1),
        ], nowMs: 0)
        XCTAssertEqual(ws.map(\.title), ["Session", "Weekly", "Opus Monthly"])
        XCTAssertEqual(ws[1].scoped, [ScopedTick(title: "Fable", percent: 0.4, resetAt: "")])
        XCTAssertEqual(Limits.binding(ws)?.title, "Opus Monthly")
    }

    func testBindingFirstWinsTie() {
        let ws = Limits.displayWindows([entry("Session", 0.5), entry("Weekly", 0.5)], nowMs: 0)
        XCTAssertEqual(Limits.binding(ws)?.title, "Session")
    }
}

final class FormatTests: XCTestCase {
    func testTokenCount() {
        XCTAssertEqual(Fmt.tokenCount(999), "999")
        XCTAssertEqual(Fmt.tokenCount(1000), "1.0K")
        XCTAssertEqual(Fmt.tokenCount(1500), "1.5K")
        XCTAssertEqual(Fmt.tokenCount(999_999), "1000.0K")
        XCTAssertEqual(Fmt.tokenCount(2_345_678), "2.3M")
        XCTAssertEqual(Fmt.tokenCount(3e9), "3.0B")
        XCTAssertEqual(Fmt.tokenCount(nil), "0")
    }

    func testDuration() {
        XCTAssertEqual(Fmt.duration(0), "now")
        XCTAssertEqual(Fmt.duration(30_000), "1m")
        XCTAssertEqual(Fmt.duration(2 * 3_600_000), "2h 0m")
        XCTAssertEqual(Fmt.duration((19 * 60 + 40) * 60_000), "19h 40m")
        XCTAssertEqual(Fmt.duration((3 * 24 + 4) * 3_600_000 + 5), "3d 4h")
    }

    func testMoney() {
        XCTAssertEqual(Fmt.money(1234.5, "USD"), "$1234.50")
        XCTAssertEqual(Fmt.money(12, "jpy"), "JPY 12.00")
        XCTAssertEqual(Fmt.money(.nan, "EUR"), "€0.00")
        let s = Spend(amount: 9, cap: 10, currency: "USD", days: [], through: "", utc: false, estimated: false)
        XCTAssertEqual(Fmt.spendValueText(s), "$9.00 of $10.00")
        XCTAssertTrue(Fmt.spendAlarming(s))
        var e = s; e.estimated = true
        XCTAssertEqual(Fmt.spendValueText(e), "≈ $9.00")
        XCTAssertTrue(Fmt.balanceAlarming(Balance(remaining: 1, funded: 10, spent: 9, currency: "USD", estimated: false)))
        XCTAssertFalse(Fmt.balanceAlarming(Balance(remaining: 1, funded: 0, spent: 0, currency: "USD", estimated: false)))
    }

    func testSpendDayText() {
        let s = Spend(amount: 5, cap: 0, currency: "USD", days: [1, 0, 3.2], through: "2026-12-04", utc: false, estimated: false)
        let days = [DayCount(date: "2026-12-02", messageCount: 1500)]
        let first = Fmt.spendDayText(s, recentDays: days, index: 0, now: Date())
        XCTAssertTrue(first.hasSuffix(": $1.00 for 1.5K tokens"), first)
        XCTAssertTrue(Fmt.spendDayText(s, recentDays: days, index: 2, now: Date()).hasSuffix(": $3.20"))
        XCTAssertEqual(Fmt.spendDayText(s, recentDays: days, index: 3, now: Date()), "")
    }

    func testFriendlyModelName() {
        XCTAssertEqual(Fmt.friendlyModelName("claude-opus-4-8"), "Opus 4.8")
        XCTAssertEqual(Fmt.friendlyModelName("claude-sonnet-4-5-20250929"), "Sonnet 4.5")
        XCTAssertEqual(Fmt.friendlyModelName("gpt-5.6-sol"), "GPT 5.6 Sol")
        XCTAssertEqual(Fmt.friendlyModelName(""), "Unknown")
    }

    func testTextHelpers() {
        XCTAssertEqual(Fmt.planLabel("max 20x"), "Max 20x")
        XCTAssertEqual(Fmt.planLabel("Prepaid"), "Prepaid")
        XCTAssertEqual(Fmt.windowDisplayTitle("Fable Weekly"), "Fable Weekly")
        XCTAssertEqual(Fmt.scopedAllowanceText(ScopedTick(title: "Fable", percent: 0.4, resetAt: ""), "Weekly"),
                       "Fable: 40% of its weekly allowance")
        XCTAssertEqual(Fmt.scopedAllowanceText(ScopedTick(title: "Fable", percent: 0.4, resetAt: ""), "Spend limit"),
                       "Fable: 40% of its Spend limit allowance")
        XCTAssertEqual(Fmt.resetCreditsText(ResetCredits(available: 1, nextExpiresAt: ""), nowMs: 0), "1 free reset")
        XCTAssertEqual(Fmt.resetCreditsText(ResetCredits(available: 2, nextExpiresAt: "1970-01-01T01:00:00Z"), nowMs: 0),
                       "2 free resets · next expires in 1h 0m")
        XCTAssertEqual(Fmt.resetCreditsText(ResetCredits(available: 0, nextExpiresAt: ""), nowMs: 0), "")
        XCTAssertEqual(Fmt.downloadRate(2_400_000), "2 MB/s")
        XCTAssertEqual(Fmt.downloadRate(0), "")
    }
}

final class LinesTests: XCTestCase {
    let twoAccounts: [String: Any] = [
        "id": "claude", "name": "Claude", "ready": true,
        "limits": [["label": "Session", "percent": 0.95]],
        "accounts": [
            ["id": "primary", "label": "Me", "email": "me@x", "plan": "max 20x", "active": true, "primary": true,
             "limits": [["label": "Session", "percent": 0.95]]],
            ["id": "work", "label": "Work", "email": "", "plan": "pro", "active": false,
             "limits": [["label": "Session", "percent": 0.99]], "stale": true],
        ],
    ]

    func testAccountLinesAndNames() {
        let lines = Agents.accountLines([line(twoAccounts)])
        XCTAssertEqual(lines.map(\.lineId), ["claude/me@x", "claude/work"])
        XCTAssertEqual(lines.map(\.name), ["Claude Me", "Claude Work"])
        XCTAssertEqual(lines[1].tierLabel, "pro")
        XCTAssertTrue(lines[1].limitsStale)
        XCTAssertTrue(lines[1].accounts.isEmpty)
    }

    func testAlarmingSkipsInactiveAccounts() {
        var json = twoAccounts
        var accts = json["accounts"] as! [[String: Any]]
        accts[0]["limits"] = [["label": "Session", "percent": 0.5]]
        json["accounts"] = accts
        XCTAssertFalse(Agents.alarming(Agents.accountLines([line(json)]), nowMs: 0))
        XCTAssertTrue(Agents.alarming(Agents.accountLines([line(twoAccounts)]), nowMs: 0))
        let spend = line(["id": "fireworks", "spend": ["amount": 95, "cap": 100]])
        XCTAssertTrue(Agents.alarming([spend], nowMs: 0))
        // A tick never counts.
        let tick = line(["id": "x", "limits": [["label": "Weekly", "percent": 0.1], ["label": "a", "title": "Opus Weekly", "percent": 0.99]]])
        XCTAssertFalse(Agents.alarming([tick], nowMs: 0))
    }

    func testNearLimit() {
        XCTAssertTrue(Agents.nearLimit([rec(twoAccounts)]))
        var low = twoAccounts
        low["limits"] = [["label": "Session", "percent": 0.5]]
        XCTAssertFalse(Agents.nearLimit([rec(low)]))
        low["limits"] = [["label": "Session", "percent": 0.8]]
        XCTAssertTrue(Agents.nearLimit([rec(low)]))
    }

    func testOrderAndMove() {
        let lines = Agents.accountLines([line(twoAccounts), line(["id": "codex", "tierLabel": "plus", "ready": true])])
        let ordered = Agents.ordered(lines, order: ["codex", "claude"])
        XCTAssertEqual(ordered.map(\.lineId), ["codex", "claude/me@x", "claude/work"])
        let moved = Agents.move(ids: ordered.map(\.lineId), id: "claude/work", to: 0, oldOrder: ["codex", "claude", "gone"])
        XCTAssertEqual(moved, ["claude/work", "codex", "claude/me@x", "claude", "gone"])
        XCTAssertNil(Agents.move(ids: ["a"], id: "a", to: 3, oldOrder: []))
        XCTAssertNil(Agents.move(ids: ["a"], id: "b", to: 0, oldOrder: []))
    }

    func testTablesAndPredicates() {
        let deepseek = line(["id": "deepseek"])
        XCTAssertTrue(Agents.opensInAgent(deepseek))
        XCTAssertEqual(Agents.defaultId(deepseek), "opencode")
        XCTAssertEqual(Agents.signOutArgs(line(["id": "codex"])), ["codex", "primary"])
        XCTAssertEqual(Agents.signOutArgs(line(["id": "zai"])), ["zai"])
        XCTAssertEqual(Agents.signOutArgs(line(["id": "ollama"])), [])
        let split = Agents.accountLines([line(twoAccounts)])
        XCTAssertEqual(Agents.signOutArgs(split[1]), ["claude", "work"])
        XCTAssertTrue(Agents.starred(split[0], defaultAgent: "claude"))
        XCTAssertFalse(Agents.starred(split[1], defaultAgent: "claude"))
        XCTAssertTrue(Agents.needsSignIn(line(["id": "claude", "usageStatusText": "Sign-in expired"])))
        XCTAssertFalse(Agents.needsSignIn(line(["id": "copilot", "usageStatusText": "Sign-in expired"])))
        XCTAssertEqual(Agents.usageNote(line(["id": "codex", "usageStatusText": "Codex limits unavailable"])), "Codex limits unavailable")
        XCTAssertEqual(Agents.usageNote(line(["id": "codex", "usageStatusText": "x", "authHelpText": "Run `codex login` to authenticate."])),
                       "Run `codex login` to authenticate.")
        XCTAssertEqual(Agents.usageNote(line(["id": "codex"])), "")
    }

    func testHasDataAndSubscription() {
        let historyOnly = line(["id": "local", "totalPrompts": 3])
        XCTAssertTrue(Agents.hasData(historyOnly))
        XCTAssertFalse(Agents.hasSubscription(historyOnly))
        XCTAssertFalse(Agents.hasData(line(["id": "x", "tierLabel": "pro"])))
        XCTAssertTrue(Agents.hasData(line(["id": "x", "tierLabel": "pro", "ready": true])))
        XCTAssertNil(line(["id": "x", "balance": ["remaining": -1]]).balance)
        XCTAssertNil(line(["id": "x", "spend": ["amount": "nope"]]).spend)
    }

    func testSummaryPhrases() {
        let a = line(["id": "a", "todayTotalTokens": 1500, "todayPrompts": 1, "todaySessions": 2,
                      "recentDays": [["date": "2026-12-01", "messageCount": 1000], ["date": "2026-12-02", "messageCount": 4000]],
                      "modelUsage": ["claude-opus-4-8": ["inputTokens": 10], "claude-opus-4-8-20260101": ["outputTokens": 5],
                                     "gpt-5": ["inputTokens": 12]]])
        let p = Agents.summaryPhrases([a])
        XCTAssertEqual(p[0], "5.0K tokens this week")
        XCTAssertEqual(p[1], "1.5K tokens today")
        XCTAssertEqual(p[2], "Mostly Opus 4.8")
        XCTAssertTrue(p[3].hasPrefix("Busiest day: "))
        XCTAssertEqual(Array(p[4...]), ["1 prompt today", "2 sessions today"])
        XCTAssertEqual(Agents.summaryPhrases([]), [])
    }

    func testDedupeKey() {
        let a = #"{"id":"x","updatedAt": "2026-01-01T00:00:00Z","n":1}"#
        let b = #"{"id":"x","updatedAt": "2026-01-02T00:00:00Z","n":1}"#
        XCTAssertEqual(recordDedupeKey(a), recordDedupeKey(b))
    }
}

final class SyncTests: XCTestCase {
    let host = { "My Mac.local" }

    func testPaths() {
        XCTAssertEqual(Sync.expandPath("~/s", home: "/h"), "/h/s")
        XCTAssertEqual(Sync.expandPath("$HOME/s", home: "/h"), "/h/s")
        XCTAssertEqual(Sync.expandPath("rel", home: "/h"), "/h/rel")
        XCTAssertEqual(Sync.expandPath(" /abs ", home: "/h"), "/abs")
        XCTAssertEqual(Sync.safeDeviceId("", hostName: host), "My-Mac.local")
        XCTAssertEqual(Sync.safeDeviceId("..__", hostName: host), "device")
        XCTAssertEqual(Sync.safeSnapshotFileName("", "", hostName: host), "My-Mac.local.json")
        XCTAssertEqual(Sync.safeSnapshotFileName("/x/y/laptop", "", hostName: host), "laptop.json")
        XCTAssertEqual(Sync.safeSnapshotFileName(String(repeating: "a", count: 120), "", hostName: host).count, 100)
        var s = PanelSettings()
        s.syncDir = "~/sync"
        XCTAssertEqual(Sync.target(s, home: "/h", hostName: host), Sync.Target(path: "/h/sync/My-Mac.local.json", fileName: "My-Mac.local.json", deviceId: "My-Mac.local"))
    }

    func testSettings() {
        let s = PanelSettings(raw: ["refreshIntervalSec": 5, "syncEnabled": "Yes", "syncDir": " d ",
                                    "providers": ["codex": ["enabled": false], "zai": ["enabled": true]], "hidden": ["grok"]])
        XCTAssertEqual(s.refreshIntervalSec, 30)
        XCTAssertTrue(s.syncConfigured)
        XCTAssertFalse(s.enabled("codex"))
        XCTAssertFalse(s.enabled("grok"))
        XCTAssertTrue(s.enabled("zai"))
        XCTAssertFalse(PanelSettings(raw: ["syncMode": "Off", "syncEnabled": true]).syncOn)
    }

    func testAggregate() {
        let today = Fmt.ymd(Date())
        let a: [String: Any] = ["deviceId": "a", "providers": [
            "claude": ["providerName": "Claude", "todayPrompts": 2, "totalSessions": 1, "activeDates": ["2026-01-01"], "activeDays": 1,
                       "recentDays": [["date": today, "messageCount": 100], ["date": "1999-01-01", "messageCount": 5]],
                       "modelUsage": ["m": ["inputTokens": 1]]],
            "codex": ["scope": "account", "todayPrompts": 5],
        ]]
        let b: [String: Any] = ["deviceId": "b", "providers": [
            "claude": ["todayPrompts": 3, "activeDates": ["2026-01-02", "2026-01-01"], "hasPromptStats": false,
                       "recentDays": [["date": today, "messageCount": 50]], "modelUsage": ["m": ["inputTokens": 2]]],
            "codex": ["scope": "account", "todayPrompts": 7],
        ]]
        let agg = Sync.aggregate([a, b], now: Date(), hostName: host)
        XCTAssertEqual(agg.deviceCount, 2)
        let c = agg.providers["claude"]!
        XCTAssertEqual(c.todayPrompts, 5)
        XCTAssertEqual(c.activeDays, 2)
        XCTAssertEqual(c.recentDays.count, 7)
        XCTAssertEqual(c.recentDays.last, DayCount(date: today, messageCount: 150))
        XCTAssertEqual(c.modelUsage["m"]?.inputTokens, 3)
        XCTAssertEqual(c.providerName, "Claude")
        XCTAssertTrue(c.hasPromptStats)
        XCTAssertTrue(c.ready)
        XCTAssertEqual(c.deviceCount, 2)
        XCTAssertEqual(agg.providers["codex"]!.todayPrompts, 7)
    }

    func testSnapshotRoundTrip() {
        let r = rec(["id": "codex", "name": "Codex", "ready": true, "todayPrompts": 4, "scope": "account"] as [String: Any])
        let snap = Sync.localSnapshot([r], enabled: { _ in true }, deviceId: "me", now: Date())
        XCTAssertTrue(JSONSerialization.isValidJSONObject(snap))
        let agg = Sync.aggregate([snap], now: Date(), hostName: host)
        XCTAssertEqual(agg.providers["codex"]?.todayPrompts, 4)
        XCTAssertTrue(Sync.localSnapshot([r], enabled: { _ in false }, deviceId: "me", now: Date())["providers"].map { ($0 as! [String: Any]).isEmpty } ?? false)
    }
}

final class KeyTests: XCTestCase {
    func lines() -> [Line] {
        [line(["id": "claude", "tierLabel": "max", "usageStatusText": "Sign-in expired"]), line(["id": "zai", "tierLabel": "x"]),
         line(["id": "ollama", "tierLabel": "x"])]
    }

    func testRows() {
        var s = KeyGridState()
        s.instructionsShown = true
        s.addButtonShown = true
        s.lines = lines()
        s.defaultAgent = "claude"
        let rows = KeyGrid.rows(s)
        XCTAssertEqual(rows[0].map(\.kind), [.instructions, .add])
        // claude is the default: no star stop.
        XCTAssertEqual(rows[1].map(\.kind), [.providerRemove, .providerLaunch])
        XCTAssertEqual(rows[2].map(\.kind), [.providerSignin])
        XCTAssertEqual(rows[3].map(\.kind), [.providerRemove, .providerStar, .providerLaunch])
        XCTAssertEqual(rows[4].map(\.kind), [.providerRemove, .provider])
        XCTAssertEqual(rows.count, 5)
    }

    func testPickRows() {
        var s = KeyGridState()
        s.picking = true
        let rows = KeyGrid.rows(s)
        XCTAssertEqual(rows.map(\.count), [4, 4, 4])
        XCTAssertEqual(rows[2].map(\.id), ["fireworks", "opencode", "openrouter", "more-providers"])
        s.picking = false
        s.addStage = "more"
        s.addMore = "moreProviders"
        XCTAssertEqual(KeyGrid.rows(s).map { $0[0].id }, ["deepseek", "opencode-other"])
    }

    func testCursor() {
        var s = KeyGridState()
        s.addButtonShown = true
        s.instructionsShown = true
        s.lines = lines()
        let rows = KeyGrid.rows(s)
        var c = KeyCursor()
        XCTAssertNil(c.target(rows))
        c.moveKey(dx: 0, dy: 1, rows: rows)            // the first arrow only reveals
        XCTAssertEqual(c.target(rows)?.kind, .instructions)
        c.moveKey(dx: 0, dy: 1, rows: rows)            // lands on the terminal button
        XCTAssertEqual(c.target(rows), Stop(kind: .providerLaunch, index: 0))
        c.moveKey(dx: -5, dy: 0, rows: rows)           // no wrapping
        XCTAssertEqual(c.target(rows)?.kind, .providerRemove)
        c.moveKey(dx: 0, dy: 1, rows: rows)
        XCTAssertEqual(c.target(rows)?.kind, .providerSignin)
        c.moveKey(dx: 0, dy: 1, rows: rows)
        XCTAssertEqual(c.target(rows), Stop(kind: .providerLaunch, index: 1))
        c.moveKey(dx: 0, dy: 9, rows: rows)
        XCTAssertEqual(c.target(rows), Stop(kind: .provider, index: 2))
        XCTAssertEqual(c.target(rows)?.line, 2)
        XCTAssertTrue(c.pointAt(Stop(kind: .add), rows))
        XCTAssertTrue(c.has(Stop(kind: .add), rows))
        c.cursorActive = false
        c.pointerActive = true
        XCTAssertEqual(c.target(rows)?.kind, .add)     // Enter acts on what the mouse is over
        XCTAssertFalse(c.has(Stop(kind: .add), rows))
    }
}

final class DragTests: XCTestCase {
    func testTargets() {
        let pitches: [Double] = [100, 50, 100]
        XCTAssertEqual(Drag.rowsPassed(from: 0, offset: 125, rowPitch: 100, pitches: pitches), 1.75, accuracy: 1e-9)
        XCTAssertEqual(Drag.targetFor(from: 0, offset: 20, rowPitch: 100, heldTarget: 0, count: 3, pitches: pitches), 0)
        XCTAssertEqual(Drag.targetFor(from: 0, offset: 40, rowPitch: 100, heldTarget: 0, count: 3, pitches: pitches), 1)
        XCTAssertEqual(Drag.targetFor(from: 0, offset: 1000, rowPitch: 100, heldTarget: 1, count: 3, pitches: pitches), 2)
        XCTAssertEqual(Drag.targetFor(from: 2, offset: -60, rowPitch: 100, heldTarget: 2, count: 3, pitches: pitches), 1)
        XCTAssertEqual(Drag.rowShift(index: 1, from: 0, target: 2, offset: 7, rowPitch: 100), -100)
        XCTAssertEqual(Drag.rowShift(index: 0, from: 2, target: 0, offset: 7, rowPitch: 100), 100)
        XCTAssertEqual(Drag.rowShift(index: 2, from: 2, target: 0, offset: 7, rowPitch: 100), 7)
        XCTAssertEqual(Drag.dropOffset(from: 0, target: 2, rowPitch: 100, pitches: pitches), 150)
        XCTAssertEqual(Drag.dropOffset(from: 2, target: 0, rowPitch: 100, pitches: pitches), -150)
        XCTAssertEqual(Drag.dropOffset(from: 1, target: 1, rowPitch: 100, pitches: pitches), 0)
    }
}

final class AddFlowTests: XCTestCase {
    func testDownloadThenSignIn() {
        var f = AddFlow()
        f.begin(provider: "claude", isPrivate: false, isReauth: false)
        XCTAssertEqual(f.status, "Starting…")
        XCTAssertEqual(f.handle(line: "@@agentbar progress 0 0 0", nowMs: 0, printsPage: false), [])
        XCTAssertEqual(f.phase, "get")
        XCTAssertTrue(f.creeping)
        _ = f.handle(line: "@@agentbar progress 50 100 2000000 downloading", nowMs: 1000, printsPage: false)
        XCTAssertEqual(f.installFill, 0.4, accuracy: 1e-9)
        _ = f.handle(line: "@@agentbar progress 10 100 0 downloading", nowMs: 2000, printsPage: false)
        XCTAssertEqual(f.installFill, 0.4, accuracy: 1e-9)   // never runs backward
        XCTAssertEqual(f.handle(line: "@@agentbar status Sign in to Claude in the browser window that opens.", nowMs: 3000, printsPage: false), [.startHoldTimer])
        XCTAssertTrue(f.fetched)
        f.beginSignIn(f.heldStatus)
        XCTAssertEqual(f.phase, "signin")
        XCTAssertTrue(f.pasteLinkShown)
        _ = f.handle(line: "\u{1b}[1mOpen https://claude.ai/oauth?x=1 to continue\u{1b}[0m", nowMs: 0, printsPage: false)
        XCTAssertEqual(f.url, "https://claude.ai/oauth?x=1")
        XCTAssertTrue(f.reopenShown)
        XCTAssertEqual(f.handle(line: "@@agentbar done Signed in to Claude.", nowMs: 0, printsPage: false),
                       [.stopHoldTimer, .done(provider: "claude"), .finished])
        XCTAssertEqual(f.stage, "")
    }

    func testCodesAndErrors() {
        var f = AddFlow()
        f.begin(provider: "muse", isPrivate: false, isReauth: false)
        _ = f.handle(line: "@@agentbar status Sign in", nowMs: 0, printsPage: true)
        XCTAssertEqual(f.phase, "signin")
        _ = f.handle(line: "Your code: ABCD-1234", nowMs: 0, printsPage: true)
        XCTAssertEqual(f.code, "ABCD-1234")
        XCTAssertEqual(f.handle(line: "visit https://muse.example/device", nowMs: 0, printsPage: true), [.openURL("https://muse.example/device")])
        XCTAssertEqual(f.handle(line: "again https://other", nowMs: 0, printsPage: true), [])
        _ = f.handle(line: "@@agentbar key It's checked with Fireworks, then saved in OpenCode.", nowMs: 0, printsPage: false)
        XCTAssertTrue(f.needsPaste && f.keyEntry)
        f.pasted()
        XCTAssertFalse(f.checkingCode)
        _ = f.handle(line: "@@agentbar error Fireworks didn't accept that key.", nowMs: 0, printsPage: false)
        XCTAssertEqual(f.stage, "error")
        XCTAssertEqual(f.result, "Fireworks didn't accept that key.")
        var g = AddFlow()
        g.begin(provider: "agy", isPrivate: false, isReauth: false)
        g.exited()
        XCTAssertEqual(g.result, "The sign-in didn't finish.")
    }

    func testCheckAndProgress() {
        XCTAssertEqual(AddFlow.parseCheck("claude first\ncodex additional\nusage: agentbar x y z\n\n"),
                       ["claude": "first", "codex": "additional"])
        XCTAssertEqual(AddFlow.phaseProgress(5, 10), 0.45, accuracy: 1e-9)
        XCTAssertEqual(AddFlow.cliInstallProgress(stage: "installing", done: 1, total: 1, startedMs: 0, nowMs: 0), 0.98, accuracy: 1e-9)
        XCTAssertEqual(AddFlow.cliInstallProgress(stage: "", done: 0, total: 0, startedMs: 0, nowMs: 0), 0.03, accuracy: 1e-9)
    }
}

final class ArgvTests: XCTestCase {
    func testArgv() {
        typealias A = Actions.Argv
        XCTAssertEqual(A.add("claude", label: "Work"), ["account", "add", "--events", "claude", "Work"])
        XCTAssertEqual(A.add("zai", label: ""), ["account", "add", "--events", "zai"])
        XCTAssertEqual(A.reauth("claude", account: ":primary"), ["account", "add", "--events", "--reauth", ":primary", "claude"])
        XCTAssertEqual(A.remove(["codex", "primary"]), ["account", "remove", "--yes", "--agent", "codex", "primary"])
        XCTAssertEqual(A.launch(agent: "claude", account: "work"), ["launch", "--agent", "claude", "--account", "work"])
        XCTAssertEqual(A.launch(provider: "zai"), ["launch", "--provider", "zai"])
        XCTAssertEqual(A.setDefault("opencode"), ["default", "agent", "--select", "opencode"])
    }

    func testAgentBarEvents() {
        var f = AddFlow()
        f.begin(provider: "agy", isPrivate: false, isReauth: false)
        _ = f.handle(line: "@@agentbar paste Once you've signed in, paste the code the page shows here.", nowMs: 0, printsPage: false)
        XCTAssertTrue(f.needsPaste)
        _ = f.handle(line: "@@agentbar error Gemini isn't installed.", nowMs: 0, printsPage: false)
        XCTAssertEqual(f.stage, "error")
    }

    func testWindowTitleByLength() {
        XCTAssertEqual(Limits.title("720h window"), "Monthly")
        XCTAssertEqual(Limits.title("168h window"), "Weekly")
        XCTAssertEqual(Limits.title("5h window"), "Session")
        XCTAssertEqual(Limits.title("Session (5-hour)"), "Session")
        XCTAssertEqual(Limits.title("Weekly (7-day)"), "Weekly")
    }
}
