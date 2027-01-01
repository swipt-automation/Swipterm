import CoreLocation
import Foundation
import SwiptermKit
#if os(iOS)
    import Perception
    import UIKit
#endif

extension HostLocation {
    nonisolated enum Accuracy: String, Comparable, Sendable {
        case reduced
        case threeKilometers = "3km"
        case kilometer = "1km"
        case hundredMeters = "100m"
        case tenMeters = "10m"
        case best
        case navigation = "nav"

        init?(argument: String) {
            if argument == "navigation" {
                self = .navigation
                return
            }
            self.init(rawValue: argument)
        }

        private var rank: Int {
            switch self {
            case .reduced: 0
            case .threeKilometers: 1
            case .kilometer: 2
            case .hundredMeters: 3
            case .tenMeters: 4
            case .best: 5
            case .navigation: 6
            }
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rank < rhs.rank
        }

        var coreLocationValue: CLLocationAccuracy {
            switch self {
            case .reduced: kCLLocationAccuracyReduced
            case .threeKilometers: kCLLocationAccuracyThreeKilometers
            case .kilometer: kCLLocationAccuracyKilometer
            case .hundredMeters: kCLLocationAccuracyHundredMeters
            case .tenMeters: kCLLocationAccuracyNearestTenMeters
            case .best: kCLLocationAccuracyBest
            case .navigation: kCLLocationAccuracyBestForNavigation
            }
        }

        var requiresFullAccuracy: Bool {
            self >= .tenMeters
        }

        var targetHorizontalAccuracy: CLLocationAccuracy? {
            switch self {
            case .reduced, .threeKilometers: nil
            case .kilometer: 1500
            case .hundredMeters: 250
            case .tenMeters, .best, .navigation: 100
            }
        }
    }
}

#if os(iOS)
    @Perceptible
    final class HostLocation: NSObject {
        nonisolated enum Failure: OperationFailure {
            case authorizationDenied
            case foregroundRequired
            case alwaysAuthorizationRequired
            case timedOut

            var errorCode: String {
                switch self {
                case .authorizationDenied: OperationError.Code.permissionDenied.rawValue
                case .foregroundRequired: OperationError.Code.missingPrecondition.rawValue
                case .alwaysAuthorizationRequired: OperationError.Code.permissionDenied.rawValue
                case .timedOut: "location_timeout"
                }
            }

            var errorDescription: String? {
                switch self {
                case .authorizationDenied:
                    "location access is denied"
                case .foregroundRequired:
                    "location authorization must be granted while Swipterm is in the foreground"
                case .alwaysAuthorizationRequired:
                    "starting location updates in the background requires Always authorization"
                case .timedOut:
                    "timed out waiting for location"
                }
            }
        }

        private struct Lease {
            let accuracy: Accuracy?
            let startedAt: Date
            let handler: (Result<(CLLocation, CLAccuracyAuthorization), any Error>) -> Void
        }

        private final class SingleRequest {
            var leaseID: UUID?
            var fallbackTask: Task<Void, Never>?
            var timeoutTask: Task<Void, Never>?
            var bestCandidate: (CLLocation, CLAccuracyAuthorization)?
            var continuation: CheckedContinuation<(CLLocation, CLAccuracyAuthorization), any Error>?
        }

        private static let precisePurposeKey = "PreciseLocation"
        private static let recentFixAge: TimeInterval = 10
        private static let refinementTimeout: TimeInterval = 5
        private static let requestTimeout: TimeInterval = 15

        private(set) var authorization: CLAuthorizationStatus
        private(set) var accuracyAuthorization: CLAccuracyAuthorization
        private(set) var isKeepingBackgroundAlive = false {
            didSet {
                guard isKeepingBackgroundAlive != oldValue else { return }
                onBackgroundKeepAliveChange?()
            }
        }

        var isPresentingDeniedAlert = false
        @PerceptionIgnored var onBackgroundKeepAliveChange: (() -> Void)?

        @PerceptionIgnored private let manager = CLLocationManager()
        @PerceptionIgnored private let settings: AppSettings
        #if DEBUG || SIDELOAD
            @PerceptionIgnored private let backgroundAssertion = BackgroundAssertion()
            @PerceptionIgnored private var caffeinateCommands = 0
        #endif
        @PerceptionIgnored private var isUpdating = false
        @PerceptionIgnored private var isContainerActive = false
        @PerceptionIgnored private var requestedAlwaysUpgrade = false
        @PerceptionIgnored private var authorizationWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        @PerceptionIgnored private var leases: [UUID: Lease] = [:]
        @PerceptionIgnored private var singleRequests: [UUID: SingleRequest] = [:]

        init(settings: AppSettings) {
            self.settings = settings
            authorization = manager.authorizationStatus
            accuracyAuthorization = manager.accuracyAuthorization
            super.init()
            manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
            manager.distanceFilter = CLLocationDistanceMax
            manager.pausesLocationUpdatesAutomatically = false
            manager.delegate = self
            #if DEBUG || SIDELOAD
                backgroundAssertion.onActiveChange = { [weak self] in
                    self?.reconcile()
                }
            #endif
        }

        func updateContainerActive(_ isActive: Bool) {
            guard isContainerActive != isActive else { return }
            isContainerActive = isActive
            reconcile()
        }

        #if DEBUG || SIDELOAD
            func holdBackgroundAssertion(_ invocation: HostCommandInvocation) async throws -> Int32 {
                try await withBackgroundAssertion {
                    guard backgroundAssertion.isActive else {
                        if let error = backgroundAssertion.lastError { throw error }
                        return 1
                    }
                    try await invocation.standardOutput.write(Data("+".utf8))
                    _ = try await invocation.standardInput.read()
                    return 0
                }
            }

            func withBackgroundAssertion<Result>(_ body: () async throws -> Result) async rethrows -> Result {
                caffeinateCommands += 1
                reconcile()
                defer {
                    caffeinateCommands -= 1
                    reconcile()
                }
                return try await body()
            }
        #endif

        #if !DEBUG && !SIDELOAD
            func setCaffeinateEnabled(_ isEnabled: Bool) throws {
                try settings.setCaffeinateEnabled(isEnabled)
                reconcile()
            }

            func enableCaffeinateFromCommand() async throws {
                try setCaffeinateEnabled(true)
                try await requestAuthorizationIfNeeded()
                if let failure = authorizationFailure {
                    throw failure
                }
            }
        #endif

        func prepareAccess(accuracy: Accuracy?) async throws {
            try await requestAuthorizationIfNeeded()
            if let failure = authorizationFailure {
                throw failure
            }
            if authorization == .authorizedWhenInUse, UIApplication.shared.applicationState != .background {
                requestAlwaysIfNeeded()
            }
            if let accuracy,
               accuracy.requiresFullAccuracy,
               accuracyAuthorization == .reducedAccuracy,
               UIApplication.shared.applicationState != .background
            {
                try await manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: Self.precisePurposeKey)
                accuracyAuthorization = manager.accuracyAuthorization
            }
        }

        func addLease(
            accuracy: Accuracy?,
            handler: @escaping (Result<(CLLocation, CLAccuracyAuthorization), any Error>) -> Void
        ) -> UUID {
            let id = UUID()
            let startedAt = Date()
            leases[id] = Lease(
                accuracy: accuracy,
                startedAt: startedAt,
                handler: handler
            )
            reconcile()
            if let cached = manager.location,
               cached.horizontalAccuracy >= 0,
               abs(cached.timestamp.timeIntervalSince(startedAt)) <= Self.recentFixAge
            {
                handler(.success((cached, accuracyAuthorization)))
            }
            return id
        }

        func removeLease(_ id: UUID) {
            guard leases.removeValue(forKey: id) != nil else { return }
            reconcile()
        }

        func nextLocation(accuracy: Accuracy?) async throws -> (CLLocation, CLAccuracyAuthorization) {
            let requestID = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let request = SingleRequest()
                    request.continuation = continuation
                    request.timeoutTask = Task {
                        try? await Task.sleep(seconds: Self.requestTimeout)
                        guard !Task.isCancelled else { return }
                        if let candidate = singleRequests[requestID]!.bestCandidate {
                            completeSingleRequest(requestID, with: .success(candidate))
                        } else {
                            completeSingleRequest(requestID, with: .failure(Failure.timedOut))
                        }
                    }
                    singleRequests[requestID] = request
                    let leaseID = addLease(accuracy: accuracy) { result in
                        switch result {
                        case let .success((location, accuracyAuth)):
                            if self.satisfiesTargetAccuracy(location, requested: accuracy) {
                                self.completeSingleRequest(requestID, with: .success((location, accuracyAuth)))
                                return
                            }
                            let active = self.singleRequests[requestID]!
                            if let current = active.bestCandidate {
                                if location.horizontalAccuracy < current.0.horizontalAccuracy {
                                    active.bestCandidate = (location, accuracyAuth)
                                }
                            } else {
                                active.bestCandidate = (location, accuracyAuth)
                                active.fallbackTask = Task {
                                    try? await Task.sleep(seconds: Self.refinementTimeout)
                                    guard !Task.isCancelled else { return }
                                    self.completeSingleRequest(requestID, with: .success(self.singleRequests[requestID]!.bestCandidate!))
                                }
                            }
                        case let .failure(error):
                            self.completeSingleRequest(requestID, with: .failure(error))
                        }
                    }
                    if let active = singleRequests[requestID] {
                        active.leaseID = leaseID
                    } else {
                        removeLease(leaseID)
                    }
                }
            } onCancel: {
                Task { @MainActor in
                    self.completeSingleRequest(requestID, with: .failure(CancellationError()))
                }
            }
        }

        private func completeSingleRequest(
            _ id: UUID,
            with result: Result<(CLLocation, CLAccuracyAuthorization), any Error>
        ) {
            guard let request = singleRequests.removeValue(forKey: id) else { return }
            request.fallbackTask?.cancel()
            request.timeoutTask?.cancel()
            if let leaseID = request.leaseID {
                removeLease(leaseID)
            }
            request.continuation!.resume(with: result)
        }

        func satisfiesTargetAccuracy(_ location: CLLocation, requested: Accuracy?) -> Bool {
            guard accuracyAuthorization == .fullAccuracy else {
                return true
            }
            let effective = requested ?? .best
            guard let target = effective.targetHorizontalAccuracy else {
                return true
            }
            return location.horizontalAccuracy <= target
        }

        func reconcile() {
            let inBackground = UIApplication.shared.applicationState == .background
            let caffeinateWantsUpdate = settings.isCaffeinateEnabled && isContainerActive
            var usesBackgroundAssertion = false
            #if DEBUG || SIDELOAD
                usesBackgroundAssertion = backgroundAssertion.setActive(caffeinateWantsUpdate || caffeinateCommands > 0)
            #endif
            let locationCaffeinate = caffeinateWantsUpdate && !usesBackgroundAssertion
            if locationCaffeinate, !inBackground {
                switch authorization {
                case .notDetermined:
                    manager.requestWhenInUseAuthorization()
                case .authorizedWhenInUse:
                    requestAlwaysIfNeeded()
                default:
                    break
                }
            }

            let wantsUpdate = locationCaffeinate || !leases.isEmpty
            let hasAuthorization = authorization == .authorizedAlways || authorization == .authorizedWhenInUse
            let canStart = hasAuthorization && (authorization == .authorizedAlways || isUpdating || !inBackground)

            guard wantsUpdate, canStart else {
                if isUpdating {
                    manager.stopUpdatingLocation()
                    isUpdating = false
                }
                if manager.allowsBackgroundLocationUpdates {
                    manager.allowsBackgroundLocationUpdates = false
                }
                #if DEBUG || SIDELOAD
                    isKeepingBackgroundAlive = backgroundAssertion.isActive
                #else
                    isKeepingBackgroundAlive = false
                #endif
                return
            }

            var accuracies: [Accuracy] = leases.values.map { lease in
                lease.accuracy ?? (accuracyAuthorization == .fullAccuracy ? .best : .reduced)
            }
            if locationCaffeinate {
                accuracies.append(.threeKilometers)
            }
            let accuracyValue = accuracies.max()!.coreLocationValue
            let distanceFilter: CLLocationDistance = leases.isEmpty ? CLLocationDistanceMax : kCLDistanceFilterNone

            if manager.desiredAccuracy != accuracyValue {
                manager.desiredAccuracy = accuracyValue
            }
            if manager.distanceFilter != distanceFilter {
                manager.distanceFilter = distanceFilter
            }
            if !manager.allowsBackgroundLocationUpdates {
                manager.allowsBackgroundLocationUpdates = true
            }
            if !isUpdating {
                manager.startUpdatingLocation()
                isUpdating = true
            }
            isKeepingBackgroundAlive = true
        }

        private func requestAlwaysIfNeeded() {
            guard !requestedAlwaysUpgrade else { return }
            requestedAlwaysUpgrade = true
            manager.requestAlwaysAuthorization()
        }

        private var authorizationFailure: Failure? {
            switch authorization {
            case .authorizedAlways:
                nil
            case .authorizedWhenInUse:
                UIApplication.shared.applicationState == .background && !isKeepingBackgroundAlive ? .alwaysAuthorizationRequired : nil
            default:
                .authorizationDenied
            }
        }

        private func requestAuthorizationIfNeeded() async throws {
            guard authorization == .notDetermined else { return }
            guard UIApplication.shared.applicationState != .background else {
                throw Failure.foregroundRequired
            }
            manager.requestWhenInUseAuthorization()
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    authorizationWaiters[id] = continuation
                }
            } onCancel: {
                Task { @MainActor in
                    self.authorizationWaiters.removeValue(forKey: id)?.resume()
                }
            }
            try Task.checkCancellation()
        }

        private func handleAuthorizationUpdate() {
            let wasNotDetermined = authorization == .notDetermined
            authorization = manager.authorizationStatus
            accuracyAuthorization = manager.accuracyAuthorization
            if authorization != .notDetermined {
                let waiters = authorizationWaiters
                authorizationWaiters.removeAll()
                for waiter in waiters.values {
                    waiter.resume()
                }
            }
            if authorization == .denied || authorization == .restricted {
                failLeases(Failure.authorizationDenied)
                if wasNotDetermined {
                    isPresentingDeniedAlert = true
                }
            }
            reconcile()
        }

        private func handleLocations(_ locations: [CLLocation]) {
            guard !leases.isEmpty else { return }
            let currentAccuracyAuth = manager.accuracyAuthorization
            accuracyAuthorization = currentAccuracyAuth
            for location in locations where location.horizontalAccuracy >= 0 {
                let snapshot = leases
                for (_, lease) in snapshot where location.timestamp.timeIntervalSince(lease.startedAt) >= -Self.recentFixAge {
                    lease.handler(.success((location, currentAccuracyAuth)))
                }
            }
        }

        private func handleError(_ error: any Error) {
            if let clError = error as? CLError {
                switch clError.code {
                case .locationUnknown:
                    return
                case .denied:
                    failLeases(Failure.authorizationDenied)
                    reconcile()
                    return
                default:
                    break
                }
            }
            failLeases(error)
            reconcile()
        }

        private func failLeases(_ failure: any Error) {
            let activeLeases = Array(leases.values)
            leases.removeAll()
            for lease in activeLeases {
                lease.handler(.failure(failure))
            }
        }
    }

    extension HostLocation: CLLocationManagerDelegate {
        nonisolated func locationManagerDidChangeAuthorization(_: CLLocationManager) {
            MainActor.assumeIsolated {
                handleAuthorizationUpdate()
            }
        }

        nonisolated func locationManager(_: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
            MainActor.assumeIsolated {
                handleLocations(locations)
            }
        }

        nonisolated func locationManager(_: CLLocationManager, didFailWithError error: any Error) {
            MainActor.assumeIsolated {
                handleError(error)
            }
        }
    }
#else
    final class HostLocation {
        init(settings _: AppSettings) {}

        func updateContainerActive(_: Bool) {}

        func holdBackgroundAssertion(_ invocation: HostCommandInvocation) async throws -> Int32 {
            try await invocation.standardOutput.write(Data("+".utf8))
            _ = try await invocation.standardInput.read()
            return 0
        }

        func withBackgroundAssertion<Result>(_ body: () async throws -> Result) async rethrows -> Result {
            try await body()
        }
    }
#endif
