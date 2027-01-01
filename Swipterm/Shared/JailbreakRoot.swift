import Foundation

/// A roothide jbroot is /var/containers/Bundle/Application/.jbroot-<16 hex digits>, renamed by every jailbreak. Its programs
/// resolve absolute paths inside it and reach the system through /rootfs (libroothide jbroot.c, common.c is_jbroot_name).
/// jbroot:/var is a link to /var/mobile/Containers/Shared/AppGroup/<same name>/var.
nonisolated enum JailbreakRoot {
    private static let namePrefix = ".jbroot-"
    private static let systemMount = "/rootfs"

    static let directory: String? = {
        #if os(iOS) && (DEBUG || SIDELOAD)
            guard UnsandboxedPlatform.isActive else { return nil }
            let applications = "/var/containers/Bundle/Application"
            if let name = Bundle.main.bundlePath.split(separator: "/").first(where: { $0.hasPrefix(namePrefix) }) {
                return "\(applications)/\(name)"
            }
            if FileManager.default.fileExists(atPath: "/var/jb") {
                return "/var/jb"
            }
            let names = try? FileManager.default.contentsOfDirectory(atPath: applications)
            return names?.first { $0.hasPrefix(namePrefix) }.map { "\(applications)/\($0)" }
        #else
            return nil
        #endif
    }()

    private static let isShellRoot = directory?.contains("/" + namePrefix) == true
    private static let resolvedDirectory = directory.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }

    static func hostPath(_ shellPath: String) -> String {
        guard isShellRoot, let directory else { return currentPath(shellPath) }
        if shellPath == systemMount {
            return "/"
        }
        if shellPath.hasPrefix(systemMount + "/") {
            return currentPath(String(shellPath.dropFirst(systemMount.count)))
        }
        return currentPath(shellPath == "/" ? directory : directory + shellPath)
    }

    static func shellPath(_ hostPath: String) -> String {
        guard isShellRoot else { return currentPath(hostPath) }
        if let path = pathInRoot(hostPath) {
            return path.isEmpty ? "/" : path
        }
        return hostPath == "/" ? systemMount : systemMount + hostPath
    }

    static func currentPath(_ hostPath: String) -> String {
        guard let directory, let path = pathInRoot(hostPath) else { return hostPath }
        return directory + path
    }

    private static func pathInRoot(_ hostPath: String) -> String? {
        guard isShellRoot else {
            guard let resolvedDirectory, hostPath == resolvedDirectory || hostPath.hasPrefix(resolvedDirectory + "/") else { return nil }
            return String(hostPath.dropFirst(resolvedDirectory.count))
        }
        let components = hostPath.split(separator: "/")
        guard let root = components.lastIndex(where: { $0.hasPrefix(namePrefix) }) else { return nil }
        return components[(root + 1)...].map { "/" + $0 }.joined()
    }
}
