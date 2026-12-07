import SwiftUI

/// The add / sign-in screens (§4.6).
struct AddView: View {
    @Bindable var store: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelSeparator()
            if store.picking {
                PickView(store: store)
            } else if store.add.stage == "more" {
                MoreList(store: store)
            } else if store.add.stage == "name" {
                NameStage(store: store)
            } else if store.add.stage == "running" {
                RunningStage(store: store)
            } else if store.add.stage == "error" {
                Text(store.add.result).font(Theme.font(Theme.bodySmall)).foregroundStyle(Theme.urgent)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Pick (§4.6.2): the subscription and pay-as-you-go blocks.
struct PickView: View {
    @Bindable var store: Store

    var body: some View {
        let blocks = [("USE A SUBSCRIPTION", Catalog.group("subscription")), ("USE PAY AS YOU GO", Catalog.group("provider"))]
            .filter { !$0.1.isEmpty }
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { b, block in
                VStack(alignment: .leading, spacing: 10) {
                    if b > 0 { PanelSeparator() }
                    SectionHeader(text: block.0)
                    let rows = stride(from: 0, to: block.1.count, by: 4).map { Array(block.1[$0..<min($0 + 4, block.1.count)]) }
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: 10) {
                            ForEach(row, id: \.providerId) { e in AddChoiceTile(store: store, entry: e) }
                            ForEach(0..<(4 - row.count), id: \.self) { _ in Color.clear.frame(width: cell, height: 1) }
                        }
                    }
                }
            }
            // [LOCAL PLUG-IN]: "USE A NETWORK MODEL" and "USE A LOCAL MODEL" rows.
        }
    }

    private var cell: CGFloat { (Theme.contentWidth - 30) / 4 }
}

struct AddChoiceTile: View {
    @Bindable var store: Store
    var entry: AddEntry

    var body: some View {
        let stop = Stop(kind: .choice, id: entry.providerId)
        let lit = store.hasKey(stop)
        let available = store.choiceAvailable(entry)
        let size: CGFloat = 24 * 1.6
        VStack(spacing: 10) {
            Group {
                if entry.more != nil {
                    Image(systemName: Glyph.more).font(.system(size: size * 0.6)).foregroundStyle(lit ? Theme.accent : Theme.foreground)
                        .frame(width: size, height: size)
                } else {
                    MarkView(id: entry.iconId ?? entry.providerId, size: size)
                }
            }
            .scaleEffect(lit ? 1.08 : 1)
            .animation(Theme.reduceMotion ? nil : .easeOut(duration: 0.12), value: lit)
            Text(entry.providerName).font(Theme.font(Theme.body, bold: true)).foregroundStyle(lit ? Theme.accent : Theme.foreground)
                .lineLimit(1)
        }
        .frame(width: (Theme.contentWidth - 30) / 4)
        .padding(.vertical, 8)
        .background(CursorSurface(lit: lit))
        .contentShape(Rectangle())
        .onHover { if $0 { store.pointAt(stop) } }
        .onTapGesture { store.chooseAddProvider(entry.providerId) }
        .pointingHand(available)
        .id("choice-\(entry.providerId)")
    }
}

/// The More list (§4.6.3).
struct MoreList: View {
    @Bindable var store: Store
    @State private var hovered = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionHeader(text: store.add.more == "moreSubscriptions" ? "USE A SUBSCRIPTION" : "USE PAY AS YOU GO")
            ForEach(Catalog.moreChoices(store.add.more), id: \.providerId) { e in
                let stop = Stop(kind: .choice, id: e.providerId)
                let lit = store.hasKey(stop) || hovered == e.providerId
                HStack(spacing: 10) {
                    if !e.opencode { MarkView(id: e.iconId ?? e.providerId, size: 16) } else { Color.clear.frame(width: 16, height: 16) }
                    Text(e.providerName).font(Theme.font(Theme.body, bold: !e.opencode))
                        .foregroundStyle(store.hasKey(stop) ? Theme.accent : Theme.foreground)
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 8)
                .frame(height: 36)
                .background(CursorSurface(lit: lit))
                .contentShape(Rectangle())
                .onHover { inside in
                    hovered = inside ? e.providerId : (hovered == e.providerId ? "" : hovered)
                    if inside { store.pointAt(stop) }
                }
                .onTapGesture { store.chooseAddProvider(e.providerId) }
                .pointingHand()
                .id("choice-\(e.providerId)")
            }
        }
    }
}

/// Name a further account (§4.6.4).
struct NameStage: View {
    @Bindable var store: Store
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Name this account. It signs in through a private window, so your browser's current account isn't picked up.")
                .font(Theme.font(Theme.caption)).foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
            ConfirmField(placeholder: "Work", text: $text, alwaysEnabled: true, focus: $focused) {
                store.startAdd(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        .onAppear {
            text = ""
            DispatchQueue.main.async { focused = true }
        }
    }
}

/// The event-stream follower's view (§4.6.5).
struct RunningStage: View {
    @Bindable var store: Store
    @State private var paste = ""
    @FocusState private var pasteFocused: Bool

    var body: some View {
        let a = store.add
        VStack(alignment: .leading, spacing: 12) {
            switch a.phase {
            case "get":
                HStack(spacing: 0) {
                    Text(Fmt.cliInstallTitle(a.installStage)).font(Theme.font(Theme.bodySmall)).foregroundStyle(Theme.foreground)
                        .frame(width: Theme.contentWidth * 0.34, alignment: .leading)
                    let rate = a.fetched ? "" : Fmt.downloadRate(a.rateBytes)
                    Meter(value: a.fetched ? 1 : a.installFill).padding(.trailing, rate.isEmpty ? 0 : 20)
                    if !rate.isEmpty {
                        Text(rate).font(Theme.font(Theme.bodySmall).monospacedDigit()).foregroundStyle(Theme.dim)
                    }
                }
            case "signin":
                signin(a)
            default:
                Text(a.status).font(Theme.font(Theme.bodySmall)).foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: store.focusPasteToken) { DispatchQueue.main.async { pasteFocused = true } }
        .onChange(of: a.needsPaste) { _, n in if !n { paste = "" } }
    }

    @ViewBuilder
    private func signin(_ a: AddFlow) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            let headline = a.keyEntry ? (a.needsPaste ? "Paste your API key" : "Checking the key…")
                : (a.checkingCode ? "Checking the code…" : "Log in through your browser")
            Text(headline).font(Theme.font(Theme.body, bold: true)).foregroundStyle(Theme.foreground)
                .fixedSize(horizontal: false, vertical: true)
            if a.isPrivate && !a.checkingCode {
                Text(a.status).font(Theme.font(Theme.bodySmall)).foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !a.code.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Confirm this code in your browser").font(Theme.font(Theme.caption)).foregroundStyle(Theme.dim)
                    Text(a.code).font(Theme.font(Theme.display, bold: true).monospaced()).tracking(2).foregroundStyle(Theme.accent)
                        .textSelection(.enabled)
                }
            }
            if a.needsPaste {
                VStack(alignment: .leading, spacing: 6) {
                    Text(a.pasteHint.isEmpty ? "If the page shows a code instead of finishing, paste it here." : a.pasteHint)
                        .font(Theme.font(Theme.caption)).foregroundStyle(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                    ConfirmField(placeholder: a.keyEntry ? "API key" : "Code", text: $paste, secure: true, focus: $pasteFocused) {
                        store.submitPaste(paste)
                        paste = ""
                    }
                    .onAppear { DispatchQueue.main.async { pasteFocused = true } }
                }
            }
            if a.pasteLinkShown {
                let stop = Stop(kind: .pasteCode)
                TextLink(text: "Page showing a code instead?", picked: store.hasKey(stop),
                         onHover: { if $0 { store.hoverAt(stop) } }) { store.openPasteField() }
            }
            if a.reopenShown {
                let stop = Stop(kind: .reopenSignIn)
                TextLink(text: "Open the sign-in page again", picked: store.hasKey(stop),
                         onHover: { if $0 { store.hoverAt(stop) } }) { Actions.openURL(a.url, isPrivate: a.isPrivate) }
            }
        }
    }
}
