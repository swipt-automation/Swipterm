#if DEBUG || SIDELOAD
    import Foundation
    import os
    import Perception
    import SwiftUI
    import SwiptermDarwin
    import SwiptermKit

    nonisolated extension DarwinVirtualMac {
        var usesAnisetteServer: Bool {
            isRegistered || !SystemAnisette.isAvailable
        }
    }

    nonisolated extension DarwinXcode {
        func selector(in installed: [DarwinXcode]) -> String {
            installed.contains { $0.version == version && $0.id != id } ? build : version
        }
    }

    @Perceptible
    final class XcodeStore {
        private nonisolated static let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "io.nekohasekai.swipterm",
            category: "xcode"
        )

        /// Apple accepts identities created by servers running the macOS software.
        nonisolated static let anisetteServers: [(value: String, description: String)] = [
            ("ani.iloader.app", "iloader"),
            ("ani3.stikstore.app", "StikStore"),
            ("mac-ani.jkcoxson.com", "jkcoxson"),
            ("new.ani.sidestore.io", "SideStore"),
        ]

        nonisolated enum Failure: OperationFailure {
            case alreadyInstalling
            case accountNotFound(String)
            case signInRequiresXcode
            case noCompatibleVersions
            case installationNotFound(String)

            var errorCode: String {
                switch self {
                case .alreadyInstalling: DarwinError.Code.alreadyInstalling.rawValue
                case .accountNotFound: DarwinError.Code.accountNotFound.rawValue
                case .signInRequiresXcode: DarwinError.Code.signInRequiresXcode.rawValue
                case .noCompatibleVersions: DarwinError.Code.catalogFailed.rawValue
                case .installationNotFound: DarwinError.Code.notInstalled.rawValue
                }
            }

            var errorDescription: String? {
                switch self {
                case .alreadyInstalling:
                    String(localized: "Xcode is already being installed.")
                case let .accountNotFound(username):
                    String(localized: "“\(username)” isn’t signed in.")
                case .signInRequiresXcode:
                    String(localized: "You can sign in after installing Xcode.")
                case .noCompatibleVersions:
                    "The Xcode catalog contains no compatible versions."
                case let .installationNotFound(path):
                    "No Xcode installation was found at \(path)."
                }
            }
        }

        private(set) var installed: [DarwinXcode]?
        private(set) var releases: [XcodeRelease]?
        private(set) var deleting: Set<DarwinXcode.ID> = []
        private(set) var preparing: XcodeInstallation.Source?
        private(set) var installationTask: OperationTask?
        private var accountNames: [String: PersonNameComponents] = [:]
        private var container: DarwinContainerRuntime? {
            didSet {
                installed = nil
                accountNames.removeAll()
                accountNamesPath = nil
            }
        }

        @PerceptionIgnored private var accountNamesPath: String?
        @PerceptionIgnored private var repair: Task<Void, Never>?
        @PerceptionIgnored private let containers: ContainerStore
        @PerceptionIgnored var onComponentsDidChange: (() -> Void)?

        init(containers: ContainerStore) {
            self.containers = containers
        }

        var isAvailable: Bool {
            container != nil
        }

        var hasInstallations: Bool {
            installed?.isEmpty == false
        }

        var installation: OperationTask? {
            installationTask?.state == .running ? installationTask : nil
        }

        var isInstalling: Bool {
            preparing != nil || installation != nil
        }

        func attach(_ runtime: any ContainerRuntime) {
            repair?.cancel()
            container = runtime as? DarwinContainerRuntime
            if let container {
                Self.logger.info("attached macOS container runtime")
                repair = Task(priority: .utility) { await repairComponents(in: container) }
            }
        }

        func waitForRepair() async {
            await repair?.value
        }

        private func cancelRepair() async {
            guard let repair else { return }
            repair.cancel()
            await repair.value
        }

        private func repairComponents(in container: DarwinContainerRuntime) async {
            do {
                try await container.runtime.repairXcodeComponents()
                if !Task.isCancelled, container === self.container {
                    onComponentsDidChange?()
                }
            } catch {
                // An installation or a deletion that runs meanwhile installs the components itself.
                guard !Task.isCancelled, container === self.container, !isInstalling, deleting.isEmpty else { return }
                AlertState.report(String(localized: "Couldn’t Install System Components"), error: error)
            }
        }

        func runtimeDidStop() {
            repair?.cancel()
            repair = nil
            container = nil
            installationTask?.cancel()
            installationTask = nil
        }

        @discardableResult
        func refresh() async throws -> [DarwinXcode] {
            try await Trace.span("XcodeStore.refresh", layer: "xcode") {
                let container = try requireContainer()
                let installed = try await container.runtime.installedXcodes()
                try Task.checkCancellation()
                guard container === self.container else { throw ContainerError.noMachine }
                self.installed = installed
                Trace.decision("installed_count", outcome: String(installed.count))
                return installed
            }
        }

        @discardableResult
        func refreshReleases() async throws -> [XcodeRelease] {
            try await Trace.span("XcodeStore.refreshReleases", layer: "xcode") {
                let releases = try await XcodeRelease.available()
                try Task.checkCancellation()
                guard !releases.isEmpty else { throw Failure.noCompatibleVersions }
                self.releases = releases
                return releases
            }
        }

        func resolveInstalled(_ selector: String) async throws -> DarwinXcode {
            let installed = try await refresh()
            var matches = installed.filter { [$0.version, $0.build, $0.path].contains(selector) }
            if matches.isEmpty, selector.contains("-"),
               let release = try await refreshReleases().first(where: { $0.id == selector })
            {
                matches = installed.filter { $0.build == release.build }
            }
            guard let match = matches.first else {
                throw DarwinError(.notInstalled, "Xcode \(selector) is not installed")
            }
            guard matches.count == 1 else {
                let builds = matches.map(\.build).joined(separator: ", ")
                throw DarwinError(.ambiguousVersion, "several installed versions are \(selector), specify a build: \(builds)")
            }
            Trace.target("xcode", id: match.build, name: match.displayName)
            return match
        }

        func accountContext() throws -> (container: DarwinContainerRuntime, user: String) {
            let container = try requireContainer()
            guard let user = containers.activeContainer?.metadata.defaultUser else { throw ContainerError.noMachine }
            return (container, user)
        }

        func accounts() async throws -> [String] {
            try await Trace.span("XcodeStore.accounts", layer: "xcode") {
                let (container, user) = try accountContext()
                async let usernames = container.runtime.xcodeAccounts(as: user)
                await loadAccountNames(in: container, user: user)
                return try await usernames
            }
        }

        func accountName(for username: String) -> String {
            accountNames[username]?.formatted() ?? String(localized: "Apple Account")
        }

        func rawAccountName(for username: String) -> String? {
            let formatted = accountNames[username]?.formatted()
            return formatted?.isEmpty == false ? formatted : nil
        }

        private func loadAccountNames(in container: DarwinContainerRuntime, user: String) async {
            guard accountNamesPath == nil, let guest = try? await container.account(named: user) else { return }
            let path = "\(guest.home)/Library/Preferences/io.nekohasekai.swipterm.xcode-accounts.plist"
            let data = try? await container.fileSystem.contentsIfPresent(at: path)
            guard container === self.container, accountNamesPath == nil else { return }
            accountNamesPath = path
            if let data, let names = try? PropertyListDecoder().decode([String: PersonNameComponents].self, from: data) {
                accountNames = names
            }
        }

        private func setAccountName(
            _ name: PersonNameComponents?, for username: String, in container: DarwinContainerRuntime, user: String
        ) async {
            await loadAccountNames(in: container, user: user)
            guard container === self.container, accountNames[username] != name else { return }
            accountNames[username] = name
            if let path = accountNamesPath, let data = try? PropertyListEncoder().encode(accountNames) {
                try? await container.fileSystem.writeFile(path, contents: data, permissions: 0o600)
            }
        }

        func portal(for account: String) throws -> XcodeDeveloperPortal {
            let (container, user) = try accountContext()
            return XcodeDeveloperPortal(container: container, user: user, account: account)
        }

        func virtualMac() async throws -> DarwinVirtualMac {
            try await Trace.span("XcodeStore.virtualMac", layer: "xcode") {
                let (container, user) = try accountContext()
                return try await container.runtime.virtualMac(of: user)
            }
        }

        func setAnisetteServer(_ server: String) async throws {
            try await Trace.span("XcodeStore.setAnisetteServer", layer: "xcode", inputs: [
                TraceAttribute("server", .string(server)),
            ]) {
                let (container, user) = try accountContext()
                try await container.runtime.setAnisetteServer(server, for: user)
            }
        }

        @discardableResult
        func signIn(using prompt: any AppleDeveloperPrompt, anisetteServer: String? = nil) async throws -> String {
            try await Trace.span("XcodeStore.signIn", layer: "xcode") {
                guard try await !refresh().isEmpty else { throw Failure.signInRequiresXcode }
                let (container, user) = try accountContext()
                let anisette: any AnisetteProvider
                if let anisetteServer {
                    Trace.decision("anisette_provider", outcome: "explicit_server", inputs: [
                        TraceAttribute("server", .string(anisetteServer)),
                    ])
                    try await container.runtime.setAnisetteServer(anisetteServer, for: user)
                    anisette = VirtualMacAnisette(runtime: container.runtime, user: user)
                } else {
                    let mac = try await container.runtime.virtualMac(of: user)
                    let usesVirtual = mac.usesAnisetteServer
                    Trace.decision("anisette_provider", outcome: usesVirtual ? "virtual_mac" : "system_anisette")
                    anisette = usesVirtual
                        ? VirtualMacAnisette(runtime: container.runtime, user: user)
                        : try SystemAnisette()
                }
                let credentials = try await XcodeAccountAuth.signIn(anisette: anisette, prompt: prompt)
                try Task.checkCancellation()
                try await container.runtime.saveXcodeAccount(
                    username: credentials.username,
                    alternateDSID: credentials.alternateDSID,
                    token: credentials.token,
                    as: user
                )
                if !credentials.name.formatted().isEmpty {
                    await setAccountName(credentials.name, for: credentials.username, in: container, user: user)
                }
                Trace.target("xcode_account", id: credentials.username)
                return credentials.username
            }
        }

        func signOut(_ username: String) async throws -> String {
            try await Trace.span("XcodeStore.signOut", layer: "xcode", inputs: [
                TraceAttribute("account", .string(username)),
            ]) {
                let (container, user) = try accountContext()
                guard let removed = try await container.runtime.removeXcodeAccount(username: username, as: user) else {
                    throw Failure.accountNotFound(username)
                }
                await setAccountName(nil, for: removed, in: container, user: user)
                return removed
            }
        }

        private func installedPath(for xcode: DarwinXcode) throws -> String {
            guard let current = installed?.first(where: { $0.build == xcode.build }) else {
                throw Failure.installationNotFound(xcode.path)
            }
            return current.path
        }

        func select(_ xcode: DarwinXcode) async throws {
            try await Trace.span("XcodeStore.select", layer: "xcode", targets: [
                TraceTarget(kind: "xcode", id: xcode.build, name: xcode.displayName),
            ]) {
                await cancelRepair()
                try await requireContainer().runtime.selectXcode(at: installedPath(for: xcode))
                try await refresh()
                onComponentsDidChange?()
            }
        }

        func selectAutomatically() async throws {
            try await Trace.span("XcodeStore.selectAutomatically", layer: "xcode") {
                await cancelRepair()
                try await requireContainer().runtime.selectXcodeAutomatically()
                try await refresh()
                onComponentsDidChange?()
            }
        }

        func delete(_ xcode: DarwinXcode) async throws {
            try await Trace.span("XcodeStore.delete", layer: "xcode", targets: [
                TraceTarget(kind: "xcode", id: xcode.build, name: xcode.displayName),
            ]) {
                await cancelRepair()
                deleting.insert(xcode.id)
                defer { deleting.remove(xcode.id) }
                try await requireContainer().runtime.removeXcode(at: installedPath(for: xcode))
                try await refresh()
                onComponentsDidChange?()
            }
        }

        func prepare(_ source: XcodeInstallation.Source, authentication: AppleDeveloperAuth) async throws -> XcodeInstallation.Input {
            let (container, user) = try accountContext()
            guard !isInstalling else { throw Failure.alreadyInstalling }
            preparing = source
            defer { preparing = nil }
            let input = try await XcodeInstallation.prepare(
                source, container: container, user: user, authentication: authentication
            )
            try Task.checkCancellation()
            guard container === self.container else { throw ContainerError.noMachine }
            return input
        }

        func launchInstallation(
            _ input: XcodeInstallation.Input,
            services: AppServices,
            reportsFailure: Bool
        ) throws -> OperationTaskHandle<DarwinXcode> {
            let (targetContainer, user) = try accountContext()
            guard !isInstalling else { throw Failure.alreadyInstalling }
            return services.launchTask(
                kind: "xcode.install",
                title: String(localized: "Installing \(input.displayName)"),
                target: input.targetIdentifier,
                isRetryable: true,
                onStateChange: { [weak self] task in
                    self?.installationDidChange(task, reportsFailure: reportsFailure)
                }
            ) { [weak self] taskContext in
                guard let self else { throw CancellationError() }
                await self.cancelRepair()
                guard targetContainer === self.container else { throw ContainerError.noMachine }
                let installer = XcodeInstallation(
                    input: input,
                    container: targetContainer,
                    user: user,
                    console: taskContext.console,
                    reportProgress: { fraction, stepText in
                        taskContext.progress(fraction, step: stepText)
                    }
                )
                let path = try await installer.run()
                try Task.checkCancellation()
                guard targetContainer === self.container else { throw ContainerError.noMachine }
                guard let xcode = try await self.refresh().first(where: { $0.path == path }) else {
                    throw Failure.installationNotFound(path)
                }
                self.onComponentsDidChange?()
                return xcode
            }
        }

        private func installationDidChange(_ task: OperationTask, reportsFailure: Bool) {
            if task.state == .running {
                installationTask = task
                return
            }
            guard installationTask === task else { return }
            guard case let .failed(_, message) = task.state, reportsFailure else {
                installationTask = nil
                return
            }
            AlertState.report(AlertState(
                String(localized: "Couldn’t Install Xcode"),
                errorMessage: message,
                recoveryActions: [
                    AlertState.Action(label: String(localized: "Retry"), role: nil) { [weak self] in
                        if self?.installationTask === task { try? task.retry() }
                    },
                    AlertState.Action(label: String(localized: "Cancel"), role: .cancel, perform: task.cancel),
                ]
            ))
        }

        private func requireContainer() throws -> DarwinContainerRuntime {
            guard let container else { throw ContainerError.noMachine }
            return container
        }
    }
#endif
