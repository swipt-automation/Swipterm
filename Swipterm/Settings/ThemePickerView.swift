import GhosttyTheme
import SwiftUI
import UIKit

struct ThemePickerView: View {
    enum Scheme {
        case light
        case dark
    }

    private let scheme: Scheme
    @Binding private var selection: String
    private let fontFamily: String
    private let fontSize: Double
    private let themes: [GhosttyThemeDefinition]

    @State private var searchText = ""

    init(scheme: Scheme, selection: Binding<String>, fontFamily: String = "", fontSize: Double = 12) {
        self.scheme = scheme
        _selection = selection
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        themes = GhosttyThemeCatalog.allThemes
            .filter { $0.isDark == (scheme == .dark) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let selectedTheme {
                TerminalThemePreview(
                    palette: TerminalThemePalette(theme: selectedTheme),
                    fontFamily: fontFamily,
                    fontSize: fontSize
                )
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(uiColor: .systemGroupedBackground))
                Divider()
            }
            List {
                if searchText.isEmpty {
                    ForEach(grouped, id: \.letter) { letter, themes in
                        Section(letter) {
                            ForEach(themes) { theme in
                                themeRow(theme)
                            }
                        }
                    }
                } else {
                    Section("Themes") {
                        ForEach(themes.filter { $0.name.localizedCaseInsensitiveContains(searchText) }) { theme in
                            themeRow(theme)
                        }
                    }
                }
            }
        }
        .searchable(text: $searchText)
        .navigationTitle(scheme == .dark ? "Dark Theme" : "Light Theme")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var selectedTheme: GhosttyThemeDefinition? {
        themes.first { $0.name == selection } ?? GhosttyThemeCatalog.theme(named: selection)
    }

    private func themeRow(_ theme: GhosttyThemeDefinition) -> some View {
        Button {
            selection = theme.name
        } label: {
            HStack {
                Text(theme.name)
                    .foregroundStyle(.primary)
                Spacer()
                if selection == theme.name {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
