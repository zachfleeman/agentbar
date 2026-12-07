import AppKit
import SwiftUI

/// Sizes and color roles (spec §0.1, §0.2) mapped to macOS: semantic
/// NSColors and the accent color, with upstream's alpha ratios.
enum Theme {
    /// §9.3 #20: the panel and cards use 10; small controls 6 (a 10 radius
    /// on a 23 px button reads as a circle).
    static let radius: CGFloat = 10
    static let controlRadius: CGFloat = 6
    static let contentWidth: CGFloat = 380
    static let padding: CGFloat = 14
    static let maxContentHeight: CGFloat = 860

    static let caption: CGFloat = 10, bodySmall: CGFloat = 11, body: CGFloat = 12, title: CGFloat = 14,
               heading: CGFloat = 16, display: CGFloat = 24, icon: CGFloat = 14, iconSmall: CGFloat = 11

    static let foreground = Color(nsColor: .labelColor)
    static let dim = Color(nsColor: .secondaryLabelColor)
    static let dimHero = Color(nsColor: .secondaryLabelColor)
    static let accent = Color(nsColor: .controlAccentColor)
    static let urgent = Color(nsColor: .systemRed)
    static let track = Color(nsColor: .labelColor).opacity(0.18)
    static let separator = Color(nsColor: .labelColor).opacity(0.12)
    static let hoverFill = Color(nsColor: .labelColor).opacity(0.08)
    static let hoverBorder = Color(nsColor: .labelColor).opacity(0.25)
    static let tileIdle = Color(nsColor: .labelColor).opacity(0.05)
    static let tileHot = Color(nsColor: .controlAccentColor).opacity(0.14)
    static let heroBtnFill = Color(nsColor: .secondaryLabelColor).opacity(0.12)
    static let disabled = Color(nsColor: .tertiaryLabelColor)

    static func font(_ size: CGFloat, bold: Bool = false) -> Font {
        .system(size: size, weight: bold ? .bold : .regular)
    }

    /// The fixed time column: the advance of "00h 00m" in bodySmall, so
    /// every meter ends at the same x.
    static let timeColumn: CGFloat = {
        let font = NSFont.monospacedDigitSystemFont(ofSize: bodySmall, weight: .regular)
        return ceil(("00h 00m" as NSString).size(withAttributes: [.font: font]).width)
    }()

    static func textWidth(_ s: String, _ size: CGFloat) -> CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
        return ceil((s as NSString).size(withAttributes: [.font: font]).width)
    }

    /// The title's ascent: spend bars rise as tall as the letters.
    static let bodySmallAscent: CGFloat = ceil(NSFont.systemFont(ofSize: bodySmall).ascender)

    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// `Style.easeOut`, cubic-bezier(0.23, 1, 0.32, 1).
    static func easeOut(_ seconds: Double) -> Animation? {
        reduceMotion || seconds <= 0 ? nil : .timingCurve(0.23, 1.0, 0.32, 1.0, duration: seconds)
    }
}

@MainActor
func withAnimationEaseOut(_ seconds: Double, _ body: () -> Void) {
    if let a = Theme.easeOut(seconds) { withAnimation(a, body) } else { body() }
}

/// Glyphs (§0.3) as SF Symbols.
enum Glyph {
    static let robot = "cpu"
    static let instructions = "doc.text"
    static let add = "plus"
    static let back = "xmark"
    static let more = "ellipsis"
    static let terminal = "apple.terminal"
    static let desktop = "desktopcomputer"
    static let starFilled = "star.fill"
    static let star = "star"
    static let delete = "xmark.circle"
    static let info = "info.circle"
    static let check = "checkmark"
}

extension AppInfo {
    /// The hero title on the index (upstream "Agents").
    static let heroTitle = "Agents"
}
