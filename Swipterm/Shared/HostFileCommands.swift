import Darwin
import Foundation
import ObjectiveC
import PhotosUI
import QuickLook
import SwiptermKit
import UIKit
import UniformTypeIdentifiers

nonisolated enum ShareItem: Sendable {
    case file(URL)
    case url(URL)
}

nonisolated enum DocumentPickerMode: Sendable {
    case export([URL])
    case openFiles(allowsMultiple: Bool, contentTypes: [UTType] = [.item])
    case openFolder
}

nonisolated struct PickedPhotoProvider: @unchecked Sendable {
    let provider: NSItemProvider
}

@MainActor
enum HostModalPresenter {
    private static var associatedCoordinatorKey: UInt8 = 0

    static func topViewController() throws -> UIViewController {
        guard UIApplication.shared.applicationState != .background else {
            throw HostCommands.Failure(message: "Swipterm is in the background")
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
        guard var controller = window?.rootViewController else {
            throw HostCommands.Failure(message: "no active window")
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
            AlertState.report(String(localized: "Couldn’t Delete File"), error: error)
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

nonisolated extension HostCommands {
    private static let linuxNativeImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "svg",
    ]

    static let pickOptions: [(short: Character, long: String, description: String)] = [
        ("d", "directory", "Copy a folder and its contents"),
        ("p", "photo", "Pick photos or videos instead of files"),
        ("f", "force", "Overwrite files and merge existing folders"),
        ("h", "help", "Show help"),
    ]

    static let pickUsage = usage("swipterm pick [options] [<dest>]", [
        ("options", pickOptions.map { ("-\($0.short), --\($0.long)", $0.description) }),
    ])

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
            throw cleanup(directory, after: error)
        }
        if removeOnSuccess {
            try FileManager.default.removeItem(at: directory)
        }
        return value
    }

    private static func cleanup(_ item: URL, after failure: any Error) -> any Error {
        do {
            try FileManager.default.removeItem(at: item)
        } catch CocoaError.fileNoSuchFile {
        } catch {
            if failure is CancellationError { return error }
            return Failure(message: "\(failure.diagnosticMessage)\nRemoving \(item.path): \(error.diagnosticMessage)", status: (failure as? Failure)?.status ?? 1)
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
            throw Failure(message: "\(rawPath): Is a directory")
        }
        let slotDirectory = batchDirectory.appendingPathComponent(String(index), isDirectory: true)
        try FileManager.default.createDirectory(at: slotDirectory, withIntermediateDirectories: true)
        let destination = slotDirectory.appendingPathComponent(fileName)

        let fileSystem = invocation.fileSystem
        do {
            if let hostURL = try await fileSystem.hostURL(for: path, writable: false, followingLast: true) {
                if try hostURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    throw Failure(message: "Is a directory")
                }
                if clonefile(hostURL.path, destination.path, 0) != 0 {
                    try FileManager.default.copyItem(at: hostURL, to: destination)
                }
            } else {
                guard let type = try await fileSystem.fileType(at: path) else { throw POSIXError(ENOENT, operation: "fileType", path: path) }
                guard type != .directory else { throw Failure(message: "Is a directory") }
                guard type == .regular || type == .symbolicLink else { throw Failure(message: "Not a regular file") }
                try await fileSystem.copyToHost(path, to: destination)
            }
            return destination
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure(message: "\(rawPath): \(error.diagnosticMessage)")
        }
    }

    struct OpenRequest {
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
                    guard rest.isEmpty else { throw Failure(message: "passing arguments to iOS apps is not supported") }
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
                    throw Failure(message: "\(argument) is not supported\n" + Self.usage)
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
                            throw Failure(message: "option requires an argument: -\(option)\n" + Self.usage)
                        }
                        options = ""
                        if option == "u" {
                            guard let url = URL(string: value), url.scheme != nil else { throw Failure(message: "invalid URL: \(value)") }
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
                            throw Failure(message: "Unable to find application named '\(value)'")
                        }
                    default:
                        throw Failure(message: "-\(option) is not supported\n" + Self.usage)
                    }
                }
            }
            guard standardInput || !targets.isEmpty else { throw Failure(message: Self.usage) }
            for target in targets {
                guard let url = URL(string: target), url.scheme != nil, !url.isFileURL else { continue }
                guard targets.count == 1, !standardInput else { throw Failure(message: "open one URL at a time") }
                guard !wait else { throw Failure(message: "cannot wait for an external browser on iOS") }
                guard application != .preview else { throw Failure(message: "Preview requires a file") }
                webURL = url
            }
            if application == .safari, !["http", "https"].contains(webURL?.scheme?.lowercased()) {
                throw Failure(message: "Safari requires an HTTP or HTTPS URL")
            }
        }
    }

    func handleOpen(
        _ invocation: Invocation,
        arguments: ArraySlice<String>,
        commandName: String,
        strictHelp: Bool
    ) async throws -> Int32 {
        var targets: [String] = []
        var standardInput = false
        var wait = false
        var url: URL?
        if platform == .macOS, commandName == "open" {
            do {
                let request = try OpenRequest(arguments)
                targets = request.targets
                standardInput = request.standardInput
                wait = request.wait
                url = request.webURL
            } catch let error as Failure {
                try await invocation.standardError.write(Data("\(commandName): \(error.message)\n".utf8))
                return error.status
            }
        } else {
            var parsingOptions = true
            for argument in arguments {
                if parsingOptions, argument == "--" {
                    parsingOptions = false
                    continue
                }
                if parsingOptions, strictHelp, argument == "-h" || argument == "--help" {
                    try await invocation.standardOutput.write(Data(Self.commandUsage("open", invokedAs: commandName).utf8))
                    return 0
                }
                if parsingOptions, argument.hasPrefix("-") {
                    if strictHelp {
                        try await invocation.standardError.write(
                            Data("\(commandName): unknown option: \(argument)\n\(Self.commandUsage("open", invokedAs: commandName))".utf8)
                        )
                        return 2
                    }
                    continue
                }
                targets.append(argument)
            }
            guard !targets.isEmpty else {
                try await invocation.standardError.write(Data(Self.commandUsage("open", invokedAs: commandName).utf8))
                return 2
            }
            if targets.count == 1, let candidate = URL(string: targets[0]), candidate.scheme != nil, !candidate.isFileURL {
                url = candidate
            }
        }
        if let url {
            await MainActor.run {
                system.pendingOpenURL = url
            }
            return 0
        }

        do {
            return try await Self.withStagingDirectory(prefix: "SwiptermPreview", removeOnSuccess: false) { batchDirectory in
                var stagedURLs: [URL] = []
                if standardInput {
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
                    let path: String = if let url = URL(string: target), url.isFileURL {
                        url.path
                    } else {
                        target
                    }
                    try await stagedURLs.append(stageFile(path, invocation: invocation, in: batchDirectory, index: index))
                }
                let dismissed = try await HostModalPresenter.presentPreview(urls: stagedURLs, cleanupDirectory: batchDirectory)
                if wait {
                    for await _ in dismissed {}
                }
                return 0
            }
        } catch {
            return await invocation.standardError.report(error, for: commandName)
        }
    }

    func handleShare(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
        let usageText = Self.commandUsage("share")
        var targets: [String] = []
        var parsingOptions = true
        for argument in arguments {
            if parsingOptions, argument == "--" {
                parsingOptions = false
                continue
            }
            if parsingOptions, argument == "-h" || argument == "--help" {
                try await invocation.standardOutput.write(Data(usageText.utf8))
                return 0
            }
            if parsingOptions, argument.hasPrefix("-"), argument.count > 1 {
                try await invocation.standardError.write(Data("swipterm share: unknown option: \(argument)\n\(usageText)".utf8))
                return 2
            }
            targets.append(argument)
        }
        guard !targets.isEmpty else {
            try await invocation.standardError.write(Data(usageText.utf8))
            return 2
        }

        do {
            return try await Self.withStagingDirectory(prefix: "SwiptermShare") { batchDirectory in
                var items: [ShareItem] = []
                for (index, target) in targets.enumerated() {
                    if let url = URL(string: target),
                       let scheme = url.scheme,
                       !scheme.isEmpty,
                       scheme.lowercased() != "file"
                    {
                        guard try await invocation.fileSystem.fileType(at: invocation.path(target)) != nil else {
                            items.append(.url(url))
                            continue
                        }
                    }
                    let path = if let url = URL(string: target), url.isFileURL {
                        url.path
                    } else {
                        target
                    }
                    let fileURL = try await stageFile(path, invocation: invocation, in: batchDirectory, index: index)
                    items.append(.file(fileURL))
                }
                try await HostModalPresenter.share(items)
                return 0
            }
        } catch {
            return await invocation.standardError.report(error, for: "swipterm share")
        }
    }

    func handleSave(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
        let usageText = Self.commandUsage("save")
        var targets: [String] = []
        var parsingOptions = true
        for argument in arguments {
            if parsingOptions, argument == "--" {
                parsingOptions = false
                continue
            }
            if parsingOptions, argument == "-h" || argument == "--help" {
                try await invocation.standardOutput.write(Data(usageText.utf8))
                return 0
            }
            if parsingOptions, argument.hasPrefix("-"), argument.count > 1 {
                try await invocation.standardError.write(Data("swipterm save: unknown option: \(argument)\n\(usageText)".utf8))
                return 2
            }
            targets.append(argument)
        }
        guard !targets.isEmpty else {
            try await invocation.standardError.write(Data(usageText.utf8))
            return 2
        }

        do {
            return try await Self.withStagingDirectory(prefix: "SwiptermSave") { batchDirectory in
                var stagedURLs: [URL] = []
                for (index, target) in targets.enumerated() {
                    let path = if let url = URL(string: target), url.isFileURL {
                        url.path
                    } else {
                        target
                    }
                    try await stagedURLs.append(stageFile(path, invocation: invocation, in: batchDirectory, index: index))
                }
                guard try await HostModalPresenter.presentDocumentPicker(.export(stagedURLs)) != nil else {
                    return 1
                }
                return 0
            }
        } catch {
            return await invocation.standardError.report(error, for: "swipterm save")
        }
    }

    func handlePick(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
        var directory = false
        var photo = false
        var force = false
        var help = false
        var positional: [String] = []
        var parsingOptions = true

        do {
            for argument in arguments {
                if parsingOptions, argument == "--" {
                    parsingOptions = false
                    continue
                }
                if parsingOptions, argument.hasPrefix("--") {
                    switch argument {
                    case "--directory":
                        directory = true
                    case "--photo", "--photos":
                        photo = true
                    case "--force":
                        force = true
                    case "--help":
                        help = true
                    default:
                        throw Failure(message: "unknown option: \(argument)\n\(Self.pickUsage)", status: 2)
                    }
                    continue
                }
                if parsingOptions, argument.hasPrefix("-"), argument.count > 1 {
                    for flag in argument.dropFirst() {
                        switch flag {
                        case "d":
                            directory = true
                        case "p":
                            photo = true
                        case "f":
                            force = true
                        case "h":
                            help = true
                        default:
                            throw Failure(message: "unknown option: -\(flag)\n\(Self.pickUsage)", status: 2)
                        }
                    }
                    continue
                }
                positional.append(argument)
            }

            if help {
                try await invocation.standardOutput.write(Data(Self.pickUsage.utf8))
                return 0
            }
            guard !directory || !photo else {
                throw Failure(message: "--directory and --photo cannot be combined\n\(Self.pickUsage)", status: 2)
            }
            guard positional.count <= 1 else {
                throw Failure(message: Self.pickUsage, status: 2)
            }

            let fileSystem = invocation.fileSystem
            let rawDest = positional.first
            let destPath = invocation.path(rawDest ?? ".")

            let targetIsDirectory: Bool
            if let stat = try await fileSystem.fileType(at: destPath) {
                if stat == .directory {
                    targetIsDirectory = true
                } else if stat == .regular || stat == .symbolicLink {
                    guard !directory else {
                        throw Failure(message: "\(rawDest ?? destPath): Not a directory")
                    }
                    guard force else {
                        throw Failure(message: "\(rawDest ?? destPath): File exists (use -f to overwrite)")
                    }
                    targetIsDirectory = false
                } else {
                    throw Failure(message: "\(rawDest ?? destPath): Invalid destination")
                }
            } else {
                if rawDest?.hasSuffix("/") == true {
                    throw Failure(message: "\(rawDest!): No such directory")
                }
                let parent = (destPath as NSString).deletingLastPathComponent
                let parentPath = parent.isEmpty ? "/" : parent
                guard try await fileSystem.fileType(at: parentPath) == .directory else {
                    throw Failure(message: "\(invocation.displayPath(parentPath)): No such directory")
                }
                targetIsDirectory = false
            }

            let writtenPaths: [String]
            if photo {
                guard let providers = try await HostModalPresenter.presentPhotoPicker(allowsMultipleSelection: targetIsDirectory) else {
                    return 1
                }
                writtenPaths = try await importPickedProviders(
                    providers,
                    fileSystem: fileSystem,
                    destPath: destPath,
                    targetIsDirectory: targetIsDirectory,
                    force: force
                )
            } else {
                let mode: DocumentPickerMode = directory ? .openFolder : .openFiles(allowsMultiple: targetIsDirectory)
                guard let urls = try await HostModalPresenter.presentDocumentPicker(mode), !urls.isEmpty else {
                    return 1
                }
                writtenPaths = try await importPickedURLs(
                    urls,
                    directory: directory,
                    fileSystem: fileSystem,
                    destPath: destPath,
                    targetIsDirectory: targetIsDirectory,
                    force: force
                )
            }

            guard !writtenPaths.isEmpty else {
                return 1
            }
            let output = writtenPaths.map { invocation.displayPath($0) + "\n" }.joined()
            try await invocation.standardOutput.write(Data(output.utf8))
            return 0
        } catch let error as POSIXError where error.code == .EPIPE {
            return 0
        } catch {
            return await invocation.standardError.report(error, for: "swipterm pick")
        }
    }

    private func importPickedURLs(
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

    private func importPickedProviders(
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
            guard let type = Self.pickableType(of: provider) else {
                throw Failure(message: "\(provider.suggestedName ?? "photo"): unsupported type \(provider.registeredTypeIdentifiers.joined(separator: ", "))")
            }
            try await Self.withStagingDirectory(prefix: "SwiptermPick") { directory in
                let file = try await Self.loadProviderToTemporaryFile(provider, type: type, in: directory)
                var baseName = provider.suggestedName ?? file.deletingPathExtension().lastPathComponent
                if baseName.isEmpty {
                    baseName = "photo"
                }
                var ext = file.pathExtension
                if ext.isEmpty {
                    ext = type.preferredFilenameExtension ?? ""
                }
                let isNonNativeImage = type.conforms(to: .image) && !Self.linuxNativeImageExtensions.contains(ext.lowercased())
                if isNonNativeImage {
                    ext = "png"
                }
                let fileName = ext.isEmpty ? baseName : "\((baseName as NSString).deletingPathExtension.isEmpty ? baseName : (baseName as NSString).deletingPathExtension).\(ext)"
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

    private func resolvePickTargetPath(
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

    private func copyDirectory(
        _ sourceURL: URL,
        toGuestPath guestPath: String,
        fileSystem: any GuestFileSystem,
        force: Bool
    ) async throws {
        try Task.checkCancellation()
        guard try GuestFileType.hostFileType(at: sourceURL.path) == .directory else {
            throw Failure(message: "\(sourceURL.lastPathComponent): Not a directory")
        }
        let hostDest = try await fileSystem.hostURL(for: guestPath, writable: true, followingLast: false)
        if let hostDest, hostDest.resolvingSymlinksInPath().pathComponents.starts(with: sourceURL.resolvingSymlinksInPath().pathComponents) {
            throw Failure(message: "\(guestPath): Cannot copy a directory into itself")
        }
        if let existing = try await fileSystem.fileType(at: guestPath) {
            guard existing == .directory else {
                throw Failure(message: "\(guestPath): Not a directory")
            }
            guard force else {
                throw Failure(message: "\(guestPath): File exists (use -f to merge)")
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

    private func writeSourceURL(
        _ sourceURL: URL,
        convertImageIfNeeded: Bool,
        toGuestPath guestPath: String,
        fileSystem: any GuestFileSystem
    ) async throws {
        try Task.checkCancellation()
        guard try GuestFileType.hostFileType(at: sourceURL.path) == .regular else {
            throw Failure(message: "\(sourceURL.lastPathComponent): Not a regular file")
        }
        let hostDest = try await fileSystem.hostURL(for: guestPath, writable: true, followingLast: false)
        if convertImageIfNeeded {
            guard let image = try UIImage(data: Data(contentsOf: sourceURL)) else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [
                    NSFilePathErrorKey: sourceURL.path,
                    NSDebugDescriptionErrorKey: "UIImage(data:) could not decode the selected image for PNG conversion",
                ])
            }
            let png = try HostPasteStaging.normalizedPNGData(for: image)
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
                throw Self.cleanup(temporary, after: error)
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
                    continuation.resume(throwing: Failure(message: "NSItemProvider returned no file for \(type.identifier)"))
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

    static func pickCompletionCandidates(for words: [String]) -> [(value: String, description: String)] {
        let current = words[words.count - 1]
        let prior = words.dropLast()
        guard current.hasPrefix("-") else { return [] }
        let includeShort = !current.hasPrefix("--")
        var candidates: [(value: String, description: String)] = []
        var used = Set<Character>()
        for token in prior where token.hasPrefix("-") {
            if token.hasPrefix("--") {
                if let option = pickOptions.first(where: { token == "--\($0.long)" || ($0.short == "p" && token == "--photos") }) {
                    used.insert(option.short)
                }
            } else {
                used.formUnion(token.dropFirst())
            }
        }
        if used.contains("p") || used.contains("d") {
            used.formUnion("pd")
        }
        for option in pickOptions where !used.contains(option.short) {
            let long = "--\(option.long)"
            if includeShort {
                candidates.append(("-\(option.short)", option.description))
            }
            candidates.append((long, option.description))
        }
        return candidates.filter { $0.value.hasPrefix(current) }
    }
}
