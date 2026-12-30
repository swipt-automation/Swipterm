import Perception
import SwiftUI
import UniformTypeIdentifiers

struct FontPickerView: View {
    @Environment(\.appServices) private var services
    @Environment(ImportedFontStore.self) private var fontStore
    @State private var families: [String] = []
    @State private var searchText = ""
    @State private var showFileImporter = false
    @State private var alert: AlertState?
    @State private var editMode: EditMode = .inactive
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        WithPerceptionTracking {
            let selection = services.settings.fontFamily
            List {
                if searchText.isEmpty {
                    Section {
                        familyRow(name: "", selection: selection, label: Text("Follow Theme"))
                    }
                    if hasImportedFonts {
                        Section("Imported") {
                            ForEach(fontStore.fonts) { font in
                                familyRow(name: font.familyName, selection: selection, label: Text(font.familyName))
                            }
                            .onDelete { offsets in
                                let targets = offsets.map { fontStore.fonts[$0].fileURL }
                                Task { await deleteImported(targets) }
                            }
                            ForEach(fontStore.unavailable) { failure in
                                Button {
                                    alert = AlertState(String(localized: "Couldn’t Load Font"), errorMessage: failure.diagnosticMessage, actions: [
                                        .init(label: String(localized: "Delete"), role: .destructive) {
                                            Task { await deleteImported([failure.fileURL]) }
                                        },
                                    ])
                                } label: {
                                    Label(failure.fileURL.lastPathComponent, systemImage: "exclamationmark.triangle")
                                }
                            }
                            .onDelete { offsets in
                                let targets = offsets.map { fontStore.unavailable[$0].fileURL }
                                Task { await deleteImported(targets) }
                            }
                        }
                    }
                    ForEach(grouped, id: \.letter) { letter, families in
                        Section(letter) {
                            ForEach(families, id: \.self) { family in
                                familyRow(name: family, selection: selection, label: Text(family))
                            }
                        }
                    }
                } else {
                    Section("Fonts") {
                        ForEach(filteredFamilies, id: \.self) { family in
                            familyRow(name: family, selection: selection, label: Text(family))
                        }
                    }
                }
            }
            .searchable(text: $searchText)
            .navigationTitle("Font")
            .navigationBarTitleDisplayMode(.inline)
            .environment(\.editMode, $editMode)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            showFileImporter = true
                        } label: {
                            Label("Import from File", systemImage: "doc.badge.plus")
                        }
                        if hasImportedFonts {
                            Button {
                                withAnimation {
                                    editMode = editMode.isEditing ? .inactive : .active
                                }
                            } label: {
                                Label(editMode.isEditing ? "Done" : "Manage Imported Fonts", systemImage: "slider.horizontal.3")
                            }
                        }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                }
            }
            .alert($alert)
            .task { await loadFonts() }
            .onChangeCompat(of: fontStore.fonts, initial: true) { _ in
                families = ImportedFontStore.monospaceFontFamilies()
            }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.font], allowsMultipleSelection: true) { result in
                Task {
                    do {
                        let urls = try result.get()
                        _ = try await services.perform(
                            FontImportOperation.self,
                            input: .init(sources: urls.map(FontImportOperation.Source.hostURL), activate: false)
                        )
                    } catch {
                        alert = AlertState(String(localized: "Couldn’t Update Fonts"), errorMessage: error.diagnosticMessage)
                    }
                }
            }
        }
    }

    private var hasImportedFonts: Bool {
        !fontStore.fonts.isEmpty || !fontStore.unavailable.isEmpty
    }

    private func loadFonts() async {
        do {
            _ = try await services.perform(FontBootstrapOperation.self)
        } catch {
            guard !Task.isCancelled else { return }
            alert = AlertState(String(localized: "Couldn’t Update Fonts"), errorMessage: error.diagnosticMessage, actions: [
                .init(label: String(localized: "Retry"), role: nil) {
                    Task { await loadFonts() }
                },
            ])
        }
    }

    private func familyRow(name: String, selection: String, label: Text) -> some View {
        Button {
            selectFont(name)
        } label: {
            HStack {
                label
                    .font(name.isEmpty ? .body : .custom(name, size: 17))
                    .foregroundStyle(.primary)
                Spacer()
                if selection == name {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func selectFont(_ name: String) {
        Task {
            do {
                _ = try await services.perform(
                    FontUseOperation.self,
                    input: .init(family: name.isEmpty ? "theme" : name)
                )
                dismiss()
            } catch {
                alert = AlertState(String(localized: "Couldn’t Update Fonts"), errorMessage: error.diagnosticMessage)
            }
        }
    }

    private var filteredFamilies: [String] {
        var seen = Set<String>()
        return (fontStore.fonts.map(\.familyName) + families)
            .filter { seen.insert($0).inserted && $0.localizedCaseInsensitiveContains(searchText) }
    }

    private var grouped: [(letter: String, families: [String])] {
        let imported = Set(fontStore.fonts.map(\.familyName))
        return Dictionary(grouping: families.filter { !imported.contains($0) }) { family in
            let first = family.prefix(1).uppercased()
            return first.first?.isLetter == true ? first : "#"
        }
        .sorted { $0.key < $1.key }
        .map { (letter: $0.key, families: $0.value) }
    }

    private func deleteImported(_ targets: [URL]) async {
        do {
            _ = try await services.perform(
                FontRemoveOperation.self,
                input: .init(target: .urls(targets))
            )
            if !hasImportedFonts, editMode.isEditing {
                withAnimation { editMode = .inactive }
            }
        } catch {
            alert = AlertState(String(localized: "Couldn’t Update Fonts"), errorMessage: error.diagnosticMessage)
        }
    }
}
