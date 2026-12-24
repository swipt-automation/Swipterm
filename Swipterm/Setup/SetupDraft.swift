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

    struct InvalidInput: LocalizedError {
        let message: String

        var errorDescription: String? {
            message
        }
    }

    var platform = ContainerPlatform.linux
    var containerName = LinuxDistribution.alpine.defaultContainerName
    var lastAutoContainerName = LinuxDistribution.alpine.defaultContainerName
    var username = ""
    var password = ""
    var ssh = SetupSSH()
    var linux = Linux()
    var macOSSoftware = ContainerSoftware(shell: .zsh)

    func creation(
        release: LinuxReleaseImage?,
        defaultSSHPort: Int,
        defaultUsername: String
    ) throws -> ContainerCreation.Request.Creation {
        if password.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw InvalidInput(message: String(localized: "The password can’t contain line breaks or control characters."))
        }
        let usesRootUser = platform == .linux && linux.usesRootUser
        if !usesRootUser, let usernameProblem {
            throw InvalidInput(message: usernameProblem)
        }
        let server = try sshServer(defaultPort: defaultSSHPort)
        let system: ContainerCreation.Request.Creation.System
        switch platform {
        case .linux:
            system = .linux(linuxCreation(release: release, ssh: server))
        case .macOS:
            var software = macOSSoftware
            software.ssh = server
            system = .macOS(software)
        }
        return ContainerCreation.Request.Creation(
            containerName: Container.sanitizedName(containerName, platform: platform),
            user: usesRootUser ? "root" : username.isEmpty ? defaultUsername : username,
            password: password.isEmpty ? nil : password,
            system: system
        )
    }

    private func linuxCreation(release: LinuxReleaseImage?, ssh: SSHServer?) -> ContainerCreation.Request.Creation.Linux {
        let source: ContainerCreation.Request.Creation.Linux.Source = switch linux.source {
        case .distribution: .catalog(release!)
        case .localArchive: .localArchive(linux.customFileURL!)
        case .archiveURL: .remoteArchive(linux.remoteArchiveURL!)
        case .image: .image(linux.imageReference!)
        }
        var software = linux.software
        if linux.distribution == nil {
            software.shell = nil
        }
        software.ssh = ssh
        return ContainerCreation.Request.Creation.Linux(source: source, software: software, kernel: linux.kernel)
    }

    private func sshServer(defaultPort: Int) throws -> SSHServer? {
        guard ssh.isEnabled else { return nil }
        guard let port = ssh.validPort(default: defaultPort) else {
            throw InvalidInput(message: String(localized: "Use a port from \(SSHServer.ports.lowerBound) to \(SSHServer.ports.upperBound)."))
        }
        if !ssh.authentication.allowsPublicKey, password.isEmpty {
            throw InvalidInput(message: String(localized: "Set a password or allow public key authentication to sign in over SSH."))
        }
        return SSHServer(
            port: port,
            authentication: ssh.authentication,
            authorizedKeys: ssh.authentication.allowsPublicKey ? ssh.authorizedKeys : ""
        )
    }

    private var usernameProblem: String? {
        guard !username.isEmpty else { return nil }
        if platform == .linux, username == "root" {
            return String(localized: "To use root, turn on Don’t Use Separate User.")
        }
        if platform == .macOS, Container.macOSSystemUsers.contains(username) {
            return String(localized: "\(username) is a system account. Choose another username.")
        }
        guard !Container.isValidUsername(username) else { return nil }
        return String(localized: "Use up to 32 lowercase letters, digits, underscores (_), and hyphens (-), starting with a letter or underscore.")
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
