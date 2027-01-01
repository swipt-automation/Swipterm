#if DEBUG
    import Darwin
    import dnssd
    import Foundation
    import os
    import Perception
    import SwiptermKit
    #if os(iOS)
        import UIKit
    #endif

    final class RemoteCommandServer {
        nonisolated static let serviceType = "_swipterm._tcp"

        private nonisolated static let logger = Logger(subsystem: CommandLineServer.bundleIdentifier, category: "remote-command")
        private nonisolated static let magic = Array("SWIPTERM".utf8)
        private nonisolated static let maxFrameLength: UInt32 = 16 * 1024 * 1024
        private nonisolated static let persistedUDIDKey = "SwiptermDebugDeviceUDID"

        private let services: AppServices
        private let listener: any DispatchSourceRead
        private let advertiser: RemoteBonjourAdvertiser
        #if os(iOS)
            private var foregroundObserver: (any NSObjectProtocol)?
        #endif

        init(services: AppServices) throws {
            self.services = services
            let (descriptor, port) = try Self.listenTCP()
            let bundleID = CommandLineServer.bundleIdentifier
            let udid = Self.resolveInitialUDID(services: services)
            let deviceName = Self.resolveInitialDeviceName()
            let advertiser = RemoteBonjourAdvertiser(
                port: port,
                bundleID: bundleID,
                udid: udid,
                deviceName: deviceName
            )
            self.advertiser = advertiser

            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .global())
            source.setEventHandler { @Sendable in
                let connection = accept(descriptor, nil, nil)
                guard connection >= 0 else {
                    if errno != EINTR, errno != EAGAIN, errno != ECONNABORTED {
                        let code = errno
                        Self.logger.error("accept: \(POSIXError.message(code), privacy: .public)")
                    }
                    return
                }
                DispatchQueue.global().async {
                    Self.handleConnection(connection, services: services)
                }
            }
            source.setCancelHandler {
                Darwin.close(descriptor)
            }
            listener = source
            source.activate()
            advertiser.start()

            #if os(iOS)
                foregroundObserver = NotificationCenter.default.addObserver(
                    forName: UIApplication.didBecomeActiveNotification,
                    object: nil,
                    queue: .main
                ) { _ in
                    advertiser.retryIfNeeded()
                }
            #endif
            observeSelfDevice()
        }

        isolated deinit {
            #if os(iOS)
                if let foregroundObserver {
                    NotificationCenter.default.removeObserver(foregroundObserver)
                }
            #endif
            advertiser.stop()
            listener.cancel()
        }

        private func observeSelfDevice() {
            let udid = withPerceptionTracking {
                services.devices.selfDevice?.udid
            } onChange: { [weak self] in
                Task { @MainActor in
                    self?.observeSelfDevice()
                }
            }
            if let udid, !udid.isEmpty {
                UserDefaults.standard.set(udid, forKey: Self.persistedUDIDKey)
                advertiser.updateUDID(udid)
            }
        }

        private static func resolveInitialUDID(services: AppServices) -> String {
            let environment = ProcessInfo.processInfo.environment
            if let udid = environment["SWIPTERM_DEVICE_UDID"], !udid.isEmpty {
                UserDefaults.standard.set(udid, forKey: persistedUDIDKey)
                return udid
            }
            let argPrefix = "--swipterm-device-udid="
            if let arg = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix(argPrefix) }) {
                let udid = String(arg.dropFirst(argPrefix.count))
                if !udid.isEmpty {
                    UserDefaults.standard.set(udid, forKey: persistedUDIDKey)
                    return udid
                }
            }
            #if os(iOS)
                if let gestaltUDID = mobileGestaltString("UniqueDeviceID"), !gestaltUDID.isEmpty {
                    UserDefaults.standard.set(gestaltUDID, forKey: persistedUDIDKey)
                    return gestaltUDID
                }
            #endif
            if let selfUDID = services.devices.selfDevice?.udid, !selfUDID.isEmpty {
                UserDefaults.standard.set(selfUDID, forKey: persistedUDIDKey)
                return selfUDID
            }
            return UserDefaults.standard.string(forKey: persistedUDIDKey) ?? ""
        }

        private static func resolveInitialDeviceName() -> String {
            #if os(iOS)
                if let gestaltName = mobileGestaltString("UserAssignedDeviceName"), !gestaltName.isEmpty {
                    return gestaltName
                }
            #endif
            if let envName = ProcessInfo.processInfo.environment["SWIPTERM_DEVICE_NAME"], !envName.isEmpty {
                return envName
            }
            #if os(iOS)
                return UIDevice.current.name
            #else
                return Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            #endif
        }

        #if os(iOS)
            private nonisolated static func mobileGestaltString(_ key: String) -> String? {
                let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
                guard let symbol = dlsym(rtldDefault, "MGCopyAnswer") else { return nil }
                typealias CopyAnswer = @convention(c) (CFString, CFDictionary?) -> Unmanaged<CFTypeRef>?
                let answer = unsafeBitCast(symbol, to: CopyAnswer.self)(key as CFString, nil)?.takeRetainedValue()
                return answer as? String
            }
        #endif

        private nonisolated static func listenTCP() throws -> (descriptor: Int32, port: UInt16) {
            let descriptor = socket(AF_INET6, SOCK_STREAM, 0)
            guard descriptor >= 0 else { throw POSIXError(errno, operation: "socket(AF_INET6, SOCK_STREAM)") }
            do {
                try configureSocket(descriptor)
                var v6Only: Int32 = 0
                guard setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                    throw POSIXError(errno, operation: "setsockopt(IPV6_V6ONLY)")
                }
                var address = sockaddr_in6()
                address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                address.sin6_family = sa_family_t(AF_INET6)
                address.sin6_port = 0
                address.sin6_addr = in6addr_any
                try withUnsafePointer(to: &address) { pointer in
                    try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        guard bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0 else {
                            throw POSIXError(errno, operation: "bind([::]:0)")
                        }
                    }
                }
                guard Darwin.listen(descriptor, 16) == 0 else {
                    throw POSIXError(errno, operation: "listen")
                }
                var bound = sockaddr_in6()
                var boundLength = socklen_t(MemoryLayout<sockaddr_in6>.size)
                try withUnsafeMutablePointer(to: &bound) { pointer in
                    try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        guard getsockname(descriptor, $0, &boundLength) == 0 else {
                            throw POSIXError(errno, operation: "getsockname")
                        }
                    }
                }
                return (descriptor, UInt16(bigEndian: bound.sin6_port))
            } catch {
                Darwin.close(descriptor)
                throw error
            }
        }

        private nonisolated static func configureSocket(_ descriptor: Int32) throws {
            guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
                throw POSIXError(errno, operation: "fcntl(F_SETFD, FD_CLOEXEC)")
            }
            var enabled: Int32 = 1
            guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw POSIXError(errno, operation: "setsockopt(SO_NOSIGPIPE)")
            }
            _ = setsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &enabled, socklen_t(MemoryLayout<Int32>.size))
        }

        private nonisolated static func makePipePair() throws -> (read: Int32, write: Int32) {
            var fds: [Int32] = [-1, -1]
            guard Darwin.pipe(&fds) == 0 else {
                throw POSIXError(errno, operation: "pipe")
            }
            do {
                for fd in fds {
                    guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                        throw POSIXError(errno, operation: "fcntl(F_SETFD, FD_CLOEXEC)")
                    }
                    _ = fcntl(fd, F_SETNOSIGPIPE, 1)
                }
                return (fds[0], fds[1])
            } catch {
                Darwin.close(fds[0])
                Darwin.close(fds[1])
                throw error
            }
        }

        private nonisolated static func handleConnection(_ connection: Int32, services: AppServices) {
            let wakePipe: (read: Int32, write: Int32)
            do {
                try configureSocket(connection)
                wakePipe = try makePipePair()
            } catch {
                logger.error("configure connection: \(error.diagnosticMessage, privacy: .public)")
                Darwin.close(connection)
                return
            }

            let start: RemoteInvocationStart
            do {
                var preamble = [UInt8](repeating: 0, count: magic.count)
                let readPreamble = try preamble.withUnsafeMutableBytes {
                    try readExact($0, from: connection, wakeFD: wakePipe.read)
                }
                guard readPreamble, preamble == magic,
                      let frame = try readFrame(from: connection, wakeFD: wakePipe.read),
                      frame.type == RemoteFrameType.start
                else {
                    Darwin.close(wakePipe.read)
                    Darwin.close(wakePipe.write)
                    Darwin.close(connection)
                    return
                }
                start = try JSONDecoder().decode(RemoteInvocationStart.self, from: frame.payload)
            } catch POSIXError.ECONNRESET {
                Darwin.close(wakePipe.read)
                Darwin.close(wakePipe.write)
                Darwin.close(connection)
                return
            } catch {
                logger.error("handshake failed: \(error.diagnosticMessage, privacy: .public)")
                Darwin.close(wakePipe.read)
                Darwin.close(wakePipe.write)
                Darwin.close(connection)
                return
            }

            let stdinPipe: (read: Int32, write: Int32)
            let stdoutPipe: (read: Int32, write: Int32)
            let stderrPipe: (read: Int32, write: Int32)
            do {
                stdinPipe = try makePipePair()
            } catch {
                logger.error("create stdin pipe: \(error.diagnosticMessage, privacy: .public)")
                Darwin.close(wakePipe.read)
                Darwin.close(wakePipe.write)
                Darwin.close(connection)
                return
            }
            do {
                stdoutPipe = try makePipePair()
            } catch {
                logger.error("create stdout pipe: \(error.diagnosticMessage, privacy: .public)")
                Darwin.close(stdinPipe.read)
                Darwin.close(stdinPipe.write)
                Darwin.close(wakePipe.read)
                Darwin.close(wakePipe.write)
                Darwin.close(connection)
                return
            }
            do {
                stderrPipe = try makePipePair()
            } catch {
                logger.error("create stderr pipe: \(error.diagnosticMessage, privacy: .public)")
                Darwin.close(stdinPipe.read)
                Darwin.close(stdinPipe.write)
                Darwin.close(stdoutPipe.read)
                Darwin.close(stdoutPipe.write)
                Darwin.close(wakePipe.read)
                Darwin.close(wakePipe.write)
                Darwin.close(connection)
                return
            }

            Task.detached {
                await serveConnection(
                    connection: connection,
                    wakePipe: wakePipe,
                    start: start,
                    stdinPipe: stdinPipe,
                    stdoutPipe: stdoutPipe,
                    stderrPipe: stderrPipe,
                    services: services
                )
            }
        }

        private nonisolated static func serveConnection(
            connection: Int32,
            wakePipe: (read: Int32, write: Int32),
            start: RemoteInvocationStart,
            stdinPipe: (read: Int32, write: Int32),
            stdoutPipe: (read: Int32, write: Int32),
            stderrPipe: (read: Int32, write: Int32),
            services: AppServices
        ) async {
            let writer = RemoteFrameWriter(descriptor: connection)
            let (resizes, resizeContinuation) = AsyncStream.makeStream(
                of: TerminalSize.self,
                bufferingPolicy: .bufferingNewest(1)
            )
            let (stdinChunks, stdinContinuation) = AsyncStream.makeStream(of: Data.self)
            let initialSize = (start.columns > 0 && start.rows > 0)
                ? TerminalSize(columns: start.columns, rows: start.rows)
                : TerminalSize(columns: 80, rows: 24)
            let rawCoordinator = RawTerminalCoordinator(
                allowsRaw: start.stdinIsTTY && start.stdoutIsTTY,
                initialSize: initialSize,
                writer: writer
            )

            let invocation = HostCommands.Invocation(
                arguments: start.arguments,
                environment: start.environment,
                workingDirectory: start.workingDirectory,
                descriptors: StandardDescriptors(
                    input: stdinPipe.read,
                    output: stdoutPipe.write,
                    error: stderrPipe.write
                ),
                terminalResizes: resizes,
                isTerminal: (
                    input: start.stdinIsTTY,
                    output: start.stdoutIsTTY,
                    error: start.stderrIsTTY
                ),
                enableRawTerminal: {
                    try await rawCoordinator.enableRawTerminal()
                }
            )

            let stdinWriter = PipeWriter(fileDescriptor: stdinPipe.write)
            let stdoutReader = PipeReader(fileDescriptor: stdoutPipe.read)
            let stderrReader = PipeReader(fileDescriptor: stderrPipe.read)

            let commandTask = Task {
                await services.location.withBackgroundAssertion {
                    await services.runCommand(invocation)
                }
            }

            let stdinTask = Task {
                do {
                    for await chunk in stdinChunks {
                        try await stdinWriter.write(chunk)
                        try? writer.sendUInt32(RemoteFrameType.stdinWindowAdjust, UInt32(chunk.count))
                    }
                } catch {}
                stdinWriter.close()
            }

            let stdoutTask = Task {
                defer { stdoutReader.close() }
                do {
                    while let chunk = try await stdoutReader.read() {
                        if !chunk.isEmpty {
                            try writer.sendData(RemoteFrameType.stdout, chunk)
                        }
                    }
                } catch {
                    commandTask.cancel()
                }
            }

            let stderrTask = Task {
                defer { stderrReader.close() }
                do {
                    while let chunk = try await stderrReader.read() {
                        if !chunk.isEmpty {
                            try writer.sendData(RemoteFrameType.stderr, chunk)
                        }
                    }
                } catch {
                    commandTask.cancel()
                }
            }

            let (readerEvents, readerFinished) = AsyncStream.makeStream(of: Void.self)
            DispatchQueue.global().async {
                defer { readerFinished.finish() }
                do {
                    while let frame = try readFrame(from: connection, wakeFD: wakePipe.read) {
                        switch frame.type {
                        case RemoteFrameType.stdin:
                            if frame.payload.isEmpty {
                                stdinContinuation.finish()
                            } else {
                                stdinContinuation.yield(frame.payload)
                            }
                        case RemoteFrameType.resize:
                            guard frame.payload.count == 4 else { continue }
                            let columns = (UInt16(frame.payload[0]) << 8) | UInt16(frame.payload[1])
                            let rows = (UInt16(frame.payload[2]) << 8) | UInt16(frame.payload[3])
                            guard columns > 0, rows > 0 else { continue }
                            let size = TerminalSize(columns: columns, rows: rows)
                            rawCoordinator.updateSize(size)
                            resizeContinuation.yield(size)
                        case RemoteFrameType.rawTerminalReply:
                            guard frame.payload.count == 5 else { continue }
                            let enabled = frame.payload[0] != 0
                            let columns = (UInt16(frame.payload[1]) << 8) | UInt16(frame.payload[2])
                            let rows = (UInt16(frame.payload[3]) << 8) | UInt16(frame.payload[4])
                            rawCoordinator.completeReply(enabled: enabled, columns: columns, rows: rows)
                        case RemoteFrameType.cancel:
                            rawCoordinator.disconnect()
                            stdinContinuation.finish()
                            commandTask.cancel()
                        default:
                            rawCoordinator.disconnect()
                            stdinContinuation.finish()
                            commandTask.cancel()
                            return
                        }
                    }
                } catch {
                    rawCoordinator.disconnect()
                    stdinContinuation.finish()
                    commandTask.cancel()
                }
            }

            let status = await commandTask.value
            resizeContinuation.finish()
            stdinContinuation.finish()
            rawCoordinator.disconnect()
            invocation.standardInput.close()
            invocation.standardOutput.close()
            invocation.standardError.close()
            await stdoutTask.value
            await stderrTask.value
            try? writer.sendInt32(RemoteFrameType.exit, status)
            writer.close()
            // Closing a TCP socket on XNU with unread bytes in the receive buffer sends RST and discards
            // queued outbound frames before the peer reads them; half-close write and wait briefly for peer EOF.
            _ = Darwin.shutdown(connection, SHUT_WR)
            let wakeGate = WakePipeCloser(descriptor: wakePipe.write)
            let timeoutItem = DispatchWorkItem { wakeGate.close() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: timeoutItem)
            for await _ in readerEvents {}
            timeoutItem.cancel()
            wakeGate.close()
            await stdinTask.value
            Darwin.close(wakePipe.read)
            Darwin.close(connection)
        }

        private nonisolated static func readFrame(
            from descriptor: Int32,
            wakeFD: Int32
        ) throws -> (type: UInt8, payload: Data)? {
            var header = [UInt8](repeating: 0, count: 5)
            let gotHeader = try header.withUnsafeMutableBytes {
                try readExact($0, from: descriptor, wakeFD: wakeFD)
            }
            guard gotHeader else { return nil }
            let type = header[0]
            let length = (UInt32(header[1]) << 24)
                | (UInt32(header[2]) << 16)
                | (UInt32(header[3]) << 8)
                | UInt32(header[4])
            guard length <= maxFrameLength else {
                throw POSIXError(EPROTO, operation: "remote frame length \(length) exceeds \(maxFrameLength)")
            }
            guard length > 0 else {
                return (type, Data())
            }
            var payload = Data(count: Int(length))
            let gotPayload = try payload.withUnsafeMutableBytes {
                try readExact($0, from: descriptor, wakeFD: wakeFD)
            }
            guard gotPayload else { return nil }
            return (type, payload)
        }

        private nonisolated static func readExact(
            _ buffer: UnsafeMutableRawBufferPointer,
            from descriptor: Int32,
            wakeFD: Int32
        ) throws -> Bool {
            var rest = buffer[...]
            while !rest.isEmpty {
                var fds = [
                    pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0),
                    pollfd(fd: wakeFD, events: Int16(POLLIN), revents: 0),
                ]
                let ready = fds.withUnsafeMutableBufferPointer { Darwin.poll($0.baseAddress, 2, -1) }
                if ready < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(errno, operation: "poll(remote socket)")
                }
                if fds[1].revents != 0 {
                    return false
                }
                if fds[0].revents == 0 {
                    continue
                }
                let count = Darwin.read(descriptor, UnsafeMutableRawBufferPointer(rebasing: rest).baseAddress, rest.count)
                if count > 0 {
                    rest = rest.dropFirst(count)
                } else if count == 0 {
                    throw POSIXError(ECONNRESET, operation: "remote socket closed")
                } else if errno != EINTR {
                    throw POSIXError(errno, operation: "read(remote socket)")
                }
            }
            return true
        }
    }

    private nonisolated enum RemoteFrameType {
        static let start: UInt8 = 0x01
        static let stdin: UInt8 = 0x02
        static let resize: UInt8 = 0x03
        static let rawTerminalReply: UInt8 = 0x04
        static let cancel: UInt8 = 0x05

        static let stdout: UInt8 = 0x81
        static let stderr: UInt8 = 0x82
        static let enableRawTerminal: UInt8 = 0x83
        static let exit: UInt8 = 0x84
        static let stdinWindowAdjust: UInt8 = 0x85
    }

    private nonisolated struct RemoteInvocationStart: Decodable, Sendable {
        let arguments: [String]
        let environment: [String: String]
        let workingDirectory: String
        let stdinIsTTY: Bool
        let stdoutIsTTY: Bool
        let stderrIsTTY: Bool
        let columns: UInt16
        let rows: UInt16
    }

    private final nonisolated class WakePipeCloser: @unchecked Sendable {
        private let lock = NSLock()
        private var descriptor: Int32

        init(descriptor: Int32) {
            self.descriptor = descriptor
        }

        func close() {
            let fd = lock.withLock {
                let current = descriptor
                descriptor = -1
                return current
            }
            if fd >= 0 {
                Darwin.close(fd)
            }
        }
    }

    private final nonisolated class RemoteFrameWriter: @unchecked Sendable {
        private let descriptor: Int32
        private let lock = NSLock()
        private var isClosed = false

        init(descriptor: Int32) {
            self.descriptor = descriptor
        }

        func sendEmpty(_ type: UInt8) throws {
            try send(type, payload: UnsafeRawBufferPointer(start: nil, count: 0))
        }

        func sendData(_ type: UInt8, _ data: Data) throws {
            try data.withUnsafeBytes { try send(type, payload: $0) }
        }

        func sendUInt32(_ type: UInt8, _ value: UInt32) throws {
            var bigEndian = value.bigEndian
            try withUnsafeBytes(of: &bigEndian) { try send(type, payload: $0) }
        }

        func sendInt32(_ type: UInt8, _ value: Int32) throws {
            var bigEndian = value.bigEndian
            try withUnsafeBytes(of: &bigEndian) { try send(type, payload: $0) }
        }

        func close() {
            lock.withLock {
                isClosed = true
            }
        }

        private func send(_ type: UInt8, payload: UnsafeRawBufferPointer) throws {
            try lock.withLock {
                guard !isClosed else { throw POSIXError(.EPIPE) }
                let count = UInt32(payload.count)
                let header: [UInt8] = [
                    type,
                    UInt8((count >> 24) & 0xFF),
                    UInt8((count >> 16) & 0xFF),
                    UInt8((count >> 8) & 0xFF),
                    UInt8(count & 0xFF),
                ]
                try header.withUnsafeBytes { try Self.writeAll($0, to: descriptor) }
                if !payload.isEmpty {
                    try Self.writeAll(payload, to: descriptor)
                }
            }
        }

        private static func writeAll(_ bytes: UnsafeRawBufferPointer, to descriptor: Int32) throws {
            var rest = bytes[...]
            while !rest.isEmpty {
                let count = Darwin.write(descriptor, UnsafeRawBufferPointer(rebasing: rest).baseAddress, rest.count)
                if count > 0 {
                    rest = rest.dropFirst(count)
                } else if count == 0 {
                    throw POSIXError(EPIPE, operation: "write(remote socket) returned zero")
                } else if errno != EINTR {
                    throw POSIXError(errno, operation: "write(remote socket)")
                }
            }
        }
    }

    private final nonisolated class RawTerminalCoordinator: @unchecked Sendable {
        private enum State {
            case idle
            case requesting
            case enabled
            case unavailable
        }

        private let allowsRaw: Bool
        private let writer: RemoteFrameWriter
        private let lock = NSLock()
        private var state: State = .idle
        private var currentSize: TerminalSize
        private var disconnected = false
        private var waiters: [CheckedContinuation<TerminalSize?, any Error>] = []

        init(allowsRaw: Bool, initialSize: TerminalSize, writer: RemoteFrameWriter) {
            self.allowsRaw = allowsRaw
            currentSize = initialSize
            self.writer = writer
        }

        func updateSize(_ size: TerminalSize) {
            lock.withLock {
                currentSize = size
            }
        }

        func enableRawTerminal() async throws -> TerminalSize? {
            guard allowsRaw else { return nil }
            return try await withCheckedThrowingContinuation { continuation in
                enum Action {
                    case complete(Result<TerminalSize?, any Error>)
                    case sendRequest
                    case waitOnly
                }
                let action: Action = lock.withLock {
                    if disconnected {
                        return .complete(.failure(POSIXError(.ECONNRESET)))
                    }
                    switch state {
                    case .enabled:
                        return .complete(.success(currentSize))
                    case .unavailable:
                        return .complete(.success(nil))
                    case .requesting:
                        waiters.append(continuation)
                        return .waitOnly
                    case .idle:
                        state = .requesting
                        waiters.append(continuation)
                        return .sendRequest
                    }
                }
                switch action {
                case let .complete(result):
                    continuation.resume(with: result)
                case .waitOnly:
                    break
                case .sendRequest:
                    do {
                        try writer.sendEmpty(RemoteFrameType.enableRawTerminal)
                    } catch {
                        let pending = lock.withLock {
                            disconnected = true
                            let drained = waiters
                            waiters.removeAll()
                            return drained
                        }
                        for waiter in pending {
                            waiter.resume(throwing: error)
                        }
                    }
                }
            }
        }

        func completeReply(enabled: Bool, columns: UInt16, rows: UInt16) {
            let (pending, result): ([CheckedContinuation<TerminalSize?, any Error>], TerminalSize?) = lock.withLock {
                if enabled {
                    if columns > 0, rows > 0 {
                        currentSize = TerminalSize(columns: columns, rows: rows)
                    }
                    state = .enabled
                } else {
                    state = .unavailable
                }
                let drained = waiters
                waiters.removeAll()
                return (drained, enabled ? currentSize : nil)
            }
            for waiter in pending {
                waiter.resume(returning: result)
            }
        }

        func disconnect() {
            let pending = lock.withLock {
                disconnected = true
                let drained = waiters
                waiters.removeAll()
                return drained
            }
            for waiter in pending {
                waiter.resume(throwing: POSIXError(.ECONNRESET))
            }
        }
    }

    private final nonisolated class RemoteBonjourAdvertiser: @unchecked Sendable {
        private static let logger = Logger(subsystem: CommandLineServer.bundleIdentifier, category: "bonjour")
        private static let minRetryDelay: TimeInterval = 1
        private static let maxRetryDelay: TimeInterval = 60

        private let queue = DispatchQueue(label: "io.nekohasekai.swipterm.remote-bonjour")
        private let port: UInt16
        private let bundleID: String
        private var udid: String
        private var deviceName: String
        private var reference: DNSServiceRef?
        private var retryItem: DispatchWorkItem?
        private var retryDelay = RemoteBonjourAdvertiser.minRetryDelay
        private var isStarted = false

        init(port: UInt16, bundleID: String, udid: String, deviceName: String) {
            self.port = port
            self.bundleID = bundleID
            self.udid = udid
            self.deviceName = deviceName
        }

        func start() {
            queue.async { [self] in
                guard !isStarted else { return }
                isStarted = true
                register()
            }
        }

        func stop() {
            queue.sync { [self] in
                isStarted = false
                retryItem?.cancel()
                retryItem = nil
                retryDelay = Self.minRetryDelay
                release()
            }
        }

        func retryIfNeeded() {
            queue.async { [self] in
                guard isStarted, reference == nil else { return }
                retryItem?.cancel()
                retryItem = nil
                retryDelay = Self.minRetryDelay
                register()
            }
        }

        func updateUDID(_ newUDID: String) {
            queue.async { [self] in
                guard newUDID != udid else { return }
                udid = newUDID
                updateTXTRecord()
            }
        }

        private func encodeTXT() -> Data {
            let entries: [(String, String)] = [
                ("udid", udid),
                ("name", deviceName),
                ("bundle", bundleID),
            ]
            var record = Data()
            for (key, value) in entries {
                var item = Data("\(key)=\(value)".utf8)
                if item.count > Int(UInt8.max) {
                    item = item.prefix(Int(UInt8.max))
                }
                record.append(UInt8(item.count))
                record.append(item)
            }
            return record
        }

        private func updateTXTRecord() {
            guard let reference else { return }
            let record = encodeTXT()
            let error = record.withUnsafeBytes { buffer in
                DNSServiceUpdateRecord(reference, nil, 0, UInt16(buffer.count), buffer.baseAddress, 0)
            }
            if error != kDNSServiceErr_NoError {
                lost(error)
            }
        }

        private func release() {
            if let reference {
                DNSServiceRefDeallocate(reference)
            }
            reference = nil
        }

        private func register() {
            guard isStarted else { return }
            release()
            let record = encodeTXT()
            let context = Unmanaged.passUnretained(self).toOpaque()
            var serviceReference: DNSServiceRef?
            let error = record.withUnsafeBytes { buffer in
                DNSServiceRegister(
                    &serviceReference,
                    0,
                    0,
                    nil,
                    RemoteCommandServer.serviceType,
                    nil,
                    nil,
                    port.bigEndian,
                    UInt16(buffer.count),
                    buffer.baseAddress,
                    { _, _, errorCode, registeredName, _, _, context in
                        guard let context else { return }
                        let advertiser = Unmanaged<RemoteBonjourAdvertiser>.fromOpaque(context).takeUnretainedValue()
                        let resolvedName = registeredName.map { String(cString: $0) }
                        advertiser.registered(errorCode, resolvedName: resolvedName)
                    },
                    context
                )
            }
            guard error == kDNSServiceErr_NoError, let serviceReference else {
                lost(error)
                return
            }
            reference = serviceReference
            let dispatchError = DNSServiceSetDispatchQueue(serviceReference, queue)
            if dispatchError != kDNSServiceErr_NoError {
                lost(dispatchError)
            }
        }

        private func registered(_ errorCode: DNSServiceErrorType, resolvedName: String?) {
            guard reference != nil else { return }
            guard errorCode == kDNSServiceErr_NoError else {
                // mDNSResponder decides local network access once per request and never reevaluates it, so a denied
                // registration stays dead until it is registered again (iOS 27.3 24C65, _handle_regservice_request_with_trust).
                lost(errorCode)
                return
            }
            retryDelay = Self.minRetryDelay
            if let resolvedName, !resolvedName.isEmpty, resolvedName != deviceName {
                deviceName = resolvedName
                updateTXTRecord()
            }
        }

        private func lost(_ errorCode: DNSServiceErrorType) {
            guard isStarted else { return }
            release()
            retryItem?.cancel()
            let delay = retryDelay
            retryDelay = min(delay * 2, Self.maxRetryDelay)
            Self.logger.error("Advertise \(RemoteCommandServer.serviceType, privacy: .public): error \(errorCode), retrying in \(delay) s")
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.isStarted else { return }
                self.retryItem = nil
                self.register()
            }
            retryItem = item
            queue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }
#endif
