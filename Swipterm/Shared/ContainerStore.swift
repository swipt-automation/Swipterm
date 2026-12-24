import Foundation
import GRDB
import Perception
import SwiptermKit

nonisolated enum ContainerOccupancy: Equatable, Sendable {
    case mounted(path: String, readOnly: Bool)
    case entered
    case exporting
}

nonisolated enum ContainerError: LocalizedError {
    case busy(String)
    case active(String)
    case readOnly(String)
    case notMounted(String)
    case noMachine
    case halted

    var errorDescription: String? {
        switch self {
        case let .busy(name):
            String(localized: "\(name) is in use.")
        case let .active(name):
            String(localized: "\(name) is the active container.")
        case let .readOnly(name):
            String(localized: "\(name) is mounted read-only; unmount it first.")
        case let .notMounted(name):
            String(localized: "\(name) isn’t mounted.")
        case .noMachine:
            String(localized: "No container is running.")
        case .halted:
            String(localized: "The container stopped unexpectedly.")
        }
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
    case macOS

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
            configuration = .macOS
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
        case .macOS:
            try container.encode(ContainerPlatform.macOS, forKey: .platform)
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
    }

    var container: Container {
        let configuration: ContainerConfiguration = switch platform {
        case .linux:
            .linux(LinuxContainerConfiguration(distributionID: distributionID, kernel: kernel))
        case .macOS:
            .macOS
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
    private struct Attachment {
        let disk: LinuxDisk
        var mountPath: String?
        var users = 0
    }

    private(set) var containers: [Container] = []
    private(set) var creations: [ContainerCreation] = []
    private(set) var activeContainerID: String? {
        didSet {
            if let activeContainerID {
                preferences.set(activeContainerID, for: Self.activeContainerKey)
            } else {
                preferences.remove(Self.activeContainerKey)
            }
        }
    }

    private(set) var exportProgress: [String: Double] = [:]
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

    func occupancy(of id: String) -> ContainerOccupancy? {
        if exportProgress[id] != nil {
            return .exporting
        }
        guard let attachment = attachments[id] else {
            return transitions.contains(id) ? .entered : nil
        }
        if let path = attachment.mountPath {
            return .mounted(path: path, readOnly: attachment.disk.isReadOnly)
        }
        return .entered
    }

    func load() async -> [ContainerCreation.Job] {
        let legacy = await Task.detached {
            for directory in Self.containersDirectoryURLs {
                try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            Self.moveToTrash(Self.exportDirectoryURL)
            Self.migrateLegacyRoot()
            return Self.legacyRecords()
        }.value
        var (stored, jobs) = try! await database.write { db in
            for container in legacy.containers {
                try ContainerRecord(container).insert(db, onConflict: .ignore)
            }
            for job in legacy.jobs {
                try job.insert(db, onConflict: .ignore)
            }
            let stored = try ContainerRecord.order(Column("installedAt")).fetchAll(db).map(\.container)
            _ = try ContainerCreation.Job.filter(keys: stored.map(\.id)).deleteAll(db)
            return try (stored, ContainerCreation.Job.fetchAll(db))
        }
        let migrated = legacy.containers.map(\.id) + legacy.jobs.map(\.id)
        if !migrated.isEmpty {
            preferences.set(Array(Set(legacyGuestMetadata + migrated)), for: Self.legacyGuestMetadataKey)
        }
        let jobIDs = jobs.map(\.id)
        let missing = await Task.detached { [stored] in
            for url in legacy.files {
                try! FileManager.default.removeItem(at: url)
            }
            return Self.reconcile(containers: stored, jobs: jobIDs)
        }.value
        if !missing.isEmpty {
            _ = try! await database.write { try ContainerRecord.deleteAll($0, keys: missing) }
            stored.removeAll { missing.contains($0.id) }
        }
        emptyTrash()
        containers = stored.filter(\.metadata.setupCompleted)
        let storedID = preferences.value(String.self, for: Self.activeContainerKey)
        activeContainerID = containers.contains { $0.id == storedID } ? storedID : containers.first?.id
        return jobs + stored.filter { !$0.metadata.setupCompleted }.map { ContainerCreation.Job(id: $0.id, source: nil, metadata: $0.metadata) }
    }

    func activate(_ id: String?) {
        activeContainerID = id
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

    func update(_ container: Container) {
        try! database.write { try ContainerRecord(container).save($0) }
        containers = containers.map { $0.id == container.id ? container : $0 }
    }

    func save(_ job: ContainerCreation.Job) {
        try! database.write { try job.save($0) }
    }

    func job(_ id: String) -> ContainerCreation.Job? {
        try! database.read { try ContainerCreation.Job.fetchOne($0, key: id) }
    }

    func install(_ job: ContainerCreation.Job) {
        try! database.write { db in
            try ContainerRecord(Container(id: job.id, metadata: job.metadata!)).save(db)
            _ = try ContainerCreation.Job.deleteOne(db, key: job.id)
        }
    }

    func discard(_ id: String) {
        try! database.write { db in
            _ = try ContainerCreation.Job.deleteOne(db, key: id)
            _ = try ContainerRecord.deleteOne(db, key: id)
        }
        didRemoveLegacyGuestMetadata(id)
    }

    func hasLegacyGuestMetadata(_ id: String) -> Bool {
        legacyGuestMetadata.contains(id)
    }

    func didRemoveLegacyGuestMetadata(_ id: String) {
        let remaining = legacyGuestMetadata.filter { $0 != id }
        if remaining.isEmpty {
            preferences.remove(Self.legacyGuestMetadataKey)
        } else {
            preferences.set(remaining, for: Self.legacyGuestMetadataKey)
        }
    }

    private var legacyGuestMetadata: [String] {
        preferences.value([String].self, for: Self.legacyGuestMetadataKey) ?? []
    }

    func createBlank(name: String, user: String, kernel: ContainerKernel = .swipterm) async throws -> Container {
        let metadata = ContainerMetadata(
            name: name,
            configuration: .linux(LinuxContainerConfiguration(kernel: kernel)),
            installedAt: Date(),
            defaultUser: user,
            setupCompleted: true,
            setup: nil
        )
        let container = Container(id: UUID().uuidString, metadata: metadata)
        let root = Self.rootURL(for: container.id, platform: .linux)
        try await Task.detached {
            try await LinuxRootImageBuilder(root: root).finish()
        }.value
        update(container)
        containers.append(container)
        return container
    }

    func delete(_ container: Container) throws {
        guard occupancy(of: container.id) == nil else {
            throw ContainerError.busy(container.metadata.name)
        }
        containers.removeAll { $0.id == container.id }
        discard(container.id)
        Self.moveToTrash(Self.rootURL(for: container.id, platform: container.metadata.platform))
        emptyTrash()
    }

    func export(_ container: Container, prepare: () async throws -> Void = {}) async throws -> URL {
        guard occupancy(of: container.id) == nil else {
            throw ContainerError.busy(container.metadata.name)
        }
        exportProgress[container.id] = 0
        defer {
            exportProgress[container.id] = nil
        }
        try await prepare()
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: Self.exportDirectoryURL, withIntermediateDirectories: true)
        let archiveURL = Self.exportDirectoryURL.appendingPathComponent("\(container.metadata.name).tar.gz")
        let id = container.id
        let metadata = try JSONEncoder().encode(container.metadata)
        let progress: @Sendable (Double) -> Void = { fraction in
            Task { @MainActor in
                if self.exportProgress[id] != nil {
                    self.exportProgress[id] = fraction
                }
            }
        }
        switch container.metadata.platform {
        case .linux:
            try await LinuxRootImage.export(from: Self.rootURL(for: id, platform: .linux), to: archiveURL, adding: [Self.archiveMetadataPath: metadata], progress: progress)
        case .macOS:
            try await ContainerPlatform.requireMacOS().exportVolume(at: Self.rootURL(for: id, platform: .macOS), to: archiveURL, metadata: metadata, progress: progress)
        }
        return archiveURL
    }

    func readiness(of container: Container, linux: LinuxContainerConfiguration) async throws -> ContainerReadiness {
        guard occupancy(of: container.id) == nil, container.id != activeContainerID else {
            throw ContainerError.busy(container.metadata.name)
        }
        let user = container.metadata.defaultUser
        let kernel = linux.effectiveKernel
        return try await Task.detached {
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
    }

    func mount(_ container: Container, at path: String, readOnly: Bool) async throws {
        try await transition(container) {
            if let attachment = attachments[container.id] {
                guard attachment.mountPath == nil else {
                    throw ContainerError.busy(container.metadata.name)
                }
                guard readOnly || !attachment.disk.isReadOnly else {
                    throw ContainerError.readOnly(container.metadata.name)
                }
                try await attachment.disk.mount(at: path)
            } else {
                let disk = try await attach(container.id, readOnly: readOnly)
                do {
                    try await disk.mount(at: path)
                } catch {
                    try? await disk.detach()
                    attachments[container.id] = nil
                    throw error
                }
            }
            attachments[container.id]?.mountPath = path
        }
    }

    func unmount(_ container: Container) async throws {
        try await transition(container) {
            guard let attachment = attachments[container.id], let path = attachment.mountPath else {
                throw ContainerError.notMounted(container.metadata.name)
            }
            if attachment.users == 0 {
                try await attachment.disk.detach()
                attachments[container.id] = nil
            } else {
                try await attachment.disk.unmount(at: path)
                attachments[container.id]?.mountPath = nil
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
        guard !transitions.contains(id), exportProgress[id] == nil else {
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
        do {
            let result = try await body(disk)
            await release(disk, of: id)
            return result
        } catch {
            await release(disk, of: id)
            throw error
        }
    }

    private func release(_ disk: LinuxDisk, of id: String) async {
        guard attachments[id]?.disk === disk else { return }
        attachments[id]!.users -= 1
        guard attachments[id]!.users == 0, attachments[id]!.mountPath == nil else { return }
        attachments[id] = nil
        transitions.insert(id)
        try? await disk.detach()
        transitions.remove(id)
    }

    func runtimeDidStop() {
        runtime = nil
        attachments.removeAll()
    }

    func emptyTrash(after teardown: Task<Void, Never>? = nil) {
        let previous = pendingTrashRemoval
        pendingTrashRemoval = Task.detached(priority: .utility) {
            await teardown?.value
            await previous?.value
            for directory in Self.containersDirectoryURLs + [FileManager.default.temporaryDirectory] {
                for item in Self.items(in: directory, withPrefix: Self.trashPrefix) {
                    try! FileManager.default.removeItem(at: item)
                }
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
        guard !transitions.contains(container.id), exportProgress[container.id] == nil else {
            throw ContainerError.busy(container.metadata.name)
        }
        transitions.insert(container.id)
        defer { transitions.remove(container.id) }
        try await body()
    }

    nonisolated static let archiveMetadataPath = "/etc/swipterm-container.json"
    nonisolated static let macOSArchiveMetadataPath = "private/etc/swipterm-container.json"
    private nonisolated static let activeContainerKey = "activeContainer"
    private nonisolated static let legacyGuestMetadataKey = "legacyGuestMetadata"
    private nonisolated static let installPrefix = ".installing."
    private nonisolated static let trashPrefix = ".trash."

    private nonisolated static var containersDirectoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Containers", isDirectory: true)
    }

    private nonisolated static var macOSContainersDirectoryURL: URL? {
        switch ContainerPlatform.macOSSupport?.storage {
        case .unrestricted: containersDirectoryURL
        case let .shared(shared): shared.appendingPathComponent("Library/Application Support/Containers", isDirectory: true)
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
        return (directory ?? containersDirectoryURL).appendingPathComponent(id, isDirectory: true)
    }

    nonisolated static func installDirectoryURL(for id: String) -> URL {
        containersDirectoryURL.appendingPathComponent(installPrefix + id, isDirectory: true)
    }

    nonisolated static func dataSize(of container: Container) throws -> Int64 {
        let root = rootURL(for: container.id, platform: container.metadata.platform)
        switch container.metadata.platform {
        case .linux:
            let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])!
            var size: Int64 = 0
            for case let url as URL in enumerator {
                size += Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
            }
            return size
        case .macOS:
            return try ContainerPlatform.requireMacOS().volumeSize(at: root)
        }
    }

    nonisolated static func moveToTrash(_ url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        let trashURL = url.deletingLastPathComponent()
            .appendingPathComponent(trashPrefix + UUID().uuidString, isDirectory: true)
        try! fm.moveItem(at: url, to: trashURL)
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

    private nonisolated static func migrateLegacyRoot() {
        let fm = FileManager.default
        for item in items(in: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0], withPrefix: ".Root.") {
            try! fm.removeItem(at: item)
        }
        let legacyRootURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Root", isDirectory: true)
        guard fm.fileExists(atPath: legacyRootURL.path) else { return }
        try! fm.moveItem(at: legacyRootURL, to: rootURL(for: UUID().uuidString, platform: .linux))
    }

    private nonisolated static func legacyRecords() -> (containers: [Container], jobs: [ContainerCreation.Job], files: [URL]) {
        var containers: [Container] = []
        var jobs: [ContainerCreation.Job] = []
        var files: [URL] = []
        for url in items(in: containersDirectoryURL, withPrefix: "") where !url.lastPathComponent.hasPrefix(trashPrefix) {
            if url.lastPathComponent.hasPrefix(installPrefix) {
                let jobURL = url.appendingPathComponent("job.json")
                let metadataURL = url.appendingPathComponent("metadata.json")
                guard FileManager.default.fileExists(atPath: jobURL.path) else { continue }
                var object = try! JSONSerialization.jsonObject(with: Data(contentsOf: jobURL)) as! [String: Any]
                if let source = object["source"].flatMap(AppDatabase.legacyCatalogSource) {
                    object["source"] = source
                }
                let job = try! JSONDecoder().decode(ContainerCreation.Job.self, from: JSONSerialization.data(withJSONObject: object))
                let metadata = (try? Data(contentsOf: metadataURL)).flatMap { try? JSONDecoder().decode(ContainerMetadata.self, from: $0) }
                jobs.append(ContainerCreation.Job(id: job.id, source: job.source, metadata: metadata ?? job.metadata))
                files += [jobURL, metadataURL].filter { FileManager.default.fileExists(atPath: $0.path) }
            } else {
                let metadataURL = url.appendingPathComponent("swipterm-machine.json")
                guard let data = try? Data(contentsOf: metadataURL),
                      let metadata = try? JSONDecoder().decode(ContainerMetadata.self, from: data)
                else { continue }
                containers.append(Container(id: url.lastPathComponent, metadata: metadata))
                files.append(metadataURL)
            }
        }
        return (containers, jobs, files)
    }

    private nonisolated static func reconcile(containers: [Container], jobs: [String]) -> [String] {
        let ids = containers.map(\.id)
        for url in containersDirectoryURLs.flatMap({ items(in: $0, withPrefix: "") }) where !url.lastPathComponent.hasPrefix(trashPrefix) {
            let name = url.lastPathComponent
            let id = name.hasPrefix(installPrefix) ? String(name.dropFirst(installPrefix.count)) : name
            if !jobs.contains(id), name.hasPrefix(installPrefix) || !ids.contains(id) {
                moveToTrash(url)
            }
        }
        let missing = containers.filter { container in
            let platform = container.metadata.platform
            // An installation signed differently may not have access to them.
            if platform == .macOS, macOSContainersDirectoryURL == nil {
                return false
            }
            return !isInstalled(at: rootURL(for: container.id, platform: platform), platform: platform)
        }
        for container in missing {
            moveToTrash(rootURL(for: container.id, platform: container.metadata.platform))
        }
        return missing.map(\.id)
    }

    nonisolated static func isInstalled(at root: URL, platform: ContainerPlatform) -> Bool {
        switch platform {
        case .linux:
            LinuxRootImage.isInstalled(at: root)
        case .macOS:
            FileManager.default.fileExists(atPath: root.path)
        }
    }

    private nonisolated static func items(in directory: URL, withPrefix prefix: String) -> [URL] {
        try! FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
    }
}
