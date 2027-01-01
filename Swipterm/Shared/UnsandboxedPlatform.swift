#if DEBUG || SIDELOAD
    import Darwin
    import Foundation
    import os

    nonisolated enum UnsandboxedPlatform {
        #if os(macOS)
            static let isActive: Bool = {
                let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
                guard let symbol = dlsym(rtldDefault, "sandbox_check") else { return false }
                // Without an operation it returns whether any sandbox applies to the process.
                typealias SandboxCheck = @convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32
                return unsafeBitCast(symbol, to: SandboxCheck.self)(getpid(), nil, 0) == 0
            }()

            static func removeMemoryLimit() {}
        #else
            private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Swipterm", category: "platform")

            static let isActive = AppEntitlements.value(for: "com.apple.private.security.no-sandbox") as? Bool == true

            private static let settleQueue = DispatchQueue(label: "io.nekohasekai.swipterm.memorystatus", qos: .utility)

            /// XNU treats memlimit <= 0 as a reset to the entitled task limit (6 GB fatal with increased-memory-limit);
            /// MEMORYSTATUS_CMD_SET_JETSAM_HIGH_WATER_MARK (5) with INT32_MAX clears MEMORYSTATUS_MEMLIMIT_ATTR_FATAL on both active and inactive states.
            /// RunningBoard applies its initial launch and scene role RBJetsamProperties asynchronously after UIApplication notifications fire.
            static func removeMemoryLimit() {
                guard isActive else { return }
                applyUnlimitedHighWaterMark()
                settleQueue.asyncAfter(deadline: .now() + 1.0) {
                    applyUnlimitedHighWaterMark()
                }
            }

            private static func applyUnlimitedHighWaterMark() {
                let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
                guard let symbol = dlsym(rtldDefault, "memorystatus_control") else { return }
                typealias MemoryStatusControl = @convention(c) (UInt32, Int32, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
                let status = unsafeBitCast(symbol, to: MemoryStatusControl.self)(5, getpid(), UInt32(Int32.max), nil, 0)
                if status != 0 {
                    let code = errno
                    logger.error("memorystatus_control(MEMORYSTATUS_CMD_SET_JETSAM_HIGH_WATER_MARK) returned \(status): \(POSIXError.message(code), privacy: .public)")
                }
            }

            /// Package-manager installs bypass SpringBoard's first-launch wireless data prompt, leaving per-app data denied on China-region devices unless opened via CoreTelephony (com.apple.CommCenter.fine-grained: spi, data-allowed-write).
            static func allowNetworkAccess() {
                guard isActive, let bundleID = Bundle.main.bundleIdentifier else { return }
                DispatchQueue.global(qos: .utility).async {
                    guard let handle = dlopen("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony", RTLD_NOW),
                          let createSymbol = dlsym(handle, "_CTServerConnectionCreate"),
                          let copySymbol = dlsym(handle, "_CTServerConnectionCopyCellularUsagePolicy"),
                          let setSymbol = dlsym(handle, "_CTServerConnectionSetCellularUsagePolicy")
                    else { return }

                    typealias Create = @convention(c) (CFAllocator?, UnsafeRawPointer?, UnsafeRawPointer?) -> Unmanaged<AnyObject>?
                    typealias CopyPolicy = @convention(c) (AnyObject, CFString, UnsafeMutablePointer<Unmanaged<CFDictionary>?>) -> Int64
                    typealias SetPolicy = @convention(c) (AnyObject, CFString, CFDictionary) -> Int64

                    guard let connection = unsafeBitCast(createSymbol, to: Create.self)(kCFAllocatorDefault, nil, nil)?.takeRetainedValue() else {
                        return
                    }
                    let cellularKey = "kCTCellularDataUsagePolicy"
                    let wifiKey = "kCTWiFiDataUsagePolicy"
                    let alwaysAllow = "kCTCellularDataUsagePolicyAlwaysAllow"

                    var copied: Unmanaged<CFDictionary>?
                    if unsafeBitCast(copySymbol, to: CopyPolicy.self)(connection, bundleID as CFString, &copied) == 0,
                       let policy = copied?.takeRetainedValue() as? [String: Any],
                       policy[cellularKey] as? String == alwaysAllow,
                       policy[wifiKey] as? String == alwaysAllow
                    {
                        return
                    }
                    let wanted = [cellularKey: alwaysAllow, wifiKey: alwaysAllow] as CFDictionary
                    let status = unsafeBitCast(setSymbol, to: SetPolicy.self)(connection, bundleID as CFString, wanted)
                    if status != 0 {
                        logger.error("_CTServerConnectionSetCellularUsagePolicy(\(bundleID, privacy: .public)) returned \(status)")
                    }
                }
            }
        #endif
    }
#endif
