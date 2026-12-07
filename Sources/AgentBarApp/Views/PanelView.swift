import SwiftUI

/// The panel's content (§4.0): hero, add view or lines, footer.
struct PanelView: View {
    @Bindable var store: Store
    var onHeight: (CGFloat) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                PanelContent(store: store)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
            }
            .scrollIndicators(.automatic)
            .onChange(of: store.scrollToTopToken) { proxy.scrollTo("top", anchor: .top) }
            .onChange(of: store.cursor) { _, c in
                // Reveal: a stop that gains the visible cursor scrolls into view.
                guard c.cursorActive, let t = store.keyTarget else { return }
                if t.line >= 0, t.line < store.providers.count {
                    withAnimation(Theme.easeOut(0.15)) { proxy.scrollTo("line-\(store.providers[t.line].lineId)") }
                } else if t.kind == .choice {
                    withAnimation(Theme.easeOut(0.15)) { proxy.scrollTo("choice-\(t.id)") }
                }
            }
        }
        .overlay { if let target = store.deleteTarget { ConfirmDialog(store: store, target: target) } }
        .onContinuousHover { phase in
            if case .active = phase { store.pointerMoved() }
        }
    }
}

/// The main column, padded: hero, add view or lines, footer.
struct PanelContent: View {
    @Bindable var store: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HeroView(store: store).id("top")
            if !store.indexShown { AddView(store: store) }
            if store.indexShown { LinesView(store: store) }
            // Make something cool: the starter block (§4.5) plugs in here.
            if !store.footerText.isEmpty {
                Text(store.footerText).font(Theme.font(Theme.caption)).foregroundStyle(Theme.dim)
                    .lineLimit(1).truncationMode(.tail).padding(.top, 2)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .frame(width: Theme.contentWidth, alignment: .leading)
        .padding(Theme.padding)
    }
}

// MARK: - Hero (§4.1)

struct HeroView: View {
    @Bindable var store: Store

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            Group {
                if store.setupShown, let e = store.addEntry {
                    MarkView(id: e.iconId ?? e.providerId, size: 28.8)
                } else {
                    Image(systemName: Glyph.robot).font(.system(size: Theme.display * 0.85)).foregroundStyle(Theme.foreground)
                }
            }
            .frame(width: 28, height: 34)
            .padding(.trailing, 14)
            VStack(alignment: .leading, spacing: 2) {
                Text(store.heroTitle).font(Theme.font(Theme.title, bold: true)).foregroundStyle(Theme.foreground)
                    .lineLimit(1).truncationMode(.tail)
                let phrase = store.heroPhrase.uppercased()
                if !phrase.isEmpty {
                    Text(phrase).font(Theme.font(Theme.caption, bold: true)).tracking(1.2).foregroundStyle(Theme.dimHero)
                        .lineLimit(1).truncationMode(.tail)
                        .opacity(store.indexShown ? store.phraseOpacity : 1)
                }
            }
            Spacer(minLength: 12)
            if store.addButtonShown {
                HStack(spacing: 6) {
                    if store.instructionsShown {
                        HeroButton(glyph: Glyph.instructions, tooltip: "Edit AGENTS.md, the instructions every agent follows",
                                   lit: store.hasKey(Stop(kind: .instructions)),
                                   onHover: { if $0 { store.hoverAt(Stop(kind: .instructions)) } }) { store.editInstructions() }
                    }
                    let adding = !store.add.stage.isEmpty
                    HeroButton(glyph: adding ? Glyph.back : Glyph.add, tooltip: adding ? "Back to the limits" : "Add an agent",
                               lit: store.hasKey(Stop(kind: .add)),
                               onHover: { if $0 { store.hoverAt(Stop(kind: .add)) } }) {
                        adding ? store.cancelAdd() : store.addAccount()
                    }
                }
            }
        }
    }
}

// MARK: - Confirm dialog (§6.7)

struct ConfirmDialog: View {
    @Bindable var store: Store
    var target: Line

    var body: some View {
        let message = Agents.forgets(target) ? "Remove \(target.name)?"
            : "Hide \(target.providerName) from the panel? Credentials and sign-in will be kept."
        ZStack {
            Color(nsColor: .windowBackgroundColor).opacity(0.7)
                .contentShape(Rectangle())
                .onTapGesture { store.deleteTarget = nil }
            VStack(alignment: .trailing, spacing: 18) {
                Text(message).font(Theme.font(Theme.title)).foregroundStyle(Theme.foreground)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 10) {
                    dialogButton("Cancel", index: 0, destructive: false) { store.deleteTarget = nil }
                    dialogButton("Confirm", index: 1, destructive: true) { store.confirmDelete() }
                }
            }
            .padding(18)
            .frame(width: min(Theme.contentWidth + 2 * Theme.padding - 32, 370))
            .background(RoundedRectangle(cornerRadius: Theme.radius).fill(.regularMaterial))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.accent, lineWidth: 1))
        }
    }

    private func dialogButton(_ title: String, index: Int, destructive: Bool, action: @escaping () -> Void) -> some View {
        let selected = store.dialogSelection == index
        let fill: Color = selected ? (destructive ? Theme.urgent.opacity(0.22) : Theme.foreground.opacity(0.08)) : .clear
        let border: Color = destructive ? (selected ? Theme.urgent : Theme.urgent.opacity(0.56))
            : (selected ? Theme.accent : Theme.foreground.opacity(0.38))
        let text: Color = selected ? (destructive ? Theme.urgent : Theme.accent) : Theme.foreground
        return Text(title).font(Theme.font(Theme.caption)).foregroundStyle(text)
            .frame(width: 88, height: 34)
            .background(Rectangle().fill(fill))
            .overlay(Rectangle().stroke(border, lineWidth: 1))
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .onHover { if $0 { store.dialogSelection = index } }
            .pointingHand()
    }
}
