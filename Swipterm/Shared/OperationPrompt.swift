import Darwin
import Foundation
import ObjectiveC
import Perception
import SwiftUI
import SwiptermKit
import UIKit
import UniformTypeIdentifiers

nonisolated enum PromptKeyboardKind: Sendable, Equatable {
    case standard
    case email
    case url
    case number
    case ascii
}

nonisolated struct TextPromptRequest: Sendable, Equatable {
    let title: String
    var message: String?
    var label: String?
    var placeholder: String = ""
    var defaultValue: String = ""
    var isSecret: Bool = false
    var allowsEmpty: Bool = false
    var keyboard: PromptKeyboardKind = .standard
}

nonisolated struct CredentialsPromptRequest: Sendable, Equatable {
    let title: String
    var message: String?
    var prefilledAccount: String?
    var accountLabel: String = "Account"
    var passwordLabel: String = "Password"
}

nonisolated struct CredentialsPromptResponse: Sendable, Equatable {
    let account: String
    let password: String
}

nonisolated struct CodePromptAlternative: Sendable, Equatable, Identifiable {
    let id: String
    let cliKeyword: String
    let label: String
}

nonisolated struct CodePromptRequest: Sendable, Equatable {
    let title: String
    var message: String?
    var digits: Int = 6
    var incorrect: Bool = false
    var throttleSeconds: Int = 0
    var echoInTerminal: Bool = true
    var alternatives: [CodePromptAlternative] = []
}

nonisolated enum CodePromptResponse: Sendable, Equatable {
    case code(String)
    case alternative(String)
}

nonisolated struct ChoicePromptItem: Sendable, Equatable, Identifiable {
    let id: Int
    let title: String
    var subtitle: String?

    init(id: Int, title: String, subtitle: String? = nil) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
    }
}

nonisolated struct ChoicePromptRequest: Sendable, Equatable {
    let title: String
    var message: String?
    let items: [ChoicePromptItem]
}

nonisolated struct FilePromptRequest: Sendable {
    enum Mode: Sendable {
        case openFiles(allowsMultiple: Bool, contentTypes: [UTType] = [.item])
        case openDirectory
        case openPhotos(allowsMultiple: Bool)
        case exportFiles([URL])
    }

    let title: String
    let mode: Mode
    var usesSystemPickerWhenForeground: Bool = false
}

nonisolated enum PromptSelectedFile: Sendable {
    case hostURL(URL)
    case invocationPath(String)
    case photo(PickedPhotoProvider)
}

nonisolated protocol PromptChannel: Sendable {
    func inform(_ message: String) async throws
    func requestText(_ request: TextPromptRequest) async throws -> String
    func requestCredentials(_ request: CredentialsPromptRequest) async throws -> CredentialsPromptResponse
    func requestCode(_ request: CodePromptRequest) async throws -> CodePromptResponse
    func requestChoice(_ request: ChoicePromptRequest) async throws -> Int
    func requestFiles(_ request: FilePromptRequest) async throws -> [PromptSelectedFile]
}

nonisolated extension PromptChannel {
    func requestPIN(
        title: String,
        message: String? = nil,
        digits: Int = 6,
        incorrect: Bool = false,
        throttleSeconds: Int = 0
    ) async throws -> String {
        let response = try await requestCode(CodePromptRequest(
            title: title,
            message: message,
            digits: digits,
            incorrect: incorrect,
            throttleSeconds: throttleSeconds,
            echoInTerminal: true
        ))
        switch response {
        case let .code(pin):
            return pin
        case let .alternative(action):
            throw OperationError(.invalidArgument, "unexpected PIN action: \(action)")
        }
    }

    func choose<Option: Sendable>(
        title: String,
        message: String? = nil,
        from options: [Option],
        label: (Option) -> String,
        subtitle: ((Option) -> String?)? = nil
    ) async throws -> Option {
        guard !options.isEmpty else {
            throw OperationError(.invalidArgument, "no choices available for \(title)")
        }
        let items = options.enumerated().map { index, option in
            ChoicePromptItem(id: index, title: label(option), subtitle: subtitle?(option))
        }
        let index = try await requestChoice(ChoicePromptRequest(title: title, message: message, items: items))
        return options[index]
    }
}

nonisolated struct NonInteractivePromptChannel: PromptChannel {
    init() {}

    func inform(_: String) async throws {}

    func requestText(_ request: TextPromptRequest) async throws -> String {
        throw OperationError(.promptRequired, "interactive input required: \(request.title)")
    }

    func requestCredentials(_ request: CredentialsPromptRequest) async throws -> CredentialsPromptResponse {
        throw OperationError(.promptRequired, "interactive credentials required: \(request.title)")
    }

    func requestCode(_ request: CodePromptRequest) async throws -> CodePromptResponse {
        throw OperationError(.promptRequired, "interactive verification code required: \(request.title)")
    }

    func requestChoice(_ request: ChoicePromptRequest) async throws -> Int {
        throw OperationError(.promptRequired, "interactive selection required: \(request.title)")
    }

    func requestFiles(_ request: FilePromptRequest) async throws -> [PromptSelectedFile] {
        throw OperationError(.promptRequired, "interactive file selection required: \(request.title)")
    }
}

actor TerminalPromptChannel: PromptChannel {
    private let invocation: HostCommands.Invocation
    private var isRaw = false
    private var attemptedFullRaw = false
    private var pending: [UInt8] = []
    private var offset = 0

    init(invocation: HostCommands.Invocation) {
        self.invocation = invocation
    }

    func inform(_ message: String) async throws {
        try await invocation.standardError.write(Data(formatted(message + "\n").utf8))
    }

    func requestText(_ request: TextPromptRequest) async throws -> String {
        try await Trace.span("prompt.text", layer: "prompt", inputs: [
            TraceAttribute("title", .string(request.title)),
            TraceAttribute("secret", .bool(request.isSecret)),
        ]) {
            if let message = request.message, !message.isEmpty {
                try await inform(message)
            }
            let fieldLabel = request.label ?? request.title
            let defaultSuffix = request.defaultValue.isEmpty ? "" : " [\(request.defaultValue)]"
            let promptText = "\(fieldLabel)\(defaultSuffix): "
            while true {
                let raw = try await readLine(prompt: promptText, echo: !request.isSecret)
                let value = request.isSecret ? raw : raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolved = value.isEmpty ? request.defaultValue : value
                if !resolved.isEmpty || request.allowsEmpty {
                    Trace.decision("prompt_text_answered", outcome: request.isSecret ? "redacted" : "provided")
                    return resolved
                }
                try await inform("\(fieldLabel) is required.")
            }
        }
    }

    func requestCredentials(_ request: CredentialsPromptRequest) async throws -> CredentialsPromptResponse {
        try await Trace.span("prompt.credentials", layer: "prompt", inputs: [
            TraceAttribute("title", .string(request.title)),
        ]) {
            if let message = request.message, !message.isEmpty {
                try await inform(message)
            }
            var account = request.prefilledAccount?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if account.isEmpty {
                account = try await readLine(prompt: "\(request.accountLabel): ", echo: true)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !account.isEmpty else {
                throw OperationError(.invalidArgument, "\(request.accountLabel) is required")
            }
            let password = try await readLine(prompt: "\(request.passwordLabel): ", echo: false)
            guard !password.isEmpty else {
                throw OperationError(.invalidArgument, "\(request.passwordLabel) is required")
            }
            return CredentialsPromptResponse(account: account, password: password)
        }
    }

    func requestCode(_ request: CodePromptRequest) async throws -> CodePromptResponse {
        try await Trace.span("prompt.code", layer: "prompt", inputs: [
            TraceAttribute("title", .string(request.title)),
            TraceAttribute("digits", .int(Int64(request.digits))),
            TraceAttribute("incorrect", .bool(request.incorrect)),
        ]) {
            if request.incorrect {
                try await inform("The code you entered was not valid.")
            }
            if request.throttleSeconds > 0 {
                try await inform("Try again in \(request.throttleSeconds) seconds.")
            }
            if let message = request.message, !message.isEmpty {
                try await inform(message)
            }
            let promptLabel: String
            if request.alternatives.isEmpty {
                promptLabel = "\(request.title): "
            } else {
                let keywords = request.alternatives.map { "\"\($0.cliKeyword)\"" }.joined(separator: " or ")
                promptLabel = "\(request.title) (or \(keywords)): "
            }
            while true {
                let reply = try await readLine(prompt: promptLabel, echo: request.echoInTerminal)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let match = request.alternatives.first(where: { $0.cliKeyword.caseInsensitiveCompare(reply) == .orderedSame }) {
                    Trace.decision("prompt_code_action", outcome: match.id)
                    return .alternative(match.id)
                }
                let digits = reply.filter(\.isNumber)
                if digits.count == request.digits {
                    Trace.decision("prompt_code_action", outcome: "code")
                    return .code(digits)
                }
                try await inform("Enter the \(request.digits)-digit code.")
            }
        }
    }

    func requestChoice(_ request: ChoicePromptRequest) async throws -> Int {
        try await Trace.span("prompt.choice", layer: "prompt", inputs: [
            TraceAttribute("title", .string(request.title)),
            TraceAttribute("count", .int(Int64(request.items.count))),
        ]) {
            guard !request.items.isEmpty else {
                throw OperationError(.invalidArgument, "no choices available")
            }
            if let message = request.message, !message.isEmpty {
                try await inform(message)
            }
            for (index, item) in request.items.enumerated() {
                if let subtitle = item.subtitle, !subtitle.isEmpty {
                    try await inform("  \(index + 1)) \(item.title) (\(subtitle))")
                } else {
                    try await inform("  \(index + 1)) \(item.title)")
                }
            }
            while true {
                let reply = try await readLine(prompt: "\(request.title) [1-\(request.items.count)]: ", echo: true)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let number = Int(reply), (1 ... request.items.count).contains(number) {
                    Trace.decision("prompt_choice_selected", outcome: String(number - 1))
                    return number - 1
                }
                try await inform("Enter a number between 1 and \(request.items.count).")
            }
        }
    }

    func requestFiles(_ request: FilePromptRequest) async throws -> [PromptSelectedFile] {
        try await Trace.span("prompt.files", layer: "prompt", inputs: [
            TraceAttribute("title", .string(request.title)),
        ]) {
            if request.usesSystemPickerWhenForeground {
                let canPresent = await MainActor.run { UIApplication.shared.applicationState != .background }
                if canPresent {
                    return try await GUIPromptPresenter.shared.presentFilePicker(request)
                }
            }
            switch request.mode {
            case .openFiles, .openDirectory:
                let raw = try await readLine(prompt: "\(request.title) path: ", echo: true)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else {
                    throw CancellationError()
                }
                let resolved = invocation.path(raw)
                if let hostURL = try await invocation.fileSystem.hostURL(for: resolved, writable: false, followingLast: true) {
                    return [.hostURL(hostURL)]
                }
                return [.invocationPath(resolved)]
            case .openPhotos:
                return try await GUIPromptPresenter.shared.presentFilePicker(request)
            case let .exportFiles(urls):
                let raw = try await readLine(prompt: "\(request.title) destination path: ", echo: true)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else {
                    throw CancellationError()
                }
                let destination = invocation.path(raw)
                let destinationType = try await invocation.fileSystem.fileType(at: destination)
                if urls.count > 1 || destinationType == .directory {
                    try await invocation.fileSystem.createDirectory(destination, withIntermediateDirectories: true)
                    var results: [PromptSelectedFile] = []
                    for url in urls {
                        let target = (destination as NSString).appendingPathComponent(url.lastPathComponent)
                        try await invocation.fileSystem.copyFromHost(url, to: target, permissions: 0o644)
                        results.append(.invocationPath(target))
                    }
                    return results
                } else if let single = urls.first {
                    try await invocation.fileSystem.copyFromHost(single, to: destination, permissions: 0o644)
                    return [.invocationPath(destination)]
                }
                return []
            }
        }
    }

    private func prepareTerminalInput() async throws -> (() -> Void)? {
        if !attemptedFullRaw {
            attemptedFullRaw = true
            isRaw = try await invocation.enableRawTerminal() != nil
        }
        if isRaw {
            return nil
        }
        if case let .host(descriptors) = invocation.origin, invocation.isInputTerminal {
            var saved = termios()
            if tcgetattr(descriptors.input, &saved) == 0 {
                var raw = saved
                cfmakeraw(&raw)
                if tcsetattr(descriptors.input, TCSANOW, &raw) == 0 {
                    let fd = descriptors.input
                    let original = saved
                    return {
                        var copy = original
                        _ = tcsetattr(fd, TCSANOW, &copy)
                    }
                }
            }
        }
        return nil
    }

    private func readLine(prompt: String, echo: Bool) async throws -> String {
        let restore = try await prepareTerminalInput()
        let usesRawRead = isRaw || restore != nil
        defer { restore?() }
        try await invocation.standardError.write(Data(prompt.utf8))
        if usesRawRead {
            return try await readRawLine(echo: echo)
        }
        return try await readCookedLine()
    }

    private func formatted(_ text: String) -> String {
        isRaw ? text.replacingOccurrences(of: "\n", with: "\r\n") : text
    }

    private func nextByte() async throws -> UInt8? {
        if offset < pending.count {
            let byte = pending[offset]
            offset += 1
            return byte
        }
        guard let chunk = try await invocation.standardInput.read(), !chunk.isEmpty else {
            return nil
        }
        pending = Array(chunk)
        offset = 1
        return pending[0]
    }

    private func readCookedLine() async throws -> String {
        var bytes: [UInt8] = []
        while let byte = try await nextByte() {
            if byte == 0x0A {
                if bytes.last == 0x0D {
                    bytes.removeLast()
                }
                return String(decoding: bytes, as: UTF8.self)
            }
            bytes.append(byte)
        }
        if bytes.isEmpty {
            throw OperationError(.promptRequired, "end of input while waiting for interactive prompt")
        }
        if bytes.last == 0x0D {
            bytes.removeLast()
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func readRawLine(echo: Bool) async throws -> String {
        var bytes: [UInt8] = []
        var echoedChars = 0

        while let byte = try await nextByte() {
            switch byte {
            case 0x03:
                try await invocation.standardError.write(Data("\r\n".utf8))
                throw CancellationError()
            case 0x04:
                try await invocation.standardError.write(Data("\r\n".utf8))
                if bytes.isEmpty {
                    throw CancellationError()
                }
                return String(decoding: bytes, as: UTF8.self)
            case 0x0D, 0x0A:
                if byte == 0x0D, offset < pending.count, pending[offset] == 0x0A {
                    offset += 1
                }
                try await invocation.standardError.write(Data("\r\n".utf8))
                return String(decoding: bytes, as: UTF8.self)
            case 0x7F, 0x08:
                guard !bytes.isEmpty else { continue }
                while let last = bytes.popLast(), (last & 0xC0) == 0x80 {}
                if echo, echoedChars > 0 {
                    echoedChars -= 1
                    try await invocation.standardError.write(Data("\u{08} \u{08}".utf8))
                }
            case 0x15:
                bytes.removeAll(keepingCapacity: true)
                if echo, echoedChars > 0 {
                    let erase = String(repeating: "\u{08} \u{08}", count: echoedChars)
                    echoedChars = 0
                    try await invocation.standardError.write(Data(erase.utf8))
                }
            case 0x1B:
                if offset < pending.count {
                    let lead = pending[offset]
                    if lead == 0x5B {
                        offset += 1
                        while offset < pending.count {
                            let next = pending[offset]
                            offset += 1
                            if next >= 0x40, next <= 0x7E { break }
                        }
                    } else if lead == 0x4F {
                        offset = min(offset + 2, pending.count)
                    }
                }
            default:
                guard byte >= 0x20 else { continue }
                bytes.append(byte)
                if echo {
                    if (byte & 0xC0) != 0x80 {
                        echoedChars += 1
                    }
                    try await invocation.standardError.write(Data([byte]))
                }
            }
        }
        try await invocation.standardError.write(Data("\r\n".utf8))
        if bytes.isEmpty {
            throw CancellationError()
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

actor GUIPromptChannel: PromptChannel {
    private var pendingNotices: [String] = []

    init() {}

    func inform(_ message: String) async throws {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            pendingNotices.append(trimmed)
        }
    }

    private func mergedMessage(_ explicit: String?) -> String? {
        let notices = pendingNotices
        pendingNotices.removeAll()
        let parts = ([explicit] + notices.map(Optional.some)).compactMap { value -> String? in
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    func requestText(_ request: TextPromptRequest) async throws -> String {
        var resolved = request
        resolved.message = mergedMessage(request.message)
        return try await Trace.span("prompt.gui.text", layer: "prompt", inputs: [
            TraceAttribute("title", .string(request.title)),
            TraceAttribute("secret", .bool(request.isSecret)),
        ]) {
            try await GUIPromptPresenter.shared.presentSheet { finish in
                GUITextPromptSheet(request: resolved, finish: finish)
            }
        }
    }

    func requestCredentials(_ request: CredentialsPromptRequest) async throws -> CredentialsPromptResponse {
        var resolved = request
        resolved.message = mergedMessage(request.message)
        return try await Trace.span("prompt.gui.credentials", layer: "prompt", inputs: [
            TraceAttribute("title", .string(request.title)),
        ]) {
            try await GUIPromptPresenter.shared.presentSheet { finish in
                GUICredentialsPromptSheet(request: resolved, finish: finish)
            }
        }
    }

    func requestCode(_ request: CodePromptRequest) async throws -> CodePromptResponse {
        var resolved = request
        resolved.message = mergedMessage(request.message)
        return try await Trace.span("prompt.gui.code", layer: "prompt", inputs: [
            TraceAttribute("title", .string(request.title)),
            TraceAttribute("digits", .int(Int64(request.digits))),
            TraceAttribute("incorrect", .bool(request.incorrect)),
        ]) {
            try await GUIPromptPresenter.shared.presentSheet { finish in
                GUICodePromptSheet(request: resolved, finish: finish)
            }
        }
    }

    func requestChoice(_ request: ChoicePromptRequest) async throws -> Int {
        var resolved = request
        resolved.message = mergedMessage(request.message)
        return try await Trace.span("prompt.gui.choice", layer: "prompt", inputs: [
            TraceAttribute("title", .string(request.title)),
            TraceAttribute("count", .int(Int64(request.items.count))),
        ]) {
            try await GUIPromptPresenter.shared.presentSheet { finish in
                GUIChoicePromptSheet(request: resolved, finish: finish)
            }
        }
    }

    func requestFiles(_ request: FilePromptRequest) async throws -> [PromptSelectedFile] {
        _ = mergedMessage(nil)
        return try await Trace.span("prompt.gui.files", layer: "prompt", inputs: [
            TraceAttribute("title", .string(request.title)),
        ]) {
            try await GUIPromptPresenter.shared.presentFilePicker(request)
        }
    }
}

@MainActor
final class GUIPromptPresenter {
    static let shared = GUIPromptPresenter()
    private static var dismissalDelegateKey: UInt8 = 0

    private var active = false
    private var queue: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    private init() {}

    private func acquireSlot() async throws {
        if !active {
            active = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.append((id, continuation))
            }
        } onCancel: {
            Task { @MainActor in
                if let index = self.queue.firstIndex(where: { $0.id == id }) {
                    let entry = self.queue.remove(at: index)
                    entry.continuation.resume(throwing: CancellationError())
                }
            }
        }
    }

    private func releaseSlot() {
        if queue.isEmpty {
            active = false
        } else {
            let next = queue.removeFirst()
            next.continuation.resume()
        }
    }

    private func waitForPresenter() async throws -> UIViewController {
        while true {
            try Task.checkCancellation()
            guard UIApplication.shared.applicationState != .background else {
                throw OperationError(.missingPrecondition, "Swipterm is in the background")
            }
            let presenter = try HostModalPresenter.topViewController()
            if presenter.viewIfLoaded?.window != nil,
               presenter.presentedViewController == nil,
               !(presenter is UIAlertController),
               !presenter.isBeingPresented,
               !presenter.isBeingDismissed
            {
                return presenter
            }
            try await Task.sleep(seconds: 0.15)
        }
    }

    func presentSheet<Value: Sendable, Content: View>(
        @ViewBuilder makeView: @MainActor (@escaping @Sendable (Result<Value, any Error>) -> Void) -> Content
    ) async throws -> Value {
        try await acquireSlot()
        defer { releaseSlot() }
        let presenter = try await waitForPresenter()
        presenter.view.endEditing(true)
        let box = PromptSheetCompletionBox<Value>()
        var hosted: UIViewController?
        let view = makeView { result in
            MainActor.assumeIsolated {
                guard box.tryResolve(result) else { return }
                if let hosted, hosted.presentingViewController != nil {
                    hosted.dismiss(animated: true) {
                        box.deliver()
                    }
                } else {
                    box.deliver()
                }
            }
        }
        let controller = UIHostingController(rootView: view)
        hosted = controller
        controller.modalPresentationStyle = .formSheet
        let dismissal = SheetDismissalBridge {
            if box.tryResolve(.failure(CancellationError())) {
                box.deliver()
            }
        }
        objc_setAssociatedObject(controller, &Self.dismissalDelegateKey, dismissal, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        controller.presentationController?.delegate = dismissal
        defer { ModalPresentations.app.didDismiss(controller) }
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<Value, any Error>, Never>) in
                box.attach(continuation)
                ModalPresentations.app.present(controller, from: presenter)
            }
        } onCancel: {
            Task { @MainActor in
                if box.tryResolve(.failure(CancellationError())) {
                    if controller.presentingViewController != nil {
                        controller.dismiss(animated: true) {
                            box.deliver()
                        }
                    } else {
                        box.deliver()
                    }
                }
            }
        }
        return try outcome.get()
    }

    func presentFilePicker(_ request: FilePromptRequest) async throws -> [PromptSelectedFile] {
        try await acquireSlot()
        defer { releaseSlot() }
        _ = try await waitForPresenter()
        switch request.mode {
        case let .openFiles(allowsMultiple, contentTypes):
            guard let urls = try await HostModalPresenter.presentDocumentPicker(
                .openFiles(allowsMultiple: allowsMultiple, contentTypes: contentTypes)
            ), !urls.isEmpty else {
                throw CancellationError()
            }
            return urls.map(PromptSelectedFile.hostURL)
        case .openDirectory:
            guard let urls = try await HostModalPresenter.presentDocumentPicker(.openFolder), !urls.isEmpty else {
                throw CancellationError()
            }
            return urls.map(PromptSelectedFile.hostURL)
        case let .openPhotos(allowsMultiple):
            guard let providers = try await HostModalPresenter.presentPhotoPicker(
                allowsMultipleSelection: allowsMultiple
            ), !providers.isEmpty else {
                throw CancellationError()
            }
            return providers.map(PromptSelectedFile.photo)
        case let .exportFiles(urls):
            guard let exported = try await HostModalPresenter.presentDocumentPicker(.export(urls)) else {
                throw CancellationError()
            }
            return exported.map(PromptSelectedFile.hostURL)
        }
    }
}

@MainActor
private final class PromptSheetCompletionBox<Value: Sendable> {
    private var continuation: CheckedContinuation<Result<Value, any Error>, Never>?
    private var result: Result<Value, any Error>?
    private var resolved = false
    private var delivered = false

    func attach(_ continuation: CheckedContinuation<Result<Value, any Error>, Never>) {
        if delivered, let result {
            self.result = nil
            continuation.resume(returning: result)
        } else {
            self.continuation = continuation
        }
    }

    func tryResolve(_ value: Result<Value, any Error>) -> Bool {
        guard !resolved else { return false }
        resolved = true
        result = value
        return true
    }

    func deliver() {
        guard resolved, !delivered else { return }
        delivered = true
        if let continuation, let result {
            self.continuation = nil
            self.result = nil
            continuation.resume(returning: result)
        }
    }
}

@MainActor
private final class SheetDismissalBridge: NSObject, UIAdaptivePresentationControllerDelegate {
    private var onDismiss: (() -> Void)?

    init(onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
    }

    func presentationControllerDidDismiss(_: UIPresentationController) {
        onDismiss?()
        onDismiss = nil
    }
}

private extension PromptKeyboardKind {
    var uiKeyboardType: UIKeyboardType {
        switch self {
        case .standard: .default
        case .email: .emailAddress
        case .url: .URL
        case .number: .numberPad
        case .ascii: .asciiCapable
        }
    }
}

private struct GUITextPromptSheet: View {
    let request: TextPromptRequest
    let finish: (Result<String, any Error>) -> Void

    @State private var text: String
    @FocusState private var isFocused: Bool

    init(request: TextPromptRequest, finish: @escaping (Result<String, any Error>) -> Void) {
        self.request = request
        self.finish = finish
        _text = State(initialValue: request.defaultValue)
    }

    private var canSubmit: Bool {
        request.allowsEmpty || !resolvedValue.isEmpty
    }

    private var resolvedValue: String {
        request.isSecret ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStackCompat {
            Form {
                Section {
                    if request.isSecret {
                        SecureField(request.label ?? request.title, text: $text, prompt: Text(verbatim: request.placeholder))
                            .focused($isFocused)
                            .submitLabel(.done)
                            .onSubmit(submit)
                    } else {
                        TextField(request.label ?? request.title, text: $text, prompt: Text(verbatim: request.placeholder))
                            .keyboardType(request.keyboard.uiKeyboardType)
                            .textInputAutocapitalization(request.keyboard == .standard ? .sentences : .never)
                            .disableAutocorrection(request.keyboard != .standard)
                            .focused($isFocused)
                            .submitLabel(.done)
                            .onSubmit(submit)
                    }
                } footer: {
                    if let message = request.message {
                        Text(verbatim: message)
                    }
                }
            }
            .scrollDismissesKeyboardInteractivelyCompat()
            .navigationTitle(Text(verbatim: request.title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        finish(.failure(CancellationError()))
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Continue", action: submit)
                        .disabled(!canSubmit)
                }
            }
            .onAppear {
                isFocused = true
            }
        }
        .presentationDetentsCompat([.medium, .large], dragIndicator: .visible)
    }

    private func submit() {
        guard canSubmit else { return }
        finish(.success(resolvedValue))
    }
}

private struct GUICredentialsPromptSheet: View {
    private enum Field {
        case account, password
    }

    let request: CredentialsPromptRequest
    let finish: (Result<CredentialsPromptResponse, any Error>) -> Void

    @State private var account: String
    @State private var password = ""
    @FocusState private var focusedField: Field?

    init(
        request: CredentialsPromptRequest,
        finish: @escaping (Result<CredentialsPromptResponse, any Error>) -> Void
    ) {
        self.request = request
        self.finish = finish
        _account = State(initialValue: request.prefilledAccount ?? "")
    }

    private var trimmedAccount: String {
        account.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        !trimmedAccount.isEmpty && !password.isEmpty
    }

    var body: some View {
        NavigationStackCompat {
            Form {
                Section {
                    LabeledContentCompat {
                        TextField(request.accountLabel, text: $account, prompt: Text("Required"))
                            .foregroundStyle(.primary)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .textContentType(.username)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .focused($focusedField, equals: .account)
                            .submitLabel(.next)
                            .onSubmit { focusedField = .password }
                    } label: {
                        Text(verbatim: request.accountLabel)
                    }
                    LabeledContentCompat {
                        SecureField(request.passwordLabel, text: $password, prompt: Text("Required"))
                            .foregroundStyle(.primary)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .textContentType(.password)
                            .focused($focusedField, equals: .password)
                            .submitLabel(.go)
                            .onSubmit(submit)
                    } label: {
                        Text(verbatim: request.passwordLabel)
                    }
                } footer: {
                    if let message = request.message {
                        Text(verbatim: message)
                    }
                }
            }
            .scrollDismissesKeyboardInteractivelyCompat()
            .navigationTitle(Text(verbatim: request.title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        finish(.failure(CancellationError()))
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Continue", action: submit)
                        .disabled(!canSubmit)
                }
            }
            .onAppear {
                focusedField = trimmedAccount.isEmpty ? .account : .password
            }
        }
        .presentationDetentsCompat([.medium, .large], dragIndicator: .visible)
    }

    private func submit() {
        guard canSubmit else { return }
        finish(.success(CredentialsPromptResponse(account: trimmedAccount, password: password)))
    }
}

private struct GUICodePromptSheet: View {
    let request: CodePromptRequest
    let finish: (Result<CodePromptResponse, any Error>) -> Void

    @State private var code = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        NavigationStackCompat {
            Form {
                Section {
                    TextField(
                        text: $code,
                        prompt: Text(verbatim: String(repeating: "0", count: max(1, request.digits)))
                    ) {
                        Text(verbatim: request.title)
                    }
                    .font(.body.monospaced())
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .multilineTextAlignment(.center)
                    .focused($isFocused)
                    .submitLabel(.done)
                    .onSubmit(submitCode)
                    .onChangeCompat(of: code) { newValue in
                        let filtered = String(newValue.filter(\.isNumber).prefix(request.digits))
                        if filtered != newValue {
                            code = filtered
                        }
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if request.incorrect {
                            Text("The code you entered was not valid.")
                                .foregroundStyle(.red)
                        }
                        if request.throttleSeconds > 0 {
                            Text(verbatim: "Try again in \(request.throttleSeconds)s")
                                .foregroundStyle(request.incorrect ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                        }
                        if let message = request.message {
                            Text(verbatim: message)
                        }
                    }
                }

                if !request.alternatives.isEmpty {
                    Section {
                        ForEach(request.alternatives) { alternative in
                            Button(alternative.label) {
                                finish(.success(.alternative(alternative.id)))
                            }
                        }
                    }
                }
            }
            .scrollDismissesKeyboardInteractivelyCompat()
            .navigationTitle(Text(verbatim: request.title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        finish(.failure(CancellationError()))
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Continue", action: submitCode)
                        .disabled(code.count != request.digits)
                }
            }
            .onAppear {
                isFocused = true
            }
        }
        .presentationDetentsCompat([.medium, .large], dragIndicator: .visible)
    }

    private func submitCode() {
        guard code.count == request.digits else { return }
        finish(.success(.code(code)))
    }
}

private struct GUIChoicePromptSheet: View {
    let request: ChoicePromptRequest
    let finish: (Result<Int, any Error>) -> Void

    var body: some View {
        NavigationStackCompat {
            Form {
                Section {
                    ForEach(request.items) { item in
                        Button {
                            finish(.success(item.id))
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: item.title)
                                    .foregroundStyle(.primary)
                                if let subtitle = item.subtitle, !subtitle.isEmpty {
                                    Text(verbatim: subtitle)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } footer: {
                    if let message = request.message {
                        Text(verbatim: message)
                    }
                }
            }
            .navigationTitle(Text(verbatim: request.title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        finish(.failure(CancellationError()))
                    }
                }
            }
        }
        .presentationDetentsCompat([.medium, .large], dragIndicator: .visible)
    }
}

#if DEBUG || SIDELOAD
    nonisolated struct PromptChannelDeveloperAdapter: AppleDeveloperPrompt {
        let prompt: any PromptChannel
        var prefilledAccount: String?
        var signInNotice: String?

        func credentials() async throws -> (account: String, password: String) {
            let response = try await prompt.requestCredentials(CredentialsPromptRequest(
                title: "Apple Developer",
                message: signInNotice,
                prefilledAccount: prefilledAccount,
                accountLabel: "Apple Account",
                passwordLabel: "Password"
            ))
            return (response.account, response.password)
        }

        func verificationCodeSent(to phone: TrustedPhoneNumber?) async throws {
            if let phone {
                try await prompt.inform(String(localized: "A verification code was sent to \(phone.displayNumber)."))
            } else {
                try await prompt.inform(String(localized: "Enter the verification code sent to your other devices."))
            }
        }

        func verificationCode(allowSMS: Bool, incorrect: Bool) async throws -> VerificationAction {
            var alternatives = [
                CodePromptAlternative(id: "resend", cliKeyword: "resend", label: String(localized: "Send Another Code")),
            ]
            if allowSMS {
                alternatives.append(
                    CodePromptAlternative(id: "sms", cliKeyword: "sms", label: String(localized: "Send Text Message"))
                )
            }
            let response = try await prompt.requestCode(CodePromptRequest(
                title: String(localized: "Verification Code"),
                digits: 6,
                incorrect: incorrect,
                echoInTerminal: false,
                alternatives: alternatives
            ))
            return switch response {
            case let .code(code): .code(code)
            case let .alternative(action) where action == "sms": .sms
            case .alternative: .resend
            }
        }

        func choosePhoneNumber(_ phones: [TrustedPhoneNumber]) async throws -> TrustedPhoneNumber {
            try await prompt.choose(
                title: String(localized: "Phone Number"),
                from: phones,
                label: \.displayNumber
            )
        }
    }

    nonisolated extension PromptChannel {
        func appleDeveloperPrompt(account: String? = nil, notice: String? = nil) -> any AppleDeveloperPrompt {
            PromptChannelDeveloperAdapter(prompt: self, prefilledAccount: account, signInNotice: notice)
        }
    }
#endif
