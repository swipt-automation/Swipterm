#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import SwiptermKit

    struct XcodeInstallation {
        nonisolated enum Source: Sendable {
            case release(XcodeRelease)
            case archive(URL)
            case guestArchive(String)
        }

        nonisolated enum Failure: OperationFailure {
            case invalidArchive(String)

            var errorCode: String {
                DarwinError.Code.invalidArchive.rawValue
            }

            var errorDescription: String? {
                switch self {
                case let .invalidArchive(name):
                    String(localized: "“\(name)” isn’t an Xcode archive.")
                }
            }
        }

        nonisolated enum Input: Sendable {
            case local(String, FileHandle)
            case guest(String, String)
            case release(XcodeRelease, URL, URLRequest?)

            var displayName: String {
                switch self {
                case let .release(release, _, _): "Xcode \(release.displayVersion)"
                case let .local(name, _), let .guest(name, _): name
                }
            }

            var targetIdentifier: String {
                switch self {
                case let .release(release, _, _): release.build
                case let .local(name, _): name
                case let .guest(_, path): path
                }
            }
        }

        let input: Input
        let container: DarwinContainerRuntime
        let user: String
        let console: ConsoleBuffer
        var reportProgress: (@MainActor (Double?, String?) -> Void)?

        static func prepare(
            _ source: Source, container: DarwinContainerRuntime, user: String, authentication: AppleDeveloperAuth
        ) async throws -> Input {
            try await Trace.span("XcodeInstallation.prepare", layer: "xcode") {
                switch source {
                case let .archive(url):
                    Trace.decision("install_source", outcome: "host_archive", inputs: [
                        TraceAttribute("file", .string(url.lastPathComponent)),
                    ])
                    return try await .local(url.lastPathComponent, open(url))
                case let .guestArchive(path):
                    let name = (path as NSString).lastPathComponent
                    Trace.decision("install_source", outcome: "guest_archive", inputs: [
                        TraceAttribute("path", .string(path)),
                    ])
                    let magic = try await container.runtime.fileSystem.readRange(of: path, length: 4)
                    guard magic == Data("xar!".utf8) else {
                        throw Failure.invalidArchive(name)
                    }
                    return .guest(name, path)
                case let .release(release):
                    Trace.target("xcode_release", id: release.build, name: release.displayVersion)
                    let archive = try archiveURL(for: release)
                    if try GuestFileType.hostFileType(at: archive.path) != nil {
                        Trace.decision("install_source", outcome: "cached_release")
                        return .release(release, archive, nil)
                    }
                    Trace.decision("install_source", outcome: "remote_release")
                    let request = try await authentication.authorizeDownload(of: release.archiveURL, in: container.runtime, as: user)
                    return .release(release, archive, request)
                }
            }
        }

        func run() async throws -> String {
            try Task.checkCancellation()
            let installStep = String(localized: "Installing \(input.displayName)")
            console.appendStep(installStep)
            reportProgress?(nil, installStep)
            let depsStep = String(localized: "Installing Dependencies")
            console.appendStep(depsStep)
            reportProgress?(nil, depsStep)
            try await container.installXcodeDependencies(as: user, console: console)
            try Task.checkCancellation()
            let path: String
            switch input {
            case let .local(_, archive):
                path = try await install(archive)
            case let .guest(_, archivePath):
                path = try await installGuestArchive(archivePath)
            case let .release(release, archive, request):
                if let request {
                    try await download(release, request: request, to: archive)
                }
                path = try await install(FileHandle(forReadingFrom: archive))
                try FileManager.default.removeItem(at: archive)
            }
            return path
        }

        private static func archiveURL(for release: XcodeRelease) throws -> URL {
            #if os(macOS)
                let directory = DarwinExtensionBackend.caches.appendingPathComponent("Xcode", isDirectory: true)
            #else
                let directory = try FileManager.default
                    .url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                    .appendingPathComponent("\(Bundle.main.bundleIdentifier!)/Xcode", isDirectory: true)
            #endif
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory.appendingPathComponent(release.archiveURL.lastPathComponent)
        }

        /// Keeps the archive until it is installed, so that a failed installation doesn’t download it again.
        private func download(_ release: XcodeRelease, request: URLRequest, to archive: URL) async throws {
            let directory = archive.deletingLastPathComponent()
            for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                where !file.lastPathComponent.hasPrefix(archive.lastPathComponent)
            {
                try FileManager.default.removeItem(at: file)
            }
            try Task.checkCancellation()
            let stepText = String(localized: "Downloading Archive")
            console.appendStep(stepText)
            reportProgress?(0, stepText)
            let epoch = console.progressEpoch
            let start = ProcessInfo.processInfo.systemUptime
            let reportProgress = reportProgress
            try await HTTPClient.resumeDownload(
                for: request,
                to: archive,
                digest: release.archiveDigest,
                size: release.archiveSize
            ) { bytesWritten, totalBytes in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        console.updateDownload(
                            bytesWritten: bytesWritten, totalBytes: totalBytes, name: archive.lastPathComponent,
                            start: start, epoch: epoch, resumedBytes: bytesWritten
                        )
                        if let totalBytes, totalBytes > 0 {
                            reportProgress?(Double(bytesWritten) / Double(totalBytes), nil)
                        }
                    }
                }
            }.requireSuccess()
        }

        private func installGuestArchive(_ archivePath: String) async throws -> String {
            try Task.checkCancellation()
            let extractStep = String(localized: "Extracting Archive")
            console.appendStep(extractStep)
            reportProgress?(nil, extractStep)
            let epoch = console.progressEpoch
            let reportProgress = reportProgress
            return try await container.runtime.installXcode(fromGuestPath: archivePath, as: user) { progress in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard console.progressEpoch == epoch else { return }
                        if case .installingPackages = progress {
                            let packagesStep = String(localized: "Installing Packages")
                            console.appendStep(packagesStep)
                            reportProgress?(nil, packagesStep)
                        }
                    }
                }
            }
        }

        private func install(_ archive: FileHandle) async throws -> String {
            try Task.checkCancellation()
            let extractStep = String(localized: "Extracting Archive")
            console.appendStep(extractStep)
            reportProgress?(0, extractStep)
            let size = try Int64(archive.seekToEnd())
            try archive.seek(toOffset: 0)
            let epoch = console.progressEpoch
            let start = ProcessInfo.processInfo.systemUptime
            let reportProgress = reportProgress
            return try await container.runtime.installXcode(from: archive, as: user) { progress in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard console.progressEpoch == epoch else { return }
                        let bytes: Int64
                        switch progress {
                        case let .extracting(fraction):
                            bytes = Int64(Double(size) * fraction)
                            reportProgress?(fraction, nil)
                        case .installingPackages:
                            bytes = size
                        }
                        console.updateDownload(bytesWritten: bytes, totalBytes: size, name: nil, start: start, epoch: epoch)
                        if case .installingPackages = progress {
                            let packagesStep = String(localized: "Installing Packages")
                            console.appendStep(packagesStep)
                            reportProgress?(nil, packagesStep)
                        }
                    }
                }
            }
        }

        /// Coordination downloads the file when a file provider has not done so yet.
        @concurrent
        private nonisolated static func open(_ url: URL) async throws -> FileHandle {
            nonisolated(unsafe) let coordinator = NSFileCoordinator()
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try url.withSecurityScopedAccess {
                    var coordinationError: NSError?
                    var result: Result<FileHandle, any Error>?
                    coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { url in
                        result = Result { try FileHandle(forReadingFrom: url) }
                    }
                    if let coordinationError {
                        throw coordinationError
                    }
                    try Task.checkCancellation()
                    guard let archive = try result?.get() else {
                        throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path])
                    }
                    guard try archive.read(upToCount: 4) == Data("xar!".utf8) else {
                        throw Failure.invalidArchive(url.lastPathComponent)
                    }
                    return archive
                }
            } onCancel: {
                coordinator.cancel()
            }
        }
    }
#endif
