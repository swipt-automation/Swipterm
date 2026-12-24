#if DEBUG || SIDELOAD
    import AppleArchive
    import Foundation
    import SwiptermDarwin
    import System

    /// Extracts the base system, which iOS doesn’t install as loose files because of its absolute symbolic links.
    actor DarwinSystemInstaller {
        private let directory: URL
        private var root = DarwinSystem.rootURL

        init(directory: URL) {
            self.directory = directory
        }

        func install() throws -> URL {
            if let root {
                return root
            }
            guard let archive = Bundle.main.url(forResource: "darwin-system", withExtension: "aar"),
                  let versionFile = Bundle.main.url(forResource: "darwin-system", withExtension: "version")
            else {
                throw POSIXError(.ENOENT)
            }
            let version = try String(contentsOf: versionFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            let fileManager = FileManager.default
            try fileManager.createDirectoryExcludedFromBackup(at: directory)
            for item in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where item.lastPathComponent != version {
                try fileManager.removeItem(at: item)
            }
            let root = directory.appendingPathComponent(version, isDirectory: true)
            if !fileManager.fileExists(atPath: root.path) {
                let staging = directory.appendingPathComponent(".installing", isDirectory: true)
                try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
                try Self.extract(archive, to: staging)
                try fileManager.moveItem(at: staging, to: root)
            }
            self.root = root
            return root
        }

        private static func extract(_ archive: URL, to directory: URL) throws {
            guard let file = ArchiveByteStream.fileStream(
                path: FilePath(archive.path),
                mode: .readOnly,
                options: [],
                permissions: []
            ) else {
                throw POSIXError(.EIO)
            }
            defer { try? file.close() }
            guard let decompression = ArchiveByteStream.decompressionStream(readingFrom: file) else {
                throw POSIXError(.EIO)
            }
            defer { try? decompression.close() }
            guard let decoder = ArchiveStream.decodeStream(readingFrom: decompression) else {
                throw POSIXError(.EIO)
            }
            defer { try? decoder.close() }
            guard let extraction = ArchiveStream.extractStream(extractingTo: FilePath(directory.path)) else {
                throw POSIXError(.EIO)
            }
            do {
                _ = try ArchiveStream.process(readingFrom: decoder, writingTo: extraction)
            } catch {
                try? extraction.close()
                throw error
            }
            try extraction.close()
        }
    }

    nonisolated extension FileManager {
        func createDirectoryExcludedFromBackup(at url: URL) throws {
            var url = url
            try createDirectory(at: url, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        }
    }
#endif
