import Foundation
import Perception
#if os(iOS)
    import GhosttyTheme
#endif

@Perceptible
final class AppSettings {
    nonisolated static let terminalAppearanceDidChange = Notification.Name("AppSettings.terminalAppearanceDidChange")
    nonisolated static let defaultLightTheme = "Alabaster"
    nonisolated static let defaultDarkTheme = "Afterglow"

    private enum Key {
        static let lightTheme = "lightTheme"
        static let darkTheme = "darkTheme"
        static let lightConfig = "lightConfig"
        static let darkConfig = "darkConfig"
        static let fontFamily = "fontFamily"
        static let fontSize = "fontSize"
        #if !DEBUG && !SIDELOAD
            static let caffeinateDisabled = "caffeinateDisabled"
        #endif
        static let shortcuts = "shortcuts"
    }

    private(set) var lightTheme: String
    private(set) var darkTheme: String
    private(set) var lightConfig: String
    private(set) var darkConfig: String
    private(set) var fontFamily: String
    private(set) var fontSize: Double

    func setLightTheme(_ theme: String) throws {
        guard theme.isEmpty || Self.isAvailable(theme: theme) else {
            throw OperationError(.notFound, "unknown Ghostty theme: \(theme)")
        }
        try saveTerminalAppearance(theme, for: Key.lightTheme, at: \.lightTheme)
    }

    func setDarkTheme(_ theme: String) throws {
        guard theme.isEmpty || Self.isAvailable(theme: theme) else {
            throw OperationError(.notFound, "unknown Ghostty theme: \(theme)")
        }
        try saveTerminalAppearance(theme, for: Key.darkTheme, at: \.darkTheme)
    }

    func setLightConfig(_ config: String) throws {
        try saveTerminalAppearance(config, for: Key.lightConfig, at: \.lightConfig)
    }

    func setDarkConfig(_ config: String) throws {
        try saveTerminalAppearance(config, for: Key.darkConfig, at: \.darkConfig)
    }

    func setFontFamily(_ family: String) throws {
        try saveTerminalAppearance(family, for: Key.fontFamily, at: \.fontFamily)
    }

    func setFontSize(_ size: Double) throws {
        guard (8 ... 32).contains(size) else {
            throw OperationError(.invalidArgument, "font size must be from 8 to 32")
        }
        try saveTerminalAppearance(size, for: Key.fontSize, at: \.fontSize)
    }

    #if DEBUG || SIDELOAD
        let isCaffeinateEnabled = true
    #else
        private(set) var isCaffeinateEnabled: Bool

        func setCaffeinateEnabled(_ enabled: Bool) throws {
            try store.update(!enabled, for: Key.caffeinateDisabled)
            isCaffeinateEnabled = enabled
        }
    #endif

    private var storedShortcuts: [TerminalShortcut]

    var shortcuts: [TerminalShortcut] {
        get { storedShortcuts }
        set {
            do {
                try setShortcuts(newValue)
            } catch {
                AppDatabase.report(error)
            }
        }
    }

    func setShortcuts(_ shortcuts: [TerminalShortcut]) throws {
        try store.update(shortcuts, for: Key.shortcuts)
        storedShortcuts = shortcuts
    }

    private let store: PreferenceStore

    init(store: PreferenceStore) {
        self.store = store
        lightTheme = Self.storedTheme(in: store, for: Key.lightTheme) ?? Self.defaultLightTheme
        darkTheme = Self.storedTheme(in: store, for: Key.darkTheme) ?? Self.defaultDarkTheme
        lightConfig = store.value(String.self, for: Key.lightConfig) ?? ""
        darkConfig = store.value(String.self, for: Key.darkConfig) ?? ""
        fontFamily = store.value(String.self, for: Key.fontFamily) ?? ""
        let size = store.value(Double.self, for: Key.fontSize) ?? 10
        if (8 ... 32).contains(size) {
            fontSize = size
        } else {
            AppDatabase.report(CocoaError(.coderReadCorrupt, userInfo: [NSDebugDescriptionErrorKey: "fontSize: \(size) outside 8...32"]))
            fontSize = 10
        }
        #if !DEBUG && !SIDELOAD
            isCaffeinateEnabled = !(store.value(Bool.self, for: Key.caffeinateDisabled) ?? false)
        #endif
        storedShortcuts = store.value([TerminalShortcut].self, for: Key.shortcuts) ?? []
    }

    private static func isAvailable(theme: String) -> Bool {
        #if os(iOS)
            GhosttyThemeCatalog.theme(named: theme) != nil
        #else
            theme == defaultLightTheme || theme == defaultDarkTheme
        #endif
    }

    private static func storedTheme(in store: PreferenceStore, for name: String) -> String? {
        guard let theme = store.value(String.self, for: name) else { return nil }
        guard theme.isEmpty || Self.isAvailable(theme: theme) else {
            AppDatabase.report(CocoaError(.coderReadCorrupt, userInfo: [NSDebugDescriptionErrorKey: "\(name): unknown theme \(theme)"]))
            return nil
        }
        return theme
    }

    private func saveTerminalAppearance<Value: Encodable>(
        _ value: Value,
        for name: String,
        at keyPath: ReferenceWritableKeyPath<AppSettings, Value>
    ) throws {
        try Trace.spanSync("AppSettings.save", layer: "settings", inputs: [
            TraceAttribute("key", .string(name)),
        ]) {
            try store.update(value, for: name)
            self[keyPath: keyPath] = value
            NotificationCenter.default.post(name: Self.terminalAppearanceDidChange, object: self)
        }
    }
}
