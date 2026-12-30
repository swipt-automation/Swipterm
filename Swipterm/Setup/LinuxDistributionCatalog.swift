import Foundation
import Perception
import SwiftUI
import SwiptermKit

nonisolated enum LinuxDistribution: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case alma
    case alpine
    case alt
    case amazon
    case aosc
    case arch
    case artix
    case azure
    case centos
    case chimera
    case debian
    case devuan
    case fedora
    case gentoo
    case kali
    case mageia
    case nixos
    case openMandriva
    case openSUSE
    case openWrt
    case oracle
    case parrot
    case rhel
    case rocky
    case slackware
    case sles
    case ubuntu
    case void

    var id: String {
        rawValue
    }

    var displayName: String {
        switch self {
        case .alma: "AlmaLinux"
        case .alpine: "Alpine Linux"
        case .alt: "ALT Linux"
        case .amazon: "Amazon Linux"
        case .aosc: "AOSC OS"
        case .arch: "Arch Linux"
        case .artix: "Artix Linux"
        case .azure: "Azure Linux"
        case .centos: "CentOS Stream"
        case .chimera: "Chimera Linux"
        case .debian: "Debian"
        case .devuan: "Devuan"
        case .fedora: "Fedora"
        case .gentoo: "Gentoo"
        case .kali: "Kali Linux"
        case .mageia: "Mageia"
        case .nixos: "NixOS"
        case .openMandriva: "OpenMandriva"
        case .openSUSE: "openSUSE"
        case .openWrt: "OpenWrt"
        case .oracle: "Oracle Linux"
        case .parrot: "Parrot OS"
        case .rhel: "Red Hat Enterprise Linux"
        case .rocky: "Rocky Linux"
        case .slackware: "Slackware"
        case .sles: "SUSE Linux Enterprise"
        case .ubuntu: "Ubuntu"
        case .void: "Void Linux"
        }
    }

    var defaultContainerName: String {
        switch self {
        case .alma: "alma"
        case .alpine: "alpine"
        case .alt: "alt"
        case .amazon: "amazon"
        case .aosc: "aosc"
        case .arch: "arch"
        case .artix: "artix"
        case .azure: "azure"
        case .centos: "centos"
        case .chimera: "chimera"
        case .debian: "debian"
        case .devuan: "devuan"
        case .fedora: "fedora"
        case .gentoo: "gentoo"
        case .kali: "kali"
        case .mageia: "mageia"
        case .nixos: "nixos"
        case .openMandriva: "openmandriva"
        case .openSUSE: "opensuse"
        case .openWrt: "openwrt"
        case .oracle: "oracle"
        case .parrot: "parrot"
        case .rhel: "rhel"
        case .rocky: "rocky"
        case .slackware: "slackware"
        case .sles: "sles"
        case .ubuntu: "ubuntu"
        case .void: "void"
        }
    }

    var simplestreamsOSKey: String? {
        switch self {
        case .alma: "almalinux"
        case .alpine: "alpine"
        case .alt: "alt"
        case .arch: "archlinux"
        case .centos: "centos"
        case .debian: "debian"
        case .devuan: "devuan"
        case .fedora: "fedora"
        case .gentoo: "gentoo"
        case .kali: "kali"
        case .openSUSE: "opensuse"
        case .oracle: "oracle"
        case .rocky: "rockylinux"
        case .ubuntu: "ubuntu"
        case .void: "voidlinux"
        case .amazon, .aosc, .artix, .azure, .chimera, .mageia, .nixos, .openMandriva, .openWrt, .parrot, .rhel,
             .slackware, .sles: nil
        }
    }

    var catalogSource: LinuxDistributionCatalogSource {
        switch self {
        case .alma, .alpine, .alt, .arch, .centos, .debian, .devuan, .fedora, .gentoo, .kali, .openSUSE, .oracle, .rocky,
             .ubuntu, .void: .linuxContainers
        case .amazon: .amazon
        case .aosc: .aosc
        case .artix: .artix
        case .azure: .azure
        case .chimera: .chimera
        case .mageia: .mageia
        case .nixos: .nixos
        case .openMandriva: .openMandriva
        case .openWrt: .openWrt
        case .parrot: .parrot
        case .rhel: .rhel
        case .slackware: .slackware
        case .sles: .sles
        }
    }

    fileprivate var simplestreamsVariants: [String] {
        switch self {
        case .gentoo: ["openrc", "systemd"]
        case .void: ["default", "musl"]
        default: ["default"]
        }
    }

    static func fromSimplestreamsOS(_ os: String) -> LinuxDistribution? {
        let normalized = os.lowercased()
        return allCases.first { $0.simplestreamsOSKey == normalized }
    }

    fileprivate var imageServerURL: URL {
        switch self {
        case .amazon: URL(string: "https://cdn.amazonlinux.com/al2023/os-images")!
        case .aosc: URL(string: "https://releases.aosc.io")!
        case .artix: URL(string: "https://armtix.artixlinux.org")!
        case .chimera: URL(string: "https://repo.chimera-linux.org")!
        case .mageia: URL(string: "https://raw.githubusercontent.com")!
        case .nixos: URL(string: "https://hydra.nixos.org")!
        case .openWrt: URL(string: "https://downloads.openwrt.org")!
        case .slackware: URL(string: "https://slackware.uk/slackwarearm/slackwarearm-devtools/minirootfs/roots")!
        default: LinuxDistributionCatalogClient.simplestreamsServerURL
        }
    }

    fileprivate var unsupportedReleases: Set<String> {
        switch self {
        case .alma, .oracle, .rocky: ["8"]
        default: []
        }
    }
}

nonisolated enum LinuxDistributionCatalogSource: CaseIterable, Hashable, Sendable {
    case linuxContainers
    case amazon
    case aosc
    case artix
    case azure
    case chimera
    case mageia
    case nixos
    case openMandriva
    case openWrt
    case parrot
    case rhel
    case slackware
    case sles
}

nonisolated struct LinuxReleaseImage: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let distribution: LinuxDistribution
    let releaseKey: String
    let displayTitle: String
    let buildSerial: String
    let payload: Payload
    let sortRank: Int
    let isRecommended: Bool
    var channel: Channel?

    nonisolated enum Payload: Hashable, Codable, Sendable {
        case archive(URL)
        case image(OCIReference)
    }

    nonisolated enum Channel: String, Codable, Hashable, Sendable {
        case rolling
        case edge
        case testing
        case unstable
    }

    var localizedTitle: LocalizedStringKey? {
        switch channel {
        case .rolling: "Rolling"
        case .edge: "Edge"
        case .testing: "\(displayTitle) (Testing)"
        case .unstable: "\(displayTitle) (Unstable)"
        case nil: nil
        }
    }
}

@Perceptible
final class LinuxDistributionCatalogStore {
    enum LoadState: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    private(set) var releasesByDistribution: [LinuxDistribution: [LinuxReleaseImage]] = [:]
    private var loadStates: [LinuxDistributionCatalogSource: LoadState] = [:]

    @PerceptionIgnored private var tasks: [LinuxDistributionCatalogSource: Task<Void, Never>] = [:]

    func releases(for distribution: LinuxDistribution) -> [LinuxReleaseImage] {
        releasesByDistribution[distribution] ?? []
    }

    func defaultRelease(for distribution: LinuxDistribution) -> LinuxReleaseImage? {
        let releases = releases(for: distribution)
        return releases.first(where: \.isRecommended) ?? releases.first
    }

    func loadState(for distribution: LinuxDistribution) -> LoadState {
        loadStates[distribution.catalogSource] ?? .loading
    }

    func loadIfNeeded(for distribution: LinuxDistribution) async {
        let source = distribution.catalogSource
        if let task = tasks[source] {
            await task.value
            return
        }
        guard loadStates[source] != .loaded else { return }
        loadStates[source] = .loading
        let task = Task {
            do {
                let releases = try await LinuxDistributionCatalogClient.fetchReleases(source)
                for distribution in LinuxDistribution.allCases where distribution.catalogSource == source {
                    releasesByDistribution[distribution] = releases[distribution]
                }
                loadStates[source] = .loaded
            } catch {
                loadStates[source] = .failed(error.diagnosticMessage)
            }
            tasks[source] = nil
        }
        tasks[source] = task
        await task.value
    }
}

private nonisolated enum LinuxDistributionCatalogClient {
    static let simplestreamsServerURL = URL(string: "https://images.linuxcontainers.org")!

    private struct AOSCRecipe: Decodable {
        struct Variant: Decodable {
            let name: String
            let retro: Bool
            let tarballs: [Tarball]

            enum CodingKeys: String, CodingKey {
                case name = "name-tr"
                case retro
                case tarballs
            }
        }

        struct Tarball: Decodable {
            let arch: String
            let date: String
            let path: String
        }

        let variants: [Variant]
    }

    static func fetchReleases(_ source: LinuxDistributionCatalogSource) async throws -> [LinuxDistribution: [LinuxReleaseImage]] {
        let images: [LinuxReleaseImage]
        switch source {
        case .linuxContainers:
            images = try await fetchLXCIndex()
        case .amazon:
            images = try await fetchAmazon()
        case .aosc:
            images = try await fetchAOSC()
        case .artix:
            images = try await fetchArtix()
        case .chimera:
            images = try await fetchChimera()
        case .mageia:
            images = try await fetchMageia()
        case .nixos:
            images = try await fetchNixOS()
        case .openWrt:
            images = try await fetchOpenWrt()
        case .slackware:
            images = try await fetchSlackware()
        case .azure:
            let client = OCIRegistryClient()
            images = try await fetchOCIImages(ociVersions(.azure, repository: "mcr.microsoft.com/azurelinux/base/core", majors: 1, client: client), client: client)
        case .parrot:
            let client = OCIRegistryClient()
            images = try await fetchOCIImages(ociVersions(.parrot, repository: "docker.io/parrotsec/core", majors: 1, client: client), client: client)
        case .sles:
            let client = OCIRegistryClient()
            let releases = try await ociVersions(.sles, repository: "registry.suse.com/bci/bci-init", majors: 2, client: client) { major, minor in
                major == 15 ? "15 SP\(minor)" : "\(major).\(minor)"
            }
            images = try await fetchOCIImages(releases, client: client)
        case .openMandriva:
            images = try await fetchOCIImages([
                OCIRelease(distribution: .openMandriva, reference: "docker.io/openmandriva/minimal:rock", releaseKey: "rock", title: "Rock", sortRank: 3),
                OCIRelease(distribution: .openMandriva, reference: "docker.io/openmandriva/minimal:rolling", releaseKey: "rolling", title: "ROME", sortRank: 2, channel: .rolling),
                OCIRelease(distribution: .openMandriva, reference: "docker.io/openmandriva/minimal:cooker", releaseKey: "cooker", title: "Cooker", sortRank: 1, channel: .unstable),
            ], client: OCIRegistryClient())
        case .rhel:
            images = try await fetchOCIImages([
                OCIRelease(distribution: .rhel, reference: "registry.access.redhat.com/ubi10/ubi:latest", releaseKey: "10", title: "UBI 10", sortRank: 10),
                OCIRelease(distribution: .rhel, reference: "registry.access.redhat.com/ubi9/ubi:latest", releaseKey: "9", title: "UBI 9", sortRank: 9),
            ], client: OCIRegistryClient())
        }
        return Dictionary(grouping: images, by: \.distribution).mapValues { images in
            images.sorted { lhs, rhs in
                if lhs.sortRank != rhs.sortRank {
                    return lhs.sortRank > rhs.sortRank
                }
                return lhs.displayTitle.localizedStandardCompare(rhs.displayTitle) == .orderedDescending
            }
        }
    }

    private struct Document {
        let url: URL
        let statusCode: Int
        let data: Data

        var text: String { String(decoding: data, as: UTF8.self) }

        func invalid(_ detail: String, underlyingError: (any Error)? = nil) -> URLError {
            var info: [String: Any] = [
                NSURLErrorFailingURLErrorKey: url,
                NSDebugDescriptionErrorKey: "HTTP \(statusCode): \(detail)",
            ]
            info[NSUnderlyingErrorKey] = underlyingError
            return URLError(.cannotParseResponse, userInfo: info)
        }
    }

    private static func fetch(_ path: String, from server: URL) async throws -> Document {
        let url = server.appendingPathComponent(path, isDirectory: false)
        do {
            let (data, response) = try await HTTPClient.data(from: url)
            try response.requireSuccess()
            return Document(url: response.url ?? url, statusCode: response.statusCode, data: data)
        } catch let error as URLError where error.failingURL == nil {
            var info = (error as NSError).userInfo
            info[NSURLErrorFailingURLErrorKey] = url
            throw URLError(error.code, userInfo: info)
        }
    }

    private static func fetchLXCIndex() async throws -> [LinuxReleaseImage] {
        let index = try await fetch("meta/1.0/index-system", from: simplestreamsServerURL)
        var latestByID: [String: LinuxReleaseImage] = [:]
        for line in index.text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ";", omittingEmptySubsequences: false)
            guard fields.count >= 6, fields[2] == "arm64" else {
                continue
            }
            let os = String(fields[0])
            let release = String(fields[1])
            let variant = String(fields[3])
            let serial = String(fields[4])
            let directory = fields[5].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let distribution = LinuxDistribution.fromSimplestreamsOS(os),
                  distribution.simplestreamsVariants.contains(variant),
                  !distribution.unsupportedReleases.contains(release),
                  !serial.isEmpty,
                  !directory.isEmpty
            else {
                continue
            }
            let id = "\(os):\(release):arm64:\(variant)"
            if let existing = latestByID[id], existing.buildSerial >= serial {
                continue
            }
            let releaseKey = variant == "default" ? release : variant
            let label = formatReleaseLabel(distribution: distribution, release: releaseKey)
            latestByID[id] = LinuxReleaseImage(
                id: id,
                distribution: distribution,
                releaseKey: releaseKey,
                displayTitle: label.title,
                buildSerial: serial,
                payload: .archive(distribution.imageServerURL.appendingPathComponent("\(directory)/rootfs.tar.xz", isDirectory: false)),
                sortRank: label.rank,
                isRecommended: distribution == .ubuntu && release.lowercased() == "noble" || distribution == .void && variant == "default",
                channel: label.channel
            )
        }
        if latestByID.isEmpty {
            throw index.invalid("No supported arm64 images in the system index")
        }
        return Array(latestByID.values)
    }

    private static func fetchAOSC() async throws -> [LinuxReleaseImage] {
        let manifest = try await fetch("manifest/recipe.json", from: LinuxDistribution.aosc.imageServerURL)
        let recipe: AOSCRecipe
        do {
            recipe = try JSONDecoder().decode(AOSCRecipe.self, from: manifest.data)
        } catch {
            throw manifest.invalid("Invalid AOSC recipe", underlyingError: error)
        }
        guard let tarball = recipe.variants
            .first(where: { $0.name == "container-name" && !$0.retro })?
            .tarballs
            .filter({ $0.arch == "arm64" })
            .max(by: { $0.date < $1.date })
        else {
            throw manifest.invalid("No arm64 container tarball in the AOSC recipe")
        }
        return [LinuxReleaseImage(
            id: "aosc:container:arm64",
            distribution: .aosc,
            releaseKey: "current",
            displayTitle: "Rolling",
            buildSerial: tarball.date,
            payload: .archive(LinuxDistribution.aosc.imageServerURL.appendingPathComponent(tarball.path, isDirectory: false)),
            sortRank: 1000,
            isRecommended: true,
            channel: .rolling
        )]
    }

    private static func fetchArtix() async throws -> [LinuxReleaseImage] {
        let checksums = try await fetch("images/sha256sums", from: LinuxDistribution.artix.imageServerURL)
        let files = checksumFiles(in: checksums.text)
        var images: [LinuxReleaseImage] = []
        for (rank, (variant, title)) in [("s6", "s6"), ("dinit", "dinit"), ("openrc", "OpenRC"), ("runit", "runit")].enumerated() {
            let prefix = "armtix-\(variant)-"
            for file in files where file.hasPrefix(prefix) && file.hasSuffix(".tar.xz") {
                images.append(LinuxReleaseImage(
                    id: "artix:\(variant):arm64",
                    distribution: .artix,
                    releaseKey: variant,
                    displayTitle: title,
                    buildSerial: String(file.dropFirst(prefix.count).dropLast(".tar.xz".count)),
                    payload: .archive(LinuxDistribution.artix.imageServerURL.appendingPathComponent("images/\(file)", isDirectory: false)),
                    sortRank: rank,
                    isRecommended: variant == "runit"
                ))
            }
        }
        if images.isEmpty {
            throw checksums.invalid("No supported armtix images in the checksum list")
        }
        return images
    }

    private static func fetchChimera() async throws -> [LinuxReleaseImage] {
        let checksums = try await fetch("live/latest/sha256sums.txt", from: LinuxDistribution.chimera.imageServerURL)
        let prefix = "chimera-linux-aarch64-ROOTFS-"
        let suffix = "-full.tar.gz"
        guard let file = checksumFiles(in: checksums.text).first(where: { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }) else {
            throw checksums.invalid("No \(prefix)*\(suffix) in the checksum list")
        }
        let serial = String(file.dropFirst(prefix.count).dropLast(suffix.count))
        return [LinuxReleaseImage(
            id: "chimera:rootfs:arm64:full",
            distribution: .chimera,
            releaseKey: "current",
            displayTitle: "Rolling",
            buildSerial: serial,
            payload: .archive(LinuxDistribution.chimera.imageServerURL.appendingPathComponent("live/\(serial)/\(file)", isDirectory: false)),
            sortRank: 1000,
            isRecommended: true,
            channel: .rolling
        )]
    }

    private static func fetchNixOS() async throws -> [LinuxReleaseImage] {
        let date = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: Date())
        let year = date.year! % 100
        let latest = date.month! >= 12 ? (year, 11) : date.month! >= 6 ? (year, 5) : (year - 1, 11)
        let previous = latest.1 == 11 ? (latest.0, 5) : (latest.0 - 1, 11)
        let releases = ["unstable"] + [latest, previous].map { String(format: "%02d.%02d", $0, $1) }
        var builds: [String: Int] = [:]
        var missing: [String: HTTPStatusError] = [:]
        try await withThrowingTaskGroup(of: (String, Result<Int, HTTPStatusError>).self) { group in
            for release in releases {
                group.addTask {
                    do {
                        let build = try await fetchNixOSBuild(jobset: release == "unstable" ? release : "release-\(release)")
                        return (release, .success(build))
                    } catch let error as HTTPStatusError where error.statusCode == 404 {
                        return (release, .failure(error))
                    }
                }
            }
            for try await (release, result) in group {
                switch result {
                case let .success(build): builds[release] = build
                case let .failure(error): missing[release] = error
                }
            }
        }
        let stable = releases.dropFirst()
        let recommended = stable.first(where: { builds[$0] != nil })
        if recommended == nil, let error = stable.compactMap({ missing[$0] }).first {
            throw error
        }
        return releases.compactMap { release in
            builds[release].map { build in
                let isUnstable = release == "unstable"
                return LinuxReleaseImage(
                    id: "nixos:\(release):arm64",
                    distribution: .nixos,
                    releaseKey: release,
                    displayTitle: isUnstable ? "Unstable" : release,
                    buildSerial: String(build),
                    payload: .archive(LinuxDistribution.nixos.imageServerURL.appendingPathComponent("build/\(build)/download/1/nixos-\(release)-aarch64-linux.tar.xz", isDirectory: false)),
                    sortRank: isUnstable ? 1_000_000 : numericRank(release),
                    isRecommended: release == recommended,
                    channel: isUnstable ? .rolling : nil
                )
            }
        }
    }

    private static func fetchNixOSBuild(jobset: String) async throws -> Int {
        let job = try await fetch("job/nixos/\(jobset)/nixos.containerTarball.aarch64-linux/latest", from: LinuxDistribution.nixos.imageServerURL)
        guard job.url.deletingLastPathComponent().lastPathComponent == "build", let build = Int(job.url.lastPathComponent) else {
            throw job.invalid("Expected a Hydra build URL for \(jobset)")
        }
        return build
    }

    private static func fetchAmazon() async throws -> [LinuxReleaseImage] {
        let checksums = try await fetch("latest/container-arm64/SHA256SUMS", from: LinuxDistribution.amazon.imageServerURL)
        let prefix = "al2023-container-"
        let suffix = "-arm64.tar.xz"
        guard let file = checksumFiles(in: checksums.text).first(where: { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }) else {
            throw checksums.invalid("No \(prefix)*\(suffix) in the checksum list")
        }
        let version = String(file.dropFirst(prefix.count).dropLast(suffix.count))
        return [LinuxReleaseImage(
            id: "amazon:2023:arm64",
            distribution: .amazon,
            releaseKey: "2023",
            displayTitle: "2023",
            buildSerial: version,
            payload: .archive(LinuxDistribution.amazon.imageServerURL.appendingPathComponent("\(version)/container-arm64/\(file)", isDirectory: false)),
            sortRank: 2023,
            isRecommended: true
        )]
    }

    private static func fetchMageia() async throws -> [LinuxReleaseImage] {
        let server = LinuxDistribution.mageia.imageServerURL
        let library = try await fetch("docker-library/official-images/master/library/mageia", from: server)
        let stanzas = library.text.components(separatedBy: "\n\n").compactMap { stanza -> (tag: String, commit: String, directory: String)? in
            var fields: [String: String] = [:]
            for line in stanza.split(whereSeparator: \.isNewline) {
                guard let colon = line.firstIndex(of: ":") else { continue }
                fields[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            guard let tag = fields["Tags"]?.split(separator: ",").first?.trimmingCharacters(in: .whitespaces),
                  let commit = fields["GitCommit"],
                  let directory = fields["arm64v8-Directory"]
            else {
                return nil
            }
            return (tag, commit, directory)
        }
        let recommended = stanzas.map(\.tag).filter { Int($0) != nil }.max { numericRank($0) < numericRank($1) }
        let images = stanzas.map { stanza in
            let isCauldron = stanza.tag == "cauldron"
            return LinuxReleaseImage(
                id: "mageia:\(stanza.tag):arm64",
                distribution: .mageia,
                releaseKey: stanza.tag,
                displayTitle: isCauldron ? "Cauldron" : stanza.tag,
                buildSerial: stanza.commit,
                payload: .archive(server.appendingPathComponent("juanluisbaptiste/docker-brew-mageia/\(stanza.commit)/\(stanza.directory)/rootfs.tar.xz", isDirectory: false)),
                sortRank: isCauldron ? 0 : numericRank(stanza.tag),
                isRecommended: stanza.tag == recommended,
                channel: isCauldron ? .unstable : nil
            )
        }
        if images.isEmpty {
            throw library.invalid("No Mageia image with Tags, GitCommit and arm64v8-Directory")
        }
        return images
    }

    private static func fetchOpenWrt() async throws -> [LinuxReleaseImage] {
        let server = LinuxDistribution.openWrt.imageServerURL
        async let releaseIndex = fetch("releases/", from: server)
        async let snapshotInfo = fetch("snapshots/targets/armsr/armv8/version.buildinfo", from: server)
        let index = try await releaseIndex
        let version = links(in: index.text)
            .filter { link in
                let components = link.dropLast().split(separator: ".", omittingEmptySubsequences: false)
                return link.hasSuffix("/") && components.count == 3 && components.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
            }
            .map { String($0.dropLast()) }
            .max { $0.compare($1, options: .numeric) == .orderedAscending }
        guard let version else {
            throw index.invalid("No OpenWrt release directories in the index")
        }
        let series = version.split(separator: ".").prefix(2).joined(separator: ".")
        return try await [
            LinuxReleaseImage(
                id: "openwrt:\(series):arm64",
                distribution: .openWrt,
                releaseKey: series,
                displayTitle: series,
                buildSerial: version,
                payload: .archive(server.appendingPathComponent(
                    "releases/\(version)/targets/armsr/armv8/openwrt-\(version)-armsr-armv8-rootfs.tar.gz",
                    isDirectory: false
                )),
                sortRank: numericRank(version),
                isRecommended: true
            ),
            LinuxReleaseImage(
                id: "openwrt:snapshot:arm64",
                distribution: .openWrt,
                releaseKey: "snapshot",
                displayTitle: "Snapshot",
                buildSerial: snapshotInfo.text.trimmingCharacters(in: .whitespacesAndNewlines),
                payload: .archive(server.appendingPathComponent("snapshots/targets/armsr/armv8/openwrt-armsr-armv8-rootfs.tar.gz", isDirectory: false)),
                sortRank: 0,
                isRecommended: false,
                channel: .unstable
            ),
        ]
    }

    private static func fetchSlackware() async throws -> [LinuxReleaseImage] {
        let server = LinuxDistribution.slackware.imageServerURL
        let details = try await fetch("slackaarch64-current-miniroot_details.txt", from: server)
        let prefix = "slackaarch64-current-miniroot_"
        let suffix = ".tar.xz"
        guard let file = checksumFiles(in: details.text).first(where: { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }) else {
            throw details.invalid("No \(prefix)*\(suffix) in the miniroot details")
        }
        return [LinuxReleaseImage(
            id: "slackware:current:arm64",
            distribution: .slackware,
            releaseKey: "current",
            displayTitle: "Current",
            buildSerial: String(file.dropFirst(prefix.count).dropLast(suffix.count)),
            payload: .archive(server.appendingPathComponent(String(file), isDirectory: false)),
            sortRank: 1000,
            isRecommended: true,
            channel: .rolling
        )]
    }

    private struct OCIRelease {
        let distribution: LinuxDistribution
        let reference: String
        let releaseKey: String
        let title: String
        let sortRank: Int
        var channel: LinuxReleaseImage.Channel?
    }

    private static func fetchOCIImages(_ releases: [OCIRelease], client: OCIRegistryClient) async throws -> [LinuxReleaseImage] {
        let recommended = releases.map(\.sortRank).max()
        return try await withThrowingTaskGroup(of: LinuxReleaseImage.self) { group in
            for release in releases {
                group.addTask {
                    let reference = try OCIReference(parsing: release.reference)
                    let digest = try await client.latestDigest(of: reference)
                    return try LinuxReleaseImage(
                        id: "\(release.distribution.rawValue):\(release.releaseKey):arm64",
                        distribution: release.distribution,
                        releaseKey: release.releaseKey,
                        displayTitle: release.title,
                        buildSerial: digest,
                        payload: .image(OCIReference(parsing: "\(reference)@\(digest)")),
                        sortRank: release.sortRank,
                        isRecommended: release.sortRank == recommended,
                        channel: release.channel
                    )
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
    }

    private static func ociVersions(
        _ distribution: LinuxDistribution,
        repository: String,
        majors: Int,
        client: OCIRegistryClient,
        title: (_ major: Int, _ minor: Int) -> String = { "\($0).\($1)" }
    ) async throws -> [OCIRelease] {
        let tags = try await client.tags(of: OCIReference(parsing: repository))
        var latest: [Int: Int] = [:]
        for tag in tags {
            let parts = tag.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
                  let major = Int(parts[0]), let minor = Int(parts[1])
            else {
                continue
            }
            latest[major] = max(latest[major] ?? minor, minor)
        }
        if latest.isEmpty {
            throw URLError(.cannotParseResponse, userInfo: [NSDebugDescriptionErrorKey: "\(repository): no major.minor tags"])
        }
        return latest.sorted { $0.key > $1.key }.prefix(majors).map { major, minor in
            OCIRelease(
                distribution: distribution,
                reference: "\(repository):\(major).\(minor)",
                releaseKey: String(major),
                title: title(major, minor),
                sortRank: major * 100 + minor
            )
        }
    }

    private static func links(in html: String) -> [String] {
        html.components(separatedBy: "href=\"").dropFirst().compactMap { $0.components(separatedBy: "\"").first }
    }

    private static func checksumFiles(in text: String) -> [Substring] {
        text.split(whereSeparator: \.isNewline).compactMap { $0.split(whereSeparator: \.isWhitespace).last }
    }

    private static func formatReleaseLabel(
        distribution: LinuxDistribution,
        release: String
    ) -> (title: String, rank: Int, channel: LinuxReleaseImage.Channel?) {
        let lowered = release.lowercased()
        switch distribution {
        case .ubuntu:
            switch lowered {
            case "resolute": return ("26.04 LTS (Resolute)", 26040, nil)
            case "stonking": return ("26.10 (Stonking)", 26030, nil)
            case "noble": return ("24.04 LTS (Noble)", 24040, nil)
            case "jammy": return ("22.04 LTS (Jammy)", 22040, nil)
            case "focal": return ("20.04 LTS (Focal)", 20040, nil)
            default: return (release.capitalized, numericRank(release), nil)
            }
        case .debian:
            switch lowered {
            case "trixie": return ("13 (Trixie)", 1300, nil)
            case "bookworm": return ("12 (Bookworm)", 1200, nil)
            case "bullseye": return ("11 (Bullseye)", 1100, nil)
            case "forky": return ("Forky", 1250, .testing)
            case "sid": return ("Sid", 1240, .unstable)
            default: return (release.capitalized, numericRank(release), nil)
            }
        case .devuan:
            switch lowered {
            case "excalibur": return ("6 (Excalibur)", 600, nil)
            case "daedalus": return ("5 (Daedalus)", 500, nil)
            case "chimaera": return ("4 (Chimaera)", 400, nil)
            default: return (release.capitalized, numericRank(release), nil)
            }
        case .alpine:
            if lowered == "edge" {
                return ("Edge", 100, .edge)
            }
            return (release, numericRank(release) + 1000, nil)
        case .centos:
            if lowered.hasSuffix("-stream") {
                let major = release.replacingOccurrences(of: "-Stream", with: "", options: .caseInsensitive)
                return (major, numericRank(major) + 1000, nil)
            }
            return (release, numericRank(release), nil)
        case .openSUSE:
            if lowered == "tumbleweed" {
                return ("Tumbleweed", 2000, nil)
            }
            return ("Leap \(release)", numericRank(release) + 1000, nil)
        case .alt:
            if lowered == "sisyphus" {
                return ("Sisyphus", 0, .unstable)
            }
            return (release, numericRank(release) + 1000, nil)
        case .gentoo:
            return lowered == "systemd" ? ("systemd", 1, nil) : ("OpenRC", 2, nil)
        case .void:
            return lowered == "musl" ? ("musl", 1, nil) : ("glibc", 2, nil)
        case .arch, .kali:
            if lowered == "current" {
                return ("Rolling", 1000, .rolling)
            }
            return (release, numericRank(release), nil)
        case .alma, .amazon, .aosc, .artix, .azure, .chimera, .fedora, .mageia, .nixos, .openMandriva, .openWrt, .oracle,
             .parrot, .rhel, .rocky, .slackware, .sles:
            return (release, numericRank(release), nil)
        }
    }

    private static func numericRank(_ text: String) -> Int {
        let parts = text
            .split { !$0.isNumber }
            .compactMap { Int($0) }
        guard let major = parts.first else { return 0 }
        let minor = parts.count > 1 ? parts[1] : 0
        return major * 100 + minor
    }
}
