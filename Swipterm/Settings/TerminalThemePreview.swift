import Foundation
import GhosttyTheme
import SwiftUI

struct TerminalThemePalette: Equatable {
    var background: Color
    var foreground: Color
    var cursorColor: Color
    var cursorText: Color
    var selectionBackground: Color
    var selectionForeground: Color
    var ansi: [Int: Color]

    init(theme: GhosttyThemeDefinition) {
        let background = Self.parseHexColor(theme.background) ?? .black
        let foreground = Self.parseHexColor(theme.foreground) ?? .white
        self.background = background
        self.foreground = foreground
        cursorColor = theme.cursorColor.flatMap(Self.parseHexColor) ?? foreground
        cursorText = theme.cursorText.flatMap(Self.parseHexColor) ?? background
        selectionBackground = theme.selectionBackground.flatMap(Self.parseHexColor) ?? foreground.opacity(0.25)
        selectionForeground = theme.selectionForeground.flatMap(Self.parseHexColor) ?? foreground
        var parsedANSI: [Int: Color] = [:]
        for (index, rawColor) in theme.palette {
            if let color = Self.parseHexColor(rawColor) {
                parsedANSI[index] = color
            }
        }
        ansi = parsedANSI
    }

    private static let ghosttyDefault = Self(
        background: Color(.sRGB, red: 0x28 / 255.0, green: 0x2C / 255.0, blue: 0x34 / 255.0, opacity: 1),
        foreground: .white,
        cursorColor: .white,
        cursorText: Color(.sRGB, red: 0x28 / 255.0, green: 0x2C / 255.0, blue: 0x34 / 255.0, opacity: 1),
        selectionBackground: .white,
        selectionForeground: Color(.sRGB, red: 0x28 / 255.0, green: 0x2C / 255.0, blue: 0x34 / 255.0, opacity: 1),
        ansi: [
            0: Color(.sRGB, red: 0x1D / 255.0, green: 0x1F / 255.0, blue: 0x21 / 255.0, opacity: 1),
            1: Color(.sRGB, red: 0xCC / 255.0, green: 0x66 / 255.0, blue: 0x66 / 255.0, opacity: 1),
            2: Color(.sRGB, red: 0xB5 / 255.0, green: 0xBD / 255.0, blue: 0x68 / 255.0, opacity: 1),
            3: Color(.sRGB, red: 0xF0 / 255.0, green: 0xC6 / 255.0, blue: 0x74 / 255.0, opacity: 1),
            4: Color(.sRGB, red: 0x81 / 255.0, green: 0xA2 / 255.0, blue: 0xBE / 255.0, opacity: 1),
            5: Color(.sRGB, red: 0xB2 / 255.0, green: 0x94 / 255.0, blue: 0xBB / 255.0, opacity: 1),
            6: Color(.sRGB, red: 0x8A / 255.0, green: 0xBE / 255.0, blue: 0xB7 / 255.0, opacity: 1),
            7: Color(.sRGB, red: 0xC5 / 255.0, green: 0xC8 / 255.0, blue: 0xC6 / 255.0, opacity: 1),
            8: Color(.sRGB, red: 0x66 / 255.0, green: 0x66 / 255.0, blue: 0x66 / 255.0, opacity: 1),
            9: Color(.sRGB, red: 0xD5 / 255.0, green: 0x4E / 255.0, blue: 0x53 / 255.0, opacity: 1),
            10: Color(.sRGB, red: 0xB9 / 255.0, green: 0xCA / 255.0, blue: 0x4A / 255.0, opacity: 1),
            11: Color(.sRGB, red: 0xE7 / 255.0, green: 0xC5 / 255.0, blue: 0x47 / 255.0, opacity: 1),
            12: Color(.sRGB, red: 0x7A / 255.0, green: 0xA6 / 255.0, blue: 0xDA / 255.0, opacity: 1),
            13: Color(.sRGB, red: 0xC3 / 255.0, green: 0x97 / 255.0, blue: 0xD8 / 255.0, opacity: 1),
            14: Color(.sRGB, red: 0x70 / 255.0, green: 0xC0 / 255.0, blue: 0xB1 / 255.0, opacity: 1),
            15: Color(.sRGB, red: 0xEA / 255.0, green: 0xEA / 255.0, blue: 0xEA / 255.0, opacity: 1),
        ]
    )

    private init(
        background: Color,
        foreground: Color,
        cursorColor: Color,
        cursorText: Color,
        selectionBackground: Color,
        selectionForeground: Color,
        ansi: [Int: Color]
    ) {
        self.background = background
        self.foreground = foreground
        self.cursorColor = cursorColor
        self.cursorText = cursorText
        self.selectionBackground = selectionBackground
        self.selectionForeground = selectionForeground
        self.ansi = ansi
    }

    static func resolve(
        themeName: String,
        customConfig: String
    ) -> Self {
        if !themeName.isEmpty, let theme = GhosttyThemeCatalog.theme(named: themeName) {
            return Self(theme: theme)
        }
        var palette = Self.ghosttyDefault
        if themeName.isEmpty {
            palette.applyCustomConfig(customConfig)
        }
        return palette
    }

    func ansiColor(_ index: Int, fallback: Color? = nil) -> Color {
        ansi[index] ?? fallback ?? foreground
    }

    private mutating func applyCustomConfig(_ customConfig: String) {
        for rawLine in customConfig.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let separator = line.firstIndex(of: "=") else { continue }
            let key = line[..<separator].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, !value.isEmpty else { continue }
            switch key {
            case "background":
                if let color = Self.parseHexColor(value) {
                    background = color
                }
            case "foreground":
                if let color = Self.parseHexColor(value) {
                    foreground = color
                }
            case "cursor-color":
                if let color = Self.parseHexColor(value) {
                    cursorColor = color
                }
            case "cursor-text":
                if let color = Self.parseHexColor(value) {
                    cursorText = color
                }
            case "selection-background":
                if let color = Self.parseHexColor(value) {
                    selectionBackground = color
                }
            case "selection-foreground":
                if let color = Self.parseHexColor(value) {
                    selectionForeground = color
                }
            case "palette":
                if let eq = value.firstIndex(of: "=") {
                    let indexPart = value[..<eq].trimmingCharacters(in: .whitespaces)
                    let colorPart = value[value.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                    if let index = Int(indexPart), let color = Self.parseHexColor(colorPart) {
                        ansi[index] = color
                    }
                }
            default:
                break
            }
        }
    }

    private static func parseHexColor(_ raw: String) -> Color? {
        var hex = raw.trimmingCharacters(in: .whitespaces)
        if hex.hasPrefix("#") {
            hex.removeFirst()
        }
        if hex.count == 3 {
            hex = hex.map { "\($0)\($0)" }.joined()
        }
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else {
            return nil
        }
        let red = Double((value >> 16) & 0xFF) / 255.0
        let green = Double((value >> 8) & 0xFF) / 255.0
        let blue = Double(value & 0xFF) / 255.0
        return Color(.sRGB, red: red, green: green, blue: blue, opacity: 1)
    }
}

struct TerminalThemePreview: View {
    let palette: TerminalThemePalette
    var fontFamily: String = ""
    var fontSize: Double = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(promptCommandLine)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(gitStatusLine)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(outputSelectionLine)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(cursorPromptLine)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(previewFont)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.background)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
    }

    private var previewFont: Font {
        let clampedSize = min(max(fontSize, 10), 15)
        if fontFamily.isEmpty {
            return .system(size: clampedSize, design: .monospaced)
        }
        return .custom(fontFamily, size: clampedSize)
    }

    private var promptCommandLine: AttributedString {
        styled("user@swipterm", foreground: palette.ansiColor(2))
            + styled(":", foreground: palette.foreground)
            + styled("~/app", foreground: palette.ansiColor(4))
            + styled(" (main)", foreground: palette.ansiColor(5))
            + styled("$ git status -s", foreground: palette.foreground)
    }

    private var gitStatusLine: AttributedString {
        styled(" M", foreground: palette.ansiColor(3))
            + styled(" main.swift  ", foreground: palette.foreground)
            + styled("??", foreground: palette.ansiColor(1))
            + styled(" theme.conf", foreground: palette.foreground)
    }

    private var outputSelectionLine: AttributedString {
        styled("✓", foreground: palette.ansiColor(10, fallback: palette.ansiColor(2)))
            + styled(" ready ", foreground: palette.ansiColor(6))
            + styled("0.4s  ", foreground: palette.ansiColor(8, fallback: palette.foreground.opacity(0.6)))
            + styled("selected", foreground: palette.selectionForeground, background: palette.selectionBackground)
    }

    private var cursorPromptLine: AttributedString {
        styled("user@swipterm", foreground: palette.ansiColor(2))
            + styled(":", foreground: palette.foreground)
            + styled("~/app", foreground: palette.ansiColor(4))
            + styled("$ ", foreground: palette.foreground)
            + styled(" ", foreground: palette.cursorText, background: palette.cursorColor)
    }

    private func styled(_ text: String, foreground: Color, background: Color? = nil) -> AttributedString {
        var attributed = AttributedString(text)
        attributed.foregroundColor = foreground
        if let background {
            attributed.backgroundColor = background
        }
        return attributed
    }
}
