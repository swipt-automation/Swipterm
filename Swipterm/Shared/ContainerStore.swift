import Foundation
import GRDB
import os
import Perception
import SwiptermKit

nonisolated enum ContainerOccupancy: Equatable, Sendable {
    case mounted(path: String, readOnly: Bool)
    case entered
    case exporting
    case converting
}

nonisolated enum ContainerError: LocalizedError {
    case busy(String)
    case active(String)
    case readOnly(String)
    case notMounted(String)
    case noMachine
    case halted(LinuxRuntime.HaltReason, readinessError: LinuxError?)

    var errorDescription: String? {
        switch self {
        case let .busy(name):
            String(localized: "\(name) is in use.")
        case let .active(name):
            String(localized: "\(name) is the current container.")
        case let .readOnly(name):
            String(localized: "\(name) is mounted read-only; unmount it first.")
        case let .notMounted(name):
            String(localized: "\(name) isn’t mounted.")
        case .noMachine:
            String(localized: "No container is running.")
        case let .halted(reason, readinessError):
            Self.bootDiagnostic(reason, readinessError: readinessError)
        }
    }

    private static func bootDiagnostic(_ reason: LinuxRuntime.HaltReason, readinessError: LinuxError?) -> String {
        let halt = switch reason {
        case .reboot: "reboot limit reached"
        case .powerOff: "powerOff"
        case .exited(nil): "exited without a wait status"
        case let .exited(.exited(code)): "exited with status \(code)"
        case let .exited(.signaled(signal)): "terminated by signal \(signal.rawValue)"
        }
        let message = "LinuxRuntime: \(halt)"
        guard let readinessError else { return message }
        return "\(message)\nwaitReady: \(readinessError.diagnosticMessage) (errno \(readinessError.rawValue))"
    }
}

nonisolated struct ContainerReadiness: Sendable {
    let kernel: ContainerKernel
    let kernels: [String]
    let hasInit: Bool
    let hasDefaultUser: Bool
    let release: OSRelease?

    var isReady: Bool {
        kernel.isInstalled(in: kernels) && hasInit && hasDefaultUser
    }
}

nonisolated struct LinuxContainerConfiguration: Equatable, Sendable {
    var distributionID: String?
    var kernel: ContainerKernel?

    var effectiveKernel: ContainerKernel {
        kernel ?? .container
    }

    var distribution: LinuxDistribution? {
        distributionID.flatMap(LinuxDistribution.init(rawValue:))
    }
}

nonisolated enum ContainerConfiguration: Equatable, Sendable {
    case linux(LinuxContainerConfiguration)
    case macOS(fileSystem: MacOSFileSystem)

    var platform: ContainerPlatform {
        switch self {
        case .linux: .linux
        case .macOS: .macOS
        }
    }
}

nonisolated struct ContainerSetup: Codable, Equatable, Sendable {
    let password: String?
    let software: ContainerSoftware
}

nonisolated struct ContainerMetadata: Codable, Equatable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case name
        case platform
        case distributionID
        case installedAt
        case defaultUser
        case setupCompleted
        case setup
        case kernel
        case fileSystem
    }

    let name: String
    var configuration: ContainerConfiguration
    let installedAt: Date
    var defaultUser: String
    var setupCompleted: Bool
    var setup: ContainerSetup?

    init(
        name: String,
        configuration: ContainerConfiguration,
        installedAt: Date,
        defaultUser: String,
        setupCompleted: Bool,
        setup: ContainerSetup?
    ) {
        self.name = name
        self.configuration = configuration
        self.installedAt = installedAt
        self.defaultUser = defaultUser
        self.setupCompleted = setupCompleted
        self.setup = setup
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        switch try container.decodeIfPresent(ContainerPlatform.self, forKey: .platform) ?? .linux {
        case .linux:
            configuration = try .linux(LinuxContainerConfiguration(
                distributionID: container.decodeIfPresent(String.self, forKey: .distributionID),
                kernel: container.decodeIfPresent(ContainerKernel.self, forKey: .kernel)
            ))
        case .macOS:
            // Archives and jobs that name none are from when fakefs was the only one.
            configuration = try .macOS(fileSystem: container.decodeIfPresent(MacOSFileSystem.self, forKey: .fileSystem) ?? .fakefs)
        }
        installedAt = try container.decode(Date.self, forKey: .installedAt)
        defaultUser = try container.decode(String.self, forKey: .defaultUser)
        setupCompleted = try container.decode(Bool.self, forKey: .setupCompleted)
        setup = try container.decodeIfPresent(ContainerSetup.self, forKey: .setup)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        switch configuration {
        case let .linux(linux):
            try container.encodeIfPresent(linux.distributionID, forKey: .distributionID)
            try container.encodeIfPresent(linux.kernel, forKey: .kernel)
        case let .macOS(fileSystem):
            try container.encode(ContainerPlatform.macOS, forKey: .platform)
            try container.encode(fileSystem, forKey: .fileSystem)
        }
        try container.encode(installedAt, forKey: .installedAt)
        try container.encode(defaultUser, forKey: .defaultUser)
        try container.encode(setupCompleted, forKey: .setupCompleted)
        try container.encodeIfPresent(setup, forKey: .setup)
    }

    var platform: ContainerPlatform {
        configuration.platform
    }

    var linux: LinuxContainerConfiguration? {
        switch configuration {
        case let .linux(linux): linux
        case .macOS: nil
        }
    }

    var macOSFileSystem: MacOSFileSystem? {
        switch configuration {
        case .linux: nil
        case let .macOS(fileSystem): fileSystem
        }
    }

    var completed: ContainerMetadata {
        var metadata = self
        metadata.setupCompleted = true
        metadata.setup = nil
        return metadata
    }
}

private nonisolated struct ContainerRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "containers"

    var id: String
    var name: String
    var platform: ContainerPlatform
    var distributionID: String?
    var installedAt: Date
    var defaultUser: String
    var setupCompleted: Bool
    var setup: ContainerSetup?
    var kernel: ContainerKernel?
    var fileSystem: MacOSFileSystem?

    init(_ container: Container) {
        let metadata = container.metadata
        id = container.id
        name = metadata.name
        platform = metadata.platform
        distributionID = metadata.linux?.distributionID
        installedAt = metadata.installedAt
        defaultUser = metadata.defaultUser
        setupCompleted = metadata.setupCompleted
        setup = metadata.setup
        kernel = metadata.linux?.kernel
        fileSystem = metadata.macOSFileSystem
    }

    var container: Container {
        let configuration: ContainerConfiguration = switch platform {
        case .linux:
            .linux(LinuxContainerConfiguration(distributionID: distributionID, kernel: kernel))
        case .macOS:
            .macOS(fileSystem: fileSystem ?? .fakefs)
        }
        return Container(id: id, metadata: ContainerMetadata(
            name: name,
            configuration: configuration,
            installedAt: installedAt,
            defaultUser: defaultUser,
            setupCompleted: setupCompleted,
            setup: setup
        ))
    }
}

nonisolated struct Container: Identifiable, Equatable, Sendable {
    static let macOSSystemUsers: Set<String> = ["root", "daemon", "nobody", "_sshd", "sshd", "_nsurlsessiond"]

    let id: String
    var metadata: ContainerMetadata

    static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 63 else { return false }
        return name.range(
            of: "[a-z0-9](?:[a-z0-9-]*[a-z0-9])?",
            options: [.regularExpression, .anchored]
        ) == name.startIndex ..< name.endIndex
    }

    static func validateName(_ name: String) throws {
        guard isValidName(name) else {
            throw OperationError(
                .invalidArgument,
                String(localized: "Container names must be 1–63 characters of lowercase letters, digits, and hyphens, starting and ending with a letter or digit.")
            )
        }
    }

    static func validatePassword(_ password: String?) throws {
        guard let password, !password.isEmpty else { return }
        if password.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw OperationError(
                .invalidArgument,
                String(localized: "The password can’t contain line breaks or control characters.")
            )
        }
    }

    static func validateUsername(_ username: String, platform: ContainerPlatform, rejectExplicitRootOnLinux: Bool = false) throws {
        if platform == .linux, rejectExplicitRootOnLinux, username == "root" {
            throw OperationError(
                .invalidArgument,
                String(localized: "Turn on “Use root” instead of entering root as the username.")
            )
        }
        if platform == .macOS, macOSSystemUsers.contains(username) {
            throw OperationError(
                .invalidArgument,
                String(localized: "\(username) is a system account. Choose another username.")
            )
        }
        guard isValidUsername(username) else {
            throw OperationError(
                .invalidArgument,
                String(localized: "Use up to 32 lowercase letters, digits, underscores (_), and hyphens (-), starting with a letter or underscore.")
            )
        }
    }

    static func isValidUsername(_ name: String) -> Bool {
        name.range(of: "[a-z_][a-z0-9_-]{0,31}", options: [.regularExpression, .anchored]) == name.startIndex ..< name.endIndex
    }

    static func sanitizedName(_ raw: String, platform: ContainerPlatform) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        let cleaned = String(raw.lowercased().map { allowed.contains($0) ? $0 : "-" })
        let collapsed = cleaned
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return collapsed.isEmpty ? platform.defaultContainerName : String(collapsed.prefix(63)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }
}

@Perceptible
final class ContainerStore {
    private nonisolated static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Swipterm", category: "container-store")

    private struct Attachment {
        let disk: LinuxDisk
        var mountPath: String?
        var users = 0
    }

    private(set) var containers: [Container] = []
    private(set) var creations: [ContainerCreation] = []
    private(set) var activeContainerID: String?

    private(set) var exportProgress: [String: Double] = [:]
    private(set) var conversionProgress: [String: Double] = [:]
    private(set) var shouldPromptFileSystemMigration = false
    private var attachments: [String: Attachment] = [:]
    private var transitions: Set<String> = []
    @PerceptionIgnored var runtime: LinuxRuntime?
    @PerceptionIgnored private var pendingTrashRemoval: Task<Void, Never>?
    @PerceptionIgnored private let preferences: PreferenceStore
    @PerceptionIgnored private let database: DatabaseQueue

    init(preferences: PreferenceStore, database: DatabaseQueue) {
        self.preferences = preferences
        self.database = database
    }

    var activeContainer: Container? {
        containers.first { $0.id == activeContainerID }
    }

    var containersNeedingMigration: [Container] {
        containers.filter { $0.metadata.macOSFileSystem == .fakefs }
    }

    var needsFileSystemMigration: Bool {
        containers.contains { $0.metadata.macOSFileSystem == .fakefs }
    }

    func occupancy(of id: String) -> ContainerOccupancy? {
        if exportProgress[id] != nil {
            return .exporting
        }
        if conversionProgress[id] != nil {
            return .converting
        }
        guard let attachment = attachments[id] else {
            return transitions.contains(id) ? .entered : nil
        }
        if let path = attachment.mountPath {
            return .mounted(path: path, readOnly: attachment.disk.isReadOnly)
        }
        return .entered
    }

    func load() async throws -> [ContainerCreation.Job] {
        let storedID = try preferences.read(String.self, for: Self.activeContainerKey)
        let dismissedMigrationPrompt = try preferences.read(Bool.self, for: Self.dismissedMigrationPromptKey) ?? false
        let legacy = try await Task.detached {
            for directory in Self.containersDirectoryURLs {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try Self.moveToTrash(Self.exportDirectoryURL)
            try Self.migrateLegacyRoot()
            return try Self.legacyRecords()
        }.value
        let (stored, jobs) = try await database.write { db in
            for container in legacy.containers {
                try ContainerRecord(container).insert(db, onConflict: .ignore)
            }
            for job in legacy.jobs {
                try job.insert(db, onConflict: .ignore)
            }
            let stored = try ContainerRecord.order(Column("installedAt")).fetchAll(db).map(\.container)
            _ = try ContainerCreation.Job.filter(keys: stored.map(\.id)).deleteAll(db)
            let jobs = try ContainerCreation.Job.fetchAll(db)
            for container in stored where !container.metadata.setupCompleted && container.metadata.setup == nil {
                throw CocoaError(.coderReadCorrupt, userInfo: [NSDebugDescriptionErrorKey: "containers[\(container.id)]: missing setup"])
            }
            for job in jobs {
                if let metadata = job.metadata {
                    guard metadata.setupCompleted || metadata.setup != nil else {
                        throw CocoaError(.coderReadCorrupt, userInfo: [NSDebugDescriptionErrorKey: "container_jobs[\(job.id)]: missing metadata.setup"])
                    }
                } else if case .localArchive = job.source {
                    continue
                } else {
                    throw CocoaError(.coderReadCorrupt, userInfo: [NSDebugDescriptionErrorKey: "container_jobs[\(job.id)]: missing metadata"])
                }
            }
            return (stored, jobs)
        }
        let migrated = legacy.containers.map(\.id) + legacy.jobs.map(\.id)
        if !migrated.isEmpty {
            try preferences.update(Array(Set(legacyGuestMetadata + migrated)), for: Self.legacyGuestMetadataKey)
        }
        let jobIDs = jobs.map(\.id)
        let convertedIDs = try await Task.detached {
            for url in legacy.files {
                try FileManager.default.removeItem(at: url)
            }
            try Self.reconcile(containers: stored, jobs: jobIDs)
            return Self.convertedMacOSContainerIDs(in: stored)
        }.value
        var resolved = stored
        if !convertedIDs.isEmpty {
            resolved = stored.map { container in
                guard convertedIDs.contains(container.id) else { return container }
                var updated = container
                updated.metadata.configuration = .macOS(fileSystem: .apfs)
                return updated
            }
            let updatedContainers = resolved.filter { convertedIDs.contains($0.id) }
            try await database.write { db in
                for container in updatedContainers {
                    try ContainerRecord(container).save(db)
                }
            }
        }
        emptyTrash()
        let completed = resolved.filter(\.metadata.setupCompleted)
        let active = completed.contains { $0.id == storedID } ? storedID : completed.first?.id
        if active != storedID {
            try preferences.update(active, for: Self.activeContainerKey)
        }
        containers = completed
        activeContainerID = active
        shouldPromptFileSystemMigration = !dismissedMigrationPrompt && completed.contains { $0.metadata.macOSFileSystem == .fakefs }
        return jobs + resolved.filter { !$0.metadata.setupCompleted }.map { ContainerCreation.Job(id: $0.id, source: nil, metadata: $0.metadata) }
    }

    func resolve(_ reference: String) throws -> Container {
        try Trace.spanSync(
            "ContainerStore.resolve",
            layer: "store",
            inputs: [TraceAttribute("reference", .string(reference))]
        ) {
            if let container = containers.first(where: { $0.id == reference }) {
                Trace.decision("match_kind", outcome: "exact_id")
                Trace.target("container", id: container.id, name: container.metadata.name)
                return container
            }
            let named = containers.filter { $0.metadata.name == reference }
            if let single = named.first, named.count == 1 {
                Trace.decision("match_kind", outcome: "name")
                Trace.target("container", id: single.id, name: single.metadata.name)
                return single
            }
            let matches = named.isEmpty
                ? containers.filter { $0.id.lowercased().hasPrefix(reference.lowercased()) }
                : named
            guard let container = matches.first else {
                Trace.decision("match_kind", outcome: "not_found")
                throw OperationError(.notFound, "no such container: \(reference)")
            }
            guard matches.count == 1 else {
                let ids = matches.map { String($0.id.prefix(8)) }.joined(separator: ", ")
                Trace.decision("match_kind", outcome: "ambiguous")
                throw OperationError(.ambiguous, "\(reference) is ambiguous; use an ID: \(ids)")
            }
            Trace.decision("match_kind", outcome: "id_prefix")
            Trace.target("container", id: container.id, name: container.metadata.name)
            return container
        }
    }

    func validateUniqueName(_ name: String, excludingID: String? = nil) throws {
        if containers.contains(where: { $0.metadata.name == name && $0.id != excludingID })
            || creations.contains(where: { $0.name == name && $0.id != excludingID })
        {
            throw OperationError(.alreadyExists, "a container named \(name) already exists")
        }
    }

    func consumeFileSystemMigrationPrompt() {
        shouldPromptFileSystemMigration = false
    }

    func dismissFileSystemMigrationPrompt() throws {
        shouldPromptFileSystemMigration = false
        try preferences.update(true, for: Self.dismissedMigrationPromptKey)
    }

    func activate(_ id: String) throws {
        try Trace.spanSync(
            "ContainerStore.activate",
            layer: "store",
            targets: [TraceTarget(kind: "container", id: id)]
        ) {
            try preferences.update(id, for: Self.activeContainerKey)
            activeContainerID = id
        }
    }

    func add(_ creation: ContainerCreation) {
        creations.append(creation)
    }

    func remove(_ creation: ContainerCreation) {
        creations.removeAll { $0 === creation }
    }

    func register(_ container: Container) {
        containers.append(container)
    }

    func update(_ container: Container) throws {
        try database.write { try ContainerRecord(container).save($0) }
        containers = containers.map { $0.id == container.id ? container : $0 }
    }

    func save(_ job: ContainerCreation.Job) throws {
        try database.write { try job.save($0) }
    }

    func install(_ job: ContainerCreation.Job) throws {
        guard let metadata = job.metadata else {
            throw CocoaError(.coderReadCorrupt, userInfo: [NSDebugDescriptionErrorKey: "container_jobs[\(job.id)]: missing metadata"])
        }
        try database.write { db in
            try ContainerRecord(Container(id: job.id, metadata: metadata)).save(db)
            _ = try ContainerCreation.Job.deleteOne(db, key: job.id)
        }
    }

    func discard(_ id: String) throws {
        let wasActive = id == activeContainerID
        let replacement = containers.first { $0.id != id }?.id
        try database.write { db in
            _ = try ContainerCreation.Job.deleteOne(db, key: id)
            _ = try ContainerRecord.deleteOne(db, key: id)
            if wasActive {
                try PreferenceStore.update(replacement, for: Self.activeContainerKey, in: db)
            }
        }
        if wasActive { activeContainerID = replacement }
        didRemoveLegacyGuestMetadata(id)
    }

    func hasLegacyGuestMetadata(_ id: String) throws -> Bool {
        try legacyGuestMetadata.contains(id)
    }

    func didRemoveLegacyGuestMetadata(_ id: String) {
        do {
            let remaining = try legacyGuestMetadata.filter { $0 != id }
            try preferences.update(remaining.isEmpty ? nil : remaining, for: Self.legacyGuestMetadataKey)
        } catch {
            Trace.recordError(error)
            Self.logger.error("didRemoveLegacyGuestMetadata(\(id, privacy: .public)): \(error.diagnosticMessage, privacy: .public)")
        }
    }

    private var legacyGuestMetadata: [String] {
        get throws { try preferences.read([String].self, for: Self.legacyGuestMetadataKey) ?? [] }
    }

    func createBlank(name: String, user: String, kernel: ContainerKernel = .swipterm) async throws -> Container {
        try await Trace.span(
            "ContainerStore.createBlank",
            layer: "store",
            inputs: [
                TraceAttribute("name", .string(name)),
                TraceAttribute("user", .string(user)),
                TraceAttribute("kernel", .string(kernel.cliName)),
            ]
        ) {
            let metadata = ContainerMetadata(
                name: name,
                configuration: .linux(LinuxContainerConfiguration(kernel: kernel)),
                installedAt: Date(),
                defaultUser: user,
                setupCompleted: true,
                setup: nil
            )
            let container = Container(id: UUID().uuidString, metadata: metadata)
            Trace.target("container", id: container.id, name: name)
            let root = Self.rootURL(for: container.id, platform: .linux)
            try await Task.detached {
                try await LinuxRootImageBuilder(root: root).finish()
            }.value
            try update(container)
            containers.append(container)
            return container
        }
    }

    func delete(_ container: Container) throws {
        try Trace.spanSync(
            "ContainerStore.delete",
            layer: "store",
            targets: [TraceTarget(kind: "container", id: container.id, name: container.metadata.name)]
        ) {
            guard occupancy(of: container.id) == nil else {
                Trace.decision("occupancy", outcome: "busy")
                throw ContainerError.busy(container.metadata.name)
            }
            let root = Self.rootURL(for: container.id, platform: container.metadata.platform)
            let trash = try Self.moveToTrash(root)
            do {
                try discard(container.id)
            } catch {
                if let trash {
                    do {
                        try FileManager.default.moveItem(at: trash, to: root)
                    } catch let restoreError {
                        Trace.recordError(restoreError)
                        Self.logger.error("restore trashed container \(container.id, privacy: .public): \(restoreError.diagnosticMessage, privacy: .public)")
                    }
                }
                throw error
            }
            containers.removeAll { $0.id == container.id }
            emptyTrash()
        }
    }

    func export(
        _ container: Container,
        prepare: () async throws -> Void = {},
        onProgress: (@MainActor (Double) -> Void)? = nil
    ) async throws -> URL {
        try await Trace.span(
            "ContainerStore.export",
            layer: "store",
            inputs: [TraceAttribute("platform", .string(container.metadata.platform.rawValue))],
            targets: [TraceTarget(kind: "container", id: container.id, name: container.metadata.name)]
        ) {
            guard occupancy(of: container.id) == nil else {
                Trace.decision("occupancy", outcome: "busy")
                throw ContainerError.busy(container.metadata.name)
            }
            exportProgress[container.id] = 0
            defer {
                exportProgress[container.id] = nil
            }
            try await prepare()
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: Self.exportDirectoryURL, withIntermediateDirectories: true)
            let archiveURL = Self.exportDirectoryURL.appendingPathComponent("\(container.metadata.name)-\(UUID().uuidString.prefix(8)).tar.gz")
            let id = container.id
            let metadata = try JSONEncoder().encode(container.metadata)
            let progress: @Sendable (Double) -> Void = { fraction in
                Task { @MainActor in
                    if self.exportProgress[id] != nil {
                        self.exportProgress[id] = fraction
                        onProgress?(fraction)
                    }
                }
            }
            switch container.metadata.platform {
            case .linux:
                Trace.decision("export_backend", outcome: "linux_root_image")
                try await LinuxRootImage.export(from: Self.rootURL(for: id, platform: .linux), to: archiveURL, adding: [Self.archiveMetadataPath: metadata], progress: progress)
            case .macOS:
                Trace.decision("export_backend", outcome: "macos_volume")
                try await ContainerPlatform.requireMacOS().exportVolume(at: Self.rootURL(for: id, platform: .macOS), to: archiveURL, metadata: metadata, progress: progress)
            }
            return archiveURL
        }
    }

    func convertToAPFS(
        _ container: Container,
        prepare: () async throws -> Void = {},
        onProgress: (@MainActor (Double) -> Void)? = nil
    ) async throws {
        try await Trace.span(
            "ContainerStore.convertToAPFS",
            layer: "store",
            targets: [TraceTarget(kind: "container", id: container.id, name: container.metadata.name)]
        ) {
            guard container.metadata.macOSFileSystem == .fakefs else {
                Trace.decision("filesystem", outcome: container.metadata.macOSFileSystem?.rawValue ?? "none")
                throw POSIXError(.ENOTSUP)
            }
            guard occupancy(of: container.id) == nil else {
                Trace.decision("occupancy", outcome: "busy")
                throw ContainerError.busy(container.metadata.name)
            }
            let id = container.id
            conversionProgress[id] = 0
            defer {
                conversionProgress[id] = nil
            }
            try await prepare()
            try Task.checkCancellation()
            let root = Self.rootURL(for: id, platform: .macOS)
            let staging = root.deletingLastPathComponent().appendingPathComponent(Self.convertPrefix + id, isDirectory: false)
            try Self.moveToTrash(staging)
            let progress: @Sendable (Double) -> Void = { fraction in
                Task { @MainActor in
                    if self.conversionProgress[id] != nil {
                        self.conversionProgress[id] = fraction
                        onProgress?(fraction)
                    }
                }
            }
            do {
                try await ContainerPlatform.requireMacOS().convertVolumeToAPFS(at: root, to: staging, progress: progress)
                try Task.checkCancellation()
            } catch {
                _ = try? Self.moveToTrash(staging)
                emptyTrash()
                throw error
            }
            guard renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, root.path, UInt32(RENAME_SWAP)) == 0 else {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                _ = try? Self.moveToTrash(staging)
                emptyTrash()
                throw error
            }
            var updated = container
            updated.metadata.configuration = .macOS(fileSystem: .apfs)
            do {
                try update(updated)
            } catch {
                _ = renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, root.path, UInt32(RENAME_SWAP))
                _ = try? Self.moveToTrash(staging)
                emptyTrash()
                throw error
            }
            _ = try? Self.moveToTrash(staging)
            emptyTrash()
        }
    }

    @concurrent
    nonisolated static func installedKernels(for id: String) async throws -> [String] {
        try LinuxRootImage.installedKernels(at: rootURL(for: id, platform: .linux))
    }

    func readiness(of container: Container, linux: LinuxContainerConfiguration) async throws -> ContainerReadiness {
        try await Trace.span(
            "ContainerStore.readiness",
            layer: "store",
            targets: [TraceTarget(kind: "container", id: container.id, name: container.metadata.name)]
        ) {
            guard occupancy(of: container.id) == nil, container.id != activeContainerID else {
                Trace.decision("occupancy", outcome: "busy_or_active")
                throw ContainerError.busy(container.metadata.name)
            }
            let user = container.metadata.defaultUser
            let kernel = linux.effectiveKernel
            let readiness = try await Task.detached {
                let root = Self.rootURL(for: container.id, platform: .linux)
                let accounts = try LinuxRootImage.contents(of: "/etc/passwd", at: root).map { String(decoding: $0, as: UTF8.self) } ?? ""
                return try ContainerReadiness(
                    kernel: kernel,
                    kernels: LinuxRootImage.installedKernels(at: root),
                    hasInit: Self.hasSystemInit { try LinuxRootImage.contents(of: $0, at: root) },
                    hasDefaultUser: accounts.split(separator: "\n").contains { $0.hasPrefix(user + ":") },
                    release: Self.osRelease { try LinuxRootImage.contents(of: $0, at: root) }
                )
            }.value
            Trace.decision("readiness", outcome: readiness.isReady ? "ready" : "not_ready", inputs: [
                TraceAttribute("has_init", .bool(readiness.hasInit)),
                TraceAttribute("has_default_user", .bool(readiness.hasDefaultUser)),
                TraceAttribute("installed_kernels", .int(Int64(readiness.kernels.count))),
            ])
            return readiness
        }
    }

    func mount(_ container: Container, at path: String, readOnly: Bool) async throws {
        try await Trace.span(
            "ContainerStore.mount",
            layer: "store",
            inputs: [
                TraceAttribute("path", .string(path)),
                TraceAttribute("read_only", .bool(readOnly)),
            ],
            targets: [TraceTarget(kind: "container", id: container.id, name: container.metadata.name)]
        ) {
            try await transition(container) {
                if let attachment = attachments[container.id] {
                    guard attachment.mountPath == nil else {
                        throw ContainerError.busy(container.metadata.name)
                    }
                    guard readOnly || !attachment.disk.isReadOnly else {
                        throw ContainerError.readOnly(container.metadata.name)
                    }
                    Trace.decision("disk_attachment", outcome: "reused")
                    try await attachment.disk.mount(at: path)
                } else {
                    Trace.decision("disk_attachment", outcome: "attached_new")
                    let disk = try await attach(container.id, readOnly: readOnly)
                    do {
                        try await disk.mount(at: path)
                    } catch {
                        attachments[container.id] = nil
                        try await Self.detach(disk, after: error)
                        throw error
                    }
                }
                attachments[container.id]?.mountPath = path
            }
        }
    }

    func unmount(_ container: Container) async throws {
        try await Trace.span(
            "ContainerStore.unmount",
            layer: "store",
            targets: [TraceTarget(kind: "container", id: container.id, name: container.metadata.name)]
        ) {
            try await transition(container) {
                guard let attachment = attachments[container.id], let path = attachment.mountPath else {
                    throw ContainerError.notMounted(container.metadata.name)
                }
                if attachment.users == 0 {
                    Trace.decision("disk_detach", outcome: "detached")
                    try await attachment.disk.detach()
                    attachments[container.id] = nil
                } else {
                    Trace.decision("disk_detach", outcome: "unmounted_still_entered")
                    try await attachment.disk.unmount(at: path)
                    attachments[container.id]?.mountPath = nil
                }
            }
        }
    }

    func container(mountedAt path: String) -> Container? {
        containers.first { attachments[$0.id]?.mountPath == path }
    }

    func withDisk<Result>(
        id: String,
        name: String,
        _ body: (LinuxDisk) async throws -> Result
    ) async throws -> Result {
        guard !transitions.contains(id), exportProgress[id] == nil, conversionProgress[id] == nil else {
            throw ContainerError.busy(name)
        }
        if let attachment = attachments[id] {
            guard !attachment.disk.isReadOnly else {
                throw ContainerError.readOnly(name)
            }
        } else {
            transitions.insert(id)
            defer { transitions.remove(id) }
            _ = try await attach(id, readOnly: false)
        }
        let disk = attachments[id]!.disk
        attachments[id]!.users += 1
        let result: Result
        do {
            result = try await body(disk)
        } catch {
            try await release(disk, of: id, after: error)
            throw error
        }
        try await release(disk, of: id)
        return result
    }

    private func release(_ disk: LinuxDisk, of id: String, after error: (any Error)? = nil) async throws {
        guard attachments[id]?.disk === disk else { return }
        attachments[id]!.users -= 1
        guard attachments[id]!.users == 0, attachments[id]!.mountPath == nil else { return }
        attachments[id] = nil
        transitions.insert(id)
        defer { transitions.remove(id) }
        try await Self.detach(disk, after: error)
    }

    private static func detach(_ disk: LinuxDisk, after failure: (any Error)?) async throws {
        do {
            try await disk.detach()
        } catch {
            guard let failure else { throw error }
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: failure.diagnosticMessage,
                NSDebugDescriptionErrorKey: "LinuxDisk.detach also failed:",
                NSUnderlyingErrorKey: error,
            ])
        }
    }

    func runtimeDidStop() {
        runtime = nil
        attachments.removeAll()
    }

    var hasEnteredContainers: Bool {
        attachments.values.contains { $0.users > 0 } || !transitions.isEmpty
    }

    func emptyTrash(after teardown: Task<Void, Never>? = nil) {
        let previous = pendingTrashRemoval
        pendingTrashRemoval = Task.detached(priority: .utility) {
            await teardown?.value
            await previous?.value
            do {
                for directory in Self.containersDirectoryURLs + [FileManager.default.temporaryDirectory] {
                    for item in try Self.items(in: directory, withPrefix: Self.trashPrefix) {
                        try FileManager.default.removeItem(at: item)
                    }
                }
            } catch {
                Self.logger.error("emptyTrash: \(error.diagnosticMessage, privacy: .public)")
            }
        }
    }

    private func attach(_ id: String, readOnly: Bool) async throws -> LinuxDisk {
        guard let runtime else {
            throw ContainerError.noMachine
        }
        let disk = try await runtime.attachDisk(root: Self.rootURL(for: id, platform: .linux), readOnly: readOnly)
        guard self.runtime === runtime else {
            throw ContainerError.noMachine
        }
        attachments[id] = Attachment(disk: disk)
        return disk
    }

    private func transition(_ container: Container, _ body: () async throws -> Void) async throws {
        guard container.id != activeContainerID else {
            throw ContainerError.active(container.metadata.name)
        }
        guard !transitions.contains(container.id), exportProgress[container.id] == nil, conversionProgress[container.id] == nil else {
            throw ContainerError.busy(container.metadata.name)
        }
        transitions.insert(container.id)
        defer { transitions.remove(container.id) }
        try await body()
    }

    nonisolated static let archiveMetadataPath = "/etc/swipterm-container.json"
    nonisolated static let macOSArchiveMetadataPath = "private/etc/swipterm-container.json"
    private nonisolated static let activeContainerKey = "activeContainer"
    private nonisolated static let dismissedMigrationPromptKey = "dismissedFileSystemMigrationPrompt"
    private nonisolated static let legacyGuestMetadataKey = "legacyGuestMetadata"
    private nonisolated static let installPrefix = ".installing."
    private nonisolated static let convertPrefix = ".converting."
    private nonisolated static let trashPrefix = ".trash."

    private nonisolated static var containersDirectoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Containers", isDirectory: true)
    }

    private nonisolated static var macOSContainersDirectoryURL: URL? {
        switch ContainerPlatform.macOSSupport?.storage {
        case .unrestricted: containersDirectoryURL
        case let .shared(shared): MacOSStorage.containersDirectoryURL(in: shared)
        case .unavailable, nil: nil
        }
    }

    private nonisolated static var containersDirectoryURLs: [URL] {
        Array(Set([containersDirectoryURL, macOSContainersDirectoryURL ?? containersDirectoryURL]))
    }

    private nonisolated static var exportDirectoryURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("SwiptermExports", isDirectory: true)
    }

    nonisolated static func rootURL(for id: String, platform: ContainerPlatform) -> URL {
        let directory = platform == .macOS ? macOSContainersDirectoryURL : nil
        return (directory ?? containersDirectoryURL).appendingPathComponent(id, isDirectory: platform == .linux)
    }

    nonisolated static func installDirectoryURL(for id: String) -> URL {
        containersDirectoryURL.appendingPathComponent(installPrefix + id, isDirectory: true)
    }

    nonisolated static func dataSize(of container: Container) throws -> Int64 {
        let root = rootURL(for: container.id, platform: container.metadata.platform)
        switch container.metadata.platform {
        case .linux:
            var failure: (any Error)?
            guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.totalFileAllocatedSizeKey], errorHandler: { _, error in
                failure = error
                return false
            }) else {
                var info: [String: Any] = [
                    NSFilePathErrorKey: root.path,
                    NSDebugDescriptionErrorKey: "FileManager.enumerator returned nil while calculating container size",
                ]
                info[NSUnderlyingErrorKey] = failure
                throw CocoaError(.fileReadUnknown, userInfo: info)
            }
            var size: Int64 = 0
            for case let url as URL in enumerator {
                try size += Int64(url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize ?? 0)
            }
            if let failure { throw failure }
            return size
        case .macOS:
            return try ContainerPlatform.requireMacOS().volumeSize(at: root)
        }
    }

    @discardableResult
    nonisolated static func moveToTrash(_ url: URL) throws -> URL? {
        let fm = FileManager.default
        let trashURL = url.deletingLastPathComponent()
            .appendingPathComponent(trashPrefix + UUID().uuidString, isDirectory: false)
        do {
            try fm.moveItem(at: url, to: trashURL)
            return trashURL
        } catch CocoaError.fileNoSuchFile {
            return nil
        }
    }

    nonisolated static func osRelease(read: (String) throws -> Data?) throws -> OSRelease? {
        for path in ["/etc/os-release", "/usr/lib/os-release"] {
            if let data = try read(path) {
                return OSRelease(String(decoding: data, as: UTF8.self))
            }
        }
        return nil
    }

    nonisolated static func hasSystemInit(read: (String) throws -> Data?) throws -> Bool {
        guard let initBinary = try read("/sbin/init") else { return false }
        for path in ["/bin/busybox", "/usr/bin/busybox"] {
            if try read(path) == initBinary {
                return try read("/sbin/openrc") != nil || read("/usr/bin/openrc") != nil
            }
        }
        return true
    }

    private nonisolated static func migrateLegacyRoot() throws {
        let fm = FileManager.default
        for item in try items(in: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0], withPrefix: ".Root.") {
            try fm.removeItem(at: item)
        }
        let legacyRootURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Root", isDirectory: true)
        do {
            try fm.moveItem(at: legacyRootURL, to: rootURL(for: UUID().uuidString, platform: .linux))
        } catch CocoaError.fileNoSuchFile {}
    }

    private nonisolated static func legacyRecords() throws -> (containers: [Container], jobs: [ContainerCreation.Job], files: [URL]) {
        func read<Value>(_ url: URL, decode: (Data) throws -> Value) throws -> Value? {
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch CocoaError.fileReadNoSuchFile {
                return nil
            }
            do {
                return try decode(data)
            } catch {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: error])
            }
        }

        func readJob(_ data: Data) throws -> ContainerCreation.Job {
            guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CocoaError(.coderReadCorrupt, userInfo: [NSDebugDescriptionErrorKey: "Expected a JSON object"])
            }
            if let source = object["source"].flatMap(AppDatabase.legacyCatalogSource) {
                object["source"] = source
            }
            return try JSONDecoder().decode(ContainerCreation.Job.self, from: JSONSerialization.data(withJSONObject: object))
        }

        func readMetadata(_ data: Data) throws -> ContainerMetadata {
            try JSONDecoder().decode(ContainerMetadata.self, from: data)
        }

        var containers: [Container] = []
        var jobs: [ContainerCreation.Job] = []
        var files: [URL] = []
        for url in try items(in: containersDirectoryURL, withPrefix: "")
            where !url.lastPathComponent.hasPrefix(trashPrefix) && !url.lastPathComponent.hasPrefix(convertPrefix)
        {
            guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { continue }
            if url.lastPathComponent.hasPrefix(installPrefix) {
                let jobURL = url.appendingPathComponent("job.json")
                let metadataURL = url.appendingPathComponent("metadata.json")
                guard let job = try read(jobURL, decode: readJob) else { continue }
                let metadata = try read(metadataURL, decode: readMetadata)
                jobs.append(ContainerCreation.Job(id: job.id, source: job.source, metadata: metadata ?? job.metadata))
                files.append(jobURL)
                if metadata != nil { files.append(metadataURL) }
            } else {
                let metadataURL = url.appendingPathComponent("swipterm-machine.json")
                guard let metadata = try read(metadataURL, decode: readMetadata) else { continue }
                containers.append(Container(id: url.lastPathComponent, metadata: metadata))
                files.append(metadataURL)
            }
        }
        return (containers, jobs, files)
    }

    private nonisolated static func reconcile(containers: [Container], jobs: [String]) throws {
        let ids = Set(containers.map(\.id) + jobs)
        for url in try containersDirectoryURLs.flatMap({ try items(in: $0, withPrefix: "") }) where !url.lastPathComponent.hasPrefix(trashPrefix) {
            let name = url.lastPathComponent
            if name.hasPrefix(installPrefix) {
                if !jobs.contains(String(name.dropFirst(installPrefix.count))) {
                    try moveToTrash(url)
                }
            } else if name.hasPrefix(convertPrefix) {
                try moveToTrash(url)
            } else if !ids.contains(name), UUID(uuidString: name) != nil {
                logger.error("Missing container record for \(name, privacy: .public) at \(url.path, privacy: .public)")
            }
        }
    }

    private nonisolated static func convertedMacOSContainerIDs(in containers: [Container]) -> Set<String> {
        var ids: Set<String> = []
        for container in containers where container.metadata.macOSFileSystem == .fakefs {
            let root = rootURL(for: container.id, platform: .macOS)
            if (try? root.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                ids.insert(container.id)
            }
        }
        return ids
    }

    nonisolated static func isInstalled(at root: URL, platform: ContainerPlatform) -> Bool {
        switch platform {
        case .linux:
            LinuxRootImage.isInstalled(at: root)
        case .macOS:
            FileManager.default.fileExists(atPath: root.path)
        }
    }

    private nonisolated static func items(in directory: URL, withPrefix prefix: String) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
    }
}
