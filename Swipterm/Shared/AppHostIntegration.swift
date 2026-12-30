import Foundation
import SwiptermKit

final class AppHostIntegration: HostIntegration {
    weak var services: AppServices?
    weak var sessionManager: TerminalSessionManager?

    private let store: ContainerStore
    private let settings: AppSettings
    private let fonts: ImportedFontStore
    private let location: HostLocation
    private let hostAudio: HostAudio
    #if DEBUG || SIDELOAD
        private let jit: JITController
        private let xcode: XcodeStore
        private let devices: DeviceStore
    #endif
    private let hostMounts: HostMountStore
    private let hostClipboard: HostClipboard
    private let pasteStaging: HostPasteStaging
    private var clearsPasteStaging = false
    private let catalog: LinuxDistributionCatalogStore
    private let powerUsage: PowerUsageStore

    #if DEBUG || SIDELOAD
        init(
            store: ContainerStore,
            settings: AppSettings,
            fonts: ImportedFontStore,
            location: HostLocation,
            audio: HostAudio,
            jit: JITController,
            xcode: XcodeStore,
            devices: DeviceStore,
            hostMounts: HostMountStore,
            clipboard: HostClipboard,
            pasteStaging: HostPasteStaging,
            catalog: LinuxDistributionCatalogStore,
            powerUsage: PowerUsageStore
        ) {
            self.store = store
            self.settings = settings
            self.fonts = fonts
            self.location = location
            hostAudio = audio
            self.jit = jit
            self.xcode = xcode
            self.devices = devices
            self.hostMounts = hostMounts
            hostClipboard = clipboard
            self.pasteStaging = pasteStaging
            self.catalog = catalog
            self.powerUsage = powerUsage
        }
    #else
        init(
            store: ContainerStore,
            settings: AppSettings,
            fonts: ImportedFontStore,
            location: HostLocation,
            audio: HostAudio,
            hostMounts: HostMountStore,
            clipboard: HostClipboard,
            pasteStaging: HostPasteStaging,
            catalog: LinuxDistributionCatalogStore,
            powerUsage: PowerUsageStore
        ) {
            self.store = store
            self.settings = settings
            self.fonts = fonts
            self.location = location
            hostAudio = audio
            self.hostMounts = hostMounts
            hostClipboard = clipboard
            self.pasteStaging = pasteStaging
            self.catalog = catalog
            self.powerUsage = powerUsage
        }
    #endif

    var clipboard: (any LinuxClipboard)? {
        hostClipboard
    }

    var audio: (any LinuxAudio)? {
        hostAudio
    }

    var activeMounts: [HostMount] {
        hostMounts.activeMounts
    }

    func commands(for _: ContainerPlatform? = nil, caller: HostCommands.Caller, system _: ContainerSystem) -> HostCommands {
        precondition(services != nil, "AppHostIntegration.services must be assigned before creating HostCommands")
        return services!.commands(caller: caller)
    }

    func prepareBoot(of system: ContainerSystem) -> HostBoot {
        let savedMounts = hostMounts.savedMounts
        let bootMounts = HostMountStore.BootState()
        let clipboard = hostClipboard
        let location = location
        let pasteStaging = pasteStaging
        let clearsPasteStaging = clearsPasteStaging
        let hostMounts = hostMounts
        #if DEBUG || SIDELOAD
            let audio = hostAudio
            let xcode = xcode
            let devices = devices
        #endif
        return HostBoot(
            prepare: { runtime in
                if clearsPasteStaging {
                    try HostPasteStaging.removeAllFiles()
                }
                try HostPasteStaging.prepareHostDirectory()
                try await runtime.connect(clipboard: clipboard, pasteStaging: pasteStaging, location: location)
                #if DEBUG || SIDELOAD
                    if runtime.platform == .macOS {
                        try await audio.register(on: runtime)
                    }
                #endif
                if !savedMounts.isEmpty {
                    await bootMounts.mount(savedMounts, on: runtime)
                }
                let commands = await self.commands(for: runtime.platform, caller: .guest, system: system)
                try await commands.register(on: runtime)
            },
            attach: { runtime in
                self.clearsPasteStaging = false
                hostMounts.attach(runtime, state: bootMounts)
                #if DEBUG || SIDELOAD
                    xcode.attach(runtime)
                    devices.attach(runtime)
                #endif
            }
        )
    }

    func runtimeDidStop(_ runtime: any ContainerRuntime) {
        hostMounts.runtimeDidStop()
        #if DEBUG || SIDELOAD
            xcode.runtimeDidStop()
            devices.runtimeDidStop()
        #endif
        if let linux = runtime.linux {
            hostClipboard.detach(from: linux)
            pasteStaging.detach(from: linux)
        }
    }

    func activeContainerDidChange() {
        do {
            try HostPasteStaging.removeAllFiles()
            clearsPasteStaging = false
        } catch {
            clearsPasteStaging = true
            AppDatabase.report(error)
        }
    }
}
