import Foundation
import GRDB
import Perception
import SwiptermKit

nonisolated struct HostMount: Equatable, Hashable, Identifiable, Sendable {
    var id: String {
        guestPath
    }

    var hostPath: String
    var guestPath: String
    var isReadOnly: Bool
    var displayName: String?
    var bookmark: Data?

    static var allowsArbitraryPaths: Bool {
        #if DEBUG || SIDELOAD
            UnsandboxedPlatform.isActive
        #else
            false
        #endif
    }

    var displayHost: String {
        if Self.allowsArbitraryPaths {
            return hostPath
        }
        if let displayName, !displayName.isEmpty {
            return displayName
        }
        let last = (hostPath as NSString).lastPathComponent
        return last.isEmpty ? hostPath : last
    }

    static func normalizedPOSIXPath(_ raw: String) -> String? {
        guard raw.hasPrefix("/") else { return nil }
        var parts: [Substring] = []
        for component in raw.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." {
                continue
            }
            if component == ".." {
                if !parts.isEmpty {
                    parts.removeLast()
                }
                continue
            }
            parts.append(component)
        }
        return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
    }

    static func normalizedHostPath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded: String
        if trimmed == "~" {
            expanded = "/var/mobile"
        } else if trimmed.hasPrefix("~/") {
            expanded = "/var/mobile/" + trimmed.dropFirst(2)
        } else {
            expanded = trimmed
        }
        return normalizedPOSIXPath(expanded)
    }

    static func normalizedGuestPath(_ raw: String, relativeTo workingDirectory: String = "/") -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let combined = trimmed.hasPrefix("/") ? trimmed : workingDirectory + "/" + trimmed
        guard let normalized = normalizedPOSIXPath(combined),
              normalized != "/",
              normalized != HostPasteStaging.guestDirectory
        else {
            return nil
        }
        return normalized
    }

    static func defaultGuestPath(forHostPath hostPath: String, displayName: String? = nil) -> String {
        guard let normalized = normalizedHostPath(hostPath), normalized != "/" else {
            return "/mnt/host"
        }
        let last = (normalized as NSString).lastPathComponent
        if last == "File Provider Storage" {
            return "/mnt/files"
        }
        if last == "com~apple~CloudDocs" {
            return "/mnt/icloud"
        }
        let candidate: String
        if last == "Documents",
           normalized.contains("/Containers/Data/Application/"),
           let displayName,
           !displayName.isEmpty
        {
            candidate = displayName
        } else {
            candidate = last
        }
        let sanitized = candidate
            .split(whereSeparator: { $0.isWhitespace || $0 == "/" })
            .joined(separator: "-")
        if sanitized.isEmpty || sanitized == "." || sanitized == ".." {
            return "/mnt/host"
        }
        return "/mnt/" + sanitized
    }
}

nonisolated enum HostMountError: LocalizedError {
    case invalidHostPath(String)
    case invalidGuestPath(String)
    case alreadyMounted(String)
    case notMounted(String)
    case ambiguousHostPath(String, [String])
    case hostDirectoryMissing(String)
    case notADirectory(String)
    case inaccessibleToMacOS

    var errorDescription: String? {
        switch self {
        case let .invalidHostPath(path):
            String(localized: "Invalid host path: \(path).")
        case let .invalidGuestPath(path):
            String(localized: "Invalid mount point: \(path).")
        case let .alreadyMounted(path):
            String(localized: "\(path) is already mounted.")
        case let .notMounted(path):
            String(localized: "No mount found for \(path).")
        case let .ambiguousHostPath(path, targets):
            String(localized: "\(path) is mounted at multiple paths: \(targets.joined(separator: ", ")).")
        case let .hostDirectoryMissing(path):
            String(localized: "\(path) doesn’t exist on this device.")
        case let .notADirectory(path):
            String(localized: "\(path) isn’t a directory.")
        case .inaccessibleToMacOS:
            String(localized: "macOS containers can’t access folders outside Swipterm unless the device is jailbroken.")
        }
    }
}

private nonisolated struct HostMountRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "host_mounts"

    var guestPath: String
    var hostPath: String
    var displayName: String?
    var bookmark: Data?
    var isReadOnly: Bool

    var mount: HostMount {
        HostMount(
            hostPath: hostPath,
            guestPath: guestPath,
            isReadOnly: isReadOnly,
            displayName: displayName,
            bookmark: bookmark
        )
    }
}

final nonisolated class SecurityScopedLease: @unchecked Sendable {
    private let lock = NSLock()
    private var url: URL?

    init(_ url: URL) {
        if url.startAccessingSecurityScopedResource() {
            self.url = url
        }
    }

    func release() {
        lock.withLock {
            url?.stopAccessingSecurityScopedResource()
            url = nil
        }
    }

    deinit {
        release()
    }
}

@Perceptible
final class HostMountStore {
    struct Entry: Equatable, Hashable, Identifiable {
        var id: String {
            mount.guestPath
        }

        let mount: HostMount
        let isSaved: Bool
        let isMounted: Bool
        let failure: String?
    }

    private(set) var savedMounts: [HostMount]
    private(set) var activeMounts: [HostMount] = []
    private(set) var bootFailures: [String: String] = [:]

    @PerceptionIgnored private var runtime: (any ContainerRuntime)?
    @PerceptionIgnored private var activeLeases: [String: SecurityScopedLease] = [:]
    @PerceptionIgnored private let database: DatabaseQueue

    init(database: DatabaseQueue) {
        self.database = database
        savedMounts = try! database.read {
            try HostMountRecord.order(Column("guestPath")).fetchAll($0).map(\.mount)
        }
    }

    var entries: [Entry] {
        let isRunning = runtime != nil
        let activeByGuest = Dictionary(uniqueKeysWithValues: activeMounts.map { ($0.guestPath, $0) })
        var result: [Entry] = savedMounts.map { item in
            let live = isRunning ? activeByGuest[item.guestPath] : nil
            return Entry(
                mount: live ?? item,
                isSaved: true,
                isMounted: live != nil,
                failure: isRunning ? bootFailures[item.guestPath] : nil
            )
        }
        if isRunning {
            let savedPaths = Set(savedMounts.map(\.guestPath))
            for active in activeMounts where !savedPaths.contains(active.guestPath) {
                result.append(Entry(mount: active, isSaved: false, isMounted: true, failure: nil))
            }
        }
        return result
    }

    final nonisolated class BootState: @unchecked Sendable {
        fileprivate(set) var mounted: [HostMount] = []
        fileprivate(set) var failures: [String: String] = [:]
        fileprivate(set) var refreshed: [HostMount] = []
        private var leases: [String: SecurityScopedLease] = [:]

        func mount(_ items: [HostMount], on runtime: any ContainerRuntime) async {
            for item in items {
                do {
                    let (resolved, lease, didRefresh) = try HostMountStore.prepareAccess(for: item)
                    do {
                        try await runtime.mount(
                            URL(fileURLWithPath: resolved.hostPath),
                            at: resolved.guestPath,
                            readOnly: resolved.isReadOnly
                        )
                    } catch {
                        lease?.release()
                        throw error
                    }
                    if let lease {
                        leases[resolved.guestPath] = lease
                    }
                    if didRefresh {
                        refreshed.append(resolved)
                    }
                    mounted.append(resolved)
                } catch {
                    failures[item.guestPath] = HostMountStore.describe(error)
                }
            }
        }

        fileprivate func takeLeases() -> [String: SecurityScopedLease] {
            let taken = leases
            leases = [:]
            return taken
        }

        deinit {
            for lease in leases.values {
                lease.release()
            }
        }
    }

    private nonisolated static func validateHostDirectory(_ path: String, displayName: String?) throws {
        var isDirectory: ObjCBool = false
        let label = HostMount.allowsArbitraryPaths ? path : (displayName ?? path)
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            throw HostMountError.hostDirectoryMissing(label)
        }
        guard isDirectory.boolValue else {
            throw HostMountError.notADirectory(label)
        }
    }

    private nonisolated static func prepareAccess(
        for item: HostMount
    ) throws -> (resolved: HostMount, lease: SecurityScopedLease?, didRefreshBookmark: Bool) {
        var resolved = item
        var lease: SecurityScopedLease?
        var didRefresh = false
        if let bookmark = item.bookmark {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            let acquired = SecurityScopedLease(url)
            resolved.hostPath = url.path
            if isStale, let updated = try? url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                resolved.bookmark = updated
                didRefresh = true
            }
            lease = acquired
        }
        do {
            try validateHostDirectory(resolved.hostPath, displayName: resolved.displayName)
            return (resolved, lease, didRefresh)
        } catch {
            lease?.release()
            throw error
        }
    }

    func attach(_ runtime: any ContainerRuntime, state: BootState) {
        releaseAllLeases()
        self.runtime = runtime
        activeMounts = state.mounted
        activeLeases = state.takeLeases()
        bootFailures = state.failures

        if !state.refreshed.isEmpty {
            let refreshedRecords = state.refreshed.map { item in
                HostMountRecord(
                    guestPath: item.guestPath,
                    hostPath: item.hostPath,
                    displayName: item.displayName,
                    bookmark: item.bookmark,
                    isReadOnly: item.isReadOnly
                )
            }
            try! database.write { db in
                for record in refreshedRecords {
                    try record.save(db)
                }
            }
            for item in state.refreshed {
                if let index = savedMounts.firstIndex(where: { $0.guestPath == item.guestPath }) {
                    savedMounts[index] = item
                }
            }
        }
    }

    func runtimeDidStop() {
        runtime = nil
        activeMounts = []
        bootFailures = [:]
        releaseAllLeases()
    }

    private func releaseAllLeases() {
        let leases = activeLeases.values
        activeLeases = [:]
        for lease in leases {
            lease.release()
        }
    }

    func mount(_ item: HostMount, persist: Bool) async throws {
        if runtime != nil, let existing = activeMounts.first(where: { $0.guestPath == item.guestPath }) {
            guard existing.hostPath == item.hostPath,
                  existing.isReadOnly == item.isReadOnly,
                  persist
            else {
                throw HostMountError.alreadyMounted(item.guestPath)
            }
            try await save(item)
            return
        }
        if persist, savedMounts.contains(where: { $0.guestPath == item.guestPath }) {
            throw HostMountError.alreadyMounted(item.guestPath)
        }

        let (resolved, lease, _) = try Self.prepareAccess(for: item)
        if let runtime {
            do {
                try await runtime.mount(
                    URL(fileURLWithPath: resolved.hostPath),
                    at: resolved.guestPath,
                    readOnly: resolved.isReadOnly
                )
            } catch {
                lease?.release()
                throw error
            }
            if self.runtime === runtime {
                activeLeases.removeValue(forKey: resolved.guestPath)?.release()
                if let lease {
                    activeLeases[resolved.guestPath] = lease
                }
                activeMounts.removeAll { $0.guestPath == resolved.guestPath }
                activeMounts.append(resolved)
                bootFailures.removeValue(forKey: resolved.guestPath)
            } else {
                lease?.release()
            }
        } else {
            lease?.release()
            if !persist {
                throw ContainerError.noMachine
            }
        }

        if persist {
            try await save(resolved)
        }
    }

    @discardableResult
    func update(from originalGuestPath: String, to item: HostMount) async throws -> HostMount {
        if item.guestPath != originalGuestPath {
            if runtime != nil, activeMounts.contains(where: { $0.guestPath == item.guestPath }) {
                throw HostMountError.alreadyMounted(item.guestPath)
            }
            if savedMounts.contains(where: { $0.guestPath == item.guestPath }) {
                throw HostMountError.alreadyMounted(item.guestPath)
            }
        }

        let (resolved, lease, _) = try Self.prepareAccess(for: item)
        if let runtime {
            let existingActive = activeMounts.first { $0.guestPath == originalGuestPath }
            if let existingActive,
               existingActive.guestPath == resolved.guestPath,
               existingActive.hostPath == resolved.hostPath,
               existingActive.isReadOnly == resolved.isReadOnly
            {
                if let lease {
                    activeLeases.removeValue(forKey: resolved.guestPath)?.release()
                    activeLeases[resolved.guestPath] = lease
                }
                if let index = activeMounts.firstIndex(where: { $0.guestPath == resolved.guestPath }) {
                    activeMounts[index] = resolved
                }
                bootFailures.removeValue(forKey: resolved.guestPath)
            } else {
                if existingActive != nil {
                    do {
                        try await runtime.unmount(at: originalGuestPath)
                    } catch {
                        lease?.release()
                        throw error
                    }
                    if self.runtime === runtime {
                        activeMounts.removeAll { $0.guestPath == originalGuestPath }
                        activeLeases.removeValue(forKey: originalGuestPath)?.release()
                    }
                }
                do {
                    try await runtime.mount(
                        URL(fileURLWithPath: resolved.hostPath),
                        at: resolved.guestPath,
                        readOnly: resolved.isReadOnly
                    )
                } catch {
                    lease?.release()
                    if let existingActive, self.runtime === runtime {
                        if let (restored, restoredLease, _) = try? Self.prepareAccess(for: existingActive),
                           (try? await runtime.mount(
                               URL(fileURLWithPath: restored.hostPath),
                               at: restored.guestPath,
                               readOnly: restored.isReadOnly
                           )) != nil
                        {
                            if let restoredLease {
                                activeLeases[restored.guestPath] = restoredLease
                            }
                            activeMounts.append(restored)
                        }
                    }
                    throw error
                }
                if self.runtime === runtime {
                    activeLeases.removeValue(forKey: resolved.guestPath)?.release()
                    if let lease {
                        activeLeases[resolved.guestPath] = lease
                    }
                    activeMounts.removeAll { $0.guestPath == resolved.guestPath }
                    activeMounts.append(resolved)
                    bootFailures.removeValue(forKey: originalGuestPath)
                    bootFailures.removeValue(forKey: resolved.guestPath)
                } else {
                    lease?.release()
                }
            }
        } else {
            lease?.release()
        }

        let record = HostMountRecord(
            guestPath: resolved.guestPath,
            hostPath: resolved.hostPath,
            displayName: resolved.displayName,
            bookmark: resolved.bookmark,
            isReadOnly: resolved.isReadOnly
        )
        let deletingOld = originalGuestPath != resolved.guestPath
        try! await database.write { db in
            if deletingOld {
                _ = try HostMountRecord.filter(Column("guestPath") == originalGuestPath).deleteAll(db)
            }
            try record.save(db)
        }
        savedMounts.removeAll { $0.guestPath == originalGuestPath || $0.guestPath == resolved.guestPath }
        savedMounts.append(resolved)
        savedMounts.sort { $0.guestPath < $1.guestPath }
        return resolved
    }

    private func save(_ item: HostMount) async throws {
        let record = HostMountRecord(
            guestPath: item.guestPath,
            hostPath: item.hostPath,
            displayName: item.displayName,
            bookmark: item.bookmark,
            isReadOnly: item.isReadOnly
        )
        try! await database.write { try record.save($0) }
        savedMounts.removeAll { $0.guestPath == item.guestPath }
        savedMounts.append(item)
        savedMounts.sort { $0.guestPath < $1.guestPath }
    }

    func unmount(guestPath: String, removeSaved: Bool) async throws {
        let isMountedLive = runtime != nil && activeMounts.contains { $0.guestPath == guestPath }
        let isSaved = savedMounts.contains { $0.guestPath == guestPath }
        guard isMountedLive || (removeSaved && isSaved) else {
            throw HostMountError.notMounted(guestPath)
        }

        if isMountedLive, let runtime {
            try await runtime.unmount(at: guestPath)
            if self.runtime === runtime {
                activeMounts.removeAll { $0.guestPath == guestPath }
                activeLeases.removeValue(forKey: guestPath)?.release()
            }
        }

        if removeSaved {
            _ = try! await database.write {
                try HostMountRecord.filter(Column("guestPath") == guestPath).deleteAll($0)
            }
            savedMounts.removeAll { $0.guestPath == guestPath }
            bootFailures.removeValue(forKey: guestPath)
        }
    }

    func resolveUnmountTarget(_ reference: String, workingDirectory: String) throws -> String {
        let candidates = entries.map(\.mount)
        if let guestPath = HostMount.normalizedGuestPath(reference, relativeTo: workingDirectory),
           candidates.contains(where: { $0.guestPath == guestPath })
        {
            return guestPath
        }
        if let hostPath = HostMount.normalizedHostPath(reference) {
            let matches = candidates.filter { $0.hostPath == hostPath }.map(\.guestPath)
            if matches.count == 1 {
                return matches[0]
            }
            if matches.count > 1 {
                throw HostMountError.ambiguousHostPath(hostPath, matches)
            }
        }
        let nameMatches = candidates.filter { $0.displayName == reference }.map(\.guestPath)
        if nameMatches.count == 1 {
            return nameMatches[0]
        }
        if nameMatches.count > 1 {
            throw HostMountError.ambiguousHostPath(reference, nameMatches)
        }
        throw HostMountError.notMounted(reference)
    }

    nonisolated static func describe(_ error: any Error) -> String {
        guard let error = error as? LinuxError else {
            return error.localizedDescription
        }
        switch error {
        case .EBUSY:
            return String(localized: "The directory is in use.")
        case .ENOTEMPTY:
            return String(localized: "The mount point directory isn’t empty.")
        case .ENOSPC:
            return String(localized: "Too many directories are mounted.")
        case .ENODEV:
            return String(localized: "This kernel doesn’t support VirtioFS.")
        default:
            return error.localizedDescription
        }
    }
}
