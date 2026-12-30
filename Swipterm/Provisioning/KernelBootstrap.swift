import CryptoKit
import Foundation
import SwiptermKit

nonisolated struct KernelPackage: Sendable {
    let name: String
    let url: URL
    let record: Data?
    let isDependency: Bool
}

private nonisolated struct KernelBootstrapError: OperationFailure {
    let errorDescription: String?

    var errorCode: String {
        "kernel_bootstrap_failed"
    }

    init(_ message: String) {
        errorDescription = message
    }

    init(_ source: URL, _ detail: String) {
        self.init("\(source.diagnosticLocation): \(detail)")
    }

    static func kernelUnavailable(_ distribution: String) -> Self {
        Self(String(localized: "\(distribution) has no kernel package for this release."))
    }
}

nonisolated struct KernelBootstrap: Sendable {
    typealias Fetch = @Sendable (_ url: URL) async throws -> URL

    struct Installed: Sendable {
        let package: KernelPackage
        let file: URL
        let contents: LinuxPackageContents
    }

    static let stagingDirectory = "/var/lib/swipterm/kernel"

    let distribution: LinuxDistribution
    let release: OSRelease

    @concurrent func packages(in builder: LinuxRootImageBuilder, fetch: Fetch) async throws -> [KernelPackage] {
        try await Trace.span(
            "KernelBootstrap.packages",
            layer: "provisioning",
            inputs: [
                TraceAttribute("distribution", .string(distribution.rawValue)),
                TraceAttribute("version", release.versionID.map(TraceValue.string) ?? .null),
            ]
        ) {
            try await resolvePackages(in: builder, fetch: fetch)
        }
    }

    @concurrent private func resolvePackages(in builder: LinuxRootImageBuilder, fetch: Fetch) async throws -> [KernelPackage] {
        switch distribution {
        case .debian:
            let codename = try release.field(\.versionCodename, "VERSION_CODENAME")
            return try await apt([
                AptSource(base: "https://deb.debian.org/debian", suite: codename),
                AptSource(base: "https://deb.debian.org/debian-security", suite: "\(codename)-security", optional: true),
            ], metas: ["linux-image-cloud-arm64"], fetch: fetch)
        case .devuan:
            let root = "https://pkgmaster.devuan.org/merged"
            let codename = try release.field(\.versionCodename, "VERSION_CODENAME")
            return try await apt([
                AptSource(base: root, suite: codename),
                AptSource(base: root, suite: "\(codename)-security", optional: true),
            ], metas: ["linux-image-cloud-arm64"], fetch: fetch)
        case .ubuntu:
            let root = "https://ports.ubuntu.com/ubuntu-ports"
            let codename = try release.field(\.versionCodename, "VERSION_CODENAME")
            return try await apt([
                AptSource(base: root, suite: codename),
                AptSource(base: root, suite: "\(codename)-updates", optional: true),
                AptSource(base: root, suite: "\(codename)-security", optional: true),
            ], metas: ["linux-image-virtual"], fetch: fetch)
        case .kali:
            return try await apt([AptSource(base: "https://kali.download/kali", suite: "kali-rolling")], metas: [
                "linux-image-cloud-arm64", "linux-image-arm64",
            ], fetch: fetch)
        case .parrot:
            let root = "https://deb.parrot.sh/parrot"
            let codename = try release.field(\.versionCodename, "VERSION_CODENAME")
            return try await apt([
                AptSource(base: root, suite: codename),
                AptSource(base: root, suite: "\(codename)-updates", optional: true),
                AptSource(base: root, suite: "\(codename)-security", optional: true),
            ], metas: ["linux-image-cloud-arm64"], fetch: fetch)
        case .alma:
            let major = try release.field(\.majorVersion, "VERSION_ID")
            return try await rpm(["https://repo.almalinux.org/almalinux/\(major)/BaseOS/aarch64/os/"], kernels: [["kernel-core", "kernel-modules-core"]], fetch: fetch)
        case .rocky:
            let major = try release.field(\.majorVersion, "VERSION_ID")
            return try await rpm(["https://dl.rockylinux.org/pub/rocky/\(major)/BaseOS/aarch64/os/"], kernels: [["kernel-core", "kernel-modules-core"]], fetch: fetch)
        case .centos:
            let major = try release.field(\.majorVersion, "VERSION_ID")
            return try await rpm(["https://mirror.stream.centos.org/\(major)-stream/BaseOS/aarch64/os/"], kernels: [["kernel-core", "kernel-modules-core"]], fetch: fetch)
        case .fedora:
            let root = "https://dl.fedoraproject.org/pub/fedora/linux"
            let version = try release.field(\.versionID, "VERSION_ID")
            return try await rpm(
                ["\(root)/releases/\(version)/Everything/aarch64/os/", "\(root)/updates/\(version)/Everything/aarch64/"],
                optional: 1,
                kernels: [["kernel-core", "kernel-modules-core"]],
                fetch: fetch
            )
        case .oracle:
            let major = try release.field(\.majorVersion, "VERSION_ID")
            return try await rpm(
                ["https://yum.oracle.com/repo/OracleLinux/OL\(major)/UEKR8/aarch64/"],
                kernels: [["kernel-uek-core", "kernel-uek-modules-core"]],
                fetch: fetch
            )
        case .azure:
            let version = try release.field(\.versionID, "VERSION_ID")
            let product = release.id == "mariner" ? "cbl-mariner" : "azurelinux"
            return try await rpm(["https://packages.microsoft.com/\(product)/\(version)/prod/base/aarch64/"], kernels: [["kernel"]], fetch: fetch)
        case .openSUSE:
            let root = "https://download.opensuse.org"
            let repository = try release.isTumbleweed
                ? "\(root)/ports/aarch64/tumbleweed/repo/oss/"
                : "\(root)/distribution/leap/\(release.field(\.versionID, "VERSION_ID"))/repo/oss/aarch64/"
            return try await rpm([repository], kernels: [["kernel-kvmsmall"], ["kernel-default-base"]], fetch: fetch)
        case .alpine:
            let version = try release.field(\.versionID, "VERSION_ID")
            let branch = version.contains("_") ? "edge" : "v" + version.split(separator: ".").prefix(2).joined(separator: ".")
            return try await apk("https://dl-cdn.alpinelinux.org/alpine/\(branch)/main", name: "linux-virt", fetch: fetch)
        case .arch:
            return try await pacman("https://ca.us.mirror.archlinuxarm.org/aarch64/core", name: "linux-aarch64", fetch: fetch)
        case .void:
            guard let base = try Self.xbpsDatabase(in: builder)["base-files"] as? [String: Any] else {
                throw KernelBootstrapError("\(Self.xbpsDatabasePath): expected a base-files dictionary")
            }
            guard let architecture = base["architecture"] as? String, !architecture.isEmpty else {
                throw KernelBootstrapError("\(Self.xbpsDatabasePath): missing base-files.architecture string")
            }
            return try await xbps("https://repo-default.voidlinux.org/current/aarch64", architecture: architecture, meta: "linux", fetch: fetch)
        case .alt, .amazon, .aosc, .artix, .chimera, .gentoo, .mageia, .nixos, .openMandriva, .openWrt, .rhel, .slackware, .sles:
            throw KernelBootstrapError.kernelUnavailable(distribution.displayName)
        }
    }

    @concurrent func register(_ installed: [Installed], in builder: LinuxRootImageBuilder) async throws {
        try await Trace.span(
            "KernelBootstrap.register",
            layer: "provisioning",
            inputs: [
                TraceAttribute("distribution", .string(distribution.rawValue)),
                TraceAttribute("packages", .list(installed.map { .string($0.package.name) })),
            ]
        ) {
            try await registerPackages(installed, in: builder)
        }
    }

    @concurrent private func registerPackages(_ installed: [Installed], in builder: LinuxRootImageBuilder) async throws {
        switch distribution {
        case .debian, .devuan, .kali, .parrot, .ubuntu:
            try registerDpkg(installed, in: builder)
        case .alpine:
            try registerAPK(installed, in: builder)
        case .arch:
            try registerPacman(installed, in: builder)
        case .void:
            try registerXBPS(installed, in: builder)
        case .alma, .azure, .centos, .fedora, .openSUSE, .oracle, .rocky:
            for item in installed {
                try await builder.write(contentsOf: item.file, to: "\(Self.stagingDirectory)/\(item.file.lastPathComponent)")
            }
        case .alt, .amazon, .aosc, .artix, .chimera, .gentoo, .mageia, .nixos, .openMandriva, .openWrt, .rhel, .slackware, .sles:
            break
        }
        try builder.write(Data(), to: "\(Self.stagingDirectory)/registered")
    }

    private struct AptSource {
        let base: String
        let suite: String
        var optional = false
    }

    private struct AptStanza {
        let base: String
        let index: URL
        let name: String
        let version: String
        let fields: [String: String]

        func dependencies() throws -> [(name: String, version: String?)] {
            try ["Pre-Depends", "Depends"].compactMap { fields[$0] }.flatMap { $0.split(separator: ",") }.map { clause in
                let parts = clause.prefix { $0 != "|" }.split(separator: "(", maxSplits: 1, omittingEmptySubsequences: false)
                guard let name = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").first else {
                    throw KernelBootstrapError(index, "\(self.name): missing package name in dependency")
                }
                var version: String?
                if parts.count == 2 {
                    let relation = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " )"))
                    if relation.hasPrefix("="), !relation.hasPrefix("=>") {
                        version = relation.dropFirst().trimmingCharacters(in: .whitespaces)
                    }
                }
                return (String(name), version)
            }
        }
    }

    private func apt(_ sources: [AptSource], metas: [String], fetch: Fetch) async throws -> [KernelPackage] {
        var stanzas: [String: [AptStanza]] = [:]
        for source in sources {
            let dists = URL(string: source.base)!.appendingPathComponent("dists/\(source.suite)")
            let releaseURL = dists.appendingPathComponent("Release")
            let releaseFile: URL
            do {
                releaseFile = try await fetch(releaseURL)
            } catch let error as HTTPStatusError where error.statusCode == 404 && source.optional {
                continue
            }
            let releaseText = try String(decoding: Data(contentsOf: releaseFile), as: UTF8.self)
            guard let index = Self.aptIndex(in: releaseText) else {
                throw KernelBootstrapError(releaseURL, "no main/binary-arm64/Packages, Packages.xz or Packages.gz entry")
            }
            let indexURL = dists.appendingPathComponent(index)
            let file = try await fetch(indexURL)
            try Self.scanAptIndex(file, index: indexURL, base: source.base, metas: Set(metas)) { stanza in
                stanzas[stanza.name, default: []].append(stanza)
            }
        }
        func newest(_ name: String, version: String? = nil) -> AptStanza? {
            (stanzas[name] ?? []).filter { version == nil || $0.version == version }.max {
                PackageVersion.compareDebian($0.version, $1.version) < 0
            }
        }
        guard let meta = metas.lazy.compactMap({ newest($0) }).first else {
            throw KernelBootstrapError.kernelUnavailable(distribution.displayName)
        }
        var selected = [meta]
        var index = 0
        while index < selected.count {
            let package = selected[index]
            for dependency in try package.dependencies()
                where Self.isKernelPackage(dependency.name) && !selected.contains(where: { $0.name == dependency.name })
            {
                guard let stanza = newest(dependency.name, version: dependency.version) else {
                    let target = dependency.name + (dependency.version.map { " (= \($0))" } ?? "")
                    throw KernelBootstrapError(package.index, "\(package.name) requires \(target), absent from the arm64 package indexes")
                }
                selected.append(stanza)
            }
            index += 1
        }
        return try selected.enumerated().map { offset, stanza in
            guard let filename = stanza.fields["Filename"], !filename.isEmpty, let url = URL(string: "\(stanza.base)/\(filename)") else {
                throw KernelBootstrapError(stanza.index, "\(stanza.name): missing or invalid Filename")
            }
            return KernelPackage(
                name: stanza.name,
                url: url,
                record: nil,
                isDependency: offset > 0
            )
        }
    }

    private static func isKernelPackage(_ name: String) -> Bool {
        name.hasPrefix("linux-image-") || name.hasPrefix("linux-modules-") ||
            name.hasPrefix("linux-base-") || name.hasPrefix("linux-binary-")
    }

    private static func aptIndex(in text: String) -> String? {
        var paths: Set<String> = []
        for line in text.split(separator: "\n") where line.hasPrefix(" ") {
            let fields = line.split(separator: " ")
            if fields.count == 3, Int64(fields[1]) != nil {
                paths.insert(String(fields[2]))
            }
        }
        return ["Packages.xz", "Packages.gz", "Packages"].map { "main/binary-arm64/\($0)" }.first(where: paths.contains)
    }

    private static func scanAptIndex(_ file: URL, index: URL, base: String, metas: Set<String>, _ body: (AptStanza) -> Void) throws {
        var lines: [String]?
        func finish() throws {
            guard let current = lines else { return }
            var fields: [String: String] = [:]
            var key: String?
            for line in current {
                if line.hasPrefix(" ") || line.hasPrefix("\t") {
                    if let key {
                        fields[key, default: ""] += "\n" + line
                    }
                } else if let colon = line.firstIndex(of: ":") {
                    key = String(line[..<colon])
                    fields[key!] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
            }
            guard let name = fields["Package"], !name.isEmpty else {
                throw KernelBootstrapError(index, "missing Package field in kernel stanza")
            }
            guard let version = fields["Version"], !version.isEmpty else {
                throw KernelBootstrapError(index, "\(name): missing Version")
            }
            if let colon = version.firstIndex(of: ":"), Int(version[..<colon]) == nil {
                throw KernelBootstrapError(index, "\(name): invalid epoch in Version")
            }
            body(AptStanza(base: base, index: index, name: name, version: version, fields: fields))
            lines = nil
        }
        let prefix = Array("Package: ".utf8)
        try LineScanner.scan(file) { line in
            if line.isEmpty {
                try finish()
            } else if line.count > prefix.count, line.starts(with: prefix) {
                try finish()
                let name = String(decoding: UnsafeBufferPointer(rebasing: line[prefix.count...]), as: UTF8.self)
                if isKernelPackage(name) || metas.contains(name) {
                    lines = [String(decoding: line, as: UTF8.self)]
                }
            } else if lines != nil {
                lines!.append(String(decoding: line, as: UTF8.self))
            }
        }
        try finish()
    }

    private struct RPMRecord {
        let name: String
        let epoch: String
        let version: String
        let release: String
        let url: URL

        var evr: (String, String, String) {
            (epoch, version, release)
        }
    }

    private func rpm(_ repositories: [String], optional: Int = 0, kernels: [[String]], fetch: Fetch) async throws -> [KernelPackage] {
        let names = Set(kernels.flatMap(\.self))
        var records: [String: [RPMRecord]] = [:]
        for (index, repository) in repositories.enumerated() {
            guard let base = URL(string: repository) else {
                throw KernelBootstrapError("\(distribution.rawValue): invalid RPM repository URL derived from os-release")
            }
            let repomdURL = base.appendingPathComponent("repodata/repomd.xml")
            let repomd: URL
            do {
                repomd = try await fetch(repomdURL)
            } catch let error as HTTPStatusError where error.statusCode == 404 && index >= repositories.count - optional {
                continue
            }
            let text = try String(decoding: Data(contentsOf: repomd), as: UTF8.self)
            guard let primary = Self.primaryLocation(in: text), !primary.isEmpty, let primaryURL = URL(string: primary, relativeTo: base) else {
                throw KernelBootstrapError(repomdURL, "missing or invalid location href for primary RPM metadata")
            }
            let file = try await fetch(primaryURL.absoluteURL)
            try Self.scanPrimary(file, index: primaryURL.absoluteURL, base: base, names: names) { record in
                records[record.name, default: []].append(record)
            }
        }
        for group in kernels {
            guard let primary = records[group[0]]?.max(by: { PackageVersion.compareEVR($0.evr, $1.evr) < 0 }) else { continue }
            let companions = try group.dropFirst().map { name in
                guard let companion = records[name]?.first(where: { $0.evr == primary.evr }) else {
                    throw KernelBootstrapError(primary.url, "no matching \(name) for \(primary.name) \(primary.epoch):\(primary.version)-\(primary.release)")
                }
                return companion
            }
            return ([primary] + companions).map { record in
                KernelPackage(
                    name: record.name,
                    url: record.url,
                    record: nil,
                    isDependency: record.name != primary.name
                )
            }
        }
        throw KernelBootstrapError.kernelUnavailable(distribution.displayName)
    }

    private static func primaryLocation(in repomd: String) -> String? {
        guard let start = repomd.range(of: "<data type=\"primary\">"),
              let end = repomd.range(of: "</data>", range: start.upperBound ..< repomd.endIndex)
        else {
            return nil
        }
        return attribute("href", in: String(repomd[start.upperBound ..< end.lowerBound]))
    }

    private static func scanPrimary(_ file: URL, index: URL, base: URL, names: Set<String>, _ body: (RPMRecord) -> Void) throws {
        var lines: [String]?
        var inPackage = false
        try LineScanner.scan(file) { line in
            let text = trimmedStart(line)
            if text.starts(with: Array("<package ".utf8)) {
                inPackage = true
                lines = nil
                return
            }
            guard inPackage else { return }
            if text.starts(with: Array("</package>".utf8)) {
                inPackage = false
                if let current = lines, let record = try rpmRecord(current, index: index, base: base) {
                    body(record)
                }
                lines = nil
                return
            }
            if lines == nil, text.starts(with: Array("<name>".utf8)) {
                guard let name = element("name", in: String(decoding: text, as: UTF8.self)), !name.isEmpty else {
                    throw KernelBootstrapError(index, "malformed RPM <name> element")
                }
                if names.contains(name) {
                    lines = [String(decoding: text, as: UTF8.self)]
                } else {
                    inPackage = false
                }
                return
            }
            lines?.append(String(decoding: text, as: UTF8.self))
        }
    }

    private static func rpmRecord(_ lines: [String], index: URL, base: URL) throws -> RPMRecord? {
        var name: String?
        var arch: String?
        var version: (String, String, String)?
        var href: String?
        for line in lines {
            if line.hasPrefix("<name>") {
                name = element("name", in: line)
            } else if line.hasPrefix("<arch>") {
                arch = element("arch", in: line)
            } else if line.hasPrefix("<version "), let ver = attribute("ver", in: line), let rel = attribute("rel", in: line) {
                version = (attribute("epoch", in: line) ?? "0", ver, rel)
            } else if line.hasPrefix("<location ") {
                href = attribute("href", in: line)
            }
        }
        guard let name else { throw KernelBootstrapError(index, "missing RPM <name>") }
        guard let arch, !arch.isEmpty else { throw KernelBootstrapError(index, "\(name): missing RPM <arch>") }
        guard arch == "aarch64" else { return nil }
        guard let version, !version.1.isEmpty, !version.2.isEmpty else {
            throw KernelBootstrapError(index, "\(name): expected ver and rel attributes in RPM <version>")
        }
        guard let href, !href.isEmpty, let url = URL(string: href, relativeTo: base) else {
            throw KernelBootstrapError(index, "\(name): missing or invalid RPM location href")
        }
        return RPMRecord(name: name, epoch: version.0, version: version.1, release: version.2, url: url.absoluteURL)
    }

    private static func trimmedStart(_ line: UnsafeBufferPointer<UInt8>) -> UnsafeBufferPointer<UInt8> {
        var start = 0
        while start < line.count, line[start] == 0x20 || line[start] == 0x09 {
            start += 1
        }
        return UnsafeBufferPointer(rebasing: line[start...])
    }

    private static func attribute(_ name: String, in text: String) -> String? {
        guard let start = text.range(of: " \(name)=\""), let end = text[start.upperBound...].firstIndex(of: "\"") else { return nil }
        return String(text[start.upperBound ..< end])
    }

    private static func element(_ name: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(name)"),
              let close = text[open.upperBound...].firstIndex(of: ">"),
              let end = text.range(of: "</\(name)>", range: close ..< text.endIndex)
        else {
            return nil
        }
        return String(text[text.index(after: close) ..< end.lowerBound])
    }

    private func apk(_ repository: String, name: String, fetch: Fetch) async throws -> [KernelPackage] {
        guard let indexURL = URL(string: "\(repository)/aarch64/APKINDEX.tar.gz") else {
            throw KernelBootstrapError("Alpine: invalid APKINDEX URL derived from os-release VERSION_ID")
        }
        let file = try await fetch(indexURL)
        guard let index = try Self.archiveFile(named: "APKINDEX", in: file) else {
            throw KernelBootstrapError(indexURL, "archive has no APKINDEX entry")
        }
        let records = String(decoding: index, as: UTF8.self).components(separatedBy: "\n\n")
        guard let record = records.first(where: { $0.hasPrefix("P:\(name)\n") || $0.contains("\nP:\(name)\n") }) else {
            throw KernelBootstrapError.kernelUnavailable(distribution.displayName)
        }
        let fields = Self.apkFields(record)
        guard let version = fields["V"], !version.isEmpty, let url = URL(string: "\(repository)/aarch64/\(name)-\(version).apk") else {
            throw KernelBootstrapError(indexURL, "\(name): missing or invalid V field in APKINDEX")
        }
        return [KernelPackage(
            name: name,
            url: url,
            record: Data(record.trimmingCharacters(in: .newlines).utf8),
            isDependency: false
        )]
    }

    private static func apkFields(_ record: String) -> [String: String] {
        var fields: [String: String] = [:]
        for line in record.split(separator: "\n") where line.count > 2 && line.dropFirst().first == ":" {
            fields[String(line.prefix(1))] = String(line.dropFirst(2))
        }
        return fields
    }

    private func pacman(_ repository: String, name: String, fetch: Fetch) async throws -> [KernelPackage] {
        let databaseURL = URL(string: "\(repository)/core.db")!
        let file = try await fetch(databaseURL)
        let reader = try LinuxArchiveReader(contentsOf: file)
        while let path = try reader.next()?.name {
            guard path.hasPrefix("\(name)-"), path.hasSuffix("/desc") else { continue }
            let desc = try Self.pacmanSections(String(decoding: reader.readToEnd(), as: UTF8.self))
            guard let package = desc["NAME"]?.first else {
                throw KernelBootstrapError(databaseURL, "missing %NAME% in \(name)-*/desc")
            }
            guard package == name else { continue }
            guard let filename = desc["FILENAME"]?.first, let url = URL(string: "\(repository)/\(filename)") else {
                throw KernelBootstrapError(databaseURL, "\(name): missing or invalid %FILENAME% in desc")
            }
            return [KernelPackage(
                name: name,
                url: url,
                record: nil,
                isDependency: false
            )]
        }
        throw KernelBootstrapError.kernelUnavailable(distribution.displayName)
    }

    private static func pacmanSections(_ text: String) -> [String: [String]] {
        var sections: [String: [String]] = [:]
        var key: String?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.count > 2, line.hasPrefix("%"), line.hasSuffix("%") {
                key = String(line.dropFirst().dropLast())
                sections[key!] = []
            } else if line.isEmpty {
                key = nil
            } else if let key {
                sections[key]!.append(String(line))
            }
        }
        return sections
    }

    private func xbps(_ repository: String, architecture: String, meta: String, fetch: Fetch) async throws -> [KernelPackage] {
        guard let indexURL = URL(string: "\(repository)/\(architecture)-repodata") else {
            throw KernelBootstrapError("\(Self.xbpsDatabasePath): invalid repository architecture in base-files.architecture")
        }
        let file = try await fetch(indexURL)
        guard let index = try Self.archiveFile(named: "index.plist", in: file) else {
            throw KernelBootstrapError(indexURL, "archive has no index.plist entry")
        }
        guard let metaEntry = try Self.xbpsEntry(meta, in: index, source: indexURL) else {
            throw KernelBootstrapError.kernelUnavailable(distribution.displayName)
        }
        guard let dependencies = metaEntry["run_depends"] as? [String] else {
            throw KernelBootstrapError(indexURL, "index.plist: expected a string array at \(meta).run_depends")
        }
        let series = dependencies.compactMap { dependency -> String? in
            let name = dependency.prefix { $0 != ">" && $0 != "<" && $0 != "=" }
            return name.range(of: #"linux[0-9]+\.[0-9]+"#, options: [.regularExpression, .anchored]) == name.startIndex ..< name.endIndex ? String(name) : nil
        }
        guard let kernel = series.first else {
            throw KernelBootstrapError(indexURL, "index.plist: no linux<major>.<minor> dependency in \(meta).run_depends")
        }
        guard let kernelEntry = try Self.xbpsEntry(kernel, in: index, source: indexURL) else {
            throw KernelBootstrapError(indexURL, "index.plist: \(meta) depends on \(kernel), but its record is missing")
        }
        return try [(meta, metaEntry, false), (kernel, kernelEntry, true)].map { name, entry, isDependency in
            guard let pkgver = entry["pkgver"] as? String, !pkgver.isEmpty, let url = URL(string: "\(repository)/\(pkgver).\(architecture).xbps") else {
                throw KernelBootstrapError(indexURL, "index.plist: missing or invalid \(name).pkgver")
            }
            return try KernelPackage(
                name: name,
                url: url,
                record: PropertyListSerialization.data(fromPropertyList: entry, format: .xml, options: 0),
                isDependency: isDependency
            )
        }
    }

    private static func xbpsEntry(_ name: String, in index: Data, source: URL) throws -> [String: Any]? {
        guard let key = index.range(of: Data("\n\t<key>\(name)</key>".utf8)) else { return nil }
        guard let start = index.range(of: Data("\n\t<dict>".utf8), options: .anchored, in: key.upperBound ..< index.endIndex),
              let end = index.range(of: Data("\n\t</dict>".utf8), in: start.upperBound ..< index.endIndex)
        else {
            throw KernelBootstrapError(source, "index.plist: malformed dictionary for \(name)")
        }
        var plist = Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\">\n<dict>".utf8)
        plist.append(index[start.upperBound ..< end.lowerBound])
        plist.append(Data("\n</dict>\n</plist>\n".utf8))
        return try xbpsDictionary(plist, source: "\(source.diagnosticLocation): index.plist[\(name)]")
    }

    private static func xbpsDictionary(_ data: Data, source: String) throws -> [String: Any] {
        let plist: Any
        do {
            plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        } catch {
            throw CocoaError(.propertyListReadCorrupt, userInfo: [NSDebugDescriptionErrorKey: source, NSUnderlyingErrorKey: error])
        }
        guard let dictionary = plist as? [String: Any] else {
            throw KernelBootstrapError("\(source): expected a property list dictionary, got \(type(of: plist))")
        }
        return dictionary
    }

    private static func archiveFile(named name: String, in file: URL) throws -> Data? {
        let reader = try LinuxArchiveReader(contentsOf: file)
        while let path = try reader.next()?.name {
            if path == name || path == "./\(name)" {
                return try reader.readToEnd()
            }
        }
        return nil
    }

    private func registerDpkg(_ installed: [Installed], in builder: LinuxRootImageBuilder) throws {
        var status = try String(decoding: builder.requiredContents(of: "/var/lib/dpkg/status"), as: UTF8.self)
        var states = try builder.contents(of: "/var/lib/apt/extended_states").map { String(decoding: $0, as: UTF8.self) } ?? ""
        for item in installed {
            let metadata = item.contents.metadata
            guard let controlData = metadata["control"] else {
                throw KernelBootstrapError(item.package.url, "Debian package has no control file")
            }
            var control = String(decoding: controlData, as: UTF8.self).trimmingCharacters(in: .newlines)
            let fields = Self.controlFields(control)
            guard let name = fields["Package"], !name.isEmpty, let packageLine = control.range(of: "Package: \(name)") else {
                throw KernelBootstrapError(item.package.url, "control: missing or malformed Package field")
            }
            guard let architecture = fields["Architecture"], !architecture.isEmpty else {
                throw KernelBootstrapError(item.package.url, "control: missing Architecture field")
            }
            control.insert(contentsOf: "\nStatus: install ok unpacked", at: packageLine.upperBound)
            let conffiles = metadata["conffiles"].map { String(decoding: $0, as: UTF8.self) }?
                .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } ?? []
            if !conffiles.isEmpty {
                control += "\nConffiles:" + conffiles.map { "\n \($0) newconffile" }.joined()
            }
            if !status.isEmpty {
                status = status.trimmingCharacters(in: .newlines) + "\n\n"
            }
            status += control + "\n"
            if item.package.isDependency {
                if !states.isEmpty {
                    states = states.trimmingCharacters(in: .newlines) + "\n\n"
                }
                states += "Package: \(name)\nArchitecture: \(architecture)\nAuto-Installed: 1\n"
            }

            let infoName = fields["Multi-Arch"] == "same" ? "\(name):\(architecture)" : name
            let info = "/var/lib/dpkg/info/\(infoName)"
            let list = (["/."] + item.contents.entries.map(\.path).filter { $0 != "/" }).joined(separator: "\n") + "\n"
            try builder.write(Data(list.utf8), to: "\(info).list")
            for (member, data) in metadata where member != "control" {
                let executable = ["preinst", "postinst", "prerm", "postrm", "config"].contains(member)
                try builder.write(data, to: "\(info).\(member)", permissions: executable ? 0o755 : 0o644)
            }
        }
        try builder.write(Data(status.utf8), to: "/var/lib/dpkg/status")
        try builder.write(Data(states.utf8), to: "/var/lib/apt/extended_states")
    }

    private static func controlFields(_ control: String) -> [String: String] {
        var fields: [String: String] = [:]
        for line in control.split(separator: "\n") where !line.hasPrefix(" ") {
            if let colon = line.firstIndex(of: ":") {
                fields[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return fields
    }

    private func registerPacman(_ installed: [Installed], in builder: LinuxRootImageBuilder) throws {
        for item in installed {
            let metadata = item.contents.metadata
            guard let pkginfo = metadata[".PKGINFO"] else {
                throw KernelBootstrapError(item.package.url, "pacman package has no .PKGINFO file")
            }
            var info: [String: [String]] = [:]
            for line in String(decoding: pkginfo, as: UTF8.self).split(separator: "\n") where !line.hasPrefix("#") {
                let parts = line.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    info[parts[0].trimmingCharacters(in: .whitespaces), default: []].append(parts[1].trimmingCharacters(in: .whitespaces))
                }
            }
            guard let name = info["pkgname"]?.first, !name.isEmpty else {
                throw KernelBootstrapError(item.package.url, ".PKGINFO: missing pkgname")
            }
            guard let version = info["pkgver"]?.first, !version.isEmpty else {
                throw KernelBootstrapError(item.package.url, ".PKGINFO: missing pkgver")
            }
            let sections: [(String, [String]?)] = [
                ("NAME", [name]),
                ("VERSION", [version]),
                ("BASE", info["pkgbase"]),
                ("DESC", info["pkgdesc"]),
                ("URL", info["url"]),
                ("ARCH", info["arch"]),
                ("BUILDDATE", info["builddate"]),
                ("INSTALLDATE", [String(Int(Date().timeIntervalSince1970))]),
                ("PACKAGER", info["packager"]),
                ("SIZE", info["size"]),
                ("REASON", item.package.isDependency ? ["1"] : nil),
                ("GROUPS", info["group"]),
                ("LICENSE", info["license"]),
                ("VALIDATION", ["none"]),
                ("REPLACES", info["replaces"]),
                ("DEPENDS", info["depend"]),
                ("OPTDEPENDS", info["optdepend"]),
                ("CONFLICTS", info["conflict"]),
                ("PROVIDES", info["provides"]),
                ("XDATA", info["xdata"]),
            ]
            let desc = sections.compactMap { key, values -> String? in
                guard let values, !values.isEmpty else { return nil }
                return "%\(key)%\n" + values.joined(separator: "\n") + "\n\n"
            }.joined()
            let paths = item.contents.entries.filter { $0.path != "/" }.map { entry in
                String(entry.path.dropFirst()) + (entry.type == .directory ? "/" : "")
            }.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            let files = "%FILES%\n" + paths.map { "\($0)\n" }.joined() + "\n"
            let directory = "/var/lib/pacman/local/\(name)-\(version)"
            try builder.write(Data(desc.utf8), to: "\(directory)/desc")
            try builder.write(Data(files.utf8), to: "\(directory)/files")
            if let mtree = metadata[".MTREE"] {
                try builder.write(mtree, to: "\(directory)/mtree")
            }
            if let install = metadata[".INSTALL"] {
                try builder.write(install, to: "\(directory)/install")
            }
        }
    }

    private func registerAPK(_ installed: [Installed], in builder: LinuxRootImageBuilder) throws {
        var database = try String(decoding: builder.requiredContents(of: "/lib/apk/db/installed"), as: UTF8.self)
        var world = try String(decoding: builder.requiredContents(of: "/etc/apk/world"), as: UTF8.self)
        for item in installed {
            guard let record = item.package.record else {
                throw KernelBootstrapError(item.package.url, "missing APKINDEX record for \(item.package.name)")
            }
            var directories: [String] = []
            var files: [String: [String]] = [:]
            func directory(_ path: String) {
                if files[path] == nil {
                    directories.append(path)
                    files[path] = []
                }
            }
            for entry in item.contents.entries where entry.path != "/" {
                let path = String(entry.path.dropFirst())
                if entry.type == .directory {
                    directory(path)
                    if entry.permissions != 0o755 {
                        files[path]!.append("M:0:0:\(String(entry.permissions, radix: 8))")
                    }
                    continue
                }
                let parent = path.split(separator: "/").dropLast().joined(separator: "/")
                directory(parent)
                var lines = ["R:\(path.split(separator: "/").last!)"]
                let permissions = entry.type == .symbolicLink ? 0o777 : entry.permissions
                if permissions != 0o644 {
                    lines.append("a:0:0:\(String(permissions, radix: 8))")
                }
                if let sha1 = entry.sha1 {
                    lines.append("Z:Q1\(sha1.base64EncodedString())")
                }
                files[parent]!.append(contentsOf: lines)
            }
            var entry = String(decoding: record, as: UTF8.self)
            for path in directories {
                if !path.isEmpty {
                    entry += "\nF:\(path)"
                }
                for line in files[path]! {
                    entry += "\n\(line)"
                }
            }
            database = database.trimmingCharacters(in: .newlines)
            database += (database.isEmpty ? "" : "\n\n") + entry + "\n\n"
            if !world.split(separator: "\n").contains(Substring(item.package.name)) {
                world = world.trimmingCharacters(in: .newlines)
                world += (world.isEmpty ? "" : "\n") + item.package.name + "\n"
            }
        }
        try builder.write(Data(database.utf8), to: "/lib/apk/db/installed")
        try builder.write(Data(world.utf8), to: "/etc/apk/world")
    }

    private func registerXBPS(_ installed: [Installed], in builder: LinuxRootImageBuilder) throws {
        var database = try Self.xbpsDatabase(in: builder)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm 'UTC'"
        let installDate = formatter.string(from: Date())
        for item in installed {
            guard let record = item.package.record else {
                throw KernelBootstrapError(item.package.url, "missing XBPS index.plist record for \(item.package.name)")
            }
            let name = item.package.name
            let source = item.package.url.diagnosticLocation
            var entry = try Self.xbpsDictionary(record, source: "\(source): index.plist[\(name)]")
            entry["pkgname"] = name
            entry["repository"] = String(item.package.url.deletingLastPathComponent().absoluteString.dropLast())
            entry["install-date"] = installDate
            entry["state"] = "installed"
            if item.package.isDependency {
                entry["automatic-install"] = true
            }
            if let script = item.contents.metadata["INSTALL"] {
                entry["install-script"] = script
            }
            if let script = item.contents.metadata["REMOVE"] {
                entry["remove-script"] = script
            }
            if let files = item.contents.metadata["files.plist"],
               try !Self.xbpsDictionary(files, source: "\(source): files.plist").isEmpty
            {
                try builder.write(files, to: "/var/db/xbps/.\(name)-files.plist")
                entry["metafile-sha256"] = SHA256.hash(data: files).map { String(format: "%02x", $0) }.joined()
            }
            database[name] = entry
        }
        try builder.write(
            PropertyListSerialization.data(fromPropertyList: database, format: .xml, options: 0),
            to: Self.xbpsDatabasePath
        )
    }

    private static let xbpsDatabasePath = "/var/db/xbps/pkgdb-0.38.plist"

    private static func xbpsDatabase(in builder: LinuxRootImageBuilder) throws -> [String: Any] {
        try xbpsDictionary(builder.requiredContents(of: xbpsDatabasePath), source: xbpsDatabasePath)
    }
}

private nonisolated extension LinuxRootImageBuilder {
    func requiredContents(of path: String) throws -> Data {
        guard let data = try contents(of: path) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: path])
        }
        return data
    }
}

private nonisolated extension OSRelease {
    func field(_ keyPath: KeyPath<OSRelease, String?>, _ name: String) throws -> String {
        guard let value = self[keyPath: keyPath] else {
            throw KernelBootstrapError("os-release: missing or invalid \(name)")
        }
        return value
    }
}

private nonisolated enum LineScanner {
    static func scan(_ file: URL, _ body: (UnsafeBufferPointer<UInt8>) throws -> Void) throws {
        let reader = try LinuxArchiveReader(contentsOf: file)
        guard try reader.next() != nil else { return }
        var pending = Data()
        while true {
            let chunk = try reader.read(upToCount: 1 << 20)
            if chunk.isEmpty {
                try pending.withUnsafeBytes { raw in
                    let bytes = raw.bindMemory(to: UInt8.self)
                    if !bytes.isEmpty {
                        try body(bytes)
                    }
                }
                return
            }
            pending.append(chunk)
            let consumed = try pending.withUnsafeBytes { raw -> Int in
                let bytes = raw.bindMemory(to: UInt8.self)
                let base = bytes.baseAddress!
                var start = 0
                while start < bytes.count, let newline = memchr(base + start, 0x0A, bytes.count - start) {
                    let end = UnsafePointer(newline.assumingMemoryBound(to: UInt8.self)) - base
                    var line = UnsafeBufferPointer(rebasing: bytes[start ..< end])
                    if line.last == 0x0D {
                        line = UnsafeBufferPointer(rebasing: line.dropLast())
                    }
                    try body(line)
                    start = end + 1
                }
                return start
            }
            pending.removeSubrange(0 ..< consumed)
        }
    }
}

nonisolated enum PackageVersion {
    static func compareDebian(_ a: String, _ b: String) -> Int {
        func split(_ version: String) -> (Int, [UInt8], [UInt8]) {
            var rest = Substring(version)
            var epoch = 0
            if let colon = rest.firstIndex(of: ":") {
                epoch = Int(rest[..<colon])!
                rest = rest[rest.index(after: colon)...]
            }
            var revision = Substring("")
            if let dash = rest.lastIndex(of: "-") {
                revision = rest[rest.index(after: dash)...]
                rest = rest[..<dash]
            }
            return (epoch, Array(rest.utf8), Array(revision.utf8))
        }
        let (ea, ua, ra) = split(a)
        let (eb, ub, rb) = split(b)
        if ea != eb {
            return ea < eb ? -1 : 1
        }
        let upstream = compareDebianPart(ua, ub)
        return upstream != 0 ? upstream : compareDebianPart(ra, rb)
    }

    private static func compareDebianPart(_ a: [UInt8], _ b: [UInt8]) -> Int {
        func isDigit(_ c: UInt8) -> Bool {
            c >= 0x30 && c <= 0x39
        }
        func order(_ c: UInt8?) -> Int {
            guard let c else { return 0 }
            if isDigit(c) {
                return 0
            }
            if (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) {
                return Int(c)
            }
            if c == 0x7E {
                return -1
            }
            return Int(c) + 256
        }
        var i = 0
        var j = 0
        while i < a.count || j < b.count {
            while (i < a.count && !isDigit(a[i])) || (j < b.count && !isDigit(b[j])) {
                let ac = order(i < a.count ? a[i] : nil)
                let bc = order(j < b.count ? b[j] : nil)
                if ac != bc {
                    return ac < bc ? -1 : 1
                }
                i += 1
                j += 1
            }
            while i < a.count, a[i] == 0x30 {
                i += 1
            }
            while j < b.count, b[j] == 0x30 {
                j += 1
            }
            var difference = 0
            while i < a.count, isDigit(a[i]), j < b.count, isDigit(b[j]) {
                if difference == 0 {
                    difference = Int(a[i]) - Int(b[j])
                }
                i += 1
                j += 1
            }
            if i < a.count, isDigit(a[i]) {
                return 1
            }
            if j < b.count, isDigit(b[j]) {
                return -1
            }
            if difference != 0 {
                return difference < 0 ? -1 : 1
            }
        }
        return 0
    }

    static func compareEVR(_ x: (String, String, String), _ y: (String, String, String)) -> Int {
        for (p, q) in [(x.0, y.0), (x.1, y.1), (x.2, y.2)] {
            let result = compareRPM(p, q)
            if result != 0 {
                return result
            }
        }
        return 0
    }

    static func compareRPM(_ a: String, _ b: String) -> Int {
        if a == b {
            return 0
        }
        func isAlnum(_ c: UInt8) -> Bool {
            (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
        }
        func isDigit(_ c: UInt8) -> Bool {
            c >= 0x30 && c <= 0x39
        }
        var x = ArraySlice(a.utf8)
        var y = ArraySlice(b.utf8)
        while !x.isEmpty || !y.isEmpty {
            while let c = x.first, !isAlnum(c), c != 0x7E, c != 0x5E {
                x = x.dropFirst()
            }
            while let c = y.first, !isAlnum(c), c != 0x7E, c != 0x5E {
                y = y.dropFirst()
            }
            if x.first == 0x7E || y.first == 0x7E {
                if x.first != 0x7E {
                    return 1
                }
                if y.first != 0x7E {
                    return -1
                }
                x = x.dropFirst()
                y = y.dropFirst()
                continue
            }
            if x.first == 0x5E || y.first == 0x5E {
                if x.isEmpty {
                    return -1
                }
                if y.isEmpty {
                    return 1
                }
                if x.first != 0x5E {
                    return 1
                }
                if y.first != 0x5E {
                    return -1
                }
                x = x.dropFirst()
                y = y.dropFirst()
                continue
            }
            if x.isEmpty || y.isEmpty {
                break
            }
            let numeric = isDigit(x.first!)
            let predicate: (UInt8) -> Bool = numeric ? isDigit : { isAlnum($0) && !isDigit($0) }
            var p = x.prefix(while: predicate)
            var q = y.prefix(while: predicate)
            x = x.dropFirst(p.count)
            y = y.dropFirst(q.count)
            if q.isEmpty {
                return numeric ? 1 : -1
            }
            if numeric {
                p = p.drop { $0 == 0x30 }
                q = q.drop { $0 == 0x30 }
                if p.count != q.count {
                    return p.count < q.count ? -1 : 1
                }
            }
            if p != q {
                return p.lexicographicallyPrecedes(q) ? -1 : 1
            }
        }
        if x.isEmpty, y.isEmpty {
            return 0
        }
        return x.isEmpty ? -1 : 1
    }
}
