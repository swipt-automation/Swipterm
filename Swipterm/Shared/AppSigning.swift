#if DEBUG || SIDELOAD
    import Foundation
    import MachO

    nonisolated enum AppSigning {
        private static let baseAppGroupIdentifier = "group.io.nekohasekai.swipterm"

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

        static let appGroup: (identifier: String, containerURL: URL)? = {
            let entitled = AppEntitlements.value(for: "com.apple.security.application-groups") as? [String] ?? []
            var candidates = [baseAppGroupIdentifier]
            if let teamIdentifier {
                candidates.append("\(baseAppGroupIdentifier).\(teamIdentifier)")
            }
            for identifier in candidates where entitled.contains(identifier) {
                if let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) {
                    return (identifier, containerURL)
                }
            }
            return nil
        }()

        private static let embeddedProfile: (teamIdentifier: String?, certificates: [Data]) = {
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
        }()

        private static var profileTeamIdentifier: String? {
            embeddedProfile.teamIdentifier
        }

        private static var entitledTeamIdentifier: String? {
            guard let applicationIdentifier = AppEntitlements.value(for: "application-identifier") as? String,
                  let suffix = Bundle.main.bundleIdentifier.map({ ".\($0)" }),
                  applicationIdentifier.hasSuffix(suffix)
            else {
                return nil
            }
            return String(applicationIdentifier.dropLast(suffix.count))
        }

        private static func executableSigningCertificateSHA1() -> String? {
            guard let url = Bundle.main.executableURL,
                  let cms = readCodeSignatureCMS(from: url)
            else {
                return nil
            }
            return extractLeafCertificateSHA1(fromCMS: cms)
        }

        private static func readCodeSignatureCMS(from url: URL) -> Data? {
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
            let csGenericBlobMagic: UInt32 = 0xFADE_0B01
            let csSlotSignatureSlot: UInt32 = 0x10000
            guard superBlob.readBE(UInt32.self, at: 0) == csSuperBlobMagic else { return nil }
            let blobCount = Int(superBlob.readBE(UInt32.self, at: 8))
            guard 12 + blobCount * 8 <= superBlob.count else { return nil }
            for index in 0 ..< blobCount {
                let entryOffset = 12 + index * 8
                let slotType = superBlob.readBE(UInt32.self, at: entryOffset)
                let blobOffset = Int(superBlob.readBE(UInt32.self, at: entryOffset + 4))
                guard slotType == csSlotSignatureSlot,
                      blobOffset >= 0, blobOffset + 8 <= superBlob.count,
                      superBlob.readBE(UInt32.self, at: blobOffset) == csGenericBlobMagic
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

        private static func extractLeafCertificateSHA1(fromCMS cms: Data) -> String? {
            var input = DERReader(cms)
            guard var contentInfo = input.next(.sequence),
                  contentInfo.next(.objectIdentifier) != nil,
                  var content = contentInfo.next(.version),
                  var signedData = content.next(.sequence),
                  signedData.next(.integer) != nil,
                  signedData.next(.set) != nil,
                  signedData.next(.sequence) != nil,
                  var certificates = signedData.next(.version)
            else {
                return nil
            }
            struct ParsedCert {
                let encoding: ArraySlice<UInt8>
                let issuer: ArraySlice<UInt8>
                let serial: ArraySlice<UInt8>
            }
            var certs: [ParsedCert] = []
            while let certElement = certificates.nextElement(.sequence) {
                var certBody = certElement.content
                guard var tbs = certBody.next(.sequence) else { continue }
                _ = tbs.next(.version)
                guard let serial = tbs.nextElement(.integer),
                      tbs.next(.sequence) != nil,
                      let issuer = tbs.nextElement(.sequence)
                else {
                    continue
                }
                certs.append(ParsedCert(encoding: certElement.encoding, issuer: issuer.encoding, serial: serial.encoding))
            }
            guard !certs.isEmpty else { return nil }

            // Optional [1] IMPLICIT crls before signerInfos SET.
            if signedData.bytes.first == 0xA1 {
                _ = signedData.next()
            }
            if var signerInfos = signedData.next(.set),
               var signerInfo = signerInfos.next(.sequence),
               signerInfo.next(.integer) != nil,
               var sid = signerInfo.next(.sequence),
               let signerIssuer = sid.nextElement(.sequence),
               let signerSerial = sid.nextElement(.integer),
               let match = certs.first(where: {
                   $0.issuer.elementsEqual(signerIssuer.encoding) && $0.serial.elementsEqual(signerSerial.encoding)
               })
            {
                return sha1Hex(match.encoding)
            }
            return sha1Hex(certs[0].encoding)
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
