#if JAILBREAK || os(macOS)
    import Darwin
    import Foundation

    #if os(macOS)
        nonisolated extension URL {
            static let swiptermTemporaryDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("Swipterm", isDirectory: true)
        }
    #endif

    nonisolated struct CommandLineRequest: Codable {
        let arguments: [String]
        let environment: [String: String]
        let workingDirectory: String
    }

    nonisolated enum CommandLineConnection {
        #if os(macOS)
            static let path: String = {
                if let path = ProcessInfo.processInfo.environment["SWIPTERM_SOCKET"], !path.isEmpty {
                    return path
                }
                return URL.swiptermTemporaryDirectory.appendingPathComponent("swipterm.sock").path
            }()
        #else
            static let bundleIdentifier: String = {
                let executable = URL(fileURLWithPath: Bundle.main.executablePath!).resolvingSymlinksInPath()
                return Bundle(url: executable.deletingLastPathComponent())!.bundleIdentifier!
            }()

            private static let path = "/var/mobile/Library/Caches/\(bundleIdentifier).sock"
        #endif

        static func listen() throws -> Int32 {
            #if os(macOS)
                try createDirectory()
                if let connection = try? connect() {
                    close(connection)
                    throw POSIXError(EADDRINUSE, operation: "listen", path: path)
                }
            #endif
            guard unlink(path) == 0 || errno == ENOENT else { throw POSIXError(errno, operation: "unlink", path: path) }
            return try open { descriptor, address, length in
                guard bind(descriptor, address, length) == 0 else { throw POSIXError(errno, operation: "bind", path: path) }
                guard Darwin.listen(descriptor, 16) == 0 else { throw POSIXError(errno, operation: "listen", path: path) }
            }
        }

        static func connect() throws -> Int32 {
            try open { descriptor, address, length in
                guard Darwin.connect(descriptor, address, length) == 0 else { throw POSIXError(errno, operation: "connect", path: path) }
            }
        }

        #if os(macOS)
            static func createDirectory() throws {
                try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
            }
        #endif

        private static func open(_ body: (Int32, UnsafePointer<sockaddr>, socklen_t) throws -> Void) throws -> Int32 {
            let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            guard descriptor >= 0 else { throw POSIXError(errno, operation: "socket(AF_UNIX, SOCK_STREAM)") }
            do {
                try configure(descriptor)
                var address = sockaddr_un()
                address.sun_family = sa_family_t(AF_UNIX)
                #if os(macOS)
                    guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else {
                        throw POSIXError(ENAMETOOLONG, operation: "socket", path: path)
                    }
                #endif
                withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
                try withUnsafePointer(to: &address) { pointer in
                    try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        try body(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
            } catch {
                close(descriptor)
                throw error
            }
            return descriptor
        }

        static func configure(_ descriptor: Int32) throws {
            guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else { throw POSIXError(errno, operation: "fcntl(F_SETFD, FD_CLOEXEC)") }
            var enabled: Int32 = 1
            guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw POSIXError(errno, operation: "setsockopt(SO_NOSIGPIPE)")
            }
        }

        static func peerProcess(of descriptor: Int32) throws -> pid_t {
            var process: pid_t = 0
            var length = socklen_t(MemoryLayout<pid_t>.size)
            guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &process, &length) == 0 else {
                throw POSIXError(errno, operation: "getsockopt(LOCAL_PEERPID)")
            }
            return process
        }

        static func send(_ request: CommandLineRequest, over descriptor: Int32) throws {
            let body = try JSONEncoder().encode(request)
            var length = UInt32(body.count)
            let sent = withStandardDescriptorsMessage(length: &length) { control, message in
                control.storeBytes(of: cmsghdr(cmsg_len: socklen_t(controlLength), cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS), as: cmsghdr.self)
                control.storeBytes(
                    of: StandardDescriptors(input: STDIN_FILENO, output: STDOUT_FILENO, error: STDERR_FILENO),
                    toByteOffset: MemoryLayout<cmsghdr>.size,
                    as: StandardDescriptors.self
                )
                return sendmsg(descriptor, message, 0)
            }
            guard sent >= 0 else { throw POSIXError(errno, operation: "sendmsg(SCM_RIGHTS)") }
            guard sent == MemoryLayout<UInt32>.size else {
                throw POSIXError(EPROTO, operation: "sendmsg wrote \(sent) of \(MemoryLayout<UInt32>.size) request header bytes")
            }
            try body.withUnsafeBytes { try writeAll($0, to: descriptor) }
        }

        static func receive(from descriptor: Int32) throws -> (CommandLineRequest, StandardDescriptors) {
            var length: UInt32 = 0
            var controlBytes: socklen_t = 0
            var descriptors: StandardDescriptors?
            let received = withStandardDescriptorsMessage(length: &length) { control, message in
                let received = recvmsg(descriptor, message, MSG_WAITALL)
                controlBytes = message.pointee.msg_controllen
                if received == MemoryLayout<UInt32>.size, controlBytes == controlLength {
                    descriptors = control.load(fromByteOffset: MemoryLayout<cmsghdr>.size, as: StandardDescriptors.self)
                }
                return received
            }
            guard received >= 0 else { throw POSIXError(errno, operation: "recvmsg(SCM_RIGHTS)") }
            guard let descriptors else {
                throw POSIXError(
                    EPROTO,
                    operation: "recvmsg read \(received) of \(MemoryLayout<UInt32>.size) request header bytes and \(controlBytes) of \(controlLength) control bytes"
                )
            }
            do {
                var body = Data(count: Int(length))
                try body.withUnsafeMutableBytes { try readAll($0, from: descriptor) }
                return try (JSONDecoder().decode(CommandLineRequest.self, from: body), descriptors)
            } catch {
                close(descriptors.input)
                close(descriptors.output)
                close(descriptors.error)
                throw error
            }
        }

        static func send(status: Int32, over descriptor: Int32) throws {
            try withUnsafeBytes(of: status) { try writeAll($0, to: descriptor) }
        }

        static func receiveStatus(from descriptor: Int32) throws -> Int32 {
            var status: Int32 = 0
            try withUnsafeMutableBytes(of: &status) { try readAll($0, from: descriptor) }
            return status
        }

        private static let controlLength = MemoryLayout<cmsghdr>.size + MemoryLayout<StandardDescriptors>.size

        private static func withStandardDescriptorsMessage(
            length: inout UInt32,
            _ body: (UnsafeMutableRawPointer, UnsafeMutablePointer<msghdr>) -> Int
        ) -> Int {
            withUnsafeMutableBytes(of: &length) { bytes in
                var vector = iovec(iov_base: bytes.baseAddress, iov_len: bytes.count)
                return withUnsafeTemporaryAllocation(byteCount: controlLength, alignment: MemoryLayout<cmsghdr>.alignment) { control in
                    withUnsafeMutablePointer(to: &vector) { vector in
                        var message = msghdr()
                        message.msg_iov = vector
                        message.msg_iovlen = 1
                        message.msg_control = control.baseAddress
                        message.msg_controllen = socklen_t(controlLength)
                        return body(control.baseAddress!, &message)
                    }
                }
            }
        }

        private static func writeAll(_ bytes: UnsafeRawBufferPointer, to descriptor: Int32) throws {
            var rest = bytes[...]
            while !rest.isEmpty {
                let count = write(descriptor, UnsafeRawBufferPointer(rebasing: rest).baseAddress, rest.count)
                if count > 0 {
                    rest = rest.dropFirst(count)
                } else if count == 0 {
                    throw POSIXError(EPIPE, operation: "write to command socket returned zero with \(rest.count) bytes remaining")
                } else if errno != EINTR {
                    throw POSIXError(errno, operation: "write to command socket")
                }
            }
        }

        private static func readAll(_ bytes: UnsafeMutableRawBufferPointer, from descriptor: Int32) throws {
            var rest = bytes[...]
            while !rest.isEmpty {
                let count = read(descriptor, UnsafeMutableRawBufferPointer(rebasing: rest).baseAddress, rest.count)
                if count > 0 {
                    rest = rest.dropFirst(count)
                } else if count == 0 {
                    throw POSIXError(ECONNRESET, operation: "read from command socket reached EOF with \(rest.count) bytes remaining")
                } else if errno != EINTR {
                    throw POSIXError(errno, operation: "read from command socket")
                }
            }
        }
    }
#endif
