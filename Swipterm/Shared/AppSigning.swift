#if DEBUG || SIDELOAD
    import Foundation
    import MachO

    nonisolated enum AppSigning {
        static let teamIdentifier = profileTeamIdentifier ?? entitledTeamIdentifier

        static let signingCertificateSHA1: String? = executableSigningCertificateSHA1()

        static let profileCertificateSHA1s: [String] = embeddedProfile.certificates.map { sha1Hex($0) }

        static let requiredCertificateSHA1s: [String] = {
            var result: [String] = []
            if let signingCertificateSHA1 {
                result.append(signingCertificateSHA1)
            }
            for fingerprint in profileCertificateSHA1s where !result.contains(fingerprint) {
                result.append(fingerprint)
            }
            return result
        }()

        #if os(iOS)
            static let workerURL = Bundle.main.builtInPlugInsURL?.appendingPathComponent("DarwinWorker.appex")

            static let appGroups = AppEntitlements.value(for: appGroupsEntitlement) as? [String] ?? []

            static let workerAppGroups = workerURL.flatMap { Bundle(url: $0)?.executableURL }
                .flatMap(readEntitlements)?[appGroupsEntitlement] as? [String] ?? []

            /// The App Group that keeps the macOS containers.
            static let appGroup: (identifier: String, containerURL: URL)? = {
                let accessible = appGroups.compactMap { identifier in
                    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier).map { (identifier: identifier, containerURL: $0) }
                }
                let shared = accessible.filter { workerAppGroups.contains($0.identifier) }
                let candidates = shared.isEmpty ? accessible : shared
                let defaults = [baseAppGroupIdentifier, teamIdentifier.map { "\(baseAppGroupIdentifier).\($0)" }]
                let ordered = candidates.filter { defaults.contains($0.identifier) } + candidates.filter { !defaults.contains($0.identifier) }
                return ordered.first { MacOSStorage.hasContainers(in: $0.containerURL) } ?? ordered.first
            }()

            private static let baseAppGroupIdentifier = "group.io.nekohasekai.swipterm"
            private static let appGroupsEntitlement = "com.apple.security.application-groups"
        #endif

        private static let embeddedProfile: (teamIdentifier: String?, certificates: [Data]) = {
            #if os(iOS)
                guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
                      let data = try? Data(contentsOf: url),
                      let start = data.range(of: Data("<?xml".utf8)),
                      let end = data.range(of: Data("</plist>".utf8), in: start.upperBound ..< data.endIndex),
                      let plist = try? PropertyListSerialization.propertyList(
                          from: data[start.lowerBound ..< end.upperBound],
                          format: nil
                      ) as? [String: Any]
                else {
                    return (nil, [])
                }
                return (
                    (plist["TeamIdentifier"] as? [String])?.first,
                    plist["DeveloperCertificates"] as? [Data] ?? []
                )
            #else
                return (nil, [])
            #endif
        }()

        private static var profileTeamIdentifier: String? {
            embeddedProfile.teamIdentifier
        }

        private static var entitledTeamIdentifier: String? {
            #if os(macOS)
                let entitlement = "com.apple.application-identifier"
            #else
                let entitlement = "application-identifier"
            #endif
            guard let applicationIdentifier = AppEntitlements.value(for: entitlement) as? String,
                  let suffix = Bundle.main.bundleIdentifier.map({ ".\($0)" }),
                  applicationIdentifier.hasSuffix(suffix)
            else {
                return nil
            }
            return String(applicationIdentifier.dropLast(suffix.count))
        }

        private static func executableSigningCertificateSHA1() -> String? {
            guard let url = Bundle.main.executableURL,
                  let cms = readCodeSignatureBlob(from: url, slot: 0x10000, magic: 0xFADE_0B01)
            else {
                return nil
            }
            return extractLeafCertificateSHA1(fromCMS: cms)
        }

        #if os(iOS)
            private static func readEntitlements(from url: URL) -> [String: Any]? {
                guard let entitlements = readCodeSignatureBlob(from: url, slot: 5, magic: 0xFADE_7171) else { return nil }
                return try? PropertyListSerialization.propertyList(from: entitlements, format: nil) as? [String: Any]
            }
        #endif

        private static func readCodeSignatureBlob(from url: URL, slot: UInt32, magic blobMagic: UInt32) -> Data? {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            guard let sliceOffset = arm64SliceOffset(in: handle), let headerData = read(handle, at: sliceOffset, count: MemoryLayout<mach_header_64>.size) else { return nil }
            let magic = headerData.readLE(UInt32.self, at: 0)
            guard magic == MH_MAGIC_64 else { return nil }
            let ncmds = Int(headerData.readLE(UInt32.self, at: 16))
            let sizeofcmds = Int(headerData.readLE(UInt32.self, at: 20))
            guard sizeofcmds > 0, sizeofcmds <= 1024 * 1024,
                  let commands = read(handle, at: sliceOffset + UInt64(MemoryLayout<mach_header_64>.size), count: sizeofcmds)
            else {
                return nil
            }
            var offset = 0
            var signatureOffset: UInt32?
            var signatureSize: UInt32?
            for _ in 0 ..< ncmds {
                guard offset + 8 <= commands.count else { break }
                let cmd = commands.readLE(UInt32.self, at: offset)
                let cmdsize = Int(commands.readLE(UInt32.self, at: offset + 4))
                guard cmdsize >= 8, offset + cmdsize <= commands.count else { break }
                if cmd == UInt32(LC_CODE_SIGNATURE), cmdsize >= 16 {
                    signatureOffset = commands.readLE(UInt32.self, at: offset + 8)
                    signatureSize = commands.readLE(UInt32.self, at: offset + 12)
                    break
                }
                offset += cmdsize
            }
            guard let signatureOffset, let signatureSize, signatureSize >= 12, signatureSize <= 16 * 1024 * 1024,
                  let superBlob = read(handle, at: sliceOffset + UInt64(signatureOffset), count: Int(signatureSize))
            else {
                return nil
            }
            let csSuperBlobMagic: UInt32 = 0xFADE_0CC0
            guard superBlob.readBE(UInt32.self, at: 0) == csSuperBlobMagic else { return nil }
            let blobCount = Int(superBlob.readBE(UInt32.self, at: 8))
            guard 12 + blobCount * 8 <= superBlob.count else { return nil }
            for index in 0 ..< blobCount {
                let entryOffset = 12 + index * 8
                let slotType = superBlob.readBE(UInt32.self, at: entryOffset)
                let blobOffset = Int(superBlob.readBE(UInt32.self, at: entryOffset + 4))
                guard slotType == slot,
                      blobOffset >= 0, blobOffset + 8 <= superBlob.count,
                      superBlob.readBE(UInt32.self, at: blobOffset) == blobMagic
                else {
                    continue
                }
                let blobLength = Int(superBlob.readBE(UInt32.self, at: blobOffset + 4))
                guard blobLength > 8, blobOffset + blobLength <= superBlob.count else { return nil }
                return superBlob.subdata(in: (blobOffset + 8) ..< (blobOffset + blobLength))
            }
            return nil
        }

        private static func arm64SliceOffset(in handle: FileHandle) -> UInt64? {
            guard let magicData = read(handle, at: 0, count: 8) else { return nil }
            let magic = magicData.readBE(UInt32.self, at: 0)
            let count = Int(magicData.readBE(UInt32.self, at: 4))
            switch magic {
            case FAT_MAGIC:
                guard count > 0, count <= 32,
                      let arches = read(handle, at: 8, count: count * 20)
                else {
                    return nil
                }
                for index in 0 ..< count {
                    let base = index * 20
                    let cpuType = Int32(bitPattern: arches.readBE(UInt32.self, at: base))
                    if cpuType == CPU_TYPE_ARM64 {
                        return UInt64(arches.readBE(UInt32.self, at: base + 8))
                    }
                }
                return nil
            case FAT_MAGIC_64:
                guard count > 0, count <= 32,
                      let arches = read(handle, at: 8, count: count * 32)
                else {
                    return nil
                }
                for index in 0 ..< count {
                    let base = index * 32
                    let cpuType = Int32(bitPattern: arches.readBE(UInt32.self, at: base))
                    if cpuType == CPU_TYPE_ARM64 {
                        return arches.readBE(UInt64.self, at: base + 8)
                    }
                }
                return nil
            default:
                return 0
            }
        }

        private static func read(_ handle: FileHandle, at offset: UInt64, count: Int) -> Data? {
            do {
                try handle.seek(toOffset: offset)
                guard let data = try handle.read(upToCount: count), data.count == count else {
                    return nil
                }
                return data
            } catch {
                return nil
            }
        }

        private static let signedDataOID: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02]
        private static let subjectKeyIdentifierOID: [UInt8] = [0x55, 0x1D, 0x0E]

        private static func extractLeafCertificateSHA1(fromCMS cms: Data) -> String? {
            var input = DERReader(cms)
            guard var contentInfo = input.next(.sequence),
                  contentInfo.next(.objectIdentifier)?.bytes.elementsEqual(signedDataOID) == true,
                  var content = contentInfo.next(.context0),
                  var signedData = content.next(.sequence),
                  signedData.next(.integer) != nil,
                  signedData.next(.set) != nil,
                  signedData.next(.sequence) != nil,
                  let certificates = signedData.next(.context0)
            else {
                return nil
            }
            _ = signedData.next(.crls)
            guard var signerInfos = signedData.next(.set) else { return nil }
            while let signerInfo = signerInfos.next(.sequence) {
                guard let signer = SignerIdentifier(signerInfo) else { continue }
                var candidates = certificates
                while let certificate = candidates.nextElement() {
                    if signer.matches(certificate) {
                        return sha1Hex(certificate.encoding)
                    }
                }
            }
            return nil
        }

        private enum SignerIdentifier {
            case issuerAndSerialNumber(issuer: ArraySlice<UInt8>, serial: ArraySlice<UInt8>)
            case subjectKeyIdentifier(ArraySlice<UInt8>)

            init?(_ signerInfo: DERReader) {
                var signerInfo = signerInfo
                guard signerInfo.next(.integer) != nil else { return nil }
                if var identifier = signerInfo.next(.sequence) {
                    guard let issuer = identifier.next(.sequence),
                          let serial = identifier.next(.integer)
                    else { return nil }
                    self = .issuerAndSerialNumber(issuer: issuer.bytes, serial: serial.bytes)
                } else if let identifier = signerInfo.next(.subjectKeyIdentifier) {
                    self = .subjectKeyIdentifier(identifier.bytes)
                } else {
                    return nil
                }
            }

            func matches(_ certificate: DERReader.Element) -> Bool {
                var content = certificate.content
                guard certificate.tag == DERReader.Tag.sequence.rawValue,
                      var body = content.next(.sequence)
                else { return false }
                switch self {
                case let .issuerAndSerialNumber(issuer, serial):
                    _ = body.next(.version)
                    return body.next(.integer)?.bytes == serial
                        && body.next(.sequence) != nil
                        && body.next(.sequence)?.bytes == issuer
                case let .subjectKeyIdentifier(identifier):
                    while let field = body.nextElement() {
                        guard field.tag == DERReader.Tag.extensions.rawValue else { continue }
                        var wrapper = field.content
                        guard var extensions = wrapper.next(.sequence) else { return false }
                        while var item = extensions.next(.sequence) {
                            guard item.next(.objectIdentifier)?.bytes.elementsEqual(subjectKeyIdentifierOID) == true else { continue }
                            _ = item.next(.boolean)
                            guard var value = item.next(.octetString) else { return false }
                            return value.next(.octetString)?.bytes == identifier
                        }
                    }
                    return false
                }
            }
        }
    }

    private extension Data {
        nonisolated func readLE<T: FixedWidthInteger>(_: T.Type, at offset: Int) -> T {
            var value: T = 0
            _ = Swift.withUnsafeMutableBytes(of: &value) { destination in
                copyBytes(to: destination, from: offset ..< (offset + MemoryLayout<T>.size))
            }
            return T(littleEndian: value)
        }

        nonisolated func readBE<T: FixedWidthInteger>(_: T.Type, at offset: Int) -> T {
            var value: T = 0
            _ = Swift.withUnsafeMutableBytes(of: &value) { destination in
                copyBytes(to: destination, from: offset ..< (offset + MemoryLayout<T>.size))
            }
            return T(bigEndian: value)
        }
    }
#endif
