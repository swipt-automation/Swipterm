#if (DEBUG || SIDELOAD) && !targetEnvironment(simulator)
    import Darwin
    import Foundation
    import IDevice
    import Network

    /// A RemotePairing tunnel from this device to itself. It goes through the address of a loopback VPN such as
    /// LocalDevVPN, because iOS does not serve developer services to its own addresses.
    nonisolated final class DeviceTunnel {
        private static let address = "10.7.0.1"
        private static let defaultPort: UInt16 = 49152

        private var adapter: OpaquePointer?
        private var handshake: OpaquePointer?

        /// Blocks. Call it off the main thread.
        init() throws {
            guard DeviceSupport.isPaired else {
                throw DeviceSupport.Failure(message: "not paired, run `swipterm device pair` first")
            }
            var record: OpaquePointer?
            try DeviceSupport.check(rp_pairing_file_read(DeviceSupport.recordURL.path, &record), "read the pairing record")
            defer { rp_pairing_file_free(record) }

            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = (Self.discoverPort() ?? Self.defaultPort).bigEndian
            inet_pton(AF_INET, Self.address, &address.sin_addr)
            let error = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    tunnel_create_rppairing($0, socklen_t(MemoryLayout<sockaddr_in>.size), "Swipterm", record, nil, nil, &adapter, &handshake)
                }
            }
            try DeviceSupport.check(error, "connect to this device (is LocalDevVPN connected?)")
        }

        deinit {
            if let handshake {
                rsd_handshake_free(handshake)
            }
            if let adapter {
                adapter_close(adapter)
                adapter_free(adapter)
            }
        }

        /// Copies the app or archive at `source` to the staging directory of the device and installs it.
        func install(_ source: URL, progress: @Sendable (String) -> Void) throws {
            var files: OpaquePointer?
            try DeviceSupport.check(afc_client_connect_rsd(adapter, handshake, &files), "open the file service")
            defer { afc_client_free(files) }

            progress("Copying \(source.lastPathComponent)")
            // The directory is there already on most devices.
            if let error = afc_make_directory(files, "PublicStaging") {
                idevice_error_free(error)
            }
            // A name of its own keeps files of an earlier build out of this one.
            let staged = "PublicStaging/\(UUID().uuidString).\(source.pathExtension)"
            defer {
                if let error = afc_remove_path_and_contents(files, staged) {
                    idevice_error_free(error)
                }
            }
            try upload(source, to: staged, with: files)

            var installer: OpaquePointer?
            try DeviceSupport.check(installation_proxy_connect_rsd(adapter, handshake, &installer), "open the installation service")
            defer { installation_proxy_client_free(installer) }

            progress("Installing")
            let options = plist_new_dict()
            defer { plist_free(options) }
            plist_dict_set_item(options, "PackageType", plist_new_string("Developer"))
            try DeviceSupport.check(installation_proxy_install_with_callback(installer, staged, options, nil, nil), "install")
        }

        private func upload(_ source: URL, to destination: String, with files: OpaquePointer?) throws {
            let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                throw DeviceSupport.Failure(message: "\(source.lastPathComponent): symbolic links are not supported")
            }
            if values.isDirectory == true {
                try DeviceSupport.check(afc_make_directory(files, destination), "create \(destination)")
                for name in try FileManager.default.contentsOfDirectory(atPath: source.path) {
                    try upload(source.appendingPathComponent(name), to: "\(destination)/\(name)", with: files)
                }
                return
            }
            var file: OpaquePointer?
            try DeviceSupport.check(afc_file_open(files, destination, AfcWrOnly, &file), "create \(destination)")
            do {
                let input = try FileHandle(forReadingFrom: source)
                defer { try? input.close() }
                while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                    try chunk.withUnsafeBytes { bytes in
                        try DeviceSupport.check(afc_file_write(file, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count), "write \(destination)")
                    }
                }
            } catch {
                if let closeError = afc_file_close(file) {
                    idevice_error_free(closeError)
                }
                throw error
            }
            try DeviceSupport.check(afc_file_close(file), "write \(destination)")
        }

        /// The port of remotepairingd, which iOS assigns, as Bonjour announces it.
        private static func discoverPort() -> UInt16? {
            let queue = DispatchQueue(label: "io.nekohasekai.swipterm.device-discovery")
            let done = DispatchSemaphore(value: 0)
            let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: nil), using: .tcp)
            // Only the queue reads and writes these two.
            nonisolated(unsafe) var connection: NWConnection?
            nonisolated(unsafe) var port: UInt16?
            browser.browseResultsChangedHandler = { results, _ in
                guard connection == nil, let result = results.first else { return }
                let resolver = NWConnection(to: result.endpoint, using: .tcp)
                connection = resolver
                resolver.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if case let .hostPort(_, resolved) = resolver.currentPath?.remoteEndpoint {
                            port = resolved.rawValue
                        }
                        done.signal()
                    case .failed:
                        done.signal()
                    default:
                        break
                    }
                }
                resolver.start(queue: queue)
            }
            browser.start(queue: queue)
            _ = done.wait(timeout: .now() + 3)
            return queue.sync {
                browser.cancel()
                connection?.cancel()
                return port
            }
        }
    }
#endif
