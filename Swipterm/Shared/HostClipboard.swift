import Foundation
import SwiptermKit
import UIKit
import UniformTypeIdentifiers

private nonisolated struct ClipboardError: LocalizedError {
    let errorDescription: String?
}

final nonisolated class HostClipboard: LinuxClipboard, @unchecked Sendable {
    private static let plainTextMIMEs = [
        "text/plain;charset=utf-8",
        "UTF8_STRING",
        "text/plain",
        "STRING",
        "TEXT",
    ]

    private let lock = NSLock()
    private weak var runtime: LinuxRuntime?
    private var lastObservedChangeCount = -1
    private var isWritingFromGuest = false

    init() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            UIPasteboard.changedNotification,
            UIPasteboard.removedNotification,
            UIApplication.willEnterForegroundNotification,
            UIApplication.didBecomeActiveNotification,
        ]
        for name in names {
            center.addObserver(forName: name, object: nil, queue: nil) { _ in
                self.syncOffers(force: false)
            }
        }
    }

    func attach(to runtime: LinuxRuntime) {
        lock.withLock {
            self.runtime = runtime
            lastObservedChangeCount = -1
        }
        syncOffers(force: true)
    }

    func detach(from runtime: LinuxRuntime) {
        lock.withLock {
            if self.runtime === runtime {
                self.runtime = nil
            }
        }
    }

    func syncOffers(force: Bool) {
        let pasteboard = UIPasteboard.general
        let changeCount = pasteboard.changeCount
        let target: LinuxRuntime? = lock.withLock {
            guard !isWritingFromGuest, let runtime else { return nil }
            if !force, changeCount == lastObservedChangeCount {
                return nil
            }
            lastObservedChangeCount = changeCount
            return runtime
        }
        guard let target else { return }
        let mimes = Self.offeredMIMETypes(from: pasteboard)
        do {
            try target.setClipboardOffers(mimes)
        } catch {
            let isCurrent = lock.withLock {
                guard runtime === target, lastObservedChangeCount == changeCount else { return false }
                lastObservedChangeCount = -1
                return true
            }
            if isCurrent {
                AlertState.report(String(localized: "Couldn’t Sync Clipboard"), error: error, context: "LinuxRuntime.setClipboardOffers")
            }
        }
    }

    func read(mime: String) throws -> Data? {
        do {
            return try Self.data(for: mime)
        } catch {
            if lock.withLock({ runtime != nil }) {
                AlertState.report(String(localized: "Couldn’t Read Clipboard"), error: error, context: "Reading \(mime) from UIPasteboard")
            }
            throw error
        }
    }

    private static func data(for mime: String) throws -> Data? {
        let pasteboard = UIPasteboard.general
        if Self.plainTextMIMEs.contains(mime) || mime.hasPrefix("text/plain") {
            if pasteboard.hasStrings, let string = pasteboard.string {
                return Data(string.utf8)
            }
            if pasteboard.hasURLs, let url = pasteboard.url {
                return Data(url.absoluteString.utf8)
            }
            if let data = try Self.loadProviderData(from: pasteboard.itemProviders, conformingTo: .plainText) {
                return data
            }
            return nil
        }

        if mime == "text/html" {
            if let data = try Self.loadProviderData(from: pasteboard.itemProviders, conformingTo: .html) {
                return data
            }
            if let raw = pasteboard.data(forPasteboardType: UTType.html.identifier) {
                return raw
            }
            if let text = pasteboard.value(forPasteboardType: UTType.html.identifier) as? String {
                return Data(text.utf8)
            }
            return nil
        }

        if mime == "image/png" {
            let providers = pasteboard.itemProviders
            if let png = try Self.loadProviderData(from: providers, exactType: .png) {
                return png
            }
            if let png = pasteboard.data(forPasteboardType: UTType.png.identifier) {
                return png
            }
            let rawImage = try Self.loadProviderData(from: providers, conformingTo: .image)
            if let rawImage, let image = UIImage(data: rawImage) {
                return try HostPasteStaging.normalizedPNGData(for: image)
            }
            if let image = pasteboard.image {
                return try HostPasteStaging.normalizedPNGData(for: image)
            }
            if let rawImage {
                throw CocoaError(.fileReadCorruptFile, userInfo: [
                    NSDebugDescriptionErrorKey: "UIImage(data:) could not decode the clipboard image (\(rawImage.count) bytes)",
                ])
            }
            return nil
        }

        let targetType: UTType? = switch mime {
        case "image/jpeg": .jpeg
        case "image/gif": .gif
        case "image/webp": .webP
        case "image/svg+xml": .svg
        default: nil
        }
        if let targetType {
            if let data = try Self.loadProviderData(from: pasteboard.itemProviders, exactType: targetType) {
                return data
            }
            if let data = pasteboard.data(forPasteboardType: targetType.identifier) {
                return data
            }
        }
        return nil
    }

    func write(_ items: [LinuxClipboardItem]) {
        var representation: [String: Any] = [:]
        for item in items {
            if Self.plainTextMIMEs.contains(item.mime) || item.mime.hasPrefix("text/plain") {
                if representation[UTType.utf8PlainText.identifier] == nil {
                    representation[UTType.utf8PlainText.identifier] = String(decoding: item.data, as: UTF8.self)
                }
            } else if item.mime == "text/html" {
                representation[UTType.html.identifier] = item.data
            } else if item.mime == "image/png" {
                representation[UTType.png.identifier] = item.data
            } else if item.mime == "image/jpeg" {
                representation[UTType.jpeg.identifier] = item.data
            } else if item.mime == "image/gif" {
                representation[UTType.gif.identifier] = item.data
            } else if item.mime == "image/webp" {
                representation[UTType.webP.identifier] = item.data
            } else if item.mime == "image/svg+xml" {
                representation[UTType.svg.identifier] = item.data
            }
        }

        if representation.isEmpty, !items.isEmpty {
            return
        }
        do {
            try replaceItems(representation.isEmpty ? [] : [representation])
        } catch {
            AlertState.report(String(localized: "Couldn’t Update Clipboard"), error: error)
        }
    }

    @discardableResult
    func replaceItems(_ items: [[String: Any]], localOnly: Bool = false) throws -> Int {
        let pasteboard = UIPasteboard.general
        let previousCount = pasteboard.changeCount
        lock.withLock {
            isWritingFromGuest = true
        }
        pasteboard.setItems(items, options: localOnly ? [.localOnly: true] : [:])
        let updatedCount = pasteboard.changeCount
        let actualCount = pasteboard.numberOfItems
        let succeeded = actualCount == items.count && (items.isEmpty || updatedCount != previousCount)
        lock.withLock {
            isWritingFromGuest = false
            lastObservedChangeCount = succeeded ? updatedCount : -1
        }
        guard succeeded else {
            throw ClipboardError(errorDescription: "UIPasteboard.changeCount: \(previousCount) → \(updatedCount)\nUIPasteboard.numberOfItems: \(actualCount) (expected \(items.count))")
        }
        return updatedCount
    }

    func writePlainTextFromDevice(_ text: String) {
        do {
            try replaceItems([[UTType.utf8PlainText.identifier: text]])
            syncOffers(force: true)
        } catch {
            AlertState.report(String(localized: "Couldn’t Update Clipboard"), error: error)
        }
    }

    static func offeredMIMETypes(from pasteboard: UIPasteboard) -> [String] {
        let types = pasteboard.types.compactMap(UTType.init)

        var mimes: [String] = []
        let hasText = pasteboard.hasStrings
            || pasteboard.hasURLs
            || types.contains { $0.conforms(to: .text) || $0.conforms(to: .url) }
        if hasText {
            mimes.append(contentsOf: plainTextMIMEs)
        }
        if types.contains(where: { $0.conforms(to: .html) }) {
            mimes.append("text/html")
        }
        let hasImage = pasteboard.hasImages || types.contains { $0.conforms(to: .image) }
        if hasImage {
            mimes.append("image/png")
            if types.contains(where: { $0.conforms(to: .jpeg) }) {
                mimes.append("image/jpeg")
            }
            if types.contains(where: { $0.conforms(to: .gif) }) {
                mimes.append("image/gif")
            }
            if types.contains(where: { $0.conforms(to: .webP) }) {
                mimes.append("image/webp")
            }
            if types.contains(where: { $0.conforms(to: .svg) }) {
                mimes.append("image/svg+xml")
            }
        }
        return mimes
    }

    private static func loadProviderData(from providers: [NSItemProvider], exactType: UTType) throws -> Data? {
        let provider = providers.first { provider in
            provider.registeredTypeIdentifiers.contains { UTType($0) == exactType }
        }
        return try provider.map { try loadDataSynchronously(from: $0, typeIdentifier: exactType.identifier) }
    }

    private static func loadProviderData(from providers: [NSItemProvider], conformingTo target: UTType) throws -> Data? {
        for provider in providers {
            if let identifier = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: target) == true }) {
                return try loadDataSynchronously(from: provider, typeIdentifier: identifier)
            }
        }
        return nil
    }

    private static func loadDataSynchronously(from provider: NSItemProvider, typeIdentifier: String) throws -> Data {
        final class Box: @unchecked Sendable {
            var result: Result<Data, any Error>?
        }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        _ = provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, error in
            box.result = Result {
                if let error { throw error }
                guard let data else {
                    throw CocoaError(.fileReadUnknown, userInfo: [
                        NSDebugDescriptionErrorKey: "NSItemProvider.loadDataRepresentation returned no data for \(typeIdentifier)",
                    ])
                }
                return data
            }
            semaphore.signal()
        }
        semaphore.wait()
        return try box.result!.get()
    }
}

final nonisolated class HostPasteStaging: @unchecked Sendable {
    static let guestDirectory = "/run/host/paste"
    static var hostDirectory: URL {
        let temporaryDirectory = if case let .shared(shared) = ContainerPlatform.macOSSupport?.storage {
            shared.appendingPathComponent("tmp", isDirectory: true)
        } else {
            FileManager.default.temporaryDirectory
        }
        return temporaryDirectory.appendingPathComponent("SwiptermPaste", isDirectory: true)
    }

    private static let staleFileAge: TimeInterval = 24 * 60 * 60
    private static let linuxNativeImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "svg",
    ]

    enum Source: @unchecked Sendable {
        case file(URL)
        case provider(NSItemProvider, UTType)

        init?(provider: NSItemProvider) {
            guard let type = HostPasteStaging.stageableType(of: provider) else { return nil }
            self = .provider(provider, type)
        }
    }

    private let lock = NSLock()
    private weak var runtime: LinuxRuntime?
    private var usesVirtioFS = true
    private var reservedNames: Set<String> = []

    func attach(to runtime: LinuxRuntime, usesVirtioFS: Bool) {
        lock.withLock {
            self.runtime = runtime
            self.usesVirtioFS = usesVirtioFS
        }
    }

    func detach(from runtime: LinuxRuntime) {
        lock.withLock {
            if self.runtime === runtime {
                self.runtime = nil
                usesVirtioFS = true
            }
        }
    }

    static func prepareHostDirectory() throws {
        let directory = hostDirectory
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        let cutoff = Date().addingTimeInterval(-staleFileAge)
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) {
            if let date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, date < cutoff {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    static func removeAllFiles() throws {
        do {
            try FileManager.default.removeItem(at: hostDirectory)
        } catch CocoaError.fileNoSuchFile {}
    }

    static func hasPasteboardContent() -> Bool {
        let pasteboard = UIPasteboard.general
        if pasteboard.hasStrings || pasteboard.hasURLs || pasteboard.hasImages {
            return true
        }
        if pasteboard.contains(pasteboardTypes: [UTType.fileURL.identifier]) {
            return true
        }
        return stageableType(among: pasteboard.types.compactMap(UTType.init)) != nil
    }

    static func stageableType(of provider: NSItemProvider) -> UTType? {
        if #available(iOS 16, *) {
            return provider.registeredContentTypesForOpenInPlace.first ?? stageableType(among: provider.registeredContentTypes)
        }
        return provider.registeredTypeIdentifiers(fileOptions: .openInPlace).lazy.compactMap { UTType($0) }.first
            ?? stageableType(among: provider.registeredTypeIdentifiers.compactMap { UTType($0) })
    }

    private static func stageableType(among types: [UTType]) -> UTType? {
        if types.contains(where: { $0.conforms(to: .text) }) {
            return nil
        }
        if let image = types.first(where: { $0.conforms(to: .image) }) {
            return image
        }
        return types.first { $0.conforms(to: .data) && !$0.conforms(to: .url) }
    }

    static func plainText(string: String?, urls: [URL]) -> String? {
        let nonFileURLs = urls.filter { url in
            !url.isFileURL && (string.map { !urlSpellsString($0, url) } ?? true)
        }
        if !nonFileURLs.isEmpty {
            return nonFileURLs.map(\.absoluteString).joined(separator: " ")
        }
        guard let string, !string.isEmpty else { return nil }
        return string
    }

    static func fileURLs(in pasteboard: UIPasteboard) throws -> [URL] {
        var result: [URL] = []
        if pasteboard.hasURLs, let urls = pasteboard.urls {
            result.append(contentsOf: urls.filter(\.isFileURL))
        }
        if result.isEmpty, pasteboard.contains(pasteboardTypes: [UTType.fileURL.identifier]) {
            for item in pasteboard.items {
                guard let raw = item[UTType.fileURL.identifier] else { continue }
                if let url = raw as? URL, url.isFileURL {
                    result.append(url)
                } else if let data = raw as? Data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL {
                    result.append(url)
                } else if let str = raw as? String, let url = URL(string: str), url.isFileURL {
                    result.append(url)
                } else {
                    throw CocoaError(.fileReadCorruptFile, userInfo: [
                        NSDebugDescriptionErrorKey: "UIPasteboard returned an invalid \(UTType.fileURL.identifier) value of type \(type(of: raw))",
                    ])
                }
            }
        }
        return result
    }

    static func normalizedPNGData(for image: UIImage) throws -> Data {
        if image.imageOrientation == .up, let data = image.pngData() {
            return data
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        guard let data = rendered.pngData() else {
            throw ClipboardError(errorDescription: "UIImage.pngData() returned nil")
        }
        return data
    }

    @MainActor
    func stage(_ sources: [Source], progress: Progress, completion: @escaping @MainActor (Result<String, any Error>) -> Void) {
        do {
            try Self.prepareHostDirectory()
        } catch {
            completion(.failure(error))
            return
        }
        let expectedRuntime = lock.withLock { runtime }
        progress.totalUnitCount = Int64(sources.count)
        var paths = [String?](repeating: nil, count: sources.count)
        var errors: [any Error] = []
        var pending = sources.count
        let receive: @MainActor @Sendable (Int, Result<String, any Error>) -> Void = { [self] index, result in
            switch result {
            case let .success(path): paths[index] = path
            case let .failure(error): errors.append(error)
            }
            pending -= 1
            guard pending == 0 else { return }
            let staged = paths.compactMap(\.self)
            let failures = errors
            Task {
                do {
                    let text = try await publish(staged, errors: failures, expectedRuntime: expectedRuntime, progress: progress)
                    completion(.success(text))
                } catch {
                    completion(.failure(error))
                }
            }
        }
        for (index, source) in sources.enumerated() {
            let itemProgress = Progress(totalUnitCount: 100, parent: progress, pendingUnitCount: 1)
            switch source {
            case let .file(url):
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    let result = Result {
                        try url.withSecurityScopedAccess {
                            try stageSingleSourceFile(at: url, suggestedName: url.lastPathComponent, type: nil, progress: itemProgress)
                        }
                    }
                    Task { @MainActor in receive(index, result) }
                }
            case let .provider(provider, type):
                let suggestedName = provider.suggestedName
                let loadProgress = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { [self] url, error in
                    let copyProgress = Progress(totalUnitCount: 0, parent: itemProgress, pendingUnitCount: 10)
                    let result = Result {
                        if let error { throw error }
                        guard let url else {
                            throw CocoaError(.fileReadUnknown, userInfo: [
                                NSDebugDescriptionErrorKey: "NSItemProvider.loadFileRepresentation returned no file for \(type.identifier)",
                            ])
                        }
                        return try stageSingleSourceFile(at: url, suggestedName: suggestedName, type: type, progress: copyProgress)
                    }
                    Task { @MainActor in receive(index, result) }
                }
                itemProgress.addChild(loadProgress, withPendingUnitCount: 90)
            }
        }
    }

    @concurrent
    private func publish(_ staged: [String], errors: [any Error], expectedRuntime: LinuxRuntime?, progress: Progress) async throws -> String {
        let target = lock.withLock { usesVirtioFS ? nil : expectedRuntime }
        var published: [String] = []
        do {
            guard !progress.isCancelled else { throw CocoaError(.userCancelled) }
            if let first = errors.first {
                if errors.count == 1 { throw first }
                throw ClipboardError(errorDescription: errors.map(\.diagnosticMessage).joined(separator: "\n"))
            }
            guard lock.withLock({ runtime === expectedRuntime }) else { throw ContainerError.noMachine }
            if let target {
                for path in staged {
                    guard !progress.isCancelled else { throw CocoaError(.userCancelled) }
                    let file = Self.hostDirectory.appendingPathComponent((path as NSString).lastPathComponent)
                    try await target.fileSystem.writeFile(path, contents: Data(contentsOf: file), permissions: 0o644)
                    published.append(path)
                }
            }
            guard !progress.isCancelled else { throw CocoaError(.userCancelled) }
            guard lock.withLock({ runtime === expectedRuntime }) else { throw ContainerError.noMachine }
            return staged.joined(separator: " ")
        } catch {
            if let target {
                for path in published {
                    do {
                        try await target.fileSystem.removeFile(path)
                    } catch let error as LinuxError where error == .ENOENT {
                    } catch {
                        AlertState.report(String(localized: "Couldn’t Delete File"), error: error, context: "Removing \(path) from the Linux container")
                    }
                }
            }
            for path in staged {
                Self.removeStagedFile(at: Self.hostDirectory.appendingPathComponent((path as NSString).lastPathComponent))
            }
            throw error
        }
    }

    private static func removeStagedFile(at url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
        } catch {
            AlertState.report(String(localized: "Couldn’t Delete File"), error: error)
        }
    }

    private func stageSingleSourceFile(at sourceURL: URL, suggestedName: String?, type: UTType?, progress: Progress) throws -> String {
        let resourceValues = try sourceURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        if resourceValues.isDirectory == true {
            throw POSIXError(EISDIR, operation: "stage clipboard file", path: sourceURL.path)
        }
        guard let size = resourceValues.fileSize else {
            throw CocoaError(.fileReadUnknown, userInfo: [
                NSFilePathErrorKey: sourceURL.path,
                NSDebugDescriptionErrorKey: "URL.resourceValues returned no fileSize for the clipboard file",
            ])
        }
        var resolvedType = type
        if resolvedType == nil, !sourceURL.pathExtension.isEmpty {
            resolvedType = UTType(filenameExtension: sourceURL.pathExtension)
        }
        let (baseName, rawExtension) = Self.splitFileName(suggestedName ?? sourceURL.lastPathComponent, type: resolvedType)
        let lowerExt = rawExtension.lowercased()
        let isImage = (resolvedType?.conforms(to: .image) ?? false)
            || UTType(filenameExtension: lowerExt)?.conforms(to: .image) == true
        progress.totalUnitCount = Int64(size)
        if isImage, !Self.linuxNativeImageExtensions.contains(lowerExt) {
            guard let image = try UIImage(data: Data(contentsOf: sourceURL)) else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [
                    NSFilePathErrorKey: sourceURL.path,
                    NSDebugDescriptionErrorKey: "UIImage(data:) could not decode the clipboard image (\(size) bytes)",
                ])
            }
            let png = try Self.normalizedPNGData(for: image)
            return try storeFile(name: baseName, extension: "png") { destination in
                try png.write(to: destination, options: .atomic)
                progress.completedUnitCount = progress.totalUnitCount
            }
        }
        return try storeFile(name: baseName, extension: rawExtension) { destination in
            try Self.copyFile(from: sourceURL, to: destination, progress: progress)
        }
    }

    private static func copyFile(from source: URL, to destination: URL, progress: Progress) throws {
        if progress.isCancelled {
            throw CocoaError(.userCancelled)
        }
        if clonefile(source.path, destination.path, 0) == 0 {
            progress.completedUnitCount = progress.totalUnitCount
            return
        }
        let input = try FileHandle(forReadingFrom: source)
        try Data().write(to: destination, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: destination)
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            if progress.isCancelled {
                throw CocoaError(.userCancelled)
            }
            try output.write(contentsOf: chunk)
            progress.completedUnitCount += Int64(chunk.count)
        }
        try output.close()
        try input.close()
    }

    private func storeFile(name: String, extension fileExtension: String, write: (URL) throws -> Void) throws -> String {
        let cleanName = name.isEmpty ? "file" : Self.shellSafeName(name)
        let suffix = fileExtension.isEmpty ? "" : "." + Self.shellSafeName(fileExtension)
        let directory = Self.hostDirectory
        let fileName: String = lock.withLock {
            let stamp = Int(Date().timeIntervalSince1970)
            var candidate = "\(cleanName)-\(stamp)\(suffix)"
            var counter = 1
            while reservedNames.contains(candidate)
                || FileManager.default.fileExists(atPath: directory.appendingPathComponent(candidate).path)
            {
                candidate = "\(cleanName)-\(stamp)-\(counter)\(suffix)"
                counter += 1
            }
            reservedNames.insert(candidate)
            return candidate
        }
        defer {
            lock.withLock { _ = reservedNames.remove(fileName) }
        }
        let destination = directory.appendingPathComponent(fileName)
        do {
            try write(destination)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o644, .modificationDate: Date()],
                ofItemAtPath: destination.path
            )
            return Self.guestDirectory + "/" + fileName
        } catch {
            Self.removeStagedFile(at: destination)
            throw error
        }
    }

    private static func splitFileName(_ fileName: String, type: UTType?) -> (name: String, extension: String) {
        let fileName = fileName as NSString
        let ext = fileName.pathExtension
        if ext.isEmpty {
            return (fileName as String, type?.preferredFilenameExtension ?? "")
        }
        return (fileName.deletingPathExtension, ext)
    }

    private static func shellSafeName(_ name: String) -> String {
        String(name.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" ? $0 : "_" })
    }

    private static func urlSpellsString(_ string: String, _ url: URL) -> Bool {
        let lhs = (url.absoluteString.removingPercentEncoding ?? url.absoluteString).trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = (string.removingPercentEncoding ?? string).trimmingCharacters(in: .whitespacesAndNewlines)
        return lhs == rhs
    }
}
