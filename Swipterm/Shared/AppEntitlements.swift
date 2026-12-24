#if DEBUG || SIDELOAD
    import Darwin
    import Foundation

    nonisolated enum AppEntitlements {
        static func value(for name: String) -> Any? {
            let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
            guard let createSymbol = dlsym(rtldDefault, "SecTaskCreateFromSelf"),
                  let copySymbol = dlsym(rtldDefault, "SecTaskCopyValueForEntitlement")
            else {
                return nil
            }
            typealias SecTaskCreate = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
            typealias SecTaskCopy = @convention(c) (CFTypeRef, CFString, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFTypeRef>?
            let create = unsafeBitCast(createSymbol, to: SecTaskCreate.self)
            let copy = unsafeBitCast(copySymbol, to: SecTaskCopy.self)
            guard let task = create(nil)?.takeRetainedValue() else {
                return nil
            }
            return copy(task, name as CFString, nil)?.takeRetainedValue()
        }
    }
#endif
