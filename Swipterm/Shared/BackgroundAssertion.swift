#if DEBUG || SIDELOAD
    import Foundation
    import ObjectiveC
    import os

    final class BackgroundAssertion {
        private struct Attribute {
            let domain: String
            let name: String
            let renewalInterval: TimeInterval?

            /// Grants unbounded background CPU, Jetsam band 100, Active base memory limit, background GPU access, and idle-sleep prevention without an expiration timer (LifecyclePolicy/DomainAttributes/com.apple.webkit.plist).
            static let mediaPlayback = Attribute(domain: "com.apple.webkit", name: "MediaPlayback", renewalInterval: nil)

            /// Requires no entitlement on iOS 27 and expires 300 seconds after each assertion is created (RunningBoard 24C5037i, LifecyclePolicy/DomainAttributes/com.apple.UnifiedAssetFramework.plist: StartPolicy Fixed, InvalidationDuration 300).
            static let assetAccess = Attribute(domain: "com.apple.UnifiedAssetFramework", name: "UAFAssetAccess", renewalInterval: 240)
        }

        private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Swipterm", category: "background")
        private static let retryInterval: TimeInterval = 15

        private static let attribute: Attribute? = {
            if UnsandboxedPlatform.isActive {
                return .mediaPlayback
            }
            guard #available(iOS 27, *) else { return nil }
            do {
                try Handle(processID: getpid(), attribute: .assetAccess) { _ in }.invalidate()
                return .assetAccess
            } catch {
                logger.info("UAFAssetAccess is unavailable: \(error, privacy: .public)")
                return nil
            }
        }()

        var onActiveChange: (() -> Void)?

        private let processID: pid_t
        private var isWanted = false
        private var handle: Handle?
        private var timer: Timer?

        init(processID: pid_t = getpid()) {
            self.processID = processID
        }

        var isActive: Bool {
            handle?.isValid == true
        }

        @discardableResult
        func setActive(_ wantsActive: Bool) -> Bool {
            isWanted = wantsActive
            if !wantsActive {
                timer?.invalidate()
                timer = nil
                handle?.invalidate()
                handle = nil
                UnsandboxedPlatform.removeMemoryLimit()
                return false
            }
            if !isActive, timer == nil {
                acquire()
            } else {
                UnsandboxedPlatform.removeMemoryLimit()
            }
            return isActive
        }

        private func acquire() {
            guard let attribute = Self.attribute else { return }
            timer?.invalidate()
            timer = nil
            let delay: TimeInterval?
            do {
                let next = try Handle(processID: processID, attribute: attribute) { [weak self] id in
                    DispatchQueue.main.async {
                        self?.handleInvalidation(id)
                    }
                }
                handle?.invalidate()
                handle = next
                delay = attribute.renewalInterval
            } catch {
                Self.logger.error("Couldn’t acquire \(attribute.name, privacy: .public): \(error, privacy: .public)")
                delay = Self.retryInterval
            }
            UnsandboxedPlatform.removeMemoryLimit()
            guard let delay else { return }
            let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.renew()
                }
            }
            timer.tolerance = 5
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        private func renew() {
            guard isWanted else { return }
            acquire()
            onActiveChange?()
        }

        private func handleInvalidation(_ id: ObjectIdentifier) {
            guard let handle, handle.id == id else { return }
            Self.logger.notice("The background assertion was invalidated")
            self.handle = nil
            renew()
        }

        private final class Handle {
            private typealias Invalidate = @convention(c) (AnyObject, Selector) -> Void
            private typealias IsValid = @convention(c) (AnyObject, Selector) -> Bool

            private struct Unavailable: LocalizedError {
                let errorDescription: String?
            }

            private static let framework = dlopen(
                "/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices",
                RTLD_NOW
            )

            private let object: AnyObject
            private let invalidateSelector: Selector
            private let invalidateMethod: Invalidate
            private let isValidSelector: Selector
            private let isValidMethod: IsValid

            init(processID: pid_t, attribute: Attribute, onInvalidate: @escaping @Sendable (ObjectIdentifier) -> Void) throws {
                guard Self.framework != nil,
                      let targetClass = NSClassFromString("RBSTarget"),
                      let attributeClass = NSClassFromString("RBSDomainAttribute"),
                      let assertionClass = NSClassFromString("RBSAssertion")
                else {
                    throw Unavailable(errorDescription: "RunningBoardServices is unavailable")
                }

                typealias Target = @convention(c) (AnyObject, Selector, Int32) -> Unmanaged<AnyObject>?
                typealias MakeAttribute = @convention(c) (AnyObject, Selector, AnyObject, AnyObject) -> Unmanaged<AnyObject>?
                typealias Allocate = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?
                typealias Initialize = @convention(c) (AnyObject, Selector, AnyObject, AnyObject, AnyObject) -> Unmanaged<AnyObject>?
                typealias InvalidationHandler = @Sendable @convention(block) (AnyObject, NSError?) -> Void
                typealias SetInvalidationHandler = @convention(c) (AnyObject, Selector, @escaping InvalidationHandler) -> Void
                typealias Acquire = @convention(c) (AnyObject, Selector, AutoreleasingUnsafeMutablePointer<NSError?>?) -> Bool

                let (targetSelector, targetIMP) = try Self.method(targetClass, "targetWithPid:", classMethod: true)
                let (attributeSelector, attributeIMP) = try Self.method(attributeClass, "attributeWithDomain:name:", classMethod: true)
                let (allocSelector, allocIMP) = try Self.method(assertionClass, "alloc", classMethod: true)
                let (initSelector, initIMP) = try Self.method(assertionClass, "initWithExplanation:target:attributes:")
                let (setHandlerSelector, setHandlerIMP) = try Self.method(assertionClass, "setInvalidationHandler:")
                let (acquireSelector, acquireIMP) = try Self.method(assertionClass, "acquireWithError:")
                let (invalidateSelector, invalidateIMP) = try Self.method(assertionClass, "invalidate")
                let (isValidSelector, isValidIMP) = try Self.method(assertionClass, "isValid")
                guard let target = unsafeBitCast(targetIMP, to: Target.self)(targetClass as AnyObject, targetSelector, processID)?.takeUnretainedValue(),
                      let domainAttribute = unsafeBitCast(attributeIMP, to: MakeAttribute.self)(
                          attributeClass as AnyObject,
                          attributeSelector,
                          attribute.domain as NSString,
                          attribute.name as NSString
                      )?.takeUnretainedValue(),
                      let allocated = unsafeBitCast(allocIMP, to: Allocate.self)(assertionClass as AnyObject, allocSelector)?.takeUnretainedValue(),
                      let object = unsafeBitCast(initIMP, to: Initialize.self)(
                          allocated,
                          initSelector,
                          "Swipterm container runtime" as NSString,
                          target,
                          [domainAttribute] as NSArray
                      )?.takeRetainedValue()
                else {
                    throw Unavailable(errorDescription: "RunningBoardServices returned no assertion")
                }

                unsafeBitCast(setHandlerIMP, to: SetInvalidationHandler.self)(object, setHandlerSelector) { assertion, _ in
                    onInvalidate(ObjectIdentifier(assertion))
                }
                var failure: NSError?
                guard unsafeBitCast(acquireIMP, to: Acquire.self)(object, acquireSelector, &failure) else {
                    throw failure ?? Unavailable(errorDescription: "RunningBoardServices denied the assertion")
                }
                self.object = object
                self.invalidateSelector = invalidateSelector
                invalidateMethod = unsafeBitCast(invalidateIMP, to: Invalidate.self)
                self.isValidSelector = isValidSelector
                isValidMethod = unsafeBitCast(isValidIMP, to: IsValid.self)
            }

            var id: ObjectIdentifier {
                ObjectIdentifier(object)
            }

            var isValid: Bool {
                isValidMethod(object, isValidSelector)
            }

            func invalidate() {
                invalidateMethod(object, invalidateSelector)
            }

            private static func method(_ type: AnyClass, _ name: String, classMethod: Bool = false) throws -> (Selector, IMP) {
                let selector = NSSelectorFromString(name)
                guard let method = classMethod ? class_getClassMethod(type, selector) : class_getInstanceMethod(type, selector) else {
                    throw Unavailable(errorDescription: "Missing \(NSStringFromClass(type)).\(name)")
                }
                return (selector, method_getImplementation(method))
            }
        }
    }
#endif
