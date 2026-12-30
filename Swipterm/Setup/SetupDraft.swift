import Foundation
import SwiptermKit

struct SetupDraft {
    struct Linux {
        enum Source: Hashable {
            case distribution(LinuxDistribution)
            case localArchive
            case archiveURL
            case image
        }

        var source = Source.distribution(.alpine)
        var selectedReleaseID: String?
        var customFileURL: URL?
        var customRemoteURLText = ""
        var customImageText = ""
        var usesRootUser = false
        var kernel = ContainerKernel.swipterm
        var software = ContainerSoftware(shell: .bash)

        var distribution: LinuxDistribution? {
            if case let .distribution(distribution) = source {
                return distribution
            }
            return nil
        }

        func release(in catalog: LinuxDistributionCatalogStore) -> LinuxReleaseImage? {
            guard let distribution else { return nil }
            if let selectedReleaseID,
               let matched = catalog.releases(for: distribution).first(where: { $0.id == selectedReleaseID })
            {
                return matched
            }
            return catalog.defaultRelease(for: distribution)
        }

        var remoteArchiveURL: URL? {
            let trimmed = customRemoteURLText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: trimmed), ["http", "https"].contains(url.scheme?.lowercased()), url.host != nil else {
                return nil
            }
            return url
        }

        var imageReference: OCIReference? {
            let trimmed = customImageText.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : try? OCIReference(parsing: trimmed)
        }
    }

    struct MacOS {
        var software = ContainerSoftware(shell: .zsh)
    }

    var platform = ContainerPlatform.linux
    var containerName = LinuxDistribution.alpine.defaultContainerName
    var lastAutoContainerName = LinuxDistribution.alpine.defaultContainerName
    var username = ""
    var password = ""
    var ssh = SetupSSH()
    var linux = Linux()
    var macOS = MacOS()

    func operationInput(
        release: LinuxReleaseImage?,
        defaultUsername: String
    ) throws -> ContainerCreateOperation.Input {
        let usesRootUser = platform == .linux && linux.usesRootUser
        let resolvedUser: String
        let rejectExplicitRootOnLinux: Bool
        if usesRootUser {
            resolvedUser = "root"
            rejectExplicitRootOnLinux = false
        } else if username.isEmpty {
            resolvedUser = defaultUsername
            rejectExplicitRootOnLinux = false
        } else {
            resolvedUser = username
            rejectExplicitRootOnLinux = platform == .linux
        }

        let sshInput: ContainerCreateOperation.SSHInput? = ssh.isEnabled
            ? ContainerCreateOperation.SSHInput(
                portText: ssh.port.isEmpty ? nil : ssh.port,
                authentication: ssh.authentication,
                inlineAuthorizedKeys: ssh.authentication.allowsPublicKey ? ssh.authorizedKeys : nil
            )
            : nil

        switch platform {
        case .linux:
            let linuxSource: ContainerCreateOperation.LinuxSourceInput
            switch linux.source {
            case let .distribution(distribution):
                guard let release else {
                    throw OperationError(.missingPrecondition, String(localized: "Select a distribution version."))
                }
                linuxSource = .distribution(name: distribution.rawValue, version: release.releaseKey, preselectedRelease: release)
            case .localArchive:
                guard let url = linux.customFileURL else {
                    throw OperationError(.invalidArgument, String(localized: "Choose a local archive file."))
                }
                linuxSource = .localArchiveURL(url)
            case .archiveURL:
                linuxSource = .remoteURL(linux.customRemoteURLText.trimmingCharacters(in: .whitespacesAndNewlines))
            case .image:
                linuxSource = .image(linux.customImageText.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return ContainerCreateOperation.Input(
                name: containerName,
                platform: .linux,
                linuxSource: linuxSource,
                kernel: linux.kernel,
                user: resolvedUser,
                rejectExplicitRootOnLinux: rejectExplicitRootOnLinux,
                password: password.isEmpty ? nil : password,
                shell: linux.distribution == nil ? nil : linux.software.shell,
                developerTools: Array(linux.software.developerTools),
                agents: Array(linux.software.agents),
                ssh: sshInput,
                detach: true
            )

        case .macOS:
            return ContainerCreateOperation.Input(
                name: containerName,
                platform: .macOS,
                kernel: .swipterm,
                user: resolvedUser,
                password: password.isEmpty ? nil : password,
                shell: macOS.software.shell,
                developerTools: Array(macOS.software.developerTools),
                agents: Array(macOS.software.agents),
                ssh: sshInput,
                detach: true
            )
        }
    }
}

struct SetupSSH: Equatable {
    var isEnabled = false
    var port = ""
    var authentication = SSHAuthentication.password
    var authorizedKeys = ""

    func validPort(default defaultPort: Int) -> Int? {
        port.isEmpty ? defaultPort : Int(port).flatMap { SSHServer.ports.contains($0) ? $0 : nil }
    }
}
