import GhosttyTheme
import Perception
import SwiftUI

struct ThemePickerView: View {
    enum Scheme {
        case light
        case dark
    }

    private let scheme: Scheme
    private let themes: [GhosttyThemeDefinition]

    @Environment(\.appServices) private var services
    @State private var searchText = ""
    @State private var alert: AlertState?

    init(scheme: Scheme) {
        self.scheme = scheme
        themes = GhosttyThemeCatalog.allThemes
            .filter { $0.isDark == (scheme == .dark) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        WithPerceptionTracking {
            let selection = scheme == .dark ? services.settings.darkTheme : services.settings.lightTheme
            List {
                if searchText.isEmpty {
                    ForEach(grouped, id: \.letter) { letter, themes in
                        Section(letter) {
                            ForEach(themes) { theme in
                                themeRow(theme, selection: selection)
                            }
                        }
                    }
                } else {
                    Section("Themes") {
                        ForEach(themes.filter { $0.name.localizedCaseInsensitiveContains(searchText) }) { theme in
                            themeRow(theme, selection: selection)
                        }
                    }
                }
            }
            .searchable(text: $searchText)
            .navigationTitle(scheme == .dark ? "Dark Theme" : "Light Theme")
            .navigationBarTitleDisplayMode(.inline)
            .alert($alert)
        }
    }

    private func themeRow(_ theme: GhosttyThemeDefinition, selection: String) -> some View {
        let isSelected = selection == theme.name
        return Button {
            select(theme.name)
        } label: {
            HStack(spacing: 12) {
                swatch(theme, isSelected: isSelected)
                Text(theme.name)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                paletteStrip(theme)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(SeparatorFromRowEdge())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func select(_ name: String) {
        Task {
            do {
                _ = try await services.perform(
                    ThemeSetOperation.self,
                    input: .init(
                        selection: name,
                        applyLight: scheme == .light,
                        applyDark: scheme == .dark
                    )
                )
            } catch {
                alert = AlertState(String(localized: "Ghostty Configuration"), errorMessage: error.diagnosticMessage)
            }
        }
    }

    private func swatch(_ theme: GhosttyThemeDefinition, isSelected: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Self.color(theme.background))
                .frame(width: 34, height: 24)
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            isSelected ? Color.accentColor : Color.primary.opacity(0.15),
                            lineWidth: isSelected ? 2 : 1
                        )
                }
            Text(verbatim: "$_")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(Self.color(theme.foreground))
        }
        .overlay(alignment: .topTrailing) {
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .bold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.accentColor)
                    .offset(x: 5, y: -5)
            }
        }
        .accessibilityHidden(true)
    }

    private func paletteStrip(_ theme: GhosttyThemeDefinition) -> some View {
        HStack(spacing: 0) {
            ForEach(0 ..< 8, id: \.self) { index in
                Self.color(theme.palette[index] ?? theme.foreground)
                    .frame(width: 7)
            }
        }
        .frame(height: 14)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }

    private static func color(_ hex: String) -> Color {
        let value = UInt32(hex, radix: 16) ?? 0
        return Color(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    private var grouped: [(letter: String, themes: [GhosttyThemeDefinition])] {
        Dictionary(grouping: themes) { theme in
            let first = theme.name.prefix(1).uppercased()
            return first.first!.isLetter ? first : "#"
        }
        .sorted { $0.key < $1.key }
        .map { (letter: $0.key, themes: $0.value) }
    }
}

private struct SeparatorFromRowEdge: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        } else {
            content
        }
    }
}
