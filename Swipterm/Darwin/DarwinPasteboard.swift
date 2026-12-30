#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import UIKit
    import UniformTypeIdentifiers

    final nonisolated class DarwinPasteboard: @unchecked Sendable {
        private enum Format: String {
            case text = "txt"
            case postScript = "ps"
            case richText = "rtf"

            var type: String {
                switch self {
                case .text: UTType.utf8PlainText.identifier
                case .postScript: "com.adobe.encapsulated-postscript"
                case .richText: UTType.rtf.identifier
                }
            }
        }

        private let clipboard: HostClipboard
        private let lock = NSLock()
        private var namedBoards: [String: [String: Data]] = [:]

        init(clipboard: HostClipboard) {
            self.clipboard = clipboard
        }

        func handleCommand(_ name: String, _ invocation: HostCommandInvocation) async throws -> Int32 {
            let copies = name == "pbcopy"
            let usage = "Usage: \(name) [-help]" + (copies ? "" : " [-Prefer rtf|ps|txt]") + "\n"
            var board = "general"
            var formats: [Format] = [.text, .postScript, .richText]
            var arguments = invocation.arguments.makeIterator()
            while let argument = arguments.next() {
                switch argument {
                case "-help", "-h", "-H":
                    try await invocation.standardError.write(Data(usage.utf8))
                    return 0
                case "-pboard":
                    guard let value = arguments.next(), ["general", "ruler", "find", "font"].contains(value) else {
                        try await invocation.standardError.write(Data(usage.utf8))
                        return 1
                    }
                    board = value
                case "-Prefer" where !copies, "-prefer" where !copies:
                    guard let value = arguments.next(), let format = Format(rawValue: value == "ascii" ? "txt" : value) else {
                        try await invocation.standardError.write(Data(usage.utf8))
                        return 1
                    }
                    formats = [format] + formats.filter { $0 != format }
                default:
                    try await invocation.standardError.write(Data(usage.utf8))
                    return 1
                }
            }
            let encoding = Self.textEncoding(in: invocation.environment)
            return copies
                ? try await copy(invocation, to: board, encoding: encoding)
                : try await paste(invocation, from: board, formats: formats, encoding: encoding)
        }

        func handleRequest(_ invocation: HostCommandInvocation) async throws -> Int32 {
            let arguments = invocation.arguments
            let response: Data
            switch arguments.first {
            case "count":
                response = Data(String(UIPasteboard.general.changeCount).utf8)
            case "types":
                let types = UIPasteboard.general.types(forItemSet: nil) ?? []
                response = try PropertyListSerialization.data(fromPropertyList: types, format: .binary, options: 0)
            case "read" where arguments.count == 2:
                guard let data = try content(ofType: arguments[1]) else { return 1 }
                response = data
            case "read" where arguments.count == 3:
                guard let index = Int(arguments[2]), (0 ..< UIPasteboard.general.numberOfItems).contains(index),
                      let data = UIPasteboard.general.data(
                          forPasteboardType: arguments[1],
                          inItemSet: IndexSet(integer: index)
                      )?.first
                else { return 1 }
                response = data
            case "write":
                let value = try await PropertyListSerialization.propertyList(from: Self.input(of: invocation), format: nil)
                guard let items = value as? [[String: Any]],
                      items.allSatisfy({ !$0.isEmpty && $0.values.allSatisfy { $0 is String || $0 is Data } })
                else { return 1 }
                let count = try clipboard.replaceItems(items, localOnly: arguments.dropFirst() == ["local"])
                response = Data(String(count).utf8)
            default:
                return 2
            }
            try await invocation.standardOutput.write(response)
            return 0
        }

        private func copy(_ invocation: HostCommandInvocation, to board: String, encoding: String.Encoding) async throws -> Int32 {
            var data = try await Self.input(of: invocation)
            let format: Format
            if data.starts(with: "{\\rtf".utf8) {
                format = .richText
            } else if data.starts(with: "%!PS-Adobe-2.0 EPSF-".utf8) {
                format = .postScript
            } else {
                guard let string = String(data: data, encoding: encoding) ?? String(data: data, encoding: .utf8) else {
                    try await invocation.standardError.write(Data("pbcopy: invalid text encoding\n".utf8))
                    return 1
                }
                format = .text
                data = Data(string.utf8)
            }
            if board == "general" {
                let value: Any = format == .text ? String(decoding: data, as: UTF8.self) : data
                try clipboard.replaceItems(data.isEmpty ? [] : [[format.type: value]])
                return 0
            }
            lock.withLock {
                namedBoards[board] = data.isEmpty ? nil : [format.type: data]
            }
            return 0
        }

        private func paste(
            _ invocation: HostCommandInvocation,
            from board: String,
            formats: [Format],
            encoding: String.Encoding
        ) async throws -> Int32 {
            let item = lock.withLock { namedBoards[board] }
            for format in formats {
                guard var data = try board == "general" ? content(ofType: format.type) : item?[format.type] else { continue }
                if format == .text, encoding != .utf8 {
                    guard let converted = String(decoding: data, as: UTF8.self).data(using: encoding, allowLossyConversion: true) else {
                        return 1
                    }
                    data = converted
                }
                try await invocation.standardOutput.write(data)
                break
            }
            return 0
        }

        private func content(ofType type: String) throws -> Data? {
            type == UTType.utf8PlainText.identifier
                ? try clipboard.read(mime: "text/plain;charset=utf-8")
                : UIPasteboard.general.data(forPasteboardType: type)
        }

        private static func input(of invocation: HostCommandInvocation) async throws -> Data {
            var data = Data()
            while let chunk = try await invocation.standardInput.read() {
                data.append(chunk)
            }
            return data
        }

        private static func textEncoding(in environment: [String: String]) -> String.Encoding {
            let locale = ["LC_ALL", "LC_CTYPE", "LANG"].compactMap { environment[$0] }.first { !$0.isEmpty }
            guard let locale, let dot = locale.firstIndex(of: ".") else { return .utf8 }
            let charset = String(locale[locale.index(after: dot)...].prefix { $0 != "@" })
            let encoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            guard encoding != kCFStringEncodingInvalidId, encoding != CFStringBuiltInEncodings.ASCII.rawValue else { return .utf8 }
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
        }
    }
#endif
