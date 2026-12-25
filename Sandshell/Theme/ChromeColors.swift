import AppKit

/// The title bar's and the Files sidebar's colours, derived from a window's
/// resolved palette so every theme (and dark mode) gets its own: the design's
/// values are the default light theme's — a sidebar a step between the title
/// bar and the panes, hairlines a shade darker than the title bar, a white pill.
extension NSColor {
    /// WCAG relative luminance.
    var relativeLuminance: Double {
        guard let c = usingColorSpace(.sRGB) else { return 0 }
        func channel(_ v: CGFloat) -> Double { v <= 0.03928 ? Double(v) / 12.92 : pow((Double(v) + 0.055) / 1.055, 2.4) }
        return 0.2126 * channel(c.redComponent) + 0.7152 * channel(c.greenComponent) + 0.0722 * channel(c.blueComponent)
    }

    /// WCAG contrast ratio with `other`.
    func contrast(with other: NSColor) -> Double {
        let (a, b) = (relativeLuminance, other.relativeLuminance)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// Text for this color as a background: the theme's, or pure white or
    /// black on a vivid mid-tone, where the theme's softer inks fall short.
    var readableInk: NSColor {
        let ink = ThemeColors.base(dark: prefersLightInk).text
        return contrast(with: ink) >= 4.5 ? ink : prefersLightInk ? .white : .black
    }

    /// Whether light text reads better on this color than dark text does.
    var prefersLightInk: Bool {
        contrast(with: ThemeColors.base(dark: true).text) >= contrast(with: ThemeColors.base(dark: false).text)
    }
}

// MARK: - The desk

/// The window's own colors, from its folder's sidebar color: the account rail,
/// the sidebar, and the desk the chat and its apps lie on as cards, whose color
/// is the sidebar's fading smoothly out (`side` at the sidebar's edge, `end` by
/// `endAt`). And the light that follows the work: the window
/// Claude is using has `glow` behind it and its title bar takes the hue.
struct DeskColors: Equatable {
    /// The window's.
    let isDark: Bool
    /// The sidebar's and the rail's: the window's, or dark in a light one (`ThemeController.sidebarStaysDark`).
    private(set) var sidebarIsDark: Bool
    private(set) var rail, side: NSColor
    private(set) var end: NSColor
    /// In full screen: it's black by the desk's far edge, however wide the desk is.
    private(set) var fadesToBlack = false
    /// Text on the rail and the sidebar.
    private(set) var ink, dim, faint: NSColor
    /// The picked row, a row that's open on the desk, the search field.
    private(set) var selected, open, field: NSColor
    /// An account's tile.
    private(set) var avatar: NSColor
    /// A card's hairline edge, and its shadow.
    let edge, shadow: NSColor
    let shadowRadius: CGFloat
    /// The window Claude is using: its title bar, the text and the small text
    /// on that, the light behind it and its edge.
    let workBar, barInk, workInk, glow, workEdge: NSColor
    let glowOpacity: Float

    static let endAt: CGFloat = 834

    /// The tabs' row and the frame around their page: the window's, so no
    /// folder's color. In full screen it's the display's own black.
    static func tabRow(dark: Bool, fullScreen: Bool = false) -> NSColor { .hex(!dark ? "DEDEE1" : fullScreen ? "000000" : "171717") }

    /// As in full screen: a dark window's desk fades all the way to black, so on
    /// an OLED display there's no telling where it ends. (A light one's as it is.)
    var inFullScreen: DeskColors {
        guard isDark else { return self }
        var desk = self
        desk.end = .hex("000000")
        desk.fadesToBlack = true
        return desk
    }

    init(sidebarHex: String, dark: Bool) {
        let (h, picked, lightness) = NSColor.hex(sidebarHex).hslComponents
        // The pick's own color (a grey stays grey), as light as text on it allows.
        let grey = picked < 0.04
        let s = grey ? picked : max(picked, 0.12)
        func c(_ saturation: CGFloat, _ l: CGFloat, _ alpha: CGFloat = 1) -> NSColor {
            .hsl(h, grey ? picked : min(saturation, 1), l, alpha)
        }
        isDark = dark
        sidebarIsDark = dark
        if dark {
            // A dark pick is used as it is; a brighter one comes down until text
            // reads on it, a muted one to a quiet background.
            let vivid = max(0, (s - 0.42) / 0.58)
            ink = .hex("EEF1F7")
            barInk = ink
            side = Self.bar(under: ink, from: min(max(lightness, 0.13), 0.24 + 0.16 * vivid), by: -0.005) { c(s, $0) }
            rail = c(s, side.hslComponents.lightness * 0.68)
            end = c(0.07, 0.12)
            dim = Self.bar(under: side, from: 0.74, by: 0.01, contrast: 4.6) { c(0.18, $0) }
            faint = Self.bar(under: side, from: 0.56, by: 0.01, contrast: 3) { c(0.12, $0) }
            selected = .white.withAlphaComponent(0.11)
            open = .white.withAlphaComponent(0.06)
            field = .black.withAlphaComponent(0.24)
            avatar = c(0.24, 0.34)
            edge = .white.withAlphaComponent(0.12)
            shadow = .black.withAlphaComponent(0.22)
            shadowRadius = 5
            workBar = Self.bar(under: ink, from: 0.29, by: -0.01) { c(0.36, $0) }
            workInk = c(0.30, 0.80)
            glow = c(0.72, 0.60)
            workEdge = c(0.45, 0.58, 0.6)
            glowOpacity = 0.36
        } else {
            let soft = min(s, 0.8)
            rail = c(soft, 0.82)
            side = c(soft + 0.14, 0.89)
            end = .hex("FAFAFB")
            ink = c(0.30, 0.15)
            barInk = ink
            dim = Self.bar(under: side, from: 0.38, by: -0.01, contrast: 4.6) { c(0.16, $0) }
            faint = c(0.12, 0.50)
            selected = .white.withAlphaComponent(0.77)
            open = .white.withAlphaComponent(0.49)
            field = .white.withAlphaComponent(0.61)
            avatar = c(0.26, 0.52)
            edge = .black.withAlphaComponent(0.12)
            shadow = NSColor.hex("1C2740").withAlphaComponent(0.10)
            shadowRadius = 5
            workBar = Self.bar(under: ink, from: 0.89, by: 0.01) { c(0.68, $0) }
            workInk = c(0.28, 0.36)
            glow = c(0.70, 0.62)
            workEdge = c(0.45, 0.58, 0.6)
            glowOpacity = 0.42
        }
    }

    /// A light window's desk with a dark window's sidebar: its color fades out
    /// to the light one, and the cards on it stay as they are.
    static func light(sidebarHex: String, darkSidebar: Bool) -> DeskColors {
        var desk = DeskColors(sidebarHex: sidebarHex, dark: false)
        guard darkSidebar else { return desk }
        let dark = DeskColors(sidebarHex: sidebarHex, dark: true)
        desk.sidebarIsDark = true
        (desk.rail, desk.side, desk.avatar) = (dark.rail, dark.side, dark.avatar)
        (desk.ink, desk.dim, desk.faint) = (dark.ink, dark.dim, dark.faint)
        (desk.selected, desk.open, desk.field) = (dark.selected, dark.open, dark.field)
        return desk
    }

    /// A color that `ink` reads on (or that reads on it, as text): some hues
    /// (yellow, green) need a step or more.
    private static func bar(under ink: NSColor, from lightness: CGFloat, by step: CGFloat, contrast: Double = 7.05,
                            _ color: (CGFloat) -> NSColor) -> NSColor {
        var l = lightness
        while color(l).contrast(with: ink) < contrast, (0.05...0.97).contains(l + step) { l += step }
        return color(l)
    }

    /// The desk's color `x` points from the sidebar's edge.
    func color(at x: CGFloat) -> NSColor {
        let t = min(max(x / Self.endAt, 0), 1)
        return t == 0 ? side : t == 1 ? end : side.mixed(with: end, t * t * (3 - 2 * t))
    }
}

extension NSColor {
    /// Hue (0–1), saturation and lightness, as CSS's `hsl()` means them.
    var hslComponents: (hue: CGFloat, saturation: CGFloat, lightness: CGFloat) {
        guard let c = usingColorSpace(.sRGB) else { return (0, 0, 0.5) }
        let (r, g, b) = (c.redComponent, c.greenComponent, c.blueComponent)
        let high = max(r, g, b), low = min(r, g, b), d = high - low, l = (high + low) / 2
        guard d > 0.0001 else { return (0, 0, l) }
        let h = high == r ? (g - b) / d + (g < b ? 6 : 0) : high == g ? (b - r) / d + 2 : (r - g) / d + 4
        return (h / 6, d / (1 - abs(2 * l - 1)), l)
    }

    static func hsl(_ h: CGFloat, _ s: CGFloat, _ l: CGFloat, _ alpha: CGFloat = 1) -> NSColor {
        let a = s * min(l, 1 - l)
        func f(_ n: CGFloat) -> CGFloat {
            let k = (n + h * 12).truncatingRemainder(dividingBy: 12)
            return l - a * max(-1, min(k - 3, 9 - k, 1))
        }
        return NSColor(srgbRed: f(0), green: f(8), blue: f(4), alpha: alpha)
    }
}
