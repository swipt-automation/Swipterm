#if DEBUG || SIDELOAD
    import Foundation
    import Perception
    import SwiptermDarwin
    import SwiptermKit

    @Perceptible
    final class XcodeInstallation {
        nonisolated enum Source: Sendable {
            case release(XcodeRelease)
            case archive(URL)

            var displayName: String {
                switch self {
                case let .release(release): "Xcode \(release.displayVersion)"
                case let .archive(url): url.lastPathComponent
                }
            }
        }

        enum Phase {
            case signingIn
            case downloading
            case installingDependencies
            case extracting
            case installingPackages
            case canceling

            var title: String {
                switch self {
                case .signingIn: String(localized: "Signing In")
                case .downloading: String(localized: "Downloading Archive")
                case .installingDependencies: String(localized: "Installing Dependencies")
                case .extracting: String(localized: "Extracting Archive")
                case .installingPackages: String(localized: "Installing Packages")
                case .canceling: String(localized: "Canceling")
                }
            }
        }

        private enum Failure: LocalizedError {
            case invalidArchive(String)

            var errorDescription: String? {
                switch self {
                case let .invalidArchive(name):
                    String(localized: "“\(name)” isn’t an Xcode archive.")
                }
            }
        }

        let source: Source
        let console = ConsoleBuffer()
        private(set) var phase: Phase
        private(set) var progress: ConsoleMeter?

        @PerceptionIgnored private let container: DarwinContainerRuntime
        @PerceptionIgnored private let user: String
        @PerceptionIgnored private var task: Task<DarwinXcode, any Error>!

        init(_ source: Source, in container: DarwinContainerRuntime, as user: String) {
            self.source = source
            self.container = container
            self.user = user
            phase = if case .release = source { .signingIn } else { .installingDependencies }
            task = Task {
                defer {
                    console.endProgress()
                    console.close()
                }
                do {
                    return try await run()
                } catch {
                    try Task.checkCancellation()
                    if !(error is CancellationError) {
                        console.appendError(error.localizedDescription)
                    }
                    throw error
                }
            }
        }

        var xcode: DarwinXcode {
            get async throws {
                try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    Task { @MainActor in cancel() }
                }
            }
        }

        /// Takes a while when there are extracted files to delete.
        func cancel() {
            guard !task.isCancelled else { return }
            task.cancel()
            begin(.canceling)
        }

        private func run() async throws -> DarwinXcode {
            let path: String
            switch source {
            case let .release(release):
                let archive = try await download(release)
                path = try await install(FileHandle(forReadingFrom: archive))
                try FileManager.default.removeItem(at: archive)
            case let .archive(url):
                path = try await install(Self.open(url))
            }
            return try await container.runtime.installedXcodes().first { $0.path == path }!
        }

        /// Keeps the archive until it is installed, so that a failed installation doesn’t download it again.
        private func download(_ release: XcodeRelease) async throws -> URL {
            let directory = try FileManager.default
                .url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("\(Bundle.main.bundleIdentifier!)/Xcode", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let archive = directory.appendingPathComponent(release.archiveURL.lastPathComponent)
            for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                where !file.lastPathComponent.hasPrefix(archive.lastPathComponent)
            {
                try FileManager.default.removeItem(at: file)
            }
            guard !FileManager.default.fileExists(atPath: archive.path) else { return archive }

            guard #available(iOS 17, *) else { preconditionFailure() }
            begin(.signingIn)
            let request = try await AppleDeveloperAuth.authorizeDownload(of: release.archiveURL, in: container.runtime, as: user)

            begin(.downloading)
            let epoch = console.progressEpoch
            let start = ProcessInfo.processInfo.systemUptime
            try await HTTPClient.resumeDownload(
                for: request,
                to: archive,
                digest: release.archiveDigest,
                size: release.archiveSize
            ) { bytesWritten, totalBytes in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        var meter = if case let .download(meter) = self.progress {
                            meter
                        } else {
                            DownloadMeter(start: start, name: archive.lastPathComponent, resumedBytes: bytesWritten)
                        }
                        meter.update(bytesWritten: bytesWritten, totalBytes: totalBytes)
                        self.update(.download(meter), epoch: epoch)
                    }
                }
            }.requireSuccess()
            return archive
        }

        private func install(_ archive: FileHandle) async throws -> String {
            try Task.checkCancellation()
            begin(.installingDependencies)
            try await installDependencies()
            begin(.extracting)
            let epoch = console.progressEpoch
            let start = ProcessInfo.processInfo.systemUptime
            return try await container.runtime.installXcode(from: archive, as: user) { progress in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard self.console.progressEpoch == epoch else { return }
                        let elapsed = ProcessInfo.processInfo.systemUptime - start
                        switch progress {
                        case let .extracting(fraction):
                            self.update(.extraction(name: nil, fraction: fraction, elapsed: elapsed), epoch: epoch)
                        case .installingPackages:
                            self.update(.extraction(name: nil, fraction: 1, elapsed: elapsed), epoch: epoch)
                            self.begin(.installingPackages)
                        }
                    }
                }
            }
        }

        private func installDependencies() async throws {
            let groups = try await container.toolGroups()
            var packages: [String] = []
            for group in groups where ["perl", "ruby", "file"].contains(group.name) && group.active == nil {
                guard group.selection == "auto" else {
                    throw HostCommands.Failure(message: "\(group.selection) is unavailable. Run 'swipterm select \(group.name) auto'.")
                }
                packages.append(group.formula)
            }
            let environment = try await container.homebrewEnvironment(of: container.account(named: user))
                .merging(["HOMEBREW_NO_INSTALL_UPGRADE": "1"]) { $1 }
            if !packages.isEmpty {
                _ = try await container.runtime.run(
                    "\(MacOSSoftware.homebrewPrefix)/bin/brew", arguments: ["install"] + packages,
                    as: user, environment: environment
                )
            }
            // ipatool uses /usr/bin/ruby, whose gems can differ from those of the shell's Ruby.
            _ = try await container.runtime.run(
                "/usr/bin/gem", arguments: ["install", "--conservative", "--no-document", "CFPropertyList", "sqlite3"],
                as: user, environment: environment
            )
        }

        private func begin(_ phase: Phase) {
            self.phase = phase
            progress = nil
            console.appendStep(phase.title)
        }

        private func update(_ meter: ConsoleMeter, epoch: UInt64) {
            guard console.progressEpoch == epoch else { return }
            progress = meter
            console.updateProgress(meter, epoch: epoch)
        }

        /// Coordination downloads the file when a file provider has not done so yet.
        @concurrent
        private nonisolated static func open(_ url: URL) async throws -> FileHandle {
            try url.withSecurityScopedAccess {
                var coordinationError: NSError?
                var result: Result<FileHandle, any Error>?
                NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { url in
                    result = Result { try FileHandle(forReadingFrom: url) }
                }
                if let coordinationError {
                    throw coordinationError
                }
                let archive = try result!.get()
                guard try archive.read(upToCount: 4) == Data("xar!".utf8) else {
                    throw Failure.invalidArchive(url.lastPathComponent)
                }
                return archive
            }
        }
    }
#endif
