import Foundation
import GRDB
import os

nonisolated enum AppDatabase {
    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "storage")
    static let queue = open()
    static let preferences = PreferenceStore(database: queue)

    private static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Swipterm.sqlite")

    private static func open() -> DatabaseQueue {
        do {
            do {
                return try load()
            } catch let error as DatabaseError where error.resultCode == .SQLITE_CORRUPT || error.resultCode == .SQLITE_NOTADB {
                logger.error("reset \(url.lastPathComponent, privacy: .public): \(error, privacy: .public)")
                try remove()
                return try load()
            }
        } catch {
            fatalError("cannot open \(url.lastPathComponent): \(error)")
        }
    }

    private static func load() throws -> DatabaseQueue {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let database = try DatabaseQueue(path: url.path)
        try migrator.migrate(database)
        return database
    }

    private static func remove() throws {
        for path in [url.path, url.path + "-journal", url.path + "-wal", url.path + "-shm"] where FileManager.default.fileExists(atPath: path) {
            try FileManager.default.removeItem(atPath: path)
        }
    }

    private static let migrator: DatabaseMigrator = {
        var migrator = DatabaseMigrator()
        migrator.eraseDatabaseOnSchemaChange = true
        migrator.registerMigration("0.1.0", migrate: createTables)
        migrator.registerMigration("0.1.1", migrate: createContainerTables)
        migrator.registerMigration("0.1.2", migrate: createHostMountTables)
        migrator.registerMigration("0.1.3", migrate: migrateCatalogJobSources)
        migrator.registerMigration("0.1.4", migrate: createUSBTables)
        migrator.registerMigration("0.1.5") { db in
            try db.alter(table: "usb_servers") { t in
                t.add(column: "isEnabled", .boolean).notNull().defaults(to: true)
            }
        }
        migrator.registerMigration("0.1.6", migrate: addContainerPlatform)
        return migrator
    }()

    private nonisolated static func createTables(_ db: Database) throws {
        try db.create(table: "preferences") { t in
            t.primaryKey("name", .text)
            t.column("data", .blob).notNull()
        }
        try db.create(table: "power_usage", options: .withoutRowID) { t in
            t.column("bucket", .integer).notNull()
            t.column("isBackground", .integer).notNull()
            t.column("process", .text).notNull()
            t.column("energyNanojoules", .integer).notNull()
            t.column("cpuMicroseconds", .integer).notNull()
            t.primaryKey(["bucket", "isBackground", "process"])
        }
    }

    private nonisolated static func createContainerTables(_ db: Database) throws {
        try db.create(table: "containers") { t in
            t.primaryKey("id", .text)
            t.column("name", .text).notNull()
            t.column("distributionID", .text)
            t.column("installedAt", .datetime).notNull()
            t.column("defaultUser", .text).notNull()
            t.column("setupCompleted", .boolean).notNull()
            t.column("setup", .jsonText)
            t.column("kernel", .jsonText)
        }
        try db.create(table: "container_jobs") { t in
            t.primaryKey("id", .text)
            t.column("source", .jsonText)
            t.column("metadata", .jsonText)
        }
        try db.create(table: "port_forwarding", options: .withoutRowID) { t in
            t.column("containerID", .text).notNull()
            t.column("transportProtocol", .text).notNull()
            t.column("port", .integer).notNull()
            t.column("isForwarded", .boolean)
            t.column("isSeen", .boolean).notNull()
            t.primaryKey(["containerID", "transportProtocol", "port"])
        }
    }

    private nonisolated static func createHostMountTables(_ db: Database) throws {
        try db.create(table: "host_mounts") { t in
            t.primaryKey("guestPath", .text)
            t.column("hostPath", .text).notNull()
            t.column("displayName", .text)
            t.column("bookmark", .blob)
            t.column("isReadOnly", .boolean).notNull()
        }
    }

    private nonisolated static func createUSBTables(_ db: Database) throws {
        try db.create(table: "usb_servers") { t in
            t.primaryKey("address", .text)
        }
        try db.create(table: "usb_devices", options: .withoutRowID) { t in
            t.column("containerID", .text).notNull()
            t.column("source", .text).notNull()
            t.column("vendorID", .integer).notNull()
            t.column("productID", .integer).notNull()
            t.column("serial", .text).notNull()
            t.column("busID", .text).notNull()
            t.column("isAttached", .boolean)
            t.column("isSeen", .boolean).notNull()
            t.primaryKey(["containerID", "source", "vendorID", "productID", "serial", "busID"])
        }
    }

    private nonisolated static func migrateCatalogJobSources(_ db: Database) throws {
        for row in try Row.fetchAll(db, sql: "SELECT id, source FROM container_jobs WHERE source IS NOT NULL") {
            let source: String = row["source"]
            guard let migrated = try legacyCatalogSource(JSONSerialization.jsonObject(with: Data(source.utf8))) else { continue }
            try db.execute(
                sql: "UPDATE container_jobs SET source = ? WHERE id = ?",
                arguments: [String(decoding: JSONSerialization.data(withJSONObject: migrated), as: UTF8.self), row["id"] as String]
            )
        }
    }

    private nonisolated static func addContainerPlatform(_ db: Database) throws {
        try db.alter(table: "containers") { t in
            t.add(column: "platform", .text).notNull().defaults(to: ContainerPlatform.linux.rawValue)
        }
    }

    nonisolated static func legacyCatalogSource(_ source: Any) -> [String: Any]? {
        guard let release = ((source as? [String: Any])?["catalog"] as? [String: Any])?["_0"] as? [String: Any],
              let path = release["artifactPath"] as? String
        else {
            return nil
        }
        let server = release["distribution"] as! String == "void" ? "https://repo-fastly.voidlinux.org" : "https://images.linuxcontainers.org"
        return ["remoteArchive": ["_0": URL(string: server)!.appendingPathComponent(path, isDirectory: false).absoluteString]]
    }
}
