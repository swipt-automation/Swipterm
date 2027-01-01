import Foundation
import GRDB
import Perception
import SwiptermKit

nonisolated struct HostMount: Equatable, Hashable, Identifiable, Sendable {
    struct Folder: Equatable {
        let path: String
        let displayName: String
        let bookmark: Data?

        init(_ mount: HostMount) {
            path = mount.hostPath
            displayName = mount.displayHost
            bookmark = mount.bookmark
        }

        init(_ url: URL) throws {
            path = JailbreakRoot.currentPath(url.path)
            (displayName, bookmark) = try url.withSecurityScopedAccess {
                let bookmark = try url.bookmarkData(options: .minimalBookmark)
                let name = try url.resourceValues(forKeys: [.localizedNameKey]).localizedName ?? ""
                return (name.isEmpty ? url.lastPathComponent : name, bookmark)
            }
        }
    }

    var id: String {
        guestPath
    }

    var hostPath: String
    var guestPath: String
    var isReadOnly: Bool
    var displayName: String?
    var bookmark: Data?

    static var homeDirectory: String {
        #if os(iOS)
            "/var/mobile"
        #else
            NSHomeDirectory()
        #endif
    }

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
            expanded = homeDirectory
        } else if trimmed.hasPrefix("~/") {
            expanded = homeDirectory + "/" + trimmed.dropFirst(2)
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

nonisolated enum HostMountError: OperationFailure {
    case invalidHostPath(String)
    case invalidGuestPath(String)
    case alreadyMounted(String)
    case notMounted(String)
    case ambiguousHostPath(String, [String])
    case notADirectory(String)
    case inaccessibleToMacOS
    case startupFailures([String: String])
    case recoveryFailed(cause: any Error, action: String, path: String, recovery: any Error)

    var errorCode: String {
        switch self {
        case .invalidHostPath: "invalid_host_path"
        case .invalidGuestPath: "invalid_guest_path"
        case .alreadyMounted: OperationError.Code.alreadyExists.rawValue
        case .notMounted: OperationError.Code.notMounted.rawValue
        case .ambiguousHostPath: OperationError.Code.ambiguous.rawValue
        case .notADirectory: OperationError.Code.invalidArgument.rawValue
        case .inaccessibleToMacOS: OperationError.Code.permissionDenied.rawValue
        case .startupFailures: "mount_startup_failed"
        case .recoveryFailed: "mount_recovery_failed"
        }
    }

    var underlyingError: (any Error)? {
        switch self {
        case let .recoveryFailed(cause, _, _, _): cause
        default: nil
        }
    }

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
        case let .notADirectory(path):
            String(localized: "\(path) isn’t a directory.")
        case .inaccessibleToMacOS:
            String(localized: "macOS containers can’t access folders outside Swipterm unless the device is jailbroken.")
        case let .startupFailures(failures):
            failures.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
        case let .recoveryFailed(cause, action, path, recovery):
            "\(HostMountStore.describe(cause))\n\n\(action)\n\(path)\n\(HostMountStore.describe(recovery))"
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
            hostPath: JailbreakRoot.currentPath(hostPath),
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

    init(database: DatabaseQueue) throws {
        self.database = database
        savedMounts = try database.read {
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
        var info = Darwin.stat()
        let label = HostMount.allowsArbitraryPaths ? path : (displayName ?? path)
        guard stat(path, &info) == 0 else {
            let code = errno
            let detail = "stat: \(POSIXError.message(code))"
            var userInfo = [NSFilePathErrorKey: path, NSLocalizedDescriptionKey: detail]
            if code == ENOENT {
                userInfo[NSLocalizedDescriptionKey] = String(localized: "\(label) doesn’t exist on this device.")
                userInfo[NSDebugDescriptionErrorKey] = detail
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: userInfo)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else {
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
            resolved.hostPath = JailbreakRoot.currentPath(url.path)
            if isStale {
                resolved.bookmark = try url.bookmarkData(options: .minimalBookmark)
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
        if !bootFailures.isEmpty {
            AlertState.report(String(localized: "Couldn’t Mount Directory"), error: HostMountError.startupFailures(bootFailures))
        }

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
            do {
                try database.write { db in
                    for record in refreshedRecords {
                        try record.save(db)
                    }
                }
            } catch {
                AppDatabase.report(error)
                return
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
        try await Trace.span("HostMountStore.mount", layer: "store", inputs: [
            TraceAttribute("host", .string(item.hostPath)),
            TraceAttribute("guest", .string(item.guestPath)),
            TraceAttribute("read_only", .bool(item.isReadOnly)),
            TraceAttribute("persist", .bool(persist)),
        ]) {
            Trace.target("mount", id: item.guestPath, name: item.displayHost)
            if let existing = activeMounts.first(where: { $0.guestPath == item.guestPath }) {
                guard existing.hostPath == item.hostPath, existing.isReadOnly == item.isReadOnly, persist else {
                    throw HostMountError.alreadyMounted(item.guestPath)
                }
                Trace.decision("mount_mode", outcome: "persist_existing")
                try await save(item, replacing: item.guestPath)
                return
            }
            if persist, savedMounts.contains(where: { $0.guestPath == item.guestPath }) {
                throw HostMountError.alreadyMounted(item.guestPath)
            }
            try await replace(at: item.guestPath, with: item, persist: persist)
        }
    }

    func update(from originalGuestPath: String, to item: HostMount) async throws {
        try await Trace.span("HostMountStore.update", layer: "store", inputs: [
            TraceAttribute("from", .string(originalGuestPath)),
            TraceAttribute("guest", .string(item.guestPath)),
            TraceAttribute("read_only", .bool(item.isReadOnly)),
        ]) {
            Trace.target("mount", id: item.guestPath, name: item.displayHost)
            if item.guestPath != originalGuestPath {
                if savedMounts.contains(where: { $0.guestPath == item.guestPath }) {
                    throw HostMountError.alreadyMounted(item.guestPath)
                }
                if let existing = activeMounts.first(where: { $0.guestPath == item.guestPath }) {
                    guard existing.hostPath == item.hostPath, existing.isReadOnly == item.isReadOnly,
                          !activeMounts.contains(where: { $0.guestPath == originalGuestPath })
                    else {
                        throw HostMountError.alreadyMounted(item.guestPath)
                    }
                    try await save(existing, replacing: originalGuestPath)
                    return
                }
            }
            try await replace(at: originalGuestPath, with: item, persist: true)
        }
    }

    func retry(guestPath: String? = nil) async throws -> [Entry] {
        try await Trace.span("HostMountStore.retry", layer: "store", inputs: [
            TraceAttribute("guest", guestPath.map(TraceValue.string) ?? .null),
        ]) {
            guard runtime != nil else {
                throw ContainerError.noMachine
            }
            let targets: [HostMount]
            if let guestPath {
                guard let saved = savedMounts.first(where: { $0.guestPath == guestPath }) else {
                    throw HostMountError.notMounted(guestPath)
                }
                targets = [saved]
            } else {
                let activePaths = Set(activeMounts.map(\.guestPath))
                targets = savedMounts.filter { bootFailures[$0.guestPath] != nil || !activePaths.contains($0.guestPath) }
            }
            Trace.decision("retry_count", outcome: String(targets.count))
            for saved in targets {
                Trace.target("mount", id: saved.guestPath, name: saved.displayHost)
                try await replace(at: saved.guestPath, with: saved, persist: true)
            }
            if let guestPath {
                return entries.filter { $0.mount.guestPath == guestPath }
            }
            return entries
        }
    }

    func unmount(guestPath: String, removeSaved: Bool) async throws {
        try await Trace.span("HostMountStore.unmount", layer: "store", inputs: [
            TraceAttribute("guest", .string(guestPath)),
            TraceAttribute("remove_saved", .bool(removeSaved)),
        ]) {
            Trace.target("mount", id: guestPath)
            let isMounted = activeMounts.contains { $0.guestPath == guestPath }
            let isSaved = savedMounts.contains { $0.guestPath == guestPath }
            guard isMounted || (removeSaved && isSaved) else {
                throw HostMountError.notMounted(guestPath)
            }
            try await replace(at: guestPath, with: nil, persist: removeSaved)
        }
    }

    private func replace(at path: String, with item: HostMount?, persist: Bool) async throws {
        let prepared = try item.map(Self.prepareAccess(for:))
        let next = prepared?.resolved
        guard let runtime else {
            guard persist else { throw ContainerError.noMachine }
            try await save(next, replacing: path)
            return
        }

        let previous = activeMounts.first { $0.guestPath == path }
        let changesMount = previous?.guestPath != next?.guestPath || previous?.hostPath != next?.hostPath
            || previous?.isReadOnly != next?.isReadOnly
        if changesMount, let previous {
            try await runtime.unmount(at: previous.guestPath)
        }

        var mounted = false
        do {
            if changesMount, let next {
                try await runtime.mount(URL(fileURLWithPath: next.hostPath), at: next.guestPath, readOnly: next.isReadOnly)
                mounted = true
            }
            if persist {
                try await save(next, replacing: path)
            }
        } catch let cause {
            guard changesMount, self.runtime === runtime else { throw cause }
            if mounted, let next {
                do {
                    try await runtime.unmount(at: next.guestPath)
                } catch {
                    guard self.runtime === runtime else { throw cause }
                    setActive(next, lease: prepared?.lease, replacing: path)
                    throw HostMountError.recoveryFailed(
                        cause: cause, action: String(localized: "Couldn’t Unmount Directory"),
                        path: next.guestPath, recovery: error
                    )
                }
            }
            if let previous, self.runtime === runtime {
                do {
                    try await runtime.mount(URL(fileURLWithPath: previous.hostPath), at: path, readOnly: previous.isReadOnly)
                } catch {
                    guard self.runtime === runtime else { throw cause }
                    setActive(nil, lease: nil, replacing: path)
                    bootFailures[path] = Self.describe(error)
                    throw HostMountError.recoveryFailed(
                        cause: cause, action: String(localized: "Couldn’t Restore Previous Mount"),
                        path: path, recovery: error
                    )
                }
            }
            throw cause
        }
        if self.runtime === runtime {
            setActive(next, lease: prepared?.lease, replacing: path)
        }
    }

    private func setActive(_ item: HostMount?, lease: SecurityScopedLease?, replacing path: String) {
        activeMounts.removeAll { $0.guestPath == path }
        activeLeases.removeValue(forKey: path)?.release()
        bootFailures.removeValue(forKey: path)
        if let item {
            activeMounts.append(item)
            activeLeases[item.guestPath] = lease
            bootFailures.removeValue(forKey: item.guestPath)
        }
    }

    private func save(_ item: HostMount?, replacing path: String) async throws {
        let record = item.map {
            HostMountRecord(
                guestPath: $0.guestPath,
                hostPath: $0.hostPath,
                displayName: $0.displayName,
                bookmark: $0.bookmark,
                isReadOnly: $0.isReadOnly
            )
        }
        try await database.write { db in
            if record?.guestPath != path {
                _ = try HostMountRecord.filter(Column("guestPath") == path).deleteAll(db)
            }
            if let record {
                try record.save(db)
            }
        }
        savedMounts.removeAll { $0.guestPath == path || $0.guestPath == item?.guestPath }
        if let item {
            savedMounts.append(item)
            savedMounts.sort { $0.guestPath < $1.guestPath }
        }
    }

    func resolveUnmountTarget(_ reference: String, hostPath: String?, workingDirectory: String) throws -> String {
        let candidates = entries.map(\.mount)
        if let guestPath = HostMount.normalizedGuestPath(reference, relativeTo: workingDirectory),
           candidates.contains(where: { $0.guestPath == guestPath })
        {
            return guestPath
        }
        if let hostPath {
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
            return error.diagnosticMessage
        }
        let detail = "\(error.diagnosticMessage) (Linux errno \(error.rawValue))"
        switch error {
        case .EBUSY:
            return String(localized: "The directory is in use.") + "\n" + detail
        case .ENOTEMPTY:
            return String(localized: "The mount point directory isn’t empty.") + "\n" + detail
        case .ENODEV:
            return "VirtioFS: \(detail)"
        default:
            return detail
        }
    }
}
