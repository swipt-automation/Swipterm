import Foundation
import SwiptermKit
#if os(iOS)
    import GhosttyTerminal
    import GhosttyTheme
#endif

nonisolated enum AppearanceOperations {
    static func registerAll(on registry: OperationRegistry) {
        registry.registerGroup(CLIGroupSpec(
            path: ["font"],
            summary: "Manage terminal fonts",
            defaultSubcommand: "list"
        ))
        registry.register(FontListOperation.self)
        registry.register(FontImportOperation.self)
        registry.register(FontUseOperation.self)
        registry.register(FontSizeOperation.self)
        registry.register(FontRemoveOperation.self)

        registry.registerGroup(CLIGroupSpec(
            path: ["theme"],
            summary: "Manage terminal color themes",
            defaultSubcommand: "get"
        ))
        registry.register(ThemeGetOperation.self)
        #if os(iOS)
            registry.register(ThemeListOperation.self)
        #endif
        registry.register(ThemeSetOperation.self)

        registry.registerGroup(CLIGroupSpec(
            path: ["config"],
            aliases: ["ghostty"],
            summary: "Manage Ghostty custom configuration",
            defaultSubcommand: "get"
        ))
        registry.register(GhosttyConfigGetOperation.self)
        registry.register(GhosttyConfigSetOperation.self)
        registry.register(GhosttyConfigResetOperation.self)
        registry.register(GhosttyConfigIssuesOperation.self)
    }

    @MainActor
    static func validateGhosttyConfiguration(services: AppServices) -> [String] {
        let settings = services.settings
        #if os(iOS)
            var issues: [String] = []
            let appearance: TerminalTheme
            do {
                appearance = try TerminalAppearance.theme(settings)
            } catch {
                issues.append(error.diagnosticMessage)
                appearance = .default
            }
            let probe = TerminalViewState(
                configSource: .none,
                theme: appearance,
                terminalConfiguration: TerminalAppearance.fontConfiguration(settings)
            )
            if let issue = probe.controller.lastConfigurationIssue,
               !issue.isEmpty,
               !issues.contains(issue)
            {
                issues.append(issue)
            }
            if let activeIssue = services.sessionManager?.configurationIssue,
               !activeIssue.isEmpty,
               !issues.contains(activeIssue)
            {
                issues.append(activeIssue)
            }
            return issues
        #else
            let configurations: [(theme: String, config: String, title: String.LocalizationValue)] = [
                (settings.lightTheme, settings.lightConfig, "Light Custom Configuration"),
                (settings.darkTheme, settings.darkConfig, "Dark Custom Configuration"),
            ]
            return configurations.compactMap { theme, config, title in
                guard theme.isEmpty else { return nil }
                do {
                    _ = try TerminalAppearance.options(in: config, title: title)
                    return nil
                } catch {
                    return error.diagnosticMessage
                }
            }
        #endif
    }
}

nonisolated struct FontBootstrapOperation: AppOperation {
    static let id = "font.bootstrap"

    static func perform(_: EmptyInput, context: OperationContext) async throws -> EmptyOutput {
        try await context.services.fonts.bootstrap()
        return EmptyOutput()
    }
}

nonisolated struct FontListOperation: AppOperation {
    static let id = "font.list"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["font", "list"],
        aliases: ["ls"],
        summary: "List current and imported fonts",
        options: [
            CLIOption(short: "a", long: "all", kind: .flag, description: "Include system monospace fonts"),
        ]
    )

    struct Input: Sendable {
        var includeAll = false
    }

    struct ImportedEntry: Codable, Sendable, Equatable {
        let family: String
        let file: String
    }

    struct UnavailableEntry: Codable, Sendable, Equatable {
        let file: String
        let reason: String
    }

    struct Output: OperationOutput, Equatable {
        let family: String
        let size: Int
        let imported: [ImportedEntry]
        let unavailable: [UnavailableEntry]
        let system: [String]?

        var exitStatus: Int32 {
            unavailable.isEmpty ? 0 : 1
        }

        func renderText(context _: OperationTextContext) -> String {
            var text = "family: \(family)\nsize: \(size)"
            if !imported.isEmpty {
                text += "\n\nimported:"
                for font in imported {
                    text += "\n  \(font.family) (\(font.file))"
                }
            }
            if let system, !system.isEmpty {
                text += "\n\nsystem:"
                for name in system {
                    text += "\n  \(name)"
                }
            }
            if !unavailable.isEmpty {
                text += "\n\nunavailable:"
                for item in unavailable {
                    text += "\n  \(item.file): \(item.reason)"
                }
            }
            return text
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("all", .bool(input.includeAll))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        Input(includeAll: parsed.flag("all"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        try await context.services.fonts.bootstrap()
        return await MainActor.run {
            let settings = context.services.settings
            let fontStore = context.services.fonts
            let currentFamily = settings.fontFamily.isEmpty ? "theme" : settings.fontFamily
            let imported = fontStore.fonts.map {
                ImportedEntry(family: $0.familyName, file: $0.fileURL.lastPathComponent)
            }
            let unavailable = fontStore.unavailable.map {
                UnavailableEntry(file: $0.fileURL.lastPathComponent, reason: $0.reason)
            }
            let system: [String]?
            if input.includeAll {
                let importedNames = Set(imported.map(\.family))
                system = ImportedFontStore.monospaceFontFamilies().filter { !importedNames.contains($0) }
            } else {
                system = nil
            }
            return Output(
                family: currentFamily,
                size: Int(settings.fontSize),
                imported: imported,
                unavailable: unavailable,
                system: system
            )
        }
    }
}

nonisolated struct FontImportOperation: AppOperation {
    static let id = "font.import"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["font", "import"],
        summary: "Import font files",
        options: [
            CLIOption(short: "u", long: "use", kind: .flag, description: "Use the imported font immediately"),
        ],
        arguments: [
            CLIArgument("file", description: "Font file paths", multiplicity: .oneOrMore),
        ]
    )

    enum Source: Sendable {
        case hostURL(URL)
        case invocationPath(String)
    }

    struct Input: Sendable {
        let sources: [Source]
        var activate = false
    }

    struct Output: OperationOutput, Equatable {
        let families: [String]
        let activeFamily: String?

        func renderText(context _: OperationTextContext) -> String {
            families.joined(separator: "\n")
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("count", .int(Int64(input.sources.count))),
            TraceAttribute("activate", .bool(input.activate)),
        ]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        Input(
            sources: parsed.positionals.map(Source.invocationPath),
            activate: parsed.flag("use")
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let dispatcher = await MainActor.run { context.services.commands(caller: context.origin == .guest ? .guest : .host) }
        let importedFamilies = try await HostCommands.withStagingDirectory(prefix: "SwiptermFonts") { directory in
            var families: [String] = []
            for (index, source) in input.sources.enumerated() {
                let targetURL: URL
                switch source {
                case let .hostURL(url):
                    targetURL = url
                case let .invocationPath(rawPath):
                    guard let invocation = context.invocation else {
                        targetURL = URL(fileURLWithPath: rawPath)
                        break
                    }
                    targetURL = try await dispatcher.stageFile(rawPath, invocation: invocation, in: directory, index: index)
                }
                let font = try await context.services.fonts.importFile(from: targetURL)
                families.append(font.familyName)
            }
            return families
        }

        if input.activate, let lastFamily = importedFamilies.last {
            try await MainActor.run {
                try context.services.settings.setFontFamily(lastFamily)
            }
            return Output(families: importedFamilies, activeFamily: lastFamily)
        }
        return Output(families: importedFamilies, activeFamily: nil)
    }
}

nonisolated struct FontUseOperation: AppOperation {
    static let id = "font.use"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["font", "use"],
        summary: "Set the terminal font family",
        arguments: [
            CLIArgument("family", description: "Font family name or 'theme'", multiplicity: .oneOrMore, completion: .dynamic { context in
                let priorPositionals = context.words.dropLast().filter { !$0.hasPrefix("-") }
                guard priorPositionals.isEmpty else { return [] }
                try? await context.services.fonts.bootstrap()
                let candidates = await MainActor.run { () -> [(String, String)] in
                    var items = [("theme", "Follow theme font")]
                    var seen: Set = ["theme"]
                    for family in context.services.fonts.fonts.map(\.familyName) where seen.insert(family).inserted {
                        items.append((family, "Imported font"))
                    }
                    for family in ImportedFontStore.monospaceFontFamilies() where seen.insert(family).inserted {
                        items.append((family, "System monospace font"))
                    }
                    return items
                }
                return candidates.filter { $0.0.lowercased().hasPrefix(context.current.lowercased()) }
            }),
        ]
    )

    struct Input: Sendable {
        let family: String
    }

    struct Output: OperationOutput, Equatable {
        let family: String

        func renderText(context _: OperationTextContext) -> String {
            ""
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("family", .string(input.family))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        Input(family: parsed.positionals.joined(separator: " "))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let requested = input.family.trimmingCharacters(in: .whitespacesAndNewlines)
        if requested.isEmpty || requested.lowercased() == "theme" || requested.lowercased() == "default" {
            try await MainActor.run {
                try context.services.settings.setFontFamily("")
            }
            return Output(family: "theme")
        }
        try await context.services.fonts.bootstrap()
        let resolved: String = try await MainActor.run {
            let candidates = context.services.fonts.fonts.map(\.familyName) + ImportedFontStore.systemFontFamilies
            guard let matched = candidates.first(where: { $0.caseInsensitiveCompare(requested) == .orderedSame }) else {
                throw OperationError(.notFound, "font family not found: \(requested)")
            }
            try context.services.settings.setFontFamily(matched)
            return matched
        }
        return Output(family: resolved)
    }
}

nonisolated struct FontSizeOperation: AppOperation {
    static let id = "font.size"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["font", "size"],
        summary: "Show or set the terminal font size",
        arguments: [
            CLIArgument("8..32", description: "Font size in points", multiplicity: .optional),
        ]
    )

    struct Input: Sendable {
        let size: Double?
    }

    struct Output: OperationOutput, Equatable {
        let size: Int
        let wasQueried: Bool

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(size, forKey: .size)
        }

        private enum CodingKeys: String, CodingKey {
            case size
        }

        func renderText(context _: OperationTextContext) -> String {
            wasQueried ? String(size) : ""
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        if let size = input.size {
            return [TraceAttribute("size", .double(size))]
        }
        return []
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        guard let raw = parsed.optionalPositional(0) else {
            return Input(size: nil)
        }
        guard let value = Int(raw), (8 ... 32).contains(value) else {
            throw OperationError(.invalidArgument, "font size must be an integer from 8 to 32")
        }
        return Input(size: Double(value))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        try await MainActor.run {
            if let size = input.size {
                try context.services.settings.setFontSize(size)
                return Output(size: Int(size), wasQueried: false)
            }
            return Output(size: Int(context.services.settings.fontSize), wasQueried: true)
        }
    }
}

nonisolated struct FontRemoveOperation: AppOperation {
    static let id = "font.remove"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["font", "remove"],
        aliases: ["rm", "delete"],
        summary: "Remove an imported font by family or file name",
        arguments: [
            CLIArgument("family|file", description: "Imported font family or file name", multiplicity: .oneOrMore, completion: .dynamic { context in
                let priorPositionals = context.words.dropLast().filter { !$0.hasPrefix("-") }
                guard priorPositionals.isEmpty else { return [] }
                try? await context.services.fonts.bootstrap()
                let names = await MainActor.run {
                    context.services.fonts.fonts.map { ($0.familyName, "Imported font") }
                        + context.services.fonts.unavailable.map { ($0.fileURL.lastPathComponent, "Unavailable font") }
                }
                return names.filter { $0.0.lowercased().hasPrefix(context.current.lowercased()) }
            }),
        ]
    )

    enum Target: Sendable {
        case query(String)
        case urls([URL])
    }

    struct Input: Sendable {
        let target: Target
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        Input(target: .query(parsed.positionals.joined(separator: " ")))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
        try await context.services.fonts.bootstrap()
        let urls: [URL] = try await MainActor.run {
            switch input.target {
            case let .urls(explicit):
                return explicit
            case let .query(requested):
                let fontStore = context.services.fonts
                let registered = fontStore.fonts.filter {
                    $0.familyName.caseInsensitiveCompare(requested) == .orderedSame
                        || $0.fileURL.lastPathComponent.caseInsensitiveCompare(requested) == .orderedSame
                }.map(\.fileURL)
                let broken = fontStore.unavailable.filter {
                    $0.fileURL.lastPathComponent.caseInsensitiveCompare(requested) == .orderedSame
                }.map(\.fileURL)
                let combined = registered + broken
                guard !combined.isEmpty else {
                    throw OperationError(.notFound, "no imported font matching: \(requested)")
                }
                return combined
            }
        }
        for url in urls {
            try await context.services.fonts.delete(url)
        }
        return EmptyOutput()
    }
}

nonisolated enum AppearanceScheme: String, Codable, Sendable {
    case light
    case dark
}

nonisolated struct ThemeStatusOutput: OperationOutput, Equatable {
    struct SchemeEntry: Codable, Sendable, Equatable {
        let mode: String
        let theme: String?
    }

    let light: SchemeEntry
    let dark: SchemeEntry

    func renderText(context _: OperationTextContext) -> String {
        let lightText = light.theme ?? "custom"
        let darkText = dark.theme ?? "custom"
        return "light: \(lightText)\ndark: \(darkText)"
    }

    @MainActor
    static func capture(from settings: AppSettings) -> ThemeStatusOutput {
        ThemeStatusOutput(
            light: SchemeEntry(
                mode: settings.lightTheme.isEmpty ? "custom" : "theme",
                theme: settings.lightTheme.isEmpty ? nil : settings.lightTheme
            ),
            dark: SchemeEntry(
                mode: settings.darkTheme.isEmpty ? "custom" : "theme",
                theme: settings.darkTheme.isEmpty ? nil : settings.darkTheme
            )
        )
    }
}

nonisolated struct ThemeGetOperation: AppOperation {
    static let id = "theme.get"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["theme", "get"],
        aliases: ["status"],
        summary: "Show current light and dark terminal themes"
    )

    static func perform(_: EmptyInput, context: OperationContext) async throws -> ThemeStatusOutput {
        await MainActor.run {
            ThemeStatusOutput.capture(from: context.services.settings)
        }
    }
}

#if os(iOS)
    nonisolated struct ThemeListOperation: AppOperation {
        static let id = "theme.list"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["theme", "list"],
            aliases: ["ls"],
            summary: "List available Ghostty terminal themes",
            options: [
                CLIOption(long: "light", kind: .flag, description: "Show only light themes"),
                CLIOption(long: "dark", kind: .flag, description: "Show only dark themes"),
            ]
        )

        struct Input: Sendable {
            var scheme: AppearanceScheme?
        }

        struct Entry: Codable, Sendable, Equatable {
            let name: String
            let scheme: AppearanceScheme
            let background: String
            let foreground: String
            let isSelected: Bool
        }

        struct Output: OperationOutput, Equatable {
            let themes: [Entry]

            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                try container.encode(themes)
            }

            func renderText(context _: OperationTextContext) -> String {
                guard !themes.isEmpty else { return "" }
                var rows = [["NAME", "SCHEME", "BG", "FG", "STATUS"]]
                for theme in themes {
                    rows.append([
                        theme.name,
                        theme.scheme.rawValue,
                        "#\(theme.background)",
                        "#\(theme.foreground)",
                        theme.isSelected ? "active" : "",
                    ])
                }
                return HostCommands.table(rows)
            }
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            let light = parsed.flag("light")
            let dark = parsed.flag("dark")
            if light, dark {
                throw OperationError(.invalidArgument, "--light and --dark cannot be combined")
            }
            if light { return Input(scheme: .light) }
            if dark { return Input(scheme: .dark) }
            return Input(scheme: nil)
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            let (activeLight, activeDark) = await MainActor.run {
                (context.services.settings.lightTheme, context.services.settings.darkTheme)
            }
            let entries = GhosttyThemeCatalog.allThemes
                .filter { theme in
                    switch input.scheme {
                    case nil: true
                    case .light: !theme.isDark
                    case .dark: theme.isDark
                    }
                }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                .map { theme in
                    let scheme: AppearanceScheme = theme.isDark ? .dark : .light
                    let selected = theme.isDark ? (theme.name == activeDark) : (theme.name == activeLight)
                    return Entry(
                        name: theme.name,
                        scheme: scheme,
                        background: theme.background,
                        foreground: theme.foreground,
                        isSelected: selected
                    )
                }
            return Output(themes: entries)
        }
    }
#endif

nonisolated struct ThemeSetOperation: AppOperation {
    static let id = "theme.set"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["theme", "set"],
        summary: "Set the light or dark terminal theme",
        options: [
            CLIOption(long: "light", kind: .flag, description: "Apply to light appearance"),
            CLIOption(long: "dark", kind: .flag, description: "Apply to dark appearance"),
        ],
        arguments: [
            CLIArgument("theme", description: "Theme name, 'custom', or 'default'", multiplicity: .oneOrMore, completion: .dynamic { context in
                let prior = context.words.dropLast()
                let nonFlags = prior.filter { !$0.hasPrefix("-") }
                guard nonFlags.isEmpty else { return [] }
                var items: [(String, String)] = [
                    ("default", "Restore default theme"),
                    ("custom", "Use custom Ghostty configuration"),
                ]
                #if os(iOS)
                    let wantsLight = prior.contains("--light")
                    let wantsDark = prior.contains("--dark")
                    for theme in GhosttyThemeCatalog.allThemes.sorted(by: { $0.name < $1.name }) {
                        if wantsLight, !wantsDark, theme.isDark { continue }
                        if wantsDark, !wantsLight, !theme.isDark { continue }
                        items.append((theme.name, theme.isDark ? "Dark theme" : "Light theme"))
                    }
                #endif
                return items.filter { $0.0.lowercased().hasPrefix(context.current.lowercased()) }
            }),
        ]
    )

    struct Input: Sendable {
        let selection: String
        var applyLight: Bool?
        var applyDark: Bool?
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("selection", .string(input.selection)),
            TraceAttribute("light", input.applyLight.map(TraceValue.bool) ?? .null),
            TraceAttribute("dark", input.applyDark.map(TraceValue.bool) ?? .null),
        ]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let light = parsed.flag("light")
        let dark = parsed.flag("dark")
        return Input(
            selection: parsed.positionals.joined(separator: " "),
            applyLight: light || dark ? light : nil,
            applyDark: light || dark ? dark : nil
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> ThemeStatusOutput {
        let trimmed = input.selection.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await MainActor.run {
            let settings = context.services.settings
            let targetsLight = input.applyLight ?? true
            let targetsDark = input.applyDark ?? true

            if trimmed.isEmpty || trimmed.caseInsensitiveCompare("custom") == .orderedSame {
                if targetsLight { try settings.setLightTheme("") }
                if targetsDark { try settings.setDarkTheme("") }
                return ThemeStatusOutput.capture(from: settings)
            }
            if trimmed.caseInsensitiveCompare("default") == .orderedSame {
                if targetsLight { try settings.setLightTheme(AppSettings.defaultLightTheme) }
                if targetsDark { try settings.setDarkTheme(AppSettings.defaultDarkTheme) }
                return ThemeStatusOutput.capture(from: settings)
            }

            #if os(iOS)
                let catalogMatch = GhosttyThemeCatalog.theme(named: trimmed)
                    ?? GhosttyThemeCatalog.allThemes.first { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
                guard let matched = catalogMatch else {
                    throw OperationError(.notFound, "unknown Ghostty theme: \(trimmed)")
                }
                if input.applyLight == nil, input.applyDark == nil {
                    context.decision("auto_scheme", outcome: matched.isDark ? "dark" : "light")
                    if matched.isDark {
                        try settings.setDarkTheme(matched.name)
                    } else {
                        try settings.setLightTheme(matched.name)
                    }
                } else {
                    if input.applyLight == true {
                        try settings.setLightTheme(matched.name)
                    }
                    if input.applyDark == true {
                        try settings.setDarkTheme(matched.name)
                    }
                }
                return ThemeStatusOutput.capture(from: settings)
            #else
                throw OperationError(.unsupportedPlatform, "Ghostty themes are not available on this host")
            #endif
        }
    }
}

nonisolated struct GhosttyConfigSnapshot: OperationOutput, Equatable {
    struct SchemeConfig: Codable, Sendable, Equatable {
        let isCustomActive: Bool
        let theme: String?
        let content: String
    }

    let light: SchemeConfig?
    let dark: SchemeConfig?
    let issues: [String]

    func renderText(context _: OperationTextContext) -> String {
        if let light, dark == nil {
            return light.content
        }
        if let dark, light == nil {
            return dark.content
        }
        var sections: [String] = []
        if let light {
            let status = light.isCustomActive ? "active" : "inactive (theme: \(light.theme ?? AppSettings.defaultLightTheme))"
            sections.append("# light (\(status))\n\(light.content)")
        }
        if let dark {
            let status = dark.isCustomActive ? "active" : "inactive (theme: \(dark.theme ?? AppSettings.defaultDarkTheme))"
            sections.append("# dark (\(status))\n\(dark.content)")
        }
        return sections.joined(separator: "\n\n").trimmingCharacters(in: .newlines)
    }

    @MainActor
    static func capture(services: AppServices, includeLight: Bool = true, includeDark: Bool = true) -> GhosttyConfigSnapshot {
        let settings = services.settings
        return GhosttyConfigSnapshot(
            light: includeLight ? SchemeConfig(
                isCustomActive: settings.lightTheme.isEmpty,
                theme: settings.lightTheme.isEmpty ? nil : settings.lightTheme,
                content: settings.lightConfig
            ) : nil,
            dark: includeDark ? SchemeConfig(
                isCustomActive: settings.darkTheme.isEmpty,
                theme: settings.darkTheme.isEmpty ? nil : settings.darkTheme,
                content: settings.darkConfig
            ) : nil,
            issues: AppearanceOperations.validateGhosttyConfiguration(services: services)
        )
    }
}

nonisolated struct GhosttyConfigGetOperation: AppOperation {
    static let id = "config.get"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["config", "get"],
        aliases: ["read", "show"],
        summary: "Read custom Ghostty configuration",
        options: [
            CLIOption(long: "light", kind: .flag, description: "Read light appearance custom configuration"),
            CLIOption(long: "dark", kind: .flag, description: "Read dark appearance custom configuration"),
        ]
    )

    struct Input: Sendable {
        var includeLight = true
        var includeDark = true
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let light = parsed.flag("light")
        let dark = parsed.flag("dark")
        if !light, !dark {
            return Input(includeLight: true, includeDark: true)
        }
        return Input(includeLight: light, includeDark: dark)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> GhosttyConfigSnapshot {
        await MainActor.run {
            GhosttyConfigSnapshot.capture(
                services: context.services,
                includeLight: input.includeLight,
                includeDark: input.includeDark
            )
        }
    }
}

nonisolated struct GhosttyConfigSetOperation: AppOperation {
    static let id = "config.set"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["config", "set"],
        aliases: ["write"],
        summary: "Write custom Ghostty configuration",
        options: [
            CLIOption(long: "light", kind: .flag, description: "Update light custom configuration"),
            CLIOption(long: "dark", kind: .flag, description: "Update dark custom configuration"),
            CLIOption(short: "f", long: "file", kind: .value(placeholder: "<file>"), description: "Read configuration from file (or '-' for stdin)"),
            CLIOption(long: "no-activate", kind: .flag, description: "Store configuration text without switching from theme mode"),
        ],
        arguments: [
            CLIArgument("content", description: "Inline Ghostty configuration text", multiplicity: .optional),
        ]
    )

    enum Source: Sendable {
        case inline(String)
        case file(String)
        case standardInput
    }

    struct Input: Sendable {
        let applyLight: Bool
        let applyDark: Bool
        let source: Source
        var activateCustomMode = true
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("light", .bool(input.applyLight)),
            TraceAttribute("dark", .bool(input.applyDark)),
            TraceAttribute("activate", .bool(input.activateCustomMode)),
        ]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let light = parsed.flag("light")
        let dark = parsed.flag("dark")
        let applyLight = (!light && !dark) ? true : light
        let applyDark = (!light && !dark) ? true : dark
        let file = parsed.value("file")
        let inline = parsed.optionalPositional(0)

        if file != nil, inline != nil {
            throw OperationError(.invalidArgument, "specify either --file or inline <content>, not both")
        }
        let source: Source
        if let file {
            source = file == "-" ? .standardInput : .file(file)
        } else if let inline {
            source = .inline(inline)
        } else {
            source = .standardInput
        }
        return Input(
            applyLight: applyLight,
            applyDark: applyDark,
            source: source,
            activateCustomMode: !parsed.flag("no-activate")
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> GhosttyConfigSnapshot {
        let content: String
        switch input.source {
        case let .inline(text):
            content = text
        case let .file(rawPath):
            if let invocation = context.invocation {
                let path = invocation.path(rawPath)
                let data = try await invocation.fileSystem.contents(of: path)
                content = String(decoding: data, as: UTF8.self)
            } else {
                content = try String(contentsOfFile: rawPath, encoding: .utf8)
            }
        case .standardInput:
            guard let invocation = context.invocation, !invocation.isInputTerminal else {
                throw OperationError(.invalidArgument, "provide configuration text via <content> or --file <file>")
            }
            var buffer = Data()
            while let chunk = try await invocation.standardInput.read() {
                buffer.append(chunk)
            }
            content = String(decoding: buffer, as: UTF8.self)
        }

        return try await MainActor.run {
            let settings = context.services.settings
            if input.applyLight {
                try settings.setLightConfig(content)
                if input.activateCustomMode {
                    try settings.setLightTheme("")
                }
            }
            if input.applyDark {
                try settings.setDarkConfig(content)
                if input.activateCustomMode {
                    try settings.setDarkTheme("")
                }
            }
            return GhosttyConfigSnapshot.capture(
                services: context.services,
                includeLight: input.applyLight,
                includeDark: input.applyDark
            )
        }
    }
}

nonisolated struct GhosttyConfigResetOperation: AppOperation {
    static let id = "config.reset"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["config", "reset"],
        summary: "Reset custom Ghostty configuration and restore default theme",
        options: [
            CLIOption(long: "light", kind: .flag, description: "Reset light custom configuration"),
            CLIOption(long: "dark", kind: .flag, description: "Reset dark custom configuration"),
        ]
    )

    struct Input: Sendable {
        var resetLight = true
        var resetDark = true
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let light = parsed.flag("light")
        let dark = parsed.flag("dark")
        if !light, !dark {
            return Input(resetLight: true, resetDark: true)
        }
        return Input(resetLight: light, resetDark: dark)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> GhosttyConfigSnapshot {
        try await MainActor.run {
            let settings = context.services.settings
            if input.resetLight {
                try settings.setLightConfig("")
                if settings.lightTheme.isEmpty {
                    try settings.setLightTheme(AppSettings.defaultLightTheme)
                }
            }
            if input.resetDark {
                try settings.setDarkConfig("")
                if settings.darkTheme.isEmpty {
                    try settings.setDarkTheme(AppSettings.defaultDarkTheme)
                }
            }
            return GhosttyConfigSnapshot.capture(
                services: context.services,
                includeLight: input.resetLight,
                includeDark: input.resetDark
            )
        }
    }
}

nonisolated struct GhosttyConfigIssuesOperation: AppOperation {
    static let id = "config.issues"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["config", "issues"],
        aliases: ["check", "validate"],
        summary: "Check Ghostty configuration for syntax or option issues"
    )

    struct Output: OperationOutput, Equatable {
        let valid: Bool
        let issues: [String]

        var exitStatus: Int32 {
            valid ? 0 : 1
        }

        func renderText(context _: OperationTextContext) -> String {
            issues.isEmpty ? "ok" : issues.joined(separator: "\n")
        }
    }

    static func perform(_: EmptyInput, context: OperationContext) async throws -> Output {
        let issues = await MainActor.run {
            AppearanceOperations.validateGhosttyConfiguration(services: context.services)
        }
        return Output(valid: issues.isEmpty, issues: issues)
    }
}
