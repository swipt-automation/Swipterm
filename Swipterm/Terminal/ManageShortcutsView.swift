import Perception
import SwiftUI

struct ManageShortcutsView: View {
    let sessionManager: TerminalSessionManager

    @Environment(\.appServices) private var services
    @State private var suggestions: [TerminalShortcut]?
    @State private var editing: TerminalShortcut?
    @State private var editMode: EditMode = .inactive
    @State private var alert: AlertState?

    var body: some View {
        WithPerceptionTracking {
            let services = services
            let shortcuts = sessionManager.shortcuts
            let commands = Set(shortcuts.map(\.command))
            let visibleSuggestions = (suggestions ?? []).filter { !commands.contains($0.command) }
            List {
                if !shortcuts.isEmpty {
                    Section("Shortcuts") {
                        ForEach(shortcuts) { shortcut in
                            row(shortcut)
                        }
                        .onDelete { offsets in
                            Task {
                                do {
                                    _ = try await services.perform(
                                        TabShortcutDeleteOperation.self,
                                        input: .offsets(offsets)
                                    )
                                } catch {
                                    alert = AlertState(String(localized: "Shortcuts"), errorMessage: error.diagnosticMessage)
                                }
                            }
                        }
                        .onMove { source, destination in
                            Task {
                                do {
                                    _ = try await services.perform(
                                        TabShortcutMoveOperation.self,
                                        input: .offsets(source: source, destination: destination)
                                    )
                                } catch {
                                    alert = AlertState(String(localized: "Shortcuts"), errorMessage: error.diagnosticMessage)
                                }
                            }
                        }
                    }
                }
                if !visibleSuggestions.isEmpty {
                    Section("Suggested") {
                        ForEach(visibleSuggestions) { shortcut in
                            row(shortcut)
                        }
                    }
                }
            }
            .overlay {
                if suggestions != nil, shortcuts.isEmpty, visibleSuggestions.isEmpty {
                    ContentUnavailableViewCompat(title: "No Shortcuts", systemImage: "terminal")
                }
            }
            .navigationTitle("Shortcuts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        editing = TerminalShortcut()
                    } label: {
                        Label("New Shortcut", systemImage: "plus")
                    }
                    .disabled(editMode.isEditing)
                }
            }
            .toolbarItemCompat(isPresent: !shortcuts.isEmpty, placement: .navigationBarLeading) {
                EditButton()
            }
            .environment(\.editMode, $editMode)
            .onChangeCompat(of: shortcuts.isEmpty) { isEmpty in
                if isEmpty {
                    editMode = .inactive
                }
            }
            .sheet(item: $editing) { shortcut in
                WithPerceptionTracking {
                    let isNew = !sessionManager.shortcuts.contains { $0.id == shortcut.id }
                    NavigationStackCompat {
                        ShortcutEditorView(
                            shortcut: shortcut,
                            isNew: isNew
                        ) { saved in
                            do {
                                let stored: TerminalShortcut = if sessionManager.shortcuts.contains(where: { $0.id == saved.id }) {
                                    try await services.perform(
                                        TabShortcutUpdateOperation.self,
                                        input: .replace(saved)
                                    )
                                } else {
                                    try await services.perform(
                                        TabShortcutAddOperation.self,
                                        input: .value(saved)
                                    )
                                }
                                return sessionManager.shortcuts.contains(stored)
                            } catch {
                                alert = AlertState(String(localized: "Shortcuts"), errorMessage: error.diagnosticMessage)
                                return false
                            }
                        }
                    }
                }
            }
            .alert($alert)
            .task { await loadSuggestions() }
        }
    }

    private func loadSuggestions() async {
        do {
            let output = try await services.perform(
                TabShortcutListOperation.self,
                input: .init(includeSuggested: true, suggestedOnly: true, excludingConfiguredSuggestions: false)
            )
            suggestions = output.suggested ?? []
        } catch {
            guard !Task.isCancelled else { return }
            alert = AlertState(String(localized: "Couldn’t Load Suggestions"), errorMessage: error.diagnosticMessage, actions: [
                .init(label: String(localized: "Retry"), role: nil) {
                    Task { await loadSuggestions() }
                },
            ])
        }
    }

    private func row(_ shortcut: TerminalShortcut) -> some View {
        let directory = shortcut.directory.trimmingCharacters(in: .whitespaces)
        let command = shortcut.command
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "; ")
        return Button {
            if !editMode.isEditing {
                editing = shortcut
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: shortcut.symbolName)
                    .font(.body)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: shortcut.name)
                        .foregroundStyle(.primary)
                    if !directory.isEmpty || !command.isEmpty {
                        HStack(spacing: 6) {
                            if !directory.isEmpty {
                                codeChip(directory)
                            }
                            if !directory.isEmpty, !command.isEmpty {
                                Text(verbatim: "·")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            if !command.isEmpty {
                                codeChip(command)
                            }
                        }
                    }
                }
            }
        }
        .tint(.primary)
    }

    private func codeChip(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.footnote.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

private struct ShortcutEditorView: View {
    @State var shortcut: TerminalShortcut
    let isNew: Bool
    let onSave: (TerminalShortcut) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var isSaving = false

    var body: some View {
        Form {
            Section("Name") {
                TextField("Name", text: $shortcut.name)
            }
            Section("Icon") {
                NavigationLink {
                    SymbolPickerView(selection: $shortcut.symbolName)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: shortcut.symbolName)
                            .frame(width: 28)
                        Text(verbatim: shortcut.symbolName)
                            .font(.body.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section("Directory") {
                TextField("Directory", text: $shortcut.directory, prompt: Text(verbatim: "~"))
                    .font(.body.monospaced())
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
            }
            Section("Command") {
                CodeEditor(text: $shortcut.command, textStyle: .body)
                    .frame(minHeight: 120)
            }
        }
        .navigationTitle(isNew ? "New Shortcut" : "Edit Shortcut")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isNew ? "Add" : "Save") {
                    guard !isSaving else { return }
                    isSaving = true
                    Task {
                        let succeeded = await onSave(shortcut)
                        isSaving = false
                        if succeeded {
                            dismiss()
                        }
                    }
                }
                .disabled(isSaving || shortcut.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}
