import AppKit
import SwiftUI

/// The lines, with drag-to-reorder (§6.5).
struct LinesView: View {
    @Bindable var store: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            let lines = store.providers
            ForEach(Array(lines.enumerated()), id: \.element.lineId) { i, line in
                let dragging = store.dragIndex >= 0
                let shift = dragging ? Drag.rowShift(index: i, from: store.dragIndex, target: store.dragTarget,
                                                     offset: store.dragOffset,
                                                     rowPitch: store.pitches.indices.contains(store.dragIndex) ? store.pitches[store.dragIndex] : 0)
                                     : 0
                LineSection(store: store, line: line, index: i)
                    .id("line-\(line.lineId)")
                    .offset(y: shift)
                    .opacity(store.dragIndex == i ? 0.9 : 1)
                    .zIndex(store.dragIndex == i ? 1 : 0)
                    .animation(store.dragIndex == i ? nil : Theme.easeOut(0.15), value: shift)
            }
        }
        .coordinateSpace(name: "lines")
    }
}

/// One line (`ProviderSection`, §4.2).
struct LineSection: View {
    @Bindable var store: Store
    var line: Line
    var index: Int

    var body: some View {
        let windows = Limits.displayWindows(line.limits, nowMs: store.nowMs)
        let noteInRow = !windows.isEmpty && Limits.resetMs(windows[0], nowMs: store.nowMs) <= 0
        VStack(alignment: .leading, spacing: 16) {
            PanelSeparator()
            HeadRow(store: store, line: line, index: index, noteInRow: noteInRow)
            // [LOCAL PLUG-IN]: facts line, local meter, logs link, memory and share errors.
            if Agents.needsSignIn(line) {
                let stop = Stop(kind: .providerSignin, index: index)
                TextLink(text: "Sign-in required", idle: Theme.urgent, picked: store.hasKey(stop),
                         tooltip: line.account != nil ? "Sign in to this account again" : "Sign in to \(line.providerName) again",
                         onHover: { if $0 { store.hoverAt(stop) } }) { store.signInAgain(line) }
            }
            if !windows.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(windows.enumerated()), id: \.offset) { i, w in
                        LimitRow(store: store, line: line, window: w,
                                 note: i == 0 && noteInRow ? Agents.usageNote(line) : "")
                    }
                    let credits = Fmt.resetCreditsText(line.resetCredits, nowMs: store.nowMs)
                    if !credits.isEmpty {
                        Text(credits).font(Theme.font(Theme.caption)).foregroundStyle(Theme.dim)
                    }
                }
            }
            if let b = line.balance {
                BalanceRow(balance: b)
            } else if let s = line.spend {
                SpendRow(spend: s, recentDays: line.stats.recentDays)
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in store.setHoveredLine(index, inside: inside) }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { store.sectionHeights[line.lineId] = $0 }
    }
}

/// Head row (§4.2.1): mark, name, account, plan, note, actions.
struct HeadRow: View {
    @Bindable var store: Store
    var line: Line
    var index: Int
    var noteInRow: Bool
    @State private var labelHovered = false
    @State private var renameText = ""
    @FocusState private var renameFocused: Bool

    var body: some View {
        let engaged = store.engaged(index)
        let lit = store.dragIndex >= 0 ? store.dragTarget == index : store.hasKey(Stop(kind: .provider, index: index))
        let editing = store.renamingLineId == line.lineId
        let note = Agents.usageNote(line)
        HStack(alignment: .center, spacing: 0) {
            mark(lit: lit)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(line.providerName).font(Theme.font(Theme.body, bold: true)).foregroundStyle(Theme.foreground)
                    .lineLimit(1).truncationMode(.tail).layoutPriority(2)
                if editing {
                    ConfirmField(placeholder: "", text: $renameText, compact: true, focus: $renameFocused) {
                        store.finishRename(line, value: renameText)
                    }
                    .onAppear {
                        renameText = currentLabel
                        DispatchQueue.main.async { renameFocused = true }
                    }
                    .onChange(of: renameFocused) { _, f in if !f && store.renamingLineId == line.lineId { store.finishRename(line, value: nil) } }
                } else {
                    if line.account != nil {
                        Text(currentLabel).font(Theme.font(Theme.caption))
                            .foregroundStyle(lit ? Theme.accent : Theme.dim)
                            .underline(labelHovered)
                            .lineLimit(1)
                            .onHover { inside in
                                labelHovered = inside
                                if inside { NSCursor.iBeam.push() } else { NSCursor.pop() }
                            }
                            .onTapGesture { store.renamingLineId = line.lineId }
                            .tip(line.accountName.isEmpty ? nil : line.accountName)
                            .layoutPriority(1)
                    }
                    let plan = Fmt.planLabel(line.tierLabel)
                    if !plan.isEmpty {
                        Text(line.account != nil ? "· " + plan : plan).font(Theme.font(Theme.caption)).foregroundStyle(Theme.dim)
                            .lineLimit(1).truncationMode(.tail)
                            .tip(line.accountName.isEmpty ? nil : line.accountName)
                    }
                    if !noteInRow && !note.isEmpty {
                        UsageNoteMark(text: note).alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + 3 }
                    }
                }
            }
            .padding(.leading, 10)
            Spacer(minLength: 8)
            actions(engaged: engaged)
        }
        .frame(minHeight: 23)
    }

    private var currentLabel: String {
        store.renamedTo[line.lineId] ?? (line.account.map { $0.label.isEmpty ? $0.id : $0.label } ?? "")
    }

    private func mark(lit: Bool) -> some View {
        MarkView(id: line.providerId, size: 16)
            .background(CursorSurface(lit: lit).frame(width: 26, height: 26))
            .padding(4)
            .contentShape(Rectangle())
            .padding(-4)
            .onHover { inside in
                if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .named("lines"))
                    .onChanged { v in
                        if store.dragIndex < 0 { store.beginDrag(index, y: v.startLocation.y); NSCursor.closedHand.push() }
                        store.moveDrag(y: v.location.y)
                    }
                    .onEnded { _ in NSCursor.pop(); store.endDrag() }
            )
    }

    @ViewBuilder
    private func actions(engaged: Bool) -> some View {
        let launches = Agents.launches(line)
        let desktop = store.desktop(line)
        let on = Agents.starred(line, defaultAgent: store.defaultAgent)
        HStack(spacing: 6) {
            if engaged && Agents.removable(line) {
                button(Glyph.delete, "Delete", .providerRemove) { store.deleteTarget = line; store.dialogSelection = 1 }
            }
            if !Agents.defaultId(line).isEmpty && !(on && engaged) {
                let visible = on || engaged
                ActionButton(glyph: on ? Glyph.starFilled : Glyph.star,
                             tooltip: on ? "Your default agent" : "Make \(line.name) your default agent",
                             lit: store.hasKey(Stop(kind: .providerStar, index: index)),
                             color: on ? Theme.accent : Theme.foreground, enabled: visible,
                             onHover: { if $0 { store.hoverAt(Stop(kind: .providerStar, index: index)) } }) {
                    store.makeDefault(line)
                }
                .opacity(visible ? 1 : 0)
                .allowsHitTesting(visible && !on)
            }
            // Make something cool: the sparkles button and make icons plug in here.
            if let desktop, engaged {
                button(Glyph.desktop, "Open \(desktop.name)", .providerDesktop) { store.launchDesktop(line) }
            }
            if launches {
                button(Glyph.terminal, "Start \(line.name)", .providerLaunch) { store.runLine(line) }
            }
        }
    }

    private func button(_ glyph: String, _ tip: String, _ kind: StopKind, action: @escaping () -> Void) -> some View {
        let stop = Stop(kind: kind, index: index)
        return ActionButton(glyph: glyph, tooltip: tip, lit: store.hasKey(stop),
                            onHover: { if $0 { store.hoverAt(stop) } }, action: action)
    }
}

/// The info mark (§4.2.6).
struct UsageNoteMark: View {
    var text: String
    var body: some View {
        Image(systemName: Glyph.info).font(.system(size: Theme.caption)).foregroundStyle(Theme.dim)
            .tip(text, capped: true)
    }
}

/// CompactLimit (§4.2.3).
struct LimitRow: View {
    @Bindable var store: Store
    var line: Line
    var window: LimitWindowRow
    var note: String

    var body: some View {
        let resetMs = Limits.resetMs(window, nowMs: store.nowMs)
        let alarming = window.percent >= 0.9
        HStack(alignment: .center, spacing: 0) {
            Text(Fmt.windowDisplayTitle(window.title)).font(Theme.font(Theme.bodySmall)).foregroundStyle(Theme.foreground)
                .lineLimit(1).truncationMode(.tail)
                .frame(width: Theme.contentWidth * 0.34, alignment: .leading)
            Meter(value: window.percent, alarming: alarming, ticks: window.scoped).padding(.trailing, 20)
            Group {
                if resetMs > 0 {
                    Text(Fmt.duration(resetMs)).font(Theme.font(Theme.bodySmall).monospacedDigit()).foregroundStyle(Theme.dim)
                } else if !note.isEmpty {
                    UsageNoteMark(text: note)
                }
            }
            .frame(width: Theme.timeColumn, alignment: .trailing)
        }
        .contentShape(Rectangle())
        .tip(tooltip(resetMs))
    }

    private func tooltip(_ resetMs: Double) -> String {
        let title = Fmt.windowDisplayTitle(window.title)
        let pct = Fmt.number((window.percent * 100).rounded())
        var lines = [resetMs > 0 ? "\(title): \(pct)% used · resets in \(Fmt.duration(resetMs))" : "\(title): \(pct)% used"]
        if line.limitsStale {
            let f = line.limitsFetchedAt
            if f > 0 && store.nowMs - f > 60_000 { lines.append("Last updated \(Fmt.duration(store.nowMs - f)) ago") }
            else if f > 0 { lines.append("Last updated less than a minute ago") }
            else { lines.append("Last updated time unavailable") }
        }
        for s in window.scoped { lines.append(Fmt.scopedAllowanceText(s, window.title)) }
        return lines.joined(separator: "\n")
    }
}

/// Prepaid balance (§4.2.4).
struct BalanceRow: View {
    var balance: Balance
    var body: some View {
        let alarming = Fmt.balanceAlarming(balance)
        let value = Fmt.money(balance.remaining, balance.currency)
        HStack(spacing: 0) {
            Text("Balance").font(Theme.font(Theme.bodySmall)).foregroundStyle(Theme.foreground)
                .frame(width: Theme.contentWidth * 0.34, alignment: .leading)
            if balance.funded > 0 {
                Meter(value: 1 - balance.remaining / balance.funded, alarming: alarming).padding(.trailing, 20)
            } else {
                Spacer(minLength: 0)
            }
            Text(value).font(Theme.font(Theme.bodySmall).monospacedDigit()).foregroundStyle(alarming ? Theme.urgent : Theme.dim)
                .lineLimit(1)
                .frame(minWidth: Theme.timeColumn, alignment: .trailing)
                .fixedSize()
        }
    }
}

/// Pay as you go (§4.2.5): a cap meter, or 30 day bars.
struct SpendRow: View {
    var spend: Spend
    var recentDays: [DayCount]
    @State private var hoveredDay = -1
    @State private var tipId = UUID()

    var body: some View {
        let alarming = Fmt.spendAlarming(spend)
        HStack(alignment: .lastTextBaseline, spacing: 0) {
            Text(spend.cap > 0 ? "This month" : "Last 30 days").font(Theme.font(Theme.bodySmall)).foregroundStyle(Theme.foreground)
                .lineLimit(1).truncationMode(.tail)
                .frame(width: Theme.contentWidth * 0.34, alignment: .leading)
            if spend.cap > 0 {
                Meter(value: spend.amount / spend.cap, alarming: alarming).padding(.trailing, 20)
                    .alignmentGuide(.lastTextBaseline) { d in d[VerticalAlignment.center] + 4 }
            } else if !spend.days.isEmpty {
                bars.padding(.trailing, 20)
            } else {
                Spacer(minLength: 0)
            }
            Text(Fmt.spendValueText(spend)).font(Theme.font(Theme.bodySmall).monospacedDigit())
                .foregroundStyle(alarming ? Theme.urgent : Theme.dim)
                .lineLimit(1)
                .frame(minWidth: Theme.timeColumn, alignment: .trailing)
                .fixedSize()
        }
    }

    private var bars: some View {
        let days = spend.days
        let n = days.count
        let h = Theme.bodySmallAscent
        let busiest = max(days.max() ?? 0, 0)
        return GeometryReader { g in
            let w = g.size.width
            let gap: CGFloat = 2
            let bw = max(0, (w - gap * CGFloat(n - 1)) / CGFloat(n))
            HStack(alignment: .bottom, spacing: gap) {
                ForEach(0..<n, id: \.self) { i in
                    let v = days[i]
                    let bh = (v > 0 && busiest > 0) ? max(2, h * CGFloat(v / busiest)) : 2
                    RoundedRectangle(cornerRadius: min(bw, bh) / 2)
                        .fill(i == hoveredDay ? Theme.accent : v > 0 ? Theme.foreground : Theme.track)
                        .frame(width: bw, height: bh)
                }
            }
            .frame(width: w, height: h, alignment: .bottomLeading)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let p):
                    let i = min(max(Int((p.x / max(w, 1) * CGFloat(n)).rounded(.down)), 0), n - 1)
                    if i != hoveredDay {
                        hoveredDay = i
                        let text = Fmt.spendDayText(spend, recentDays: recentDays, index: i, now: Date())
                        Tooltip.shared.update(tipId, text: text)
                        Tooltip.shared.hover(tipId, text: text, inside: true)
                    }
                case .ended:
                    hoveredDay = -1
                    Tooltip.shared.hover(tipId, text: nil, inside: false)
                }
            }
        }
        .frame(height: h)
        .alignmentGuide(.lastTextBaseline) { d in d[.bottom] }
    }
}
