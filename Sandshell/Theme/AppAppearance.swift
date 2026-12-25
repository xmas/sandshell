import AppKit
import Combine

/// Light or dark for Sandshell's own windows (Settings, Open, the Welcome…),
/// and for the folders that haven't picked their own (`ThemePreferences.appearance`,
/// which each folder's `ThemeController` resolves).
///
/// It sets the process-wide `NSApp.appearance` in exactly one place, observes the
/// system appearance once, and publishes `isDark` — the app's, resolved — and
/// `systemIsDark` — the Mac's — to read synchronously or observe.
@MainActor
final class AppAppearance: ObservableObject {
    static let shared = AppAppearance()

    private static let key = "appAppearanceMode"
    private static let sidebarKey = "SidebarStaysDark"

    /// The global Light/Dark/System setting. Setting it re-applies app-wide.
    @Published var mode: AppearanceMode {
        didSet {
            guard mode != oldValue else { return }
            UserDefaults.standard.set(mode.rawValue, forKey: Self.key)
            apply()
        }
    }

    /// Dark sidebars in light mode too, where a folder hasn't picked: what it
    /// was for all of them before each had its own (0.2.75).
    let sidebarStaysDark = UserDefaults.standard.bool(forKey: AppAppearance.sidebarKey)

    /// Whether the app is rendering dark right now — the resolved truth everything
    /// derives from. Read it directly, or observe `$isDark` to react to changes.
    @Published private(set) var isDark = false
    /// Whether the Mac is dark, whatever the app's own setting: a folder can follow it by itself.
    @Published private(set) var systemIsDark = false

    private var systemObserver: NSKeyValueObservation?
    private var themeObserver: AnyCancellable?

    private init() {
        if let raw = UserDefaults.standard.string(forKey: Self.key),
           let m = AppearanceMode(rawValue: raw) {
            mode = m
        } else {
            // First run: inherit the legacy per-root default's mode if the user had
            // one, otherwise follow the system.
            mode = ThemeDefaults.legacyMode ?? .system
        }
        // `apply()` touches NSApp; defer to `start()` once the app is up.
    }

    /// Call once at launch (after `NSApp` exists). Applies the chosen appearance
    /// app-wide and begins following the system for `.system` mode.
    func start() {
        apply()
        systemObserver = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in self?.refreshIsDark() }
        }
        // While the app is set to light or dark, its own appearance doesn't say what the Mac's is.
        themeObserver = DistributedNotificationCenter.default()
            .publisher(for: Notification.Name("AppleInterfaceThemeChangedNotification"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refreshIsDark() } }
    }

    /// Set the process-wide appearance — the one place that touches `NSApp.appearance`.
    private func apply() {
        switch mode {
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        case .system: NSApp.appearance = nil
        }
        refreshIsDark()
    }

    /// Re-derive `isDark`. Cheap and idempotent; the KVO calls it on system flips.
    private func refreshIsDark() {
        let system = mode == .system ? NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            : UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
        set(system: system)
    }

    private func set(system: Bool) {
        if system != systemIsDark { systemIsDark = system }
        let dark = mode.isDark(system: system)
        if dark != isDark { isDark = dark }
    }

    /// Authoritative nudge from a view whose `effectiveAppearance` just settled —
    /// sidesteps the launch-time race where an early read returns the wrong scheme.
    /// (Only from a window that has the app's: a folder's own says nothing of the Mac.)
    func systemAppearanceSettled(_ appearance: NSAppearance) {
        guard mode == .system else { return }
        set(system: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
    }
}
