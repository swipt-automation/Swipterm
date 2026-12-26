import Foundation
import SwiptermKit

final class AppHostIntegration: HostIntegration {
    weak var sessionManager: TerminalSessionManager?

    private let store: ContainerStore
    private let settings: AppSettings
    private let fonts: ImportedFontStore
    private let location: HostLocation
    private let hostAudio: HostAudio
    #if DEBUG || SIDELOAD
        private let jit: JITController
        private let xcode: XcodeStore
    #endif
    private let hostMounts: HostMountStore
    private let hostClipboard: HostClipboard
    private let pasteStaging: HostPasteStaging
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

    func commands(for platform: ContainerPlatform, caller: HostCommands.Caller, system: ContainerSystem) -> HostCommands {
        #if DEBUG || SIDELOAD
            HostCommands(
                platform: platform,
                caller: caller,
                system: system,
                store: store,
                settings: settings,
                fonts: fonts,
                powerUsage: powerUsage,
                sessionManager: sessionManager,
                location: location,
                jit: jit,
                xcode: xcode,
                hostMounts: hostMounts,
                catalog: catalog
            )
        #else
            HostCommands(
                platform: platform,
                caller: caller,
                system: system,
                store: store,
                settings: settings,
                fonts: fonts,
                powerUsage: powerUsage,
                sessionManager: sessionManager,
                location: location,
                hostMounts: hostMounts,
                catalog: catalog
            )
        #endif
    }

    func prepareBoot(of system: ContainerSystem) -> HostBoot {
        let savedMounts = hostMounts.savedMounts
        let bootMounts = HostMountStore.BootState()
        let clipboard = hostClipboard
        let location = location
        let pasteStaging = pasteStaging
        let hostMounts = hostMounts
        #if DEBUG || SIDELOAD
            let audio = hostAudio
            let xcode = xcode
        #endif
        return HostBoot(
            prepare: { runtime in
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
                hostMounts.attach(runtime, state: bootMounts)
                #if DEBUG || SIDELOAD
                    xcode.attach(runtime)
                #endif
            }
        )
    }

    func runtimeDidStop(_ runtime: any ContainerRuntime) {
        hostMounts.runtimeDidStop()
        #if DEBUG || SIDELOAD
            xcode.runtimeDidStop()
        #endif
        if let linux = runtime.linux {
            hostClipboard.detach(from: linux)
            pasteStaging.detach(from: linux)
        }
    }

    func activeContainerDidChange() {
        try! HostPasteStaging.removeAllFiles()
    }
}
