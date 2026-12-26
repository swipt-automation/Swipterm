import Foundation
import GRDB
import os

final nonisolated class PreferenceStore: Sendable {
    private struct Item: Codable, FetchableRecord, PersistableRecord {
        static let databaseTableName = "preferences"

        var name: String
        var data: Data
    }

    private let database: DatabaseQueue

    init(database: DatabaseQueue) {
        self.database = database
    }

    func value<T: Decodable>(_ type: T.Type, for name: String) -> T? {
        try! read(type, for: name)
    }

    func read<T: Decodable>(_ type: T.Type, for name: String) throws -> T? {
        guard let item = try database.read({ try Item.fetchOne($0, key: name) }) else { return nil }
        do {
            return try JSONDecoder().decode(type, from: item.data)
        } catch {
            AppDatabase.logger.error("remove unreadable preference \(name, privacy: .public): \(error, privacy: .public)")
            try update(nil, for: name)
            return nil
        }
    }

    func set(_ value: some Encodable, for name: String) {
        try! update(value, for: name)
    }

    func remove(_ name: String) {
        try! update(nil, for: name)
    }

    func update(_ value: (any Encodable)?, for name: String) throws {
        if let value {
            let data = try JSONEncoder().encode(value)
            try database.write { try Item(name: name, data: data).save($0) }
        } else {
            _ = try database.write { try Item.deleteOne($0, key: name) }
        }
    }
}
