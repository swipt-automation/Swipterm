import Perception
import SwiftUI

@main
enum SwiptermMain {
    static func main() {
        #if DEBUG || SIDELOAD
            HostExecution.runTerminalHelperIfNeeded()
        #endif
        #if (DEBUG || SIDELOAD) && !targetEnvironment(simulator)
            UnsandboxedPlatform.removeMemoryLimit()
            JITController.enableUnsandboxedJIT()
        #endif
        SwiptermApp.main()
    }
}

struct SwiptermApp: App {
    @State private var services: AppServices
    #if JAILBREAK
        private let commandLine: CommandLineServer
    #endif

    init() {
        let services = AppServices()
        _services = State(initialValue: services)
        #if JAILBREAK
            commandLine = CommandLineServer(services: services)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            Group {
                #if SWIPTERM_STORE_SCREENSHOTS && targetEnvironment(simulator)
                    StoreScreenshotBatch { ContentView(services: services) }
                #else
                    ContentView(services: services)
                #endif
            }
            .environment(services.system)
            .environment(services.containers)
            .environment(services.powerUsage)
            .environment(services.settings)
            .environment(services.catalog)
            .environment(services.fonts)
            .environment(services.location)
            #if DEBUG || SIDELOAD
                .environment(services.jit)
                .environment(services.certificates)
            #endif
        }
    }
}

private struct ContentView: View {
    let services: AppServices

    @State private var setupDraft = SetupDraft()
    @State private var showSettings = false

    #if SWIPTERM_STORE_SCREENSHOTS && targetEnvironment(simulator)
        @Environment(\.locale) private var screenshotLocale
    #endif

    private var keepsScreenAwake: Bool {
        #if DEBUG || SIDELOAD
            if services.xcode.installation != nil {
                return true
            }
        #endif
        let containers = services.containers
        return services.system.state == .shuttingDown
            || containers.creations.contains { $0.state == .running }
            || !containers.exportProgress.isEmpty
    }

    var body: some View {
        WithPerceptionTracking {
            @Perception.Bindable var location = services.location
            let system = services.system
            let sessionManager = services.sessionManager!
            let containers = services.containers
            let creation = containers.creations.first
            #if DEBUG || SIDELOAD
                let hasFailed = if case .failed = system.state { true } else { false }
            #endif
            Group {
                switch system.state {
                case .checking:
                    Color.clear
                case .setup:
                    NavigationStackCompat {
                        if let creation {
                            ProvisioningView(creation: creation)
                                .id(creation.attempt)
                        } else {
                            SetupView(draft: $setupDraft) { _ in }
                        }
                    }
                    .id(creation?.id)
                    #if SWIPTERM_STORE_SCREENSHOTS && targetEnvironment(simulator)
                        .id(screenshotLocale)
                    #endif
                case .booting, .running, .shuttingDown, .halted, .failed:
                    TerminalContainerView(sessionManager: sessionManager, showSettings: $showSettings)
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView { showSettings = false }
            }
            .modifier(KeepScreenAwakeModifier(isRequired: keepsScreenAwake))
            .alert("No Location Access", isPresented: $location.isPresentingDeniedAlert) {
                Button("Open Settings") {
                    UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                }
                Button("OK", role: .cancel) {}
            }
            .modifier(MicrophoneAccessModifier(audio: services.audio))
            .modifier(OpenURLPromptModifier())
            .modifier(BootFailurePromptModifier())
            .onChangeCompat(of: system.state) { state in
                switch state {
                case .running:
                    setupDraft = SetupDraft()
                case .setup, .shuttingDown, .failed:
                    showSettings = false
                default:
                    break
                }
            }
            #if !SWIPTERM_STORE_SCREENSHOTS || !targetEnvironment(simulator)
            .task {
                system.onWillShutdown = {
                    sessionManager.closeAll()
                }
                await services.bootstrap()
                #if DEBUG || SIDELOAD
                    if system.state == .setup {
                        await services.jit.willSetUp()
                    }
                #endif
            }
            #endif
            #if (DEBUG || SIDELOAD) && (!SWIPTERM_STORE_SCREENSHOTS || !targetEnvironment(simulator))
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                services.jit.didBecomeActive()
            }
            #endif
            #if DEBUG || SIDELOAD
            .modifier(CertificateImportFailureModifier(isEnabled: !showSettings && !hasFailed))
            .modifier(JITAlertModifier(isEnabled: !showSettings && !hasFailed))
            .onOpenURL { url in
                services.certificates.handleCallback(url)
            }
            #endif
        }
    }
}

private struct KeepScreenAwakeModifier: ViewModifier {
    let isRequired: Bool

    func body(content: Content) -> some View {
        content
            .onChangeCompat(of: isRequired, initial: true) { keepsAwake in
                UIApplication.shared.isIdleTimerDisabled = keepsAwake
            }
    }
}
