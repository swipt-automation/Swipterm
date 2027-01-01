import Darwin
import Foundation
import SwiptermKit
import UniformTypeIdentifiers
#if os(iOS)
    import ObjectiveC
    import PhotosUI
    import QuickLook
    import UIKit
#endif

nonisolated enum ShareItem: Sendable {
    case file(URL)
    case url(URL)
}

nonisolated struct PickedPhotoProvider: @unchecked Sendable {
    let provider: NSItemProvider
}

#if os(iOS)
    nonisolated enum DocumentPickerMode: Sendable {
        case export([URL])
        case openFiles(allowsMultiple: Bool, contentTypes: [UTType] = [.item])
        case openFolder
    }

    @MainActor
    enum HostModalPresenter {
        private static var associatedCoordinatorKey: UInt8 = 0

        static func topViewController() throws -> UIViewController {
            guard UIApplication.shared.applicationState != .background else {
                throw OperationError(.missingPrecondition, "Swipterm is in the background")
            }
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
            let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
            guard var controller = window?.rootViewController else {
                throw OperationError(.missingPrecondition, "no active window")
            }
            while let presented = controller.presentedViewController, !presented.isBeingDismissed {
                controller = presented
            }
            return controller
        }

        static func share(_ items: [ShareItem]) async throws {
            let presenter = try topViewController()
            presenter.view.endEditing(true)
            let activityItems: [Any] = items.map { item in
                switch item {
                case let .file(url), let .url(url):
                    url
                }
            }
            let activity = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
            if let popover = activity.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
            let state = ModalContinuation<(any Error)?>()
            activity.completionWithItemsHandler = { _, _, _, error in
                MainActor.assumeIsolated {
                    state.finish(error)
                }
            }
            let dismissal = DismissalCoordinator {
                state.finish(nil)
            }
            objc_setAssociatedObject(activity, &associatedCoordinatorKey, dismissal, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            activity.presentationController?.delegate = dismissal
            defer { ModalPresentations.app.didDismiss(activity) }
            let error = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    state.attach(continuation)
                    ModalPresentations.app.present(activity, from: presenter)
                }
            } onCancel: {
                Task { @MainActor in
                    activity.presentingViewController?.dismiss(animated: true)
                    state.finish(CancellationError())
                }
            }
            if let error {
                throw error
            }
        }

        static func presentDocumentPicker(_ mode: DocumentPickerMode) async throws -> [URL]? {
            let presenter = try topViewController()
            presenter.view.endEditing(true)
            let picker: UIDocumentPickerViewController
            switch mode {
            case let .export(urls):
                picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
            case let .openFiles(allowsMultiple, contentTypes):
                picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes)
                picker.allowsMultipleSelection = allowsMultiple
            case .openFolder:
                picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
            }
            let state = ModalContinuation<Result<[URL]?, any Error>>()
            let coordinator = DocumentPickerCoordinator { urls in
                state.finish(.success(urls))
            }
            objc_setAssociatedObject(picker, &associatedCoordinatorKey, coordinator, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            picker.delegate = coordinator
            picker.presentationController?.delegate = coordinator
            defer { ModalPresentations.app.didDismiss(picker) }
            let result = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    state.attach(continuation)
                    ModalPresentations.app.present(picker, from: presenter)
                }
            } onCancel: {
                Task { @MainActor in
                    picker.presentingViewController?.dismiss(animated: true)
                    state.finish(.failure(CancellationError()))
                }
            }
            return try result.get()
        }

        static func presentPhotoPicker(allowsMultipleSelection: Bool) async throws -> [PickedPhotoProvider]? {
            let presenter = try topViewController()
            presenter.view.endEditing(true)
            var configuration = PHPickerConfiguration()
            configuration.selectionLimit = allowsMultipleSelection ? 0 : 1
            configuration.filter = .any(of: [.images, .videos])
            let picker = PHPickerViewController(configuration: configuration)
            let state = ModalContinuation<Result<[PickedPhotoProvider]?, any Error>>()
            let coordinator = PhotoPickerCoordinator { providers in
                state.finish(.success(providers))
            }
            objc_setAssociatedObject(picker, &associatedCoordinatorKey, coordinator, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            picker.delegate = coordinator
            picker.presentationController?.delegate = coordinator
            defer { ModalPresentations.app.didDismiss(picker) }
            let result = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    state.attach(continuation)
                    ModalPresentations.app.present(picker, from: presenter)
                }
            } onCancel: {
                Task { @MainActor in
                    picker.presentingViewController?.dismiss(animated: true)
                    state.finish(.failure(CancellationError()))
                }
            }
            return try result.get()
        }

        static func presentPreview(urls: [URL], cleanupDirectory: URL) throws -> AsyncStream<Void> {
            let presenter = try topViewController()
            presenter.view.endEditing(true)
            let controller = QLPreviewController()
            let (dismissed, continuation) = AsyncStream<Void>.makeStream()
            let coordinator = PreviewCoordinator(urls: urls, cleanupDirectory: cleanupDirectory, dismissal: continuation)
            objc_setAssociatedObject(controller, &associatedCoordinatorKey, coordinator, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            controller.dataSource = coordinator
            controller.delegate = coordinator
            controller.presentationController?.delegate = coordinator
            ModalPresentations.app.present(controller, from: presenter)
            return dismissed
        }
    }

    @MainActor
    private final class ModalContinuation<Value: Sendable> {
        private var continuation: CheckedContinuation<Value, Never>?
        private var resolved: Value?
        private var completed = false

        func attach(_ continuation: CheckedContinuation<Value, Never>) {
            if completed {
                let value = resolved!
                resolved = nil
                continuation.resume(returning: value)
            } else {
                self.continuation = continuation
            }
        }

        func finish(_ value: Value) {
            guard !completed else { return }
            completed = true
            if let continuation {
                self.continuation = nil
                continuation.resume(returning: value)
            } else {
                resolved = value
            }
        }
    }

    @MainActor
    private final class DismissalCoordinator: NSObject, UIAdaptivePresentationControllerDelegate {
        private var onDismiss: (() -> Void)?

        init(onDismiss: @escaping () -> Void) {
            self.onDismiss = onDismiss
        }

        func presentationControllerDidDismiss(_: UIPresentationController) {
            onDismiss?()
            onDismiss = nil
        }
    }

    @MainActor
    private final class DocumentPickerCoordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        private var completion: (([URL]?) -> Void)?

        init(completion: @escaping ([URL]?) -> Void) {
            self.completion = completion
        }

        private func finish(_ urls: [URL]?) {
            completion?(urls)
            completion = nil
        }

        func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(urls)
        }

        func documentPickerWasCancelled(_: UIDocumentPickerViewController) {
            finish(nil)
        }

        func presentationControllerDidDismiss(_: UIPresentationController) {
            finish(nil)
        }
    }

    @MainActor
    private final class PhotoPickerCoordinator: NSObject, PHPickerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
        private var completion: (([PickedPhotoProvider]?) -> Void)?

        init(completion: @escaping ([PickedPhotoProvider]?) -> Void) {
            self.completion = completion
        }

        private func finish(_ providers: [PickedPhotoProvider]?) {
            completion?(providers)
            completion = nil
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            let providers = results.isEmpty ? nil : results.map { PickedPhotoProvider(provider: $0.itemProvider) }
            picker.dismiss(animated: true) { [weak self] in
                self?.finish(providers)
            }
        }

        func presentationControllerDidDismiss(_: UIPresentationController) {
            finish(nil)
        }
    }

    @MainActor
    private final class PreviewCoordinator: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate, UIAdaptivePresentationControllerDelegate {
        private let urls: [URL]
        private var cleanupDirectory: URL?
        private let dismissal: AsyncStream<Void>.Continuation

        init(urls: [URL], cleanupDirectory: URL, dismissal: AsyncStream<Void>.Continuation) {
            self.urls = urls
            self.cleanupDirectory = cleanupDirectory
            self.dismissal = dismissal
        }

        private func cleanup() {
            dismissal.finish()
            guard let directory = cleanupDirectory else { return }
            cleanupDirectory = nil
            Self.removePreview(at: directory)
        }

        deinit {
            dismissal.finish()
            if let directory = cleanupDirectory {
                Self.removePreview(at: directory)
            }
        }

        private nonisolated static func removePreview(at directory: URL) {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch CocoaError.fileNoSuchFile {
            } catch {
                AppDatabase.report(error)
            }
        }

        func numberOfPreviewItems(in _: QLPreviewController) -> Int {
            urls.count
        }

        func previewController(_: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            urls[index] as NSURL
        }

        func previewControllerDidDismiss(_ controller: QLPreviewController) {
            ModalPresentations.app.didDismiss(controller)
            cleanup()
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            ModalPresentations.app.didDismiss(presentationController.presentedViewController)
            cleanup()
        }
    }
#endif

nonisolated extension HostCommands {
    static let linuxNativeImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "svg",
    ]

    static func withStagingDirectory<Value>(
        prefix: String,
        removeOnSuccess: Bool = true,
        _ body: (URL) async throws -> Value
    ) async throws -> Value {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(prefix, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let value: Value
        do {
            value = try await body(directory)
        } catch {
            throw cleanupStaging(directory, after: error)
        }
        if removeOnSuccess {
            try FileManager.default.removeItem(at: directory)
        }
        return value
    }

    static func cleanupStaging(_ item: URL, after failure: any Error) -> any Error {
        do {
            try FileManager.default.removeItem(at: item)
        } catch CocoaError.fileNoSuchFile {
        } catch {
            if failure is CancellationError { return error }
            let classified = OperationError.classify(failure)
            return OperationError(
                code: classified.errorCode,
                "\(failure.diagnosticMessage)\nRemoving \(item.path): \(error.diagnosticMessage)",
                status: classified.exitStatus,
                underlying: failure
            )
        }
        return failure
    }

    func stageFile(
        _ rawPath: String,
        invocation: Invocation,
        in batchDirectory: URL,
        index: Int
    ) async throws -> URL {
        let path = invocation.path(rawPath)
        let fileName = (path as NSString).lastPathComponent
        guard !fileName.isEmpty, fileName != "/" else {
            throw OperationError(.invalidArgument, "\(rawPath): Is a directory")
        }
        let slotDirectory = batchDirectory.appendingPathComponent(String(index), isDirectory: true)
        try FileManager.default.createDirectory(at: slotDirectory, withIntermediateDirectories: true)
        let destination = slotDirectory.appendingPathComponent(fileName)

        let fileSystem = invocation.fileSystem
        do {
            if let hostURL = try await fileSystem.hostURL(for: path, writable: false, followingLast: true) {
                if try hostURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    throw OperationError(.invalidArgument, "Is a directory")
                }
                if clonefile(hostURL.path, destination.path, 0) != 0 {
                    try FileManager.default.copyItem(at: hostURL, to: destination)
                }
            } else {
                guard let type = try await fileSystem.fileType(at: path) else {
                    throw POSIXError(ENOENT, operation: "fileType", path: path)
                }
                guard type != .directory else {
                    throw OperationError(.invalidArgument, "Is a directory")
                }
                guard type == .regular || type == .symbolicLink else {
                    throw OperationError(.invalidArgument, "Not a regular file")
                }
                try await fileSystem.copyToHost(path, to: destination)
            }
            return destination
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let classified = OperationError.classify(error)
            throw OperationError(
                code: classified.errorCode,
                "\(rawPath): \(error.diagnosticMessage)",
                status: 1,
                underlying: error
            )
        }
    }

    struct MacOSOpenRequest {
        static let usage = "usage: open [-W] [-a application | -b bundle] [-f | -u url | file ...]\n"

        var targets: [String] = []
        var webURL: URL?
        var standardInput = false
        var wait = false

        init(_ arguments: ArraySlice<String>) throws {
            enum Application {
                case safari, preview
            }
            var application: Application?
            var rest = arguments
            while let argument = rest.popFirst() {
                if argument == "--" {
                    targets.append(contentsOf: rest)
                    break
                }
                if argument == "--args" {
                    guard rest.isEmpty else {
                        throw OperationError(.unsupportedPlatform, "passing arguments to iOS apps is not supported", status: 1)
                    }
                    break
                }
                guard argument.hasPrefix("-"), argument != "-" else {
                    targets.append(argument)
                    continue
                }
                var options: Substring
                switch argument {
                case "--wait-apps": options = "W"
                case "--url": options = "u"
                case _ where argument.hasPrefix("--"):
                    throw OperationError(.invalidArgument, "\(argument) is not supported\n" + Self.usage)
                default:
                    options = argument.dropFirst()
                }
                while let option = options.popFirst() {
                    switch option {
                    case "W":
                        wait = true
                    case "f":
                        standardInput = true
                    case "a", "b", "u":
                        guard let value = options.isEmpty ? rest.popFirst() : String(options) else {
                            throw OperationError(.invalidArgument, "option requires an argument: -\(option)\n" + Self.usage)
                        }
                        options = ""
                        if option == "u" {
                            guard let url = URL(string: value), url.scheme != nil else {
                                throw OperationError(.invalidArgument, "invalid URL: \(value)", status: 1)
                            }
                            targets.append(value)
                            continue
                        }
                        let name = (value as NSString).lastPathComponent.lowercased()
                        switch (option, name) {
                        case ("a", "safari"), ("a", "safari.app"), ("b", "com.apple.safari"), ("b", "com.apple.mobilesafari"):
                            application = .safari
                        case ("a", "preview"), ("a", "preview.app"), ("b", "com.apple.preview"):
                            application = .preview
                        default:
                            throw OperationError(.notFound, "Unable to find application named '\(value)'", status: 1)
                        }
                    default:
                        throw OperationError(.invalidArgument, "-\(option) is not supported\n" + Self.usage)
                    }
                }
            }
            guard standardInput || !targets.isEmpty else {
                throw OperationError(.invalidArgument, Self.usage)
            }
            for target in targets {
                guard let url = URL(string: target), url.scheme != nil, !url.isFileURL else { continue }
                guard targets.count == 1, !standardInput else {
                    throw OperationError(.invalidArgument, "open one URL at a time", status: 1)
                }
                guard !wait else {
                    throw OperationError(.unsupportedPlatform, "cannot wait for an external browser on iOS", status: 1)
                }
                guard application != .preview else {
                    throw OperationError(.invalidArgument, "Preview requires a file", status: 1)
                }
                webURL = url
            }
            if application == .safari, !["http", "https"].contains(webURL?.scheme?.lowercased()) {
                throw OperationError(.invalidArgument, "Safari requires an HTTP or HTTPS URL", status: 1)
            }
        }
    }

    func handleGuestOpenAlias(
        _ invocation: Invocation,
        commandName: String,
        runtimePlatform: ContainerPlatform
    ) async throws -> Int32 {
        try await services.traces.execute(
            operation: "file.open_alias",
            origin: OperationOrigin.guest.rawValue,
            commandLine: [commandName] + invocation.arguments,
            statusOverride: { $0 == 0 ? .succeeded : .failed }
        ) {
            var targets: [String] = []
            var standardInput = false
            var wait = false
            var url: URL?
            if runtimePlatform == .macOS, commandName == "open" {
                do {
                    let request = try MacOSOpenRequest(invocation.arguments[...])
                    targets = request.targets
                    standardInput = request.standardInput
                    wait = request.wait
                    url = request.webURL
                } catch let error as OperationError {
                    try await invocation.standardError.write(Data("\(commandName): \(error.message)\n".utf8))
                    return error.exitStatus
                }
            } else {
                var parsingOptions = true
                for argument in invocation.arguments {
                    if parsingOptions, argument == "--" {
                        parsingOptions = false
                        continue
                    }
                    if parsingOptions, argument.hasPrefix("-") {
                        continue
                    }
                    targets.append(argument)
                }
                guard !targets.isEmpty else {
                    try await invocation.standardError.write(Data("usage: \(commandName) <url|file...>\n".utf8))
                    return 2
                }
                if targets.count == 1, let candidate = URL(string: targets[0]), candidate.scheme != nil, !candidate.isFileURL {
                    url = candidate
                }
            }

            do {
                _ = try await FileOperations.executeOpen(
                    targets: targets,
                    webURL: url,
                    standardInput: standardInput,
                    wait: wait,
                    invocation: invocation,
                    services: services
                )
                return 0
            } catch {
                return await invocation.standardError.report(error, for: commandName)
            }
        }
    }
}

nonisolated enum FileOperations {
    static func registerAll(on registry: OperationRegistry) {
        registry.register(OpenOperation.self)
        registry.register(ShareOperation.self)
        registry.register(SaveOperation.self)
        registry.register(PickOperation.self)
    }

    static func executeOpen(
        targets: [String],
        webURL: URL?,
        standardInput: Bool,
        wait: Bool,
        invocation: HostCommands.Invocation?,
        services: AppServices
    ) async throws -> OpenOperation.Output {
        #if os(iOS)
            if let webURL {
                Trace.decision("open_kind", outcome: "url")
                await MainActor.run {
                    services.system.pendingOpenURL = webURL
                }
                return OpenOperation.Output(kind: "url", targets: [webURL.absoluteString])
            }

            Trace.decision("open_kind", outcome: "preview")
            let dispatcher = await MainActor.run { services.commands(caller: invocation?.origin == nil ? .host : .guest) }
            return try await HostCommands.withStagingDirectory(prefix: "SwiptermPreview", removeOnSuccess: false) { batchDirectory in
                var stagedURLs: [URL] = []
                if standardInput, let invocation {
                    let stdin = batchDirectory.appendingPathComponent("stdin.txt")
                    try Data().write(to: stdin)
                    let writer = try FileHandle(forWritingTo: stdin)
                    while let chunk = try await invocation.standardInput.read() {
                        try writer.write(contentsOf: chunk)
                    }
                    try writer.close()
                    stagedURLs.append(stdin)
                }
                for (index, target) in targets.enumerated() {
                    let path = if let url = URL(string: target), url.isFileURL {
                        url.path
                    } else {
                        target
                    }
                    if let invocation {
                        try await stagedURLs.append(dispatcher.stageFile(path, invocation: invocation, in: batchDirectory, index: index))
                    } else {
                        stagedURLs.append(URL(fileURLWithPath: path))
                    }
                }
                let dismissed = try await HostModalPresenter.presentPreview(urls: stagedURLs, cleanupDirectory: batchDirectory)
                if wait {
                    for await _ in dismissed {}
                }
                return OpenOperation.Output(kind: "preview", targets: targets)
            }
        #else
            throw OperationError(.unsupportedPlatform, "open is not available on a host without a user interface")
        #endif
    }

    static func importPickedURLs(
        _ urls: [URL],
        directory: Bool,
        fileSystem: any GuestFileSystem,
        destPath: String,
        targetIsDirectory: Bool,
        force: Bool
    ) async throws -> [String] {
        var written: [String] = []
        var reserved: Set<String> = []
        for url in urls {
            let fileName = url.lastPathComponent.isEmpty ? "file" : url.lastPathComponent
            let guestTarget = try await resolvePickTargetPath(
                fileName: fileName,
                destPath: destPath,
                targetIsDirectory: targetIsDirectory,
                force: force,
                reserved: &reserved,
                fileSystem: fileSystem
            )
            let access = url.startAccessingSecurityScopedResource()
            defer {
                if access {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            if directory {
                try await copyDirectory(url, toGuestPath: guestTarget, fileSystem: fileSystem, force: force)
            } else {
                try await writeSourceURL(url, convertImageIfNeeded: false, toGuestPath: guestTarget, fileSystem: fileSystem)
            }
            written.append(guestTarget)
        }
        return written
    }

    static func importPickedProviders(
        _ providers: [PickedPhotoProvider],
        fileSystem: any GuestFileSystem,
        destPath: String,
        targetIsDirectory: Bool,
        force: Bool
    ) async throws -> [String] {
        var written: [String] = []
        var reserved: Set<String> = []
        for item in providers {
            let provider = item.provider
            guard let type = pickableType(of: provider) else {
                throw OperationError(
                    .unsupportedPlatform,
                    "\(provider.suggestedName ?? "photo"): unsupported type \(provider.registeredTypeIdentifiers.joined(separator: ", "))"
                )
            }
            try await HostCommands.withStagingDirectory(prefix: "SwiptermPick") { directory in
                let file = try await loadProviderToTemporaryFile(provider, type: type, in: directory)
                var baseName = provider.suggestedName ?? file.deletingPathExtension().lastPathComponent
                if baseName.isEmpty {
                    baseName = "photo"
                }
                var ext = file.pathExtension
                if ext.isEmpty {
                    ext = type.preferredFilenameExtension ?? ""
                }
                let isNonNativeImage = type.conforms(to: .image) && !HostCommands.linuxNativeImageExtensions.contains(ext.lowercased())
                if isNonNativeImage {
                    ext = "png"
                }
                let stem = (baseName as NSString).deletingPathExtension
                let fileName = ext.isEmpty ? baseName : "\(stem.isEmpty ? baseName : stem).\(ext)"
                let guestTarget = try await resolvePickTargetPath(
                    fileName: fileName,
                    destPath: destPath,
                    targetIsDirectory: targetIsDirectory,
                    force: force,
                    reserved: &reserved,
                    fileSystem: fileSystem
                )
                try await writeSourceURL(
                    file,
                    convertImageIfNeeded: isNonNativeImage,
                    toGuestPath: guestTarget,
                    fileSystem: fileSystem
                )
                written.append(guestTarget)
            }
        }
        return written
    }

    private static func resolvePickTargetPath(
        fileName: String,
        destPath: String,
        targetIsDirectory: Bool,
        force: Bool,
        reserved: inout Set<String>,
        fileSystem: any GuestFileSystem
    ) async throws -> String {
        guard targetIsDirectory else {
            return destPath
        }
        let prefix = destPath == "/" ? "/" : destPath + "/"
        let nsName = fileName as NSString
        let ext = nsName.pathExtension
        let stem = ext.isEmpty ? fileName : nsName.deletingPathExtension
        var candidate = prefix + fileName
        if !force {
            var counter = 1
            while true {
                let exists: Bool = if reserved.contains(candidate) {
                    true
                } else {
                    try await fileSystem.fileType(at: candidate) != nil
                }
                guard exists else { break }
                let nextName = ext.isEmpty ? "\(stem)-\(counter)" : "\(stem)-\(counter).\(ext)"
                candidate = prefix + nextName
                counter += 1
            }
        }
        reserved.insert(candidate)
        return candidate
    }

    private static func copyDirectory(
        _ sourceURL: URL,
        toGuestPath guestPath: String,
        fileSystem: any GuestFileSystem,
        force: Bool
    ) async throws {
        try Task.checkCancellation()
        guard try GuestFileType.hostFileType(at: sourceURL.path) == .directory else {
            throw OperationError(.invalidArgument, "\(sourceURL.lastPathComponent): Not a directory")
        }
        let hostDest = try await fileSystem.hostURL(for: guestPath, writable: true, followingLast: false)
        if let hostDest, hostDest.resolvingSymlinksInPath().pathComponents.starts(with: sourceURL.resolvingSymlinksInPath().pathComponents) {
            throw OperationError(.invalidArgument, "\(guestPath): Cannot copy a directory into itself")
        }
        if let existing = try await fileSystem.fileType(at: guestPath) {
            guard existing == .directory else {
                throw OperationError(.invalidArgument, "\(guestPath): Not a directory")
            }
            guard force else {
                throw OperationError(.alreadyExists, "\(guestPath): File exists (use -f to merge)")
            }
        } else if let hostDest {
            try FileManager.default.createDirectory(at: hostDest, withIntermediateDirectories: false)
        } else {
            try await fileSystem.createDirectory(guestPath, withIntermediateDirectories: false)
        }

        let children = try FileManager.default.contentsOfDirectory(at: sourceURL, includingPropertiesForKeys: [.isDirectoryKey])
        for child in children {
            let path = guestPath + "/" + child.lastPathComponent
            if try child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                try await copyDirectory(child, toGuestPath: path, fileSystem: fileSystem, force: force)
            } else {
                try await writeSourceURL(child, convertImageIfNeeded: false, toGuestPath: path, fileSystem: fileSystem)
            }
        }
    }

    private static func writeSourceURL(
        _ sourceURL: URL,
        convertImageIfNeeded: Bool,
        toGuestPath guestPath: String,
        fileSystem: any GuestFileSystem
    ) async throws {
        try Task.checkCancellation()
        guard try GuestFileType.hostFileType(at: sourceURL.path) == .regular else {
            throw OperationError(.invalidArgument, "\(sourceURL.lastPathComponent): Not a regular file")
        }
        let hostDest = try await fileSystem.hostURL(for: guestPath, writable: true, followingLast: false)
        if convertImageIfNeeded {
            guard let png = try HostPasteStaging.normalizedPNGData(from: Data(contentsOf: sourceURL)) else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [
                    NSFilePathErrorKey: sourceURL.path,
                    NSDebugDescriptionErrorKey: "\(HostPasteStaging.imageDecoder) could not decode the selected image for PNG conversion",
                ])
            }
            if let hostDest {
                try png.write(to: hostDest, options: .atomic)
            } else {
                try await fileSystem.writeFile(guestPath, contents: png)
            }
            return
        }

        if let hostDest {
            let temporary = hostDest.deletingLastPathComponent().appendingPathComponent(".swipterm-\(UUID().uuidString)")
            do {
                if clonefile(sourceURL.path, temporary.path, 0) != 0 {
                    try FileManager.default.copyItem(at: sourceURL, to: temporary)
                }
                try Task.checkCancellation()
                guard rename(temporary.path, hostDest.path) == 0 else {
                    throw POSIXError(errno, operation: "rename \(temporary.path) to \(hostDest.path)", path: guestPath)
                }
            } catch {
                throw HostCommands.cleanupStaging(temporary, after: error)
            }
            return
        }

        let permissions = try FileManager.default.attributesOfItem(atPath: sourceURL.path)[.posixPermissions] as! Int
        try await fileSystem.copyFromHost(sourceURL, to: guestPath, permissions: permissions & 0o111 == 0 ? 0o644 : 0o755)
    }

    private static func pickableType(of provider: NSItemProvider) -> UTType? {
        let types = provider.registeredTypeIdentifiers.compactMap(UTType.init)
        if let image = types.first(where: { $0.conforms(to: .image) }) {
            return image
        }
        if let movie = types.first(where: { $0.conforms(to: .movie) || $0.conforms(to: .audiovisualContent) }) {
            return movie
        }
        return types.first { $0.conforms(to: .item) }
    }

    private static func loadProviderToTemporaryFile(
        _ provider: NSItemProvider,
        type: UTType,
        in directory: URL
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let url else {
                    continuation.resume(throwing: OperationError(.ioError, "NSItemProvider returned no file for \(type.identifier)"))
                    return
                }
                let destination = directory.appendingPathComponent(url.lastPathComponent)
                do {
                    if clonefile(url.path, destination.path, 0) != 0 {
                        try FileManager.default.copyItem(at: url, to: destination)
                    }
                    continuation.resume(returning: destination)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

nonisolated struct OpenOperation: AppOperation {
    static let id = "file.open"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["open"],
        summary: "Open a URL or preview files on the host",
        options: [
            CLIOption(short: "W", long: "wait", kind: .flag, description: "Wait until the preview closes"),
        ],
        arguments: [
            CLIArgument("url|file", description: "URL or file paths", multiplicity: .oneOrMore),
        ]
    )

    struct Input: Sendable {
        let targets: [String]
        var wait = false
    }

    struct Output: OperationOutput, Equatable {
        let kind: String
        let targets: [String]

        func renderText(context _: OperationTextContext) -> String {
            ""
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("targets", .list(input.targets.map(TraceValue.string))),
            TraceAttribute("wait", .bool(input.wait)),
        ]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        Input(targets: parsed.positionals, wait: parsed.flag("wait"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        var webURL: URL?
        if input.targets.count == 1,
           let candidate = URL(string: input.targets[0]),
           candidate.scheme != nil,
           !candidate.isFileURL
        {
            if let invocation = context.invocation,
               try await invocation.fileSystem.fileType(at: invocation.path(input.targets[0])) != nil
            {
                webURL = nil
            } else {
                webURL = candidate
            }
        }
        return try await FileOperations.executeOpen(
            targets: input.targets,
            webURL: webURL,
            standardInput: false,
            wait: input.wait,
            invocation: context.invocation,
            services: context.services
        )
    }
}

nonisolated struct ShareOperation: AppOperation {
    static let id = "file.share"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["share"],
        summary: "Share files or URLs on the host",
        arguments: [
            CLIArgument("file|url", description: "File paths or URLs", multiplicity: .oneOrMore),
        ]
    )

    struct Input: Sendable {
        let targets: [String]
    }

    struct Output: OperationOutput, Equatable {
        let shared: [String]

        func renderText(context _: OperationTextContext) -> String {
            ""
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("targets", .list(input.targets.map(TraceValue.string)))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        Input(targets: parsed.positionals)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        #if os(iOS)
            let dispatcher = await MainActor.run {
                context.services.commands(caller: context.origin == .guest ? .guest : .host)
            }
            try await HostCommands.withStagingDirectory(prefix: "SwiptermShare") { batchDirectory in
                var items: [ShareItem] = []
                for (index, target) in input.targets.enumerated() {
                    if let url = URL(string: target),
                       let scheme = url.scheme,
                       !scheme.isEmpty,
                       scheme.lowercased() != "file"
                    {
                        if let invocation = context.invocation {
                            if try await invocation.fileSystem.fileType(at: invocation.path(target)) == nil {
                                items.append(.url(url))
                                continue
                            }
                        } else {
                            items.append(.url(url))
                            continue
                        }
                    }
                    let path = if let url = URL(string: target), url.isFileURL {
                        url.path
                    } else {
                        target
                    }
                    if let invocation = context.invocation {
                        let fileURL = try await dispatcher.stageFile(path, invocation: invocation, in: batchDirectory, index: index)
                        items.append(.file(fileURL))
                    } else {
                        items.append(.file(URL(fileURLWithPath: path)))
                    }
                }
                try await HostModalPresenter.share(items)
            }
            return Output(shared: input.targets)
        #else
            throw OperationError(.unsupportedPlatform, "share is not available on a host without a user interface")
        #endif
    }
}

nonisolated struct SaveOperation: AppOperation {
    static let id = "file.save"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["save"],
        summary: "Save files to the host",
        arguments: [
            CLIArgument("file", description: "Files to export", multiplicity: .oneOrMore),
        ]
    )

    struct Input: Sendable {
        let targets: [String]
    }

    struct Output: OperationOutput, Equatable {
        let saved: [String]

        func renderText(context _: OperationTextContext) -> String {
            ""
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("targets", .list(input.targets.map(TraceValue.string)))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        Input(targets: parsed.positionals)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let dispatcher = await MainActor.run {
            context.services.commands(caller: context.origin == .guest ? .guest : .host)
        }
        try await HostCommands.withStagingDirectory(prefix: "SwiptermSave") { batchDirectory in
            var stagedURLs: [URL] = []
            for (index, target) in input.targets.enumerated() {
                let path = if let url = URL(string: target), url.isFileURL {
                    url.path
                } else {
                    target
                }
                if let invocation = context.invocation {
                    try await stagedURLs.append(dispatcher.stageFile(path, invocation: invocation, in: batchDirectory, index: index))
                } else {
                    stagedURLs.append(URL(fileURLWithPath: path))
                }
            }
            let exported = try await context.prompt.requestFiles(FilePromptRequest(
                title: "Save Files",
                mode: .exportFiles(stagedURLs),
                usesSystemPickerWhenForeground: true
            ))
            guard !exported.isEmpty else {
                throw CancellationError()
            }
        }
        return Output(saved: input.targets)
    }
}

nonisolated struct PickOperation: AppOperation {
    static let id = "file.pick"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["pick"],
        summary: "Import files, folders or photos from the host",
        options: [
            CLIOption(short: "d", long: "directory", kind: .flag, description: "Copy a folder and its contents"),
            CLIOption(short: "p", long: "photo", aliases: ["photos"], kind: .flag, description: "Pick photos or videos instead of files"),
            CLIOption(short: "f", long: "force", kind: .flag, description: "Overwrite files and merge existing folders"),
        ],
        arguments: [
            CLIArgument("dest", description: "Destination path", multiplicity: .optional),
        ]
    )

    struct Input: Sendable {
        var directory = false
        var photo = false
        var force = false
        var destination: String?
    }

    struct Output: OperationOutput, Equatable {
        let paths: [String]

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(paths)
        }

        func renderText(context: OperationTextContext) -> String {
            paths.map { context.displayPath($0) }.joined(separator: "\n")
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("directory", .bool(input.directory)),
            TraceAttribute("photo", .bool(input.photo)),
            TraceAttribute("force", .bool(input.force)),
            TraceAttribute("destination", input.destination.map(TraceValue.string) ?? .null),
        ]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let directory = parsed.flag("directory")
        let photo = parsed.flag("photo")
        if directory, photo {
            throw OperationError(.invalidArgument, "--directory and --photo cannot be combined")
        }
        return Input(
            directory: directory,
            photo: photo,
            force: parsed.flag("force"),
            destination: parsed.optionalPositional(0)
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        guard let invocation = context.invocation else {
            throw OperationError(.missingPrecondition, "pick requires an invocation target filesystem")
        }
        let fileSystem = invocation.fileSystem
        let rawDest = input.destination
        let destPath = invocation.path(rawDest ?? ".")

        let targetIsDirectory: Bool
        if let stat = try await fileSystem.fileType(at: destPath) {
            if stat == .directory {
                targetIsDirectory = true
            } else if stat == .regular || stat == .symbolicLink {
                guard !input.directory else {
                    throw OperationError(.invalidArgument, "\(rawDest ?? destPath): Not a directory", status: 1)
                }
                guard input.force else {
                    throw OperationError(.alreadyExists, "\(rawDest ?? destPath): File exists (use -f to overwrite)")
                }
                targetIsDirectory = false
            } else {
                throw OperationError(.invalidArgument, "\(rawDest ?? destPath): Invalid destination", status: 1)
            }
        } else {
            if rawDest?.hasSuffix("/") == true {
                throw OperationError(.notFound, "\(rawDest!): No such directory")
            }
            let parent = (destPath as NSString).deletingLastPathComponent
            let parentPath = parent.isEmpty ? "/" : parent
            guard try await fileSystem.fileType(at: parentPath) == .directory else {
                throw OperationError(.notFound, "\(invocation.displayPath(parentPath)): No such directory")
            }
            targetIsDirectory = false
        }

        let writtenPaths: [String]
        if input.photo {
            let selected = try await context.prompt.requestFiles(FilePromptRequest(
                title: "Pick Photos",
                mode: .openPhotos(allowsMultiple: targetIsDirectory),
                usesSystemPickerWhenForeground: true
            ))
            let providers = selected.compactMap { item -> PickedPhotoProvider? in
                if case let .photo(provider) = item { return provider }
                return nil
            }
            guard !providers.isEmpty else {
                throw CancellationError()
            }
            writtenPaths = try await FileOperations.importPickedProviders(
                providers,
                fileSystem: fileSystem,
                destPath: destPath,
                targetIsDirectory: targetIsDirectory,
                force: input.force
            )
        } else {
            let mode: FilePromptRequest.Mode = input.directory
                ? .openDirectory
                : .openFiles(allowsMultiple: targetIsDirectory)
            let selected = try await context.prompt.requestFiles(FilePromptRequest(
                title: input.directory ? "Pick Directory" : "Pick Files",
                mode: mode,
                usesSystemPickerWhenForeground: true
            ))
            let urls = selected.compactMap { item -> URL? in
                switch item {
                case let .hostURL(url): url
                case let .invocationPath(path): URL(fileURLWithPath: path)
                case .photo: nil
                }
            }
            guard !urls.isEmpty else {
                throw CancellationError()
            }
            writtenPaths = try await FileOperations.importPickedURLs(
                urls,
                directory: input.directory,
                fileSystem: fileSystem,
                destPath: destPath,
                targetIsDirectory: targetIsDirectory,
                force: input.force
            )
        }

        guard !writtenPaths.isEmpty else {
            throw CancellationError()
        }
        return Output(paths: writtenPaths)
    }
}
