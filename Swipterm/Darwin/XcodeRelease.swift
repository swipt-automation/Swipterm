#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import SwiptermKit

    nonisolated struct XcodeRelease: Identifiable, Sendable {
        enum Channel: Hashable, Sendable {
            case release
            case releaseCandidate(Int)
            case beta(Int)
        }

        let number: String
        let build: String
        let channel: Channel
        let date: Date
        let archiveURL: URL
        let archiveSize: Int64
        let archiveDigest: String

        var id: String {
            switch channel {
            case .release: number
            case .releaseCandidate(1): "\(number)-rc"
            case let .releaseCandidate(revision): "\(number)-rc\(revision)"
            case .beta(1): "\(number)-beta"
            case let .beta(revision): "\(number)-beta\(revision)"
            }
        }

        var displayVersion: String {
            switch channel {
            case .release: number
            case .releaseCandidate(1): "\(number) RC"
            case let .releaseCandidate(revision): "\(number) RC \(revision)"
            case .beta(1): "\(number) beta"
            case let .beta(revision): "\(number) beta \(revision)"
            }
        }
    }

    nonisolated extension XcodeRelease {
        private struct Entry: Decodable {
            struct Version: Decodable {
                let number: String
                let build: String
                let release: Release
            }

            struct Release: Decodable {
                let release: Bool?
                let rc: Int?
                let beta: Int?

                var channel: Channel? {
                    if release == true {
                        .release
                    } else if let rc {
                        .releaseCandidate(rc)
                    } else if let beta {
                        .beta(beta)
                    } else {
                        nil
                    }
                }
            }

            struct Links: Decodable {
                let download: Download?
            }

            struct Download: Decodable {
                let url: URL
                let size: Int64?
                let architectures: [String]?
            }

            struct Checksums: Decodable {
                let sha1: String
            }

            struct Day: Decodable {
                let year: Int
                let month: Int
                let day: Int

                var date: Date {
                    Calendar(identifier: .gregorian).date(from: DateComponents(year: year, month: month, day: day))!
                }
            }

            let version: Version
            let date: Day
            let links: Links?
            let checksums: Checksums?

            /// The catalog lists architectures since Xcode 26, and Xcode is universal since 12.2.
            var supportsAppleSilicon: Bool {
                links?.download?.architectures?.contains("arm64")
                    ?? (version.number.compare("12.2", options: .numeric) != .orderedAscending)
            }
        }

        private static let catalogURL = URL(string: "https://xcodereleases.com/data.json")!

        /// The releases for Apple silicon from the newest to the oldest, with prereleases only of versions not released yet.
        static func available() async throws -> [XcodeRelease] {
            let (data, response) = try await HTTPClient.data(from: catalogURL)
            try response.requireSuccess()
            let entries: [Entry]
            do {
                entries = try JSONDecoder().decode([Entry].self, from: data)
            } catch {
                throw DarwinError(.catalogFailed, "Xcode release catalog (\(response.responseSummary)): \(error.diagnosticMessage)", underlying: error)
            }
            var releases: [XcodeRelease] = []
            for entry in entries {
                guard let channel = entry.version.release.channel,
                      let download = entry.links?.download,
                      let size = download.size,
                      let checksums = entry.checksums,
                      entry.supportsAppleSilicon
                else { continue }
                let release = XcodeRelease(
                    number: entry.version.number,
                    build: entry.version.build,
                    channel: channel,
                    date: entry.date.date,
                    archiveURL: download.url,
                    archiveSize: size,
                    archiveDigest: "sha1:\(checksums.sha1)"
                )
                if let index = releases.firstIndex(where: { $0.id == release.id }) {
                    if release.archiveSize < releases[index].archiveSize {
                        releases[index] = release
                    }
                } else if !releases.contains(where: { $0.number == release.number && $0.channel == .release }) {
                    releases.append(release)
                }
            }
            return releases
        }
    }

    extension DarwinXcode {
        nonisolated var displayName: String {
            "\(version) (\(build))"
        }
    }
#endif
