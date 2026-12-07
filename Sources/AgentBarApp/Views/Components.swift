import AppKit
import SwiftUI

// MARK: - Marks (§4.3)

/// The agent marks in the resource bundle. Looked up inside the .app first
/// (Bundle.module can point at the build directory), then beside the
/// executable for `swift run`.
@MainActor
enum Marks {
    static let assetsDir: URL? = {
        let fm = FileManager.default
        var roots: [URL] = []
        if let r = Bundle.main.resourceURL { roots.append(r) }
        if let exe = Bundle.main.executableURL?.deletingLastPathComponent() { roots.append(exe) }
        for root in roots {
            let bundles = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "bundle" && $0.lastPathComponent.hasSuffix("_AgentBarApp.bundle") }
            for b in bundles {
                for sub in ["Assets", "Contents/Resources/Assets"] {
                    let dir = b.appendingPathComponent(sub)
                    if fm.fileExists(atPath: dir.path) {
                        NSLog("\(AppInfo.name): marks from \(dir.path)")
                        return dir
                    }
                }
            }
        }
        NSLog("\(AppInfo.name): no marks bundle found")
        return nil
    }()

    private static var cache: [String: NSImage?] = [:]

    /// `-light` first when the surface is light, then the plain mark.
    static func image(_ id: String, light: Bool) -> NSImage? {
        guard let dir = assetsDir else { return nil }
        for name in (light ? ["\(id)-light", id] : [id]) {
            if let hit = cache[name] { if let hit { return hit } else { continue } }
            let img = NSImage(contentsOf: dir.appendingPathComponent("\(name).svg"))
            // Many marks say width="1em": give the vector a real size so
            // it isn't rasterized at a few points and scaled up.
            if let img, img.size.width > 0, img.size.height > 0 {
                let k = 64 / max(img.size.width, img.size.height)
                img.size = NSSize(width: img.size.width * k, height: img.size.height * k)
            }
            cache[name] = img
            if let img { return img }
        }
        return nil
    }
}

struct MarkView: View {
    var id: String
    var size: CGFloat = 16
    var color: Color = Theme.foreground
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            if let img = Marks.image(id, light: scheme == .light) {
                Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: Glyph.robot).font(.system(size: size * 0.85)).foregroundStyle(color)
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Tooltips (§0.4 PanelToolTip)

/// A 400 ms tooltip in a small window of its own: `.help` tooltips don't
/// show reliably in a key panel of an app that isn't active.
@MainActor
final class Tooltip {
    static let shared = Tooltip()
    private var window: NSPanel?
    private var host: NSHostingView<TipView>?
    private var pending: DispatchWorkItem?
    private var owner: UUID?

    struct TipView: View {
        var text: String
        var capped: Bool
        var body: some View {
            Text(text)
                .font(Theme.font(Theme.bodySmall))
                .foregroundStyle(Color(nsColor: .labelColor))
                .frame(maxWidth: capped ? 320 : 420, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(.regularMaterial))
                .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius).stroke(Theme.separator, lineWidth: 1))
                .fixedSize()
        }
    }

    func hover(_ id: UUID, text: String?, inside: Bool, capped: Bool = false) {
        if !inside || text?.isEmpty != false {
            if owner == id { hide() }
            return
        }
        if owner == id, window?.isVisible == true { show(text!, capped: capped); return }
        pending?.cancel()
        owner = id
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { if self?.owner == id { self?.show(text!, capped: capped) } }
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    /// Update the text of a visible tip (the spend bars).
    func update(_ id: UUID, text: String, capped: Bool = false) {
        guard owner == id else { return }
        if text.isEmpty { hide(); owner = id; return }
        if window?.isVisible == true { show(text, capped: capped) } else { hover(id, text: text, inside: true, capped: capped) }
    }

    func hide() {
        pending?.cancel()
        pending = nil
        owner = nil
        window?.orderOut(nil)
    }

    private func show(_ text: String, capped: Bool) {
        if window == nil {
            let w = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = true
            w.ignoresMouseEvents = true
            w.level = .popUpMenu + 1
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            let h = NSHostingView(rootView: TipView(text: text, capped: capped))
            w.contentView = h
            window = w
            host = h
        }
        host?.rootView = TipView(text: text, capped: capped)
        let size = host?.fittingSize ?? .zero
        let mouse = NSEvent.mouseLocation
        var origin = NSPoint(x: mouse.x + 4, y: mouse.y - 22 - size.height)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })?.visibleFrame {
            origin.x = min(max(origin.x, screen.minX + 4), screen.maxX - size.width - 4)
            if origin.y < screen.minY { origin.y = mouse.y + 18 }
        }
        window?.setFrame(NSRect(origin: origin, size: size), display: true)
        window?.orderFront(nil)
    }
}

struct TipModifier: ViewModifier {
    var text: String?
    var capped = false
    @State private var id = UUID()
    func body(content: Content) -> some View {
        content
            .onHover { inside in Tooltip.shared.hover(id, text: text, inside: inside, capped: capped) }
            .onDisappear { Tooltip.shared.hover(id, text: nil, inside: false) }
    }
}

extension View {
    func tip(_ text: String?, capped: Bool = false) -> some View { modifier(TipModifier(text: text, capped: capped)) }

    /// The pointing-hand cursor while hovered.
    func pointingHand(_ on: Bool = true) -> some View {
        onHover { inside in
            guard on else { return }
            if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
    }
}

// MARK: - Shared components (§0.4)

struct PanelSeparator: View {
    var body: some View { Rectangle().fill(Theme.separator).frame(height: 1).frame(maxWidth: .infinity) }
}

struct SectionHeader: View {
    var text: String
    var body: some View {
        Text(text).font(Theme.font(Theme.caption, bold: true)).foregroundStyle(Theme.dimHero)
            .padding(.top, 2).frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CursorSurface: View {
    var lit: Bool
    var body: some View {
        RoundedRectangle(cornerRadius: Theme.controlRadius)
            .fill(lit ? Theme.hoverFill : .clear)
            .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius).stroke(lit ? Theme.hoverBorder : .clear, lineWidth: 1))
            .animation(Theme.easeOut(0.06), value: lit)
    }
}

/// PanelActionButton (outlined), 23 px.
struct ActionButton: View {
    var glyph: String
    var tooltip: String
    var lit = false
    var color: Color = Theme.foreground
    var enabled = true
    var size: CGFloat = 23
    var glyphSize: CGFloat = Theme.icon
    var onHover: (Bool) -> Void = { _ in }
    var action: () -> Void
    @State private var hovered = false

    var body: some View {
        let hot = enabled && (hovered || lit)
        Image(systemName: glyph)
            .font(.system(size: glyphSize * 0.9))
            .foregroundStyle(!enabled ? Theme.disabled : hot ? Theme.accent : color)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius).stroke(hot ? Theme.accent : .clear, lineWidth: 1))
            .contentShape(Rectangle())
            .onTapGesture { if enabled { action() } }
            .onHover { inside in hovered = inside; onHover(inside) }
            .tip(tooltip)
            .pointingHand(enabled)
    }
}

/// HeroButton: 34×34, filled, dim glyph; accent when hot.
struct HeroButton: View {
    var glyph: String
    var tooltip: String
    var lit = false
    var onHover: (Bool) -> Void = { _ in }
    var action: () -> Void
    @State private var hovered = false

    var body: some View {
        let hot = hovered || lit
        Image(systemName: glyph)
            .font(.system(size: Theme.heading * 0.9))
            .foregroundStyle(hot ? Theme.accent : Theme.dim)
            .frame(width: 34, height: 34)
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Theme.heroBtnFill))
            .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius).stroke(hot ? Theme.accent : .clear, lineWidth: 1))
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .onHover { inside in hovered = inside; onHover(inside) }
            .tip(tooltip)
            .pointingHand()
    }
}

/// TextLink: caption text, underlined and `hotColor` when hot.
struct TextLink: View {
    var text: String
    var idle: Color = Theme.dim
    var hotColor: Color = Theme.foreground
    var picked = false
    var tooltip: String? = nil
    var onHover: (Bool) -> Void = { _ in }
    var action: () -> Void
    @State private var hovered = false

    var body: some View {
        let hot = hovered || picked
        Text(text)
            .font(Theme.font(Theme.caption))
            .foregroundStyle(hot ? hotColor : idle)
            .underline(hot)
            .padding(4)
            .contentShape(Rectangle())
            .padding(-4)
            .onTapGesture(perform: action)
            .onHover { inside in hovered = inside; onHover(inside) }
            .tip(tooltip)
            .pointingHand()
    }
}

/// The meter (§4.2.3): a 4 px track, a fill, and 2×10 ticks.
struct Meter: View {
    var value: Double
    var alarming = false
    var ticks: [ScopedTick] = []
    var animated = true

    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let t: CGFloat = 4
            let fill = value < 0 ? 0 : w * CGFloat(min(max(value, 0), 1))
            let color = alarming ? Theme.urgent : Theme.foreground
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track).frame(width: w, height: t)
                Capsule().fill(color).frame(width: fill, height: t)
                    .animation(animated ? Theme.easeOut(0.16) : nil, value: fill)
                ForEach(Array(ticks.enumerated()), id: \.offset) { _, tick in
                    let tw: CGFloat = 2
                    let x = min(max(w * CGFloat(min(max(tick.percent, 0), 1)) - tw / 2, 0), max(0, w - tw))
                    RoundedRectangle(cornerRadius: 1).fill(color).frame(width: tw, height: t * 2.5).offset(x: x)
                }
            }
            .frame(width: w, height: g.size.height)
        }
        .frame(height: 10)
    }
}

/// TextField + FieldConfirm (§0.4).
struct ConfirmField: View {
    var placeholder: String
    @Binding var text: String
    var secure = false
    var alwaysEnabled = false
    var compact = false
    var focus: FocusState<Bool>.Binding
    var onSubmit: () -> Void

    @State private var hovered = false

    var body: some View {
        let enabled = alwaysEnabled || !text.trimmingCharacters(in: .whitespaces).isEmpty
        let buttonSize: CGFloat = compact ? 18 : 23
        HStack(spacing: 0) {
            Group {
                if secure {
                    SecureField(placeholder, text: $text)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .textFieldStyle(.plain)
            .font(Theme.font(Theme.body))
            .focused(focus)
            .onSubmit(onSubmit)
            ActionButton(glyph: Glyph.check, tooltip: "Confirm", enabled: enabled, size: buttonSize,
                         glyphSize: compact ? Theme.iconSmall : Theme.icon, action: onSubmit)
        }
        .padding(.leading, compact ? 4 : 10)
        .padding(.trailing, compact ? 2 : 4)
        .padding(.vertical, compact ? 1 : 3)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
            .fill(Theme.foreground.opacity(focus.wrappedValue || hovered ? 0.08 : 0.04)))
        .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius)
            .stroke(focus.wrappedValue ? Theme.accent.opacity(0.6) : Theme.hoverBorder.opacity(0.5), lineWidth: 1))
        .onHover { hovered = $0 }
    }
}
