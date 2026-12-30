import SwiftUI
import UniformTypeIdentifiers

struct EditGhosttyConfigView: View {
    private let scheme: ThemePickerView.Scheme

    @Environment(\.appServices) private var services
    @State private var content: String
    @State private var lastSaved: String
    @State private var showFileImporter = false
    @State private var alert: AlertState?

    init(scheme: ThemePickerView.Scheme, settings: AppSettings) {
        self.scheme = scheme
        let initial = scheme == .dark ? settings.darkConfig : settings.lightConfig
        _content = State(initialValue: initial)
        _lastSaved = State(initialValue: initial)
    }

    var body: some View {
        CodeEditor(text: $content, textStyle: .caption2)
            .task(id: content) {
                guard content != lastSaved else { return }
                try? await Task.sleep(seconds: 0.3)
                guard !Task.isCancelled else { return }
                await save(content)
            }
            .navigationTitle(scheme == .dark ? "Dark Custom Configuration" : "Light Custom Configuration")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Menu {
                    Button {
                        showFileImporter = true
                    } label: {
                        Label("Import from File", systemImage: "doc.badge.plus")
                    }
                } label: {
                    Label("More", systemImage: "line.3.horizontal.circle")
                }
            }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.item]) { result in
                do {
                    let url = try result.get()
                    let imported = try url.withSecurityScopedAccess {
                        try String(contentsOf: url, encoding: .utf8)
                    }
                    content = imported
                    Task { await save(imported) }
                } catch {
                    alert = AlertState(String(localized: "Couldn’t Import Configuration"), errorMessage: error.diagnosticMessage)
                }
            }
            .alert($alert)
            .onDisappear {
                let latest = content
                guard latest != lastSaved else { return }
                let services = services
                let isLight = scheme == .light
                let isDark = scheme == .dark
                Task {
                    _ = try? await services.perform(
                        GhosttyConfigSetOperation.self,
                        input: .init(
                            applyLight: isLight,
                            applyDark: isDark,
                            source: .inline(latest),
                            activateCustomMode: false
                        )
                    )
                }
            }
    }

    private func save(_ text: String) async {
        do {
            _ = try await services.perform(
                GhosttyConfigSetOperation.self,
                input: .init(
                    applyLight: scheme == .light,
                    applyDark: scheme == .dark,
                    source: .inline(text),
                    activateCustomMode: false
                )
            )
            lastSaved = text
        } catch {
            alert = AlertState(String(localized: "Ghostty Configuration"), errorMessage: error.diagnosticMessage)
        }
    }
}
