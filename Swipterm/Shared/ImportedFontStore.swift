import CoreText
import Foundation
import Perception
#if os(iOS)
    import UIKit
#endif

@Perceptible
final class ImportedFontStore {
    private(set) var fonts: [ImportedFont] = []
    private(set) var unavailable: [UnavailableFont] = []

    private let files = ImportedFontFiles()
    @PerceptionIgnored private var bootstrapTask: Task<Void, any Error>?
    private let settings: AppSettings

    init(settings: AppSettings) {
        self.settings = settings
    }

    static var systemFontFamilies: [String] {
        #if os(iOS)
            UIFont.familyNames
        #else
            CTFontManagerCopyAvailableFontFamilyNames() as? [String] ?? []
        #endif
    }

    static func monospaceFontFamilies() -> [String] {
        systemFontFamilies
            .filter { family in
                #if os(iOS)
                    return UIFont.fontNames(forFamilyName: family).contains { name in
                        UIFont(name: name, size: 12)?.fontDescriptor.symbolicTraits.contains(.traitMonoSpace) == true
                    }
                #else
                    let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family] as CFDictionary)
                    let faces = CTFontDescriptorCreateMatchingFontDescriptors(descriptor, nil) as? [CTFontDescriptor] ?? []
                    return faces.contains { CTFontGetSymbolicTraits(CTFontCreateWithFontDescriptor($0, 12, nil)).contains(.traitMonoSpace) }
                #endif
            }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    func bootstrap() async throws {
        if let bootstrapTask {
            try await bootstrapTask.value
            return
        }
        let task = Task {
            do {
                (fonts, unavailable) = try await Trace.span("ImportedFontStore.load", layer: "store") {
                    try await files.load()
                }
                for failure in unavailable {
                    AlertState.report(String(localized: "Couldn’t Load Font"), error: failure)
                }
            } catch {
                bootstrapTask = nil
                throw error
            }
        }
        bootstrapTask = task
        try await task.value
    }

    @discardableResult
    func importFile(from sourceURL: URL) async throws -> ImportedFont {
        try await bootstrap()
        return try await Trace.span("ImportedFontStore.importFile", layer: "store", inputs: [
            TraceAttribute("file", .string(sourceURL.lastPathComponent)),
        ]) {
            do {
                let font = try await files.install(from: sourceURL)
                fonts.append(font)
                fonts.sort { $0.familyName.localizedCaseInsensitiveCompare($1.familyName) == .orderedAscending }
                Trace.target("font", id: font.fileURL.lastPathComponent, name: font.familyName)
                return font
            } catch let failure as UnavailableFont {
                unavailable.append(failure)
                throw failure
            }
        }
    }

    func delete(_ url: URL) async throws {
        try await Trace.span("ImportedFontStore.delete", layer: "store", inputs: [
            TraceAttribute("file", .string(url.lastPathComponent)),
        ]) {
            let font = fonts.first { $0.fileURL == url }
            let family = settings.fontFamily
            let resetsFamily = font?.familyName == family && !fonts.contains { $0.fileURL != url && $0.familyName == family }
            if resetsFamily {
                Trace.decision("reset_active_font", outcome: "true", inputs: [TraceAttribute("family", .string(family))])
                try settings.setFontFamily("")
            }
            do {
                try await files.remove(url, registered: font != nil)
            } catch let failure as UnavailableFont {
                fonts.removeAll { $0.fileURL == url }
                unavailable.append(failure)
                throw failure
            } catch let removalError {
                if resetsFamily, settings.fontFamily.isEmpty {
                    do {
                        try settings.setFontFamily(family)
                    } catch {
                        throw CocoaError(.fileWriteUnknown, userInfo: [
                            NSFilePathErrorKey: url.path,
                            NSLocalizedDescriptionKey: removalError.diagnosticMessage,
                            NSDebugDescriptionErrorKey: "Could not restore the font family \(family)",
                            NSUnderlyingErrorKey: error,
                        ])
                    }
                }
                throw removalError
            }
            fonts.removeAll { $0.fileURL == url }
            unavailable.removeAll { $0.fileURL == url }
        }
    }
}

nonisolated struct ImportedFont: Identifiable, Hashable, Sendable {
    var id: URL { fileURL }

    let fileURL: URL
    let familyName: String
}

nonisolated struct UnavailableFont: Identifiable, OperationFailure {
    var id: URL { fileURL }
    let fileURL: URL
    let reason: String

    var errorCode: String { "font_unavailable" }
    var errorDescription: String? { "\(fileURL.path)\n\(reason)" }
}

private actor ImportedFontFiles {
    private let directory = AppDatabase.dataDirectory.appendingPathComponent("Fonts", isDirectory: true)

    func load() throws -> ([ImportedFont], [UnavailableFont]) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        var fonts: [ImportedFont] = []
        var unavailable: [UnavailableFont] = []
        for url in urls {
            do {
                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
                try fonts.append(register(url))
            } catch {
                unavailable.append(UnavailableFont(fileURL: url, reason: error.diagnosticMessage))
            }
        }
        fonts.sort { $0.familyName.localizedCaseInsensitiveCompare($1.familyName) == .orderedAscending }
        return (fonts, unavailable)
    }

    func install(from sourceURL: URL) throws -> ImportedFont {
        let data = try sourceURL.withSecurityScopedAccess {
            try Data(contentsOf: sourceURL)
        }
        let destination = uniqueDestination(basedOn: sourceURL)
        try data.write(to: destination, options: .atomic)
        do {
            return try register(destination)
        } catch let registrationError {
            do {
                try FileManager.default.removeItem(at: destination)
            } catch {
                throw UnavailableFont(fileURL: destination, reason: "\(registrationError.diagnosticMessage)\nRemoving the unregistered font file: \(error.diagnosticMessage)")
            }
            throw registrationError
        }
    }

    func remove(_ url: URL, registered: Bool) throws {
        if registered {
            try unregister(url)
        }
        do {
            try FileManager.default.removeItem(at: url)
        } catch let removalError {
            guard registered else { throw removalError }
            do {
                _ = try register(url)
            } catch {
                throw UnavailableFont(fileURL: url, reason: "\(removalError.diagnosticMessage)\nRegistering the font again: \(error.diagnosticMessage)")
            }
            throw removalError
        }
    }

    private func register(_ url: URL) throws -> ImportedFont {
        var error: Unmanaged<CFError>?
        guard CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) else {
            if let error { throw error.takeRetainedValue() as Error }
            throw CocoaError(.fileReadCorruptFile, userInfo: [
                NSFilePathErrorKey: url.path,
                NSDebugDescriptionErrorKey: "CTFontManagerRegisterFontsForURL returned false without a CFError",
            ])
        }
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let descriptor = descriptors.first,
              let familyName = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String, !familyName.isEmpty
        else {
            try unregister(url)
            throw CocoaError(.fileReadCorruptFile, userInfo: [
                NSFilePathErrorKey: url.path,
                NSDebugDescriptionErrorKey: "Core Text did not provide a family name for the first font descriptor",
            ])
        }
        return ImportedFont(fileURL: url, familyName: familyName)
    }

    private func unregister(_ url: URL) throws {
        var error: Unmanaged<CFError>?
        guard CTFontManagerUnregisterFontsForURL(url as CFURL, .process, &error) else {
            if let error { throw error.takeRetainedValue() as Error }
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSFilePathErrorKey: url.path,
                NSDebugDescriptionErrorKey: "CTFontManagerUnregisterFontsForURL returned false without a CFError",
            ])
        }
    }

    private func uniqueDestination(basedOn sourceURL: URL) -> URL {
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let pathExtension = sourceURL.pathExtension
        var candidate = directory.appendingPathComponent(sourceURL.lastPathComponent)
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let name = pathExtension.isEmpty ? "\(baseName) (\(counter))" : "\(baseName) (\(counter)).\(pathExtension)"
            candidate = directory.appendingPathComponent(name)
            counter += 1
        }
        return candidate
    }
}
