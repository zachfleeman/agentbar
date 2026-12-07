import Foundation

/// A keyboard stop (§6.1).
enum StopKind: Hashable, Sendable {
    case instructions, add, choice, pasteCode, reopenSignIn
    case providerRemove, providerStar, providerDesktop, providerLaunch, provider, providerSignin
    // Make something cool (makeToggle, make:<kind>, starter) plugs in here; dropped for now.
    // [LOCAL PLUG-IN]: ownModel, localUpdate, localShare, localToggle, localLogs.
}

struct Stop: Hashable, Sendable {
    var kind: StopKind
    var index: Int = 0
    /// The provider id of an add choice.
    var id: String = ""

    /// The line a stop belongs to, or −1.
    var line: Int {
        switch kind {
        case .provider, .providerSignin, .providerLaunch, .providerStar, .providerRemove, .providerDesktop:
            return index
        default: return -1
        }
    }
}

/// What the stop grid is built from.
struct KeyGridState {
    var instructionsShown = false
    var addButtonShown = false
    var picking = false
    var addStage = ""
    var addMore = ""
    var pasteLinkShown = false
    var reopenShown = false
    var lines: [Line] = []
    var defaultAgent = ""
    var hasDesktop: (Line) -> Bool = { _ in false }
}

enum KeyGrid {
    static func lineStop(_ line: Line) -> StopKind { Agents.launches(line) ? .providerLaunch : .provider }

    static func rows(_ s: KeyGridState) -> [[Stop]] {
        var rows: [[Stop]] = []
        var hero: [Stop] = []
        if s.instructionsShown { hero.append(Stop(kind: .instructions)) }
        if s.addButtonShown { hero.append(Stop(kind: .add)) }
        if !hero.isEmpty { rows.append(hero) }

        if s.picking {
            for block in [Catalog.group("subscription"), Catalog.group("provider")] {
                var i = 0
                while i < block.count {
                    rows.append(block[i..<min(i + 4, block.count)].map { Stop(kind: .choice, id: $0.providerId) })
                    i += 4
                }
            }
            // [LOCAL PLUG-IN]: one row per own-model offer.
        } else if s.addStage == "more" {
            for c in Catalog.moreChoices(s.addMore) { rows.append([Stop(kind: .choice, id: c.providerId)]) }
        } else if s.addStage == "running" {
            if s.pasteLinkShown { rows.append([Stop(kind: .pasteCode)]) }
            if s.reopenShown { rows.append([Stop(kind: .reopenSignIn)]) }
        } else if s.addStage == "" {
            for (p, line) in s.lines.enumerated() {
                var row: [Stop] = []
                if Agents.removable(line) { row.append(Stop(kind: .providerRemove, index: p)) }
                if !Agents.defaultId(line).isEmpty && !Agents.starred(line, defaultAgent: s.defaultAgent) {
                    row.append(Stop(kind: .providerStar, index: p))
                }
                // Make something cool: sparkles / make stops plug in here.
                if s.hasDesktop(line) { row.append(Stop(kind: .providerDesktop, index: p)) }
                row.append(Stop(kind: lineStop(line), index: p))
                rows.append(row)
                if Agents.needsSignIn(line) { rows.append([Stop(kind: .providerSignin, index: p)]) }
            }
            // Make something cool: starter tile rows plug in here.
        }
        return rows
    }
}

/// The cursor (§6.2): one highlight shared by keyboard and pointer.
struct KeyCursor: Equatable {
    var row = 0
    var column = 0
    /// The keyboard highlight is visible.
    var cursorActive = false
    /// The mouse moved last.
    var pointerActive = false

    func target(_ rows: [[Stop]]) -> Stop? {
        guard cursorActive || pointerActive, row >= 0, row < rows.count, !rows[row].isEmpty else { return nil }
        return rows[row][min(column, rows[row].count - 1)]
    }

    /// The visible highlight.
    func has(_ stop: Stop, _ rows: [[Stop]]) -> Bool { cursorActive && target(rows) == stop }

    mutating func moveKey(dx: Int, dy: Int, rows: [[Stop]]) {
        pointerActive = false
        guard !rows.isEmpty else { return }
        if !cursorActive {
            row = min(max(row, 0), rows.count - 1)
            column = min(max(column, 0), rows[row].count - 1)
            cursorActive = true
            return
        }
        if dy != 0 {
            row = min(max(row + dy, 0), rows.count - 1)
            let r = rows[row]
            switch r.last!.kind {
            case .providerLaunch, .provider: column = r.count - 1
            default: column = min(column, r.count - 1)
            }
        } else if dx != 0 {
            row = min(max(row, 0), rows.count - 1)
            let len = rows[row].count
            column = min(max(min(column, len - 1) + dx, 0), len - 1)
        }
    }

    @discardableResult
    mutating func pointAt(_ stop: Stop, _ rows: [[Stop]]) -> Bool {
        for (r, row) in rows.enumerated() {
            if let c = row.firstIndex(of: stop) {
                self.row = r
                column = c
                cursorActive = true
                return true
            }
        }
        return false
    }

    mutating func reset() { self = KeyCursor() }
}
