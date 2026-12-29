#if (DEBUG || SIDELOAD) && !targetEnvironment(simulator)
    import Darwin
    import Foundation
    import IDevice

    /// Pairs this device with itself: Swipterm announces itself as a computer, which the user approves in Settings.
    /// iOS 27 or later.
    nonisolated final class DevicePairing: @unchecked Sendable {
        private let lock = NSLock()
        private var isCancelled = false
        private var client: Int32 = -1

        static var isSupported: Bool {
            ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
        }

        func cancel() {
            lock.withLock {
                isCancelled = true
                if client >= 0 {
                    shutdown(client, SHUT_RDWR)
                }
            }
        }

        /// Blocks until the device paired or `cancel` was called. `showPIN` is called with what to type in Settings.
        func run(showPIN: @escaping @Sendable (String) -> Void) throws {
            let listener = socket(AF_INET, SOCK_STREAM, 0)
            guard listener >= 0 else { throw POSIXError(.ENOTSOCK) }
            defer { close(listener) }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let listening = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(listener, $0, length) == 0 && listen(listener, 1) == 0 && getsockname(listener, $0, &length) == 0
                }
            }
            guard listening else { throw DeviceSupport.Failure(message: "could not listen for the device") }

            var host: OpaquePointer?
            var serviceID: UnsafeMutablePointer<CChar>?
            var txt: UnsafeMutablePointer<UInt8>?
            var txtLength: UInt = 0
            var key = [UInt8](repeating: 0, count: 16)
            try DeviceSupport.check(
                pairable_host_prepare("Swipterm", "Mac17,7", false, &host, &serviceID, &txt, &txtLength, &key),
                "prepare pairing"
            )
            defer { pairable_host_free(host) }
            let name = serviceID.map { String(cString: $0) } ?? "Swipterm"
            if let serviceID {
                idevice_string_free(serviceID)
            }
            var record: [String: Data] = [:]
            if let txt {
                let data = Data(bytes: txt, count: Int(txtLength))
                idevice_data_free(txt, txtLength)
                let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] ?? [:]
                for (key, value) in values {
                    record[key] = (value as? String).map { Data($0.utf8) } ?? value as? Data
                }
            }

            let announcement = Announcement(name: name, port: Int32(UInt16(bigEndian: address.sin_port)), record: record)
            announcement.publish()
            defer { announcement.stop() }

            var accepted: Int32 = -1
            while accepted < 0 {
                if lock.withLock({ isCancelled }) { throw CancellationError() }
                var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                if poll(&descriptor, 1, 500) > 0 {
                    accepted = accept(listener, nil, nil)
                }
            }
            lock.withLock {
                client = accepted
                if isCancelled {
                    shutdown(accepted, SHUT_RDWR)
                }
            }
            defer {
                lock.withLock { client = -1 }
                close(accepted)
            }

            var peer: UnsafeMutablePointer<RpPairingPeerDeviceC>?
            var file: OpaquePointer?
            let callback = PINCallback(showPIN)
            let error = withExtendedLifetime(callback) {
                pairable_host_accept_fd(host, accepted, { pin, context in
                    guard let pin, let context else { return }
                    Unmanaged<PINCallback>.fromOpaque(context).takeUnretainedValue().show(String(cString: pin))
                }, Unmanaged.passUnretained(callback).toOpaque(), &peer, &file)
            }
            try DeviceSupport.check(error, "pair")
            if let peer {
                rppairing_peer_device_free(peer)
            }
            guard let file else { throw DeviceSupport.Failure(message: "the device returned no pairing record") }
            defer { rp_pairing_file_free(file) }
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("pairing-\(UUID().uuidString).plist")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try DeviceSupport.check(rp_pairing_file_write(file, temporary.path), "save the pairing record")
            try DeviceSupport.importRecord(from: temporary)
        }
    }

    private nonisolated final class PINCallback: Sendable {
        let show: @Sendable (String) -> Void

        init(_ show: @escaping @Sendable (String) -> Void) {
            self.show = show
        }
    }

    /// The Bonjour service under which Settings lists Swipterm. NetService needs the run loop of the main thread.
    private nonisolated final class Announcement: @unchecked Sendable {
        private let name: String
        private let port: Int32
        private let record: [String: Data]
        private var service: NetService?

        init(name: String, port: Int32, record: [String: Data]) {
            self.name = name
            self.port = port
            self.record = record
        }

        func publish() {
            DispatchQueue.main.async { [self] in
                let service = NetService(domain: "", type: "_remotepairing-pairable-host._tcp.", name: name, port: port)
                service.setTXTRecord(NetService.data(fromTXTRecord: record))
                service.publish()
                self.service = service
            }
        }

        func stop() {
            DispatchQueue.main.async { [self] in
                service?.stop()
                service = nil
            }
        }
    }
#endif
