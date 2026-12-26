import Foundation

final class AppServices {
    let settings: AppSettings
    let location: HostLocation
    let audio = HostAudio()
    let pasteStaging = HostPasteStaging()
    let fonts: ImportedFontStore
    let catalog = LinuxDistributionCatalogStore()
    let containers: ContainerStore
    let powerUsage: PowerUsageStore
    let portForwarding: PortForwardingStore
    let hostMounts: HostMountStore
    let system: ContainerSystem
    let host: AppHostIntegration
    private(set) var sessionManager: TerminalSessionManager!
    #if DEBUG || SIDELOAD
        let jit: JITController
        let xcode: XcodeStore
        let certificates = DeveloperCertificateStore()
    #endif

    init() {
        let database = AppDatabase.queue
        let preferences = AppDatabase.preferences
        settings = AppSettings(store: preferences)
        location = HostLocation(settings: settings)
        fonts = ImportedFontStore(settings: settings)
        containers = ContainerStore(preferences: preferences, database: database)
        powerUsage = PowerUsageStore(database: database)
        portForwarding = PortForwardingStore(database: database)
        hostMounts = HostMountStore(database: database)
        #if DEBUG || SIDELOAD
            jit = JITController(store: preferences)
            xcode = XcodeStore(containers: containers)
        #endif
        let clipboard = HostClipboard()
        #if DEBUG || SIDELOAD
            host = AppHostIntegration(
                store: containers,
                settings: settings,
                fonts: fonts,
                location: location,
                audio: audio,
                jit: jit,
                xcode: xcode,
                hostMounts: hostMounts,
                clipboard: clipboard,
                pasteStaging: pasteStaging,
                catalog: catalog,
                powerUsage: powerUsage
            )
        #else
            host = AppHostIntegration(
                store: containers,
                settings: settings,
                fonts: fonts,
                location: location,
                audio: audio,
                hostMounts: hostMounts,
                clipboard: clipboard,
                pasteStaging: pasteStaging,
                catalog: catalog,
                powerUsage: powerUsage
            )
        #endif
        system = ContainerSystem(store: containers, location: location, powerUsage: powerUsage, portForwarding: portForwarding, usb: USBStore(database: database, preferences: preferences), host: host)
        let sessionManager = TerminalSessionManager(services: self)
        self.sessionManager = sessionManager
        host.sessionManager = sessionManager
    }

    #if !SWIPTERM_STORE_SCREENSHOTS || !targetEnvironment(simulator)
        private lazy var bootstrapping = Task { @MainActor in
            async let jobs = containers.load()
            #if DEBUG || SIDELOAD
                system.onWillBoot = jit.willBoot
            #endif
            await fonts.bootstrap()
            system.bootstrap(jobs: await jobs)
            await system.waitWhile { system.state == .checking }
        }

        func bootstrap() async {
            await bootstrapping.value
        }
    #endif
}
