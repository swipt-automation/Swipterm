#if DEBUG || SIDELOAD
    import Foundation
    import os
    import Perception
    import SwiptermDarwin
    import SwiptermKit
    import System
    import UniformTypeIdentifiers
    #if os(iOS)
        import SwipDebugKit
        import UIKit
    #endif

    @Perceptible
    final class DeviceStore {
        private nonisolated static let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "io.nekohasekai.swipterm",
            category: "device"
        )

        #if os(iOS)
            nonisolated static let swipDebugPurpose = String(localized: "Swipterm uses SwipDebug to connect Xcode tools to this device.")
        #endif

        nonisolated static var supportsDirectRemoted: Bool {
            DarwinDeviceManager.supportsDirectRemoted
        }

        nonisolated static var supportsSelfDeviceViaSwipDebug: Bool {
            #if JAILBREAK || !os(iOS)
                return false
            #else
                if supportsDirectRemoted || UnsandboxedPlatform.isActive {
                    return false
                }
                if #available(iOS 17, *) {
                    return true
                }
                return false
            #endif
        }

        nonisolated enum Failure: OperationFailure {
            case unavailable
            case deviceBusy(String)

            var errorCode: String {
                switch self {
                case .unavailable: DarwinError.Code.deviceUnavailable.rawValue
                case .deviceBusy: DarwinError.Code.deviceBusy.rawValue
                }
            }

            var errorDescription: String? {
                switch self {
                case .unavailable:
                    String(localized: "Device management is only available while a macOS container is running.")
                case let .deviceBusy(name):
                    String(localized: "“\(name)” is already busy.")
                }
            }
        }

        private(set) var devices: [ManagedDevice] = []
        private(set) var isIdentifyingSelf = false
        private(set) var busyDevices: Set<String> = []
        private(set) var awaitingConsentDevices: Set<String> = []
        var localNetworkDenied = false

        @PerceptionIgnored private let xcode: XcodeStore
        @PerceptionIgnored private var container: DarwinContainerRuntime?
        @PerceptionIgnored private var manager: DarwinDeviceManager?
        @PerceptionIgnored private var eventTask: Task<Void, Never>?
        @PerceptionIgnored private var managerFailure: (any Error)?
        @PerceptionIgnored private var selfIdentification: Task<Void, any Error>?
        #if os(iOS)
            @PerceptionIgnored private var hasReportedSelfFailure = false
        #endif

        init(xcode: XcodeStore) {
            self.xcode = xcode
            xcode.onComponentsDidChange = { [weak self] in
                self?.manager?.setDiskImageDirectory(nil)
            }
        }

        var isAvailable: Bool {
            manager != nil
        }

        var selfDevice: ManagedDevice? {
            devices.first(where: \.isSelf)
        }

        var externalDevices: [ManagedDevice] {
            devices.filter { !$0.isSelf }
        }

        private static var storageDirectory: URL {
            AppDatabase.dataDirectory.appendingPathComponent("Devices", isDirectory: true)
        }

        private static var ddiStagingDirectory: URL {
            #if os(macOS)
                let caches = DarwinExtensionBackend.caches
            #else
                let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            #endif
            return caches.appendingPathComponent("DeveloperDiskImages", isDirectory: true)
        }

        private static var hostName: String {
            #if os(iOS)
                UIDevice.current.name
            #else
                Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            #endif
        }

        func attach(_ runtime: any ContainerRuntime) {
            runtimeDidStop()
            guard let darwin = runtime as? DarwinContainerRuntime else { return }
            container = darwin
            do {
                var storage = Self.storageDirectory
                try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try storage.setResourceValues(values)
                let manager = try DarwinDeviceManager(storageDirectory: storage, hostName: Self.hostName)
                let listenerFD = try darwin.runtime.openDeviceSocket()
                try manager.serve(listenerDescriptor: listenerFD)
                if USBHelper.isAvailable {
                    let darwinRuntime = darwin.runtime
                    manager.setUSBMuxDialer {
                        try darwinRuntime.connectUSBMux()
                    }
                }
                let darwinRuntime = darwin.runtime
                let staging = Self.ddiStagingDirectory
                let xcodeStore = xcode
                let logger = Self.logger
                manager.setDiskImageProvider { productType in
                    await xcodeStore.waitForRepair()
                    do {
                        let resolved = try await darwinRuntime.developerDiskImageDirectory(
                            for: productType,
                            stagingDirectory: staging
                        )
                        if let resolved {
                            logger.info("staged DDI for \(productType, privacy: .public) at \(resolved.path, privacy: .public)")
                        } else {
                            logger.notice("no DDI available in container for \(productType, privacy: .public)")
                        }
                        return resolved
                    } catch {
                        logger.error("DDI staging failed for \(productType, privacy: .public): \(error.diagnosticMessage, privacy: .public)")
                        throw error
                    }
                }
                self.manager = manager
                startEventLoop(for: manager)
                manager.start()
                devices = manager.devices
                Self.logger.info("DarwinDeviceManager started (initial devices: \(self.devices.count))")
                identifySelfDeviceInBackground()
            } catch {
                runtimeDidStop()
                managerFailure = error
                AlertState.report(String(localized: "Couldn’t Start Device Manager"), error: error)
            }
        }

        func runtimeDidStop() {
            eventTask?.cancel()
            eventTask = nil
            selfIdentification?.cancel()
            selfIdentification = nil
            manager?.close()
            manager = nil
            container = nil
            devices = []
            isIdentifyingSelf = false
            busyDevices = []
            awaitingConsentDevices = []
            managerFailure = nil
            localNetworkDenied = false
        }

        func identifySelfDeviceInBackground() {
            Task {
                do {
                    try await identifySelfDevice()
                } catch {
                    Self.logger.notice("self-device identification failed: \(error.diagnosticMessage, privacy: .public)")
                }
            }
        }

        func identifySelfDevice(swipDebugAuthorized: Bool = false) async throws {
            #if os(iOS)
                guard let manager, selfDevice == nil, Self.supportsSelfDeviceViaSwipDebug else { return }
                while let selfIdentification {
                    guard swipDebugAuthorized else { return try await selfIdentification.value }
                    _ = await selfIdentification.result
                    guard self.manager === manager, selfDevice == nil else { return }
                }
                isIdentifyingSelf = true
                let task = Task {
                    defer {
                        if self.manager === manager {
                            isIdentifyingSelf = false
                            selfIdentification = nil
                        }
                    }
                    do {
                        if !swipDebugAuthorized {
                            try await SwipDebug.checkAuthorization()
                        }
                        try Task.checkCancellation()
                        installSelfDeviceDialer(on: manager)
                        try await manager.identifySelfDevice()
                        try Task.checkCancellation()
                        devices = manager.devices
                    } catch SwipDebugError.canceled {
                        throw CancellationError()
                    } catch SwipDebugError.localNetworkDenied {
                        try Task.checkCancellation()
                        localNetworkDenied = true
                    }
                }
                selfIdentification = task
                try await task.value
            #endif
        }

        #if os(iOS)
            private func installSelfDeviceDialer(on manager: DarwinDeviceManager) {
                hasReportedSelfFailure = false
                manager.setSelfDeviceDialer { [weak self, weak manager] in
                    do {
                        let device = try await SwipDebug.openDevice()
                        await self?.selfDeviceDidOpen(on: manager)
                        return device.rawValue
                    } catch {
                        await self?.selfDeviceDidFail(error, on: manager)
                        throw error
                    }
                }
            }

            private func selfDeviceDidOpen(on manager: DarwinDeviceManager?) {
                guard let manager, self.manager === manager else { return }
                hasReportedSelfFailure = false
            }

            private func selfDeviceDidFail(_ error: any Error, on manager: DarwinDeviceManager?) {
                guard let manager, self.manager === manager, selfDevice != nil, !hasReportedSelfFailure else { return }
                if error is CancellationError { return }
                if case SwipDebugError.canceled = error { return }
                hasReportedSelfFailure = true
                if case SwipDebugError.localNetworkDenied = error {
                    localNetworkDenied = true
                    return
                }
                AlertState.report(String(localized: "Unable to Connect"), error: error)
            }
        #endif

        func resolve(_ selector: String, allowSelfKeyword: Bool = false) throws -> ManagedDevice {
            if allowSelfKeyword, selector == "self" {
                guard let selfDevice else {
                    throw DarwinError(.deviceNotFound, "The specified device was not found.")
                }
                return selfDevice
            }
            let list = devices
            let matchers: [(ManagedDevice) -> Bool] = [
                { $0.udid.caseInsensitiveCompare(selector) == .orderedSame },
                { $0.rsdName?.caseInsensitiveCompare(selector) == .orderedSame },
                { $0.name.caseInsensitiveCompare(selector) == .orderedSame },
            ]
            guard let matches = matchers.lazy.map({ list.filter($0) }).first(where: { !$0.isEmpty }) else {
                throw DarwinError(.deviceNotFound, "The specified device was not found. (Name: \(selector))")
            }
            guard matches.count == 1 else {
                let ids = matches.map { "\($0.name) (\($0.udid))" }.joined(separator: ", ")
                throw DarwinError(
                    .ambiguousDevice,
                    "Could not uniquely identify a device because multiple devices match '\(selector)': \(ids)"
                )
            }
            return matches[0]
        }

        func pair(
            udid: String,
            deviceName: String,
            isWired: Bool,
            prompt: any PromptChannel
        ) async throws {
            try await Trace.span("DeviceStore.pair", layer: "device", targets: [
                TraceTarget(kind: "device", id: udid, name: deviceName),
            ]) {
                let manager = try requireManager()
                guard !busyDevices.contains(udid) else {
                    throw Failure.deviceBusy(deviceName)
                }
                busyDevices.insert(udid)
                awaitingConsentDevices.remove(udid)
                defer {
                    busyDevices.remove(udid)
                    awaitingConsentDevices.remove(udid)
                }

                Self.logger.info("starting pairing with \(deviceName, privacy: .public) (\(udid, privacy: .public))")
                let stream = manager.events()
                let pairTask = Task { @MainActor in
                    try await manager.pair(udid: udid)
                }
                let eventTask = Task<Void, any Error> { @MainActor in
                    do {
                        for await event in stream {
                            try Task.checkCancellation()
                            switch event {
                            case let .awaitingUserConsent(eventUDID) where eventUDID == udid:
                                awaitingConsentDevices.insert(udid)
                                Trace.decision("pairing_step", outcome: "awaiting_user_consent")
                                try await prompt.inform(String(localized: "On \(deviceName), trust this Mac to start development."))
                            case let .pairingChallenge(eventUDID, lastAttemptIncorrect, throttleSeconds) where eventUDID == udid:
                                awaitingConsentDevices.remove(udid)
                                Trace.decision("pairing_step", outcome: "pin_challenge", inputs: [
                                    TraceAttribute("incorrect", .bool(lastAttemptIncorrect)),
                                    TraceAttribute("throttle_seconds", .int(Int64(throttleSeconds))),
                                ])
                                let pin = try await prompt.requestPIN(
                                    title: deviceName,
                                    message: String(localized: "Enter the verification code displayed on \"\(deviceName)\"."),
                                    digits: 6,
                                    incorrect: lastAttemptIncorrect,
                                    throttleSeconds: throttleSeconds
                                )
                                try await manager.attemptPIN(udid: udid, pin: pin)
                            case .localNetworkDenied where !isWired:
                                throw DarwinError(.localNetworkDenied, "local network access is denied")
                            default:
                                break
                            }
                        }
                    } catch {
                        pairTask.cancel()
                        try? await manager.cancelPair(udid: udid)
                        throw error
                    }
                }

                do {
                    try await withTaskCancellationHandler {
                        try await pairTask.value
                    } onCancel: {
                        pairTask.cancel()
                        eventTask.cancel()
                        Task { try? await manager.cancelPair(udid: udid) }
                    }
                    eventTask.cancel()
                    Self.logger.info("paired with \(deviceName, privacy: .public) (\(udid, privacy: .public))")
                } catch {
                    eventTask.cancel()
                    if error is CancellationError {
                        if case let .failure(eventError) = await eventTask.result {
                            throw eventError
                        }
                        try? await manager.cancelPair(udid: udid)
                    }
                    throw error
                }
            }
        }

        func attemptPIN(udid: String, pin: String) async throws {
            try await requireManager().attemptPIN(udid: udid, pin: pin)
        }

        func cancelPair(udid: String) async throws {
            awaitingConsentDevices.remove(udid)
            try await requireManager().cancelPair(udid: udid)
        }

        func unpair(udid: String) async throws {
            try await Trace.span("DeviceStore.unpair", layer: "device", targets: [
                TraceTarget(kind: "device", id: udid),
            ]) {
                let manager = try requireManager()
                guard !busyDevices.contains(udid) else {
                    throw Failure.deviceBusy(udid)
                }
                busyDevices.insert(udid)
                defer { busyDevices.remove(udid) }
                try await manager.unpair(udid: udid)
                Self.logger.info("unpaired device \(udid, privacy: .public)")
            }
        }

        @discardableResult
        func importPairingRecord(_ data: Data) throws -> ManagedDevice {
            try Trace.spanSync("DeviceStore.importPairingRecord", layer: "device") {
                let imported = try requireManager().importPairingRecord(data)
                Trace.target("device", id: imported.udid, name: imported.name)
                Self.logger.info("imported pairing record for \(imported.name, privacy: .public) (\(imported.udid, privacy: .public))")
                return imported
            }
        }

        func exportPairingRecord(udid: String) throws -> Data {
            try Trace.spanSync("DeviceStore.exportPairingRecord", layer: "device", targets: [
                TraceTarget(kind: "device", id: udid),
            ]) {
                try requireManager().exportPairingRecord(udid: udid)
            }
        }

        func events() throws -> AsyncStream<DeviceEvent> {
            try requireManager().events()
        }

        func startBeaconing() throws -> AsyncStream<BeaconingEvent> {
            try Trace.spanSync("DeviceStore.startBeaconing", layer: "device") {
                Self.logger.info("started wireless pairing beacon")
                return try requireManager().startBeaconing()
            }
        }

        func requireManager() throws -> DarwinDeviceManager {
            guard let manager else {
                if let managerFailure {
                    throw managerFailure
                }
                throw Failure.unavailable
            }
            return manager
        }

        private func startEventLoop(for manager: DarwinDeviceManager) {
            let stream = manager.events()
            eventTask = Task { [weak self] in
                for await event in stream {
                    guard let self, self.manager === manager else { return }
                    switch event {
                    case let .devicesChanged(updated):
                        devices = updated
                    case let .awaitingUserConsent(udid):
                        Self.logger.info("awaiting user consent on device \(udid, privacy: .public)")
                    case let .pairingChallenge(udid, incorrect, throttle):
                        Self.logger.info("pairing challenge for \(udid, privacy: .public) (incorrect=\(incorrect), throttle=\(throttle)s)")
                    case .localNetworkDenied:
                        Self.logger.warning("local network permission denied during device discovery")
                        localNetworkDenied = true
                    }
                }
            }
        }
    }

    #if os(iOS)
        nonisolated extension SwipDebugError {
            var requiresSetup: Bool {
                switch self {
                case .notInstalled, .notRunning, .notAuthorized, .denied, .notReady: true
                default: false
                }
            }
        }
    #endif

    nonisolated extension ManagedDevice {
        var marketingName: String? {
            guard let model else { return nil }
            if let name = DarwinSystem.deviceMarketingName(for: model), !name.isEmpty {
                return name
            }
            guard let type = UTType(tag: model, tagClass: UTTagClass(rawValue: "com.apple.device-model-code"), conformingTo: nil),
                  !type.isDynamic
            else { return nil }
            return type.localizedDescription
        }
    }
#endif
