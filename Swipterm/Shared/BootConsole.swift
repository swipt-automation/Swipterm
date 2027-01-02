import Foundation
import SwiptermKit

final nonisolated class ConsoleNewlineNormalizer: @unchecked Sendable {
    private let lock = NSLock()
    private var lastByteWasCR = false

    func normalize(_ data: Data) -> Data {
        lock.withLock {
            var out = Data()
            out.reserveCapacity(data.count + 16)
            for byte in data {
                if byte == 0x0A, !lastByteWasCR {
                    out.append(0x0D)
                }
                out.append(byte)
                lastByteWasCR = (byte == 0x0D)
            }
            return out
        }
    }
}

nonisolated struct ConsoleBlankLineFilter {
    private var blankLines = Data()
    private var pending = Data()
    private var escape: Data?
    private var lineHasContent = false

    mutating func filter(_ data: Data) -> Data {
        var out = Data()
        for byte in data {
            if lineHasContent {
                out.append(byte)
                lineHasContent = byte != 0x0A
                continue
            }
            if var sequence = escape {
                sequence.append(byte)
                let isCSI = sequence.count > 1 && sequence[sequence.startIndex + 1] == UInt8(ascii: "[")
                if isCSI, sequence.count == 2 || !(0x40 ... 0x7E).contains(byte) {
                    escape = sequence
                    continue
                }
                escape = nil
                if isCSI, byte == UInt8(ascii: "m") {
                    pending.append(sequence)
                } else {
                    out.append(blankLines)
                    beginLine(with: sequence, into: &out)
                }
                continue
            }
            switch byte {
            case 0x0A:
                blankLines.append(pending)
                blankLines.append(byte)
                pending.removeAll()
            case 0x1B:
                escape = Data([byte])
            case 0x00 ... 0x20, 0x7F:
                pending.append(byte)
            default:
                beginLine(with: Data([byte]), into: &out)
            }
        }
        return out
    }

    private mutating func beginLine(with bytes: Data, into out: inout Data) {
        out.append(pending)
        out.append(bytes)
        blankLines.removeAll()
        pending.removeAll()
        lineHasContent = true
    }
}

nonisolated enum ConsoleText {
    static func plain(_ chunks: some Sequence<Data>) -> String {
        var data = Data()
        for chunk in chunks {
            data.append(chunk)
        }
        var lines: [String] = []
        var line = String.UnicodeScalarView()
        var scalars = String(decoding: data, as: UTF8.self).unicodeScalars.makeIterator()
        var pending: Unicode.Scalar?
        func next() -> Unicode.Scalar? {
            if let scalar = pending {
                pending = nil
                return scalar
            }
            return scalars.next()
        }
        while let scalar = next() {
            switch scalar {
            case "\u{1B}":
                skipEscape(next: next)
            case "\n":
                lines.append(String(line))
                line.removeAll()
            case "\r":
                var following = next()
                while following == "\r" {
                    following = next()
                }
                if let following, following != "\n" {
                    line.removeAll()
                }
                pending = following
            case "\u{8}":
                if !line.isEmpty {
                    line.removeLast()
                }
            case "\t":
                line.append(scalar)
            default:
                if scalar.value >= 0x20, scalar.value != 0x7F {
                    line.append(scalar)
                }
            }
        }
        if !line.isEmpty {
            lines.append(String(line))
        }
        return lines.joined(separator: "\n")
    }

    private static func skipEscape(next: () -> Unicode.Scalar?) {
        guard let introducer = next() else { return }
        switch introducer {
        case "[":
            while let scalar = next(), !(0x40 ... 0x7E).contains(scalar.value) {}
        case "]", "P", "_", "^":
            var previous: Unicode.Scalar?
            while let scalar = next() {
                if scalar == "\u{7}" || (previous == "\u{1B}" && scalar == "\\") {
                    break
                }
                previous = scalar
            }
        default:
            var scalar: Unicode.Scalar? = introducer
            while let current = scalar, (0x20 ... 0x2F).contains(current.value) {
                scalar = next()
            }
        }
    }
}

nonisolated enum ConsoleMeter {
    case download(DownloadMeter)
    case extraction(name: String?, fraction: Double, elapsed: TimeInterval)

    func lines(width: Int) -> [String] {
        switch self {
        case let .download(meter):
            meter.lines(width: width)
        case let .extraction(name, fraction, elapsed):
            ConsoleLayout.progress(name: name, fields: [ConsoleFormat.clock(elapsed)], fraction: fraction, width: width)
        }
    }
}

nonisolated struct DownloadMeter {
    private struct Sample {
        let time: TimeInterval
        let bytes: Int64
    }

    private static let window: TimeInterval = 3

    private let start: TimeInterval
    private let name: String?
    private let resumedBytes: Int64
    private var now: TimeInterval
    private(set) var bytesWritten: Int64 = 0
    private(set) var totalBytes: Int64?
    private var samples: [Sample] = []

    init(start: TimeInterval, name: String?, resumedBytes: Int64 = 0) {
        self.start = start
        self.name = name
        self.resumedBytes = resumedBytes
        now = start
    }

    mutating func update(bytesWritten: Int64, totalBytes: Int64?) {
        now = ProcessInfo.processInfo.systemUptime
        self.bytesWritten = bytesWritten
        self.totalBytes = totalBytes
        samples.append(Sample(time: now, bytes: bytesWritten))
        while samples.count > 2, now - samples[1].time >= Self.window {
            samples.removeFirst()
        }
    }

    var fractionCompleted: Double? {
        totalBytes.map { Double(bytesWritten) / Double(max($0, 1)) }
    }

    var remainingTime: TimeInterval? {
        guard let totalBytes, let recentRate, recentRate > 0 else { return nil }
        return Double(totalBytes - bytesWritten) / recentRate
    }

    func lines(width: Int) -> [String] {
        let elapsed = now - start
        let complete = totalBytes.map { bytesWritten >= $0 } ?? false
        let rate = complete ? Double(bytesWritten - resumedBytes) / elapsed : recentRate
        let clock = (complete ? elapsed : remainingTime).map(ConsoleFormat.clock) ?? "--:--"
        let fields = [ConsoleFormat.transfer(bytesWritten, of: totalBytes), rate.map(ConsoleFormat.rate), clock].compactMap(\.self)
        return ConsoleLayout.progress(name: name, fields: fields, fraction: fractionCompleted, width: width)
    }

    private var recentRate: Double? {
        let first = samples.first!, last = samples.last!
        let span = last.time - first.time
        guard span >= 1 else { return nil }
        return Double(last.bytes - first.bytes) / span
    }
}

nonisolated enum ConsoleFormat {
    private static let units = ["B", "KiB", "MiB", "GiB", "TiB"]

    static func size(_ bytes: Int64) -> String {
        let (divisor, unit) = scale(Double(bytes))
        return String(format: "%.1f", Double(bytes) / divisor) + " " + unit
    }

    static func transfer(_ written: Int64, of total: Int64?) -> String {
        guard let total, written < total else { return size(written) }
        let (divisor, unit) = scale(Double(total))
        return String(format: "%.1f / %.1f", Double(written) / divisor, Double(total) / divisor) + " " + unit
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        let (divisor, unit) = scale(bytesPerSecond)
        let value = bytesPerSecond / divisor
        let format = value < 9.995 ? "%.2f" : value < 99.95 ? "%.1f" : "%.0f"
        return String(format: format, value) + " " + unit + "/s"
    }

    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds < 100 * 3600 else { return "--:--" }
        let seconds = Int(seconds)
        let (hours, minutes) = (seconds / 3600, seconds / 60 % 60)
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds % 60)
        }
        return String(format: "%02d:%02d", minutes, seconds % 60)
    }

    private static func scale(_ value: Double) -> (divisor: Double, unit: String) {
        var divisor = 1.0
        var index = 0
        while index < units.count - 1, value / divisor > 2048 {
            divisor *= 1024
            index += 1
        }
        return (divisor, units[index])
    }
}

nonisolated enum ConsoleLayout {
    private static let minimumBar = 10
    private static let minimumName = 8

    static func progress(name: String?, fields: [String], fraction: Double?, width: Int) -> [String] {
        guard let fraction else {
            return Self.info(name: name, fields: fields, width: width)
        }
        let info = fields.joined(separator: " ")
        let percent = String(format: "%3d%%", Int(fraction * 100))
        let tail = info.count + 1 + 1 + percent.count
        if let name {
            let room = width - 1 - 2 - tail - minimumBar
            if room >= min(name.count, minimumName) {
                let label = String(name.prefix(room))
                let available = width - 1 - label.count - 2 - tail
                let barWidth = min(available, max(minimumBar, width * 2 / 5))
                return [" " + label + String(repeating: " ", count: 2 + available - barWidth) + info + " " + bar(fraction, width: barWidth) + " " + percent]
            }
        } else if width - 1 - tail >= minimumBar {
            let barWidth = min(width - 1 - tail, max(minimumBar, width * 2 / 5))
            return [" " + info + " " + bar(fraction, width: barWidth) + " " + percent]
        }
        return Self.info(name: name, fields: fields, width: width) + [" " + bar(fraction, width: width - 2 - percent.count) + " " + percent]
    }

    private static func info(name: String?, fields: [String], width: Int) -> [String] {
        var fields = fields
        while fields.count > 1, 1 + fields.joined(separator: " ").count > width {
            fields.removeLast()
        }
        let info = String(fields.joined(separator: " ").prefix(width - 1))
        guard let name else {
            return [" " + info]
        }
        let gap = width - 1 - name.count - info.count
        if gap >= 2 {
            return [" " + name + String(repeating: " ", count: gap) + info]
        }
        return [" " + String(name.prefix(width - 1)), " " + info]
    }

    private static func bar(_ fraction: Double, width: Int) -> String {
        let inner = width - 2
        let filled = Int(Double(inner) * fraction)
        return "[" + String(repeating: "#", count: filled) + String(repeating: "-", count: inner - filled) + "]"
    }
}

final class ConsoleBuffer {
    nonisolated struct Failure: LocalizedError {
        let summary: String
        let output: String

        var errorDescription: String? {
            output.isEmpty ? summary : "\(output)\n\(summary)"
        }
    }

    private struct Progress {
        var meter: ConsoleMeter
        var chunkIndex: Int?
        var lineLengths: [Int] = []
    }

    private static let outputDrainTimeout: TimeInterval = 1

    private(set) var terminalSize: TerminalSize
    private(set) var chunks: [Data] = []
    private(set) var progressEpoch: UInt64 = 0
    private(set) var isClosed = false
    private var listeners: [UUID: (showsProgress: Bool, handler: (Data) -> Void)] = [:]
    private var openProgress: Progress?
    private var terminal: (any TerminalEndpoint)?

    init(terminalSize: TerminalSize = TerminalSize(columns: 40, rows: 24)) {
        self.terminalSize = terminalSize
    }

    /// Without `showsProgress`, the handler receives a progress bar once, when it ends.
    func subscribe(showsProgress: Bool = true, _ handler: @escaping (Data) -> Void) -> UUID {
        let id = UUID()
        for (index, chunk) in chunks.enumerated() where showsProgress || index != openProgress?.chunkIndex {
            handler(chunk)
        }
        if !isClosed {
            listeners[id] = (showsProgress, handler)
        }
        return id
    }

    func unsubscribe(_ id: UUID) {
        listeners.removeValue(forKey: id)
    }

    func close() {
        isClosed = true
        listeners.removeAll()
    }

    func resize(columns: UInt16, rows: UInt16) {
        let size = TerminalSize(columns: columns, rows: rows)
        guard columns > 0, rows > 0, size != terminalSize else { return }
        let previous = terminalSize
        terminalSize = size
        terminal?.resize(size)
        if columns != previous.columns, openProgress != nil {
            renderProgress()
        }
    }

    func run(_ command: String, terminal: any TerminalEndpoint, spawn: () async throws -> any GuestProcess) async throws {
        let start = chunks.endIndex
        self.terminal = terminal
        defer {
            terminal.close()
            self.terminal = nil
        }
        let output = Task.detached {
            var filter = ConsoleBlankLineFilter()
            for await chunk in terminal.output {
                let visible = filter.filter(chunk)
                guard !visible.isEmpty else { continue }
                await self.append(visible)
            }
        }
        let summary: String
        do {
            let process = try await spawn()
            let termination = await withTaskCancellationHandler {
                await process.termination
            } onCancel: {
                process.cancel()
            }
            if Task.isCancelled {
                terminal.close()
            }
            let drainDeadline = Task {
                try await Task.sleep(seconds: Self.outputDrainTimeout)
                terminal.close()
            }
            await output.value
            drainDeadline.cancel()
            switch termination {
            case .exited(0):
                try Task.checkCancellation()
                return
            case let .exited(code):
                summary = "\(command) exited with status \(code)"
            case let .signaled(signal):
                summary = "\(command) was terminated by signal \(signal.rawValue)"
            }
        } catch {
            terminal.close()
            await output.value
            if error is CancellationError { throw error }
            summary = "\(command): \(error.diagnosticMessage)"
        }
        try Task.checkCancellation()
        let outputChunks = chunks[start...]
        let text = await Task.detached {
            ConsoleText.plain(outputChunks).trimmingCharacters(in: .whitespacesAndNewlines)
        }.value
        throw Failure(summary: summary, output: text)
    }

    func append(_ chunk: Data) {
        guard !isClosed else { return }
        chunks.append(chunk)
        for listener in listeners.values {
            listener.handler(chunk)
        }
    }

    func appendStep(_ title: String) {
        endProgress()
        appendLines("\u{1B}[1m==> \(title)\u{1B}[0m\r\n")
    }

    func appendError(_ error: any Error) {
        let message = (error as? Failure)?.summary ?? error.diagnosticMessage
        endProgress()
        appendLines("\u{1B}[1;31merror:\u{1B}[0m \(message)\r\n")
    }

    func updateProgress(_ meter: ConsoleMeter, epoch: UInt64) {
        guard !isClosed, progressEpoch == epoch else { return }
        var progress = openProgress ?? Progress(meter: meter)
        progress.meter = meter
        openProgress = progress
        renderProgress()
    }

    func updateDownload(bytesWritten: Int64, totalBytes: Int64?, name: String?, start: TimeInterval, epoch: UInt64, resumedBytes: Int64 = 0) {
        var meter = DownloadMeter(start: start, name: name, resumedBytes: resumedBytes)
        if case let .download(current)? = openProgress?.meter {
            meter = current
        }
        meter.update(bytesWritten: bytesWritten, totalBytes: totalBytes)
        updateProgress(.download(meter), epoch: epoch)
    }

    func endProgress() {
        progressEpoch &+= 1
        let chunkIndex = openProgress?.chunkIndex
        openProgress = nil
        if let chunkIndex {
            for listener in listeners.values where !listener.showsProgress {
                listener.handler(chunks[chunkIndex])
            }
            append(Data("\r\n".utf8))
        }
    }

    private func appendLines(_ text: String) {
        let atLineStart = chunks.last.map { $0.last == 0x0A } ?? true
        append(Data(((atLineStart ? "" : "\r\n") + text).utf8))
    }

    private func renderProgress() {
        var progress = openProgress!
        let columns = Int(terminalSize.columns)
        let lines = progress.meter.lines(width: max(columns - 1, 20))
        let snapshot = lines.joined(separator: "\r\n")
        let rows = progress.lineLengths.reduce(0) { $0 + max(($1 + columns - 1) / columns, 1) }
        let redraw = Data(("\r" + (rows > 1 ? "\u{1B}[\(rows - 1)A" : "") + "\u{1B}[J" + snapshot).utf8)
        if let chunkIndex = progress.chunkIndex {
            chunks[chunkIndex] = Data(snapshot.utf8)
        } else {
            progress.chunkIndex = chunks.count
            chunks.append(Data(snapshot.utf8))
        }
        progress.lineLengths = lines.map(\.count)
        openProgress = progress
        for listener in listeners.values where listener.showsProgress {
            listener.handler(redraw)
        }
    }
}
