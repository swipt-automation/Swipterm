#if DEBUG || SIDELOAD
    import Perception
    import SwiftUI
    import SwipDebugKit
    import SwiptermDarwin
    import SwiptermKit
    import UIKit
    import UniformTypeIdentifiers

    private enum DeviceRoute: Hashable {
        case swipDebugSetup
    }

    private enum DeviceSheet: Identifiable {
        case beacon
        case pin

        var id: Self { self }
    }

    @MainActor
    @Perceptible
    private final class DevicePairingPrompt: PromptChannel {
        struct Challenge: Equatable {
            let deviceName: String
            let lastAttemptIncorrect: Bool
            let throttleSeconds: Int
        }

        private(set) var challenge: Challenge?
        @PerceptionIgnored private var continuation: CheckedContinuation<String, any Error>?

        @MainActor
        func requestCode(_ request: CodePromptRequest) async throws -> CodePromptResponse {
            challenge = Challenge(
                deviceName: request.title,
                lastAttemptIncorrect: request.incorrect,
                throttleSeconds: request.throttleSeconds
            )
            let pin = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation = $0 }
            } onCancel: {
                Task { @MainActor in self.resume(with: .failure(CancellationError())) }
            }
            return .code(pin)
        }

        func submit(_ pin: String) {
            resume(with: .success(pin))
        }

        private func resume(with result: Result<String, any Error>) {
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    private struct DevicePairing {
        let prompt: DevicePairingPrompt
        let task: Task<Void, Never>
    }

    struct DevicesPanel: View {
        let store: DeviceStore

        @Environment(\.appServices) private var services
        @State private var path: [DeviceRoute] = []
        @State private var isBeaconing = false
        @State private var pairing: DevicePairing?
        @State private var unpairTarget: ManagedDevice?
        @State private var isImporting = false
        @State private var exportedPairingURL: URL?
        @State private var isExporting = false
        @State private var alert: AlertState?

        var body: some View {
            WithPerceptionTracking {
                let selfDevice = store.selfDevice
                let externalDevices = store.externalDevices
                let availableDevices = externalDevices.filter { $0.connectionState != .unavailable }
                let unavailableDevices = externalDevices.filter { $0.connectionState == .unavailable }
                let hasSelfSection = DeviceStore.supportsDirectRemoted || DeviceStore.supportsSelfDeviceViaSwipDebug
                NavigationStackCompat(path: $path) {
                    Group {
                        if !hasSelfSection, externalDevices.isEmpty {
                            ContentUnavailableViewCompat(title: "No Devices", systemImage: "iphone")
                        } else {
                            List {
                                if hasSelfSection {
                                    Section("This Device") {
                                        SelfDeviceRow(
                                            device: selfDevice,
                                            isIdentifying: store.isIdentifyingSelf,
                                            needsSwipDebugSetup: selfDevice == nil && store.needsSwipDebugSetup,
                                            path: $path
                                        )
                                    }
                                }
                                if !availableDevices.isEmpty {
                                    Section("Available (device)") {
                                        ForEach(availableDevices, content: deviceRow)
                                    }
                                }
                                if !unavailableDevices.isEmpty {
                                    Section("Unavailable") {
                                        ForEach(unavailableDevices, content: deviceRow)
                                    }
                                }
                            }
                            .listStyle(.insetGrouped)
                        }
                    }
                    .navigationTitle("Devices")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Menu {
                                Button {
                                    isBeaconing = true
                                } label: {
                                    Label("Pair Nearby Device…", systemImage: "antenna.radiowaves.left.and.right")
                                }
                                .disabled(pairing != nil)
                                Button {
                                    isImporting = true
                                } label: {
                                    Label("Import Pairing File", systemImage: "square.and.arrow.down")
                                }
                            } label: {
                                Label("Add", systemImage: "plus")
                            }
                        }
                    }
                    .navigationDestinationCompat(for: DeviceRoute.self, path: $path) { route in
                        switch route {
                        case .swipDebugSetup:
                            SwipDebugSetupView(
                                purpose: DeviceStore.swipDebugPurpose,
                                onAuthorized: {
                                    if path.last == .swipDebugSetup {
                                        path.removeLast()
                                    }
                                    services.jit.swipDebugAuthorizationChanged(true)
                                    Task { await store.identifySelfDevice(swipDebugAuthorized: true) }
                                },
                                onBlocked: { _ in
                                    services.jit.swipDebugAuthorizationChanged(false)
                                }
                            )
                        }
                    }
                }
                .sheet(item: Binding<DeviceSheet?> {
                    if isBeaconing {
                        return .beacon
                    }
                    return pairing?.prompt.challenge == nil ? nil : .pin
                } set: { sheet in
                    guard sheet == nil else { return }
                    if isBeaconing {
                        isBeaconing = false
                    } else {
                        pairing?.task.cancel()
                    }
                }) { sheet in
                    switch sheet {
                    case .beacon:
                        DeviceBeaconingView(
                            store: store,
                            onPairDevice: { device in
                                isBeaconing = false
                                pair(device)
                            },
                            onFinished: {
                                isBeaconing = false
                            }
                        )
                        .presentationDetentsCompat([.large], dragIndicator: .visible)
                    case .pin:
                        if let pairing {
                            PairingPINView(prompt: pairing.prompt, onCancel: pairing.task.cancel)
                                .presentationDetentsCompat([.medium, .large], dragIndicator: .visible)
                        }
                    }
                }
                .fileImporter(isPresented: $isImporting, allowedContentTypes: [.item]) { result in
                    importPairing(result)
                }
                .fileMoverCompat(isPresented: $isExporting, file: exportedPairingURL) { result in
                    switch result {
                    case .success:
                        discardExportedPairing()
                    case let .failure(error):
                        discardExportedPairing()
                        alert = AlertState(String(localized: "Couldn’t Export Pairing File"), errorMessage: error.diagnosticMessage)
                    }
                } onCancellation: {
                    discardExportedPairing()
                }
                .confirmationDialog(
                    "Remove \(unpairTarget?.name ?? "")?",
                    isPresented: Binding { unpairTarget != nil } set: { if !$0 { unpairTarget = nil } },
                    titleVisibility: .visible,
                    presenting: unpairTarget
                ) { device in
                    Button("Remove", role: .destructive) {
                        unpair(device)
                    }
                }
                .alert($alert)
                .task {
                    await store.identifySelfDevice()
                }
                .onChangeCompat(of: store.localNetworkDenied, initial: true) { denied in
                    if denied, !isBeaconing {
                        store.localNetworkDenied = false
                        alert = .noLocalNetworkAccess
                    }
                }
                .onChangeCompat(of: store.managerFailure != nil, initial: true) { hasFailure in
                    if hasFailure, let failure = store.managerFailure {
                        store.clearManagerFailure()
                        alert = AlertState(String(localized: "Couldn’t Start Device Manager"), errorMessage: failure.diagnosticMessage)
                    }
                }
                .onChangeCompat(of: store.selfDeviceFailure != nil, initial: true) { hasFailure in
                    if hasFailure, let failure = store.selfDeviceFailure {
                        store.clearSelfDeviceFailure()
                        alert = selfDeviceAlert(failure)
                    }
                }
                .onDisappear {
                    if !isExporting {
                        discardExportedPairing()
                    }
                }
            }
        }

        private func deviceRow(_ device: ManagedDevice) -> some View {
            let isBusy = store.busyDevices.contains(device.udid) || device.authState == .manualPairingInProgress
            let isPaired = device.authState == .authenticated
            return DeviceRow(
                device: device,
                isBusy: isBusy,
                isPairingDisabled: pairing != nil,
                awaitingConsent: store.awaitingConsentDevices.contains(device.udid)
            ) {
                pair(device)
            }
            .swipeActions(allowsFullSwipe: false) {
                if isPaired {
                    Button("Remove", role: .destructive) {
                        unpairTarget = device
                    }
                    .disabled(isBusy)
                    if device.hasPairingRecord {
                        Button("Export") {
                            exportPairing(device)
                        }
                        .tint(.blue)
                        .disabled(isBusy)
                    }
                }
            }
            .contextMenu {
                if isPaired {
                    if device.hasPairingRecord {
                        Button {
                            exportPairing(device)
                        } label: {
                            Label("Export Pairing File", systemImage: "square.and.arrow.up")
                        }
                        .disabled(isBusy)
                    }
                    Button(role: .destructive) {
                        unpairTarget = device
                    } label: {
                        Label("Remove", systemImage: "xmark.circle")
                    }
                    .disabled(isBusy)
                }
            }
        }

        private func selfDeviceAlert(_ failure: any Error) -> AlertState {
            var actions: [AlertState.Action] = []
            if store.selfDevice == nil {
                actions.append(.init(label: String(localized: "Retry"), role: nil) {
                    Task { await store.identifySelfDevice() }
                })
            } else if let error = failure as? SwipDebugError, error.requiresSetup {
                actions.append(.init(label: String(localized: "Set Up"), role: nil) {
                    if path.last != .swipDebugSetup {
                        path.append(.swipDebugSetup)
                    }
                })
            }
            return AlertState(String(localized: "Unable to Connect"), errorMessage: failure.diagnosticMessage, actions: actions)
        }

        private func pair(_ device: ManagedDevice) {
            guard pairing == nil, !store.busyDevices.contains(device.udid) else { return }
            let prompt = DevicePairingPrompt()
            let task = Task {
                defer { pairing = nil }
                do {
                    _ = try await services.perform(DevicePairOperation.self, input: .init(selector: device.udid), prompt: prompt)
                } catch is CancellationError {
                } catch let error as DarwinError where error.code == .localNetworkDenied {
                    alert = .noLocalNetworkAccess
                } catch {
                    alert = AlertState(String(localized: "Unable to Pair"), errorMessage: error.diagnosticMessage)
                }
            }
            pairing = DevicePairing(prompt: prompt, task: task)
        }

        private func unpair(_ device: ManagedDevice) {
            Task {
                do {
                    _ = try await services.perform(DeviceUnpairOperation.self, input: .init(selector: device.udid))
                } catch {
                    alert = AlertState(String(localized: "Failed to Remove Device"), errorMessage: error.diagnosticMessage)
                }
            }
        }

        private func importPairing(_ result: Result<URL, any Error>) {
            Task {
                do {
                    let url = try result.get()
                    let data = try url.withSecurityScopedAccess { try Data(contentsOf: url) }
                    _ = try await services.perform(DeviceImportOperation.self, input: .init(sourcePath: nil, rawData: data))
                } catch {
                    alert = AlertState(String(localized: "Couldn’t Import Pairing File"), errorMessage: error.diagnosticMessage)
                }
            }
        }

        private func exportPairing(_ device: ManagedDevice) {
            discardExportedPairing()
            Task {
                do {
                    let exported = try await services.perform(
                        DeviceExportOperation.self,
                        input: .init(selector: device.udid, destinationPath: nil)
                    )
                    let directory = FileManager.default.temporaryDirectory
                        .appendingPathComponent("SwiptermPairing", isDirectory: true)
                        .appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let fileURL = directory.appendingPathComponent("\(device.udid).plist")
                    try exported.data.write(to: fileURL, options: .atomic)
                    exportedPairingURL = fileURL
                    isExporting = true
                } catch {
                    discardExportedPairing()
                    alert = AlertState(String(localized: "Couldn’t Export Pairing File"), errorMessage: error.diagnosticMessage)
                }
            }
        }

        private func discardExportedPairing() {
            guard let url = exportedPairingURL else { return }
            exportedPairingURL = nil
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }

    private struct SelfDeviceRow: View {
        let device: ManagedDevice?
        let isIdentifying: Bool
        let needsSwipDebugSetup: Bool
        @Binding var path: [DeviceRoute]

        var body: some View {
            if needsSwipDebugSetup {
                NavigationLinkCompat(value: DeviceRoute.swipDebugSetup, path: $path) {
                    row
                }
            } else {
                row
            }
        }

        private var row: some View {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: device?.name ?? UIDevice.current.name)
                        .lineLimit(1)
                    Group {
                        if needsSwipDebugSetup {
                            Text("SwipDebug Required")
                        } else if let detail = device?.subtitle {
                            Text(verbatim: detail)
                        }
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if device == nil, isIdentifying, !needsSwipDebugSetup {
                    ProgressView()
                }
            }
        }
    }

    private struct DeviceRow: View {
        let device: ManagedDevice
        let isBusy: Bool
        let isPairingDisabled: Bool
        let awaitingConsent: Bool
        let onPair: () -> Void

        var body: some View {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: device.name)
                        .lineLimit(1)
                    if let detail = device.subtitle {
                        Text(verbatim: detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if isBusy {
                    if awaitingConsent {
                        Text("Pairing Required")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .layoutPriority(1)
                    }
                    ProgressView()
                } else if device.connectionState != .unavailable && device.authState == .unauthenticated {
                    Button("Pair", action: onPair)
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .disabled(isPairingDisabled)
                }
            }
        }
    }

    private struct PairingPINView: View {
        let prompt: DevicePairingPrompt
        let onCancel: () -> Void

        @State private var pin = ""
        @FocusState private var isFocused: Bool

        private static let retryFormatter: DateComponentsFormatter = {
            let formatter = DateComponentsFormatter()
            formatter.unitsStyle = .full
            return formatter
        }()

        var body: some View {
            WithPerceptionTracking {
                let challenge = prompt.challenge
                let deviceName = challenge?.deviceName ?? ""
                let instruction = Text("Enter the verification code displayed on \"\(deviceName)\".")
                NavigationStackCompat {
                    Form {
                        Section {
                            TextField(text: $pin, prompt: Text(verbatim: "000000")) {
                                instruction
                            }
                            .font(.body.monospaced())
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .submitLabel(.done)
                            .multilineTextAlignment(.center)
                            .focused($isFocused)
                            .onSubmit(submit)
                            .onChangeCompat(of: pin) { newValue in
                                let filtered = String(newValue.filter(\.isNumber).prefix(6))
                                if filtered != newValue {
                                    pin = filtered
                                }
                            }
                        } footer: {
                            Group {
                                if let throttleSeconds = challenge?.throttleSeconds, throttleSeconds > 0 {
                                    Text("Try again in \(Self.retryFormatter.string(from: TimeInterval(throttleSeconds)) ?? "")")
                                } else {
                                    instruction
                                }
                            }
                            .foregroundStyle(challenge?.lastAttemptIncorrect == true ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                        }
                    }
                    .scrollDismissesKeyboardInteractivelyCompat()
                    .navigationTitle(Text(verbatim: deviceName))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel", action: onCancel)
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Pair", action: submit)
                                .disabled(pin.count != 6)
                        }
                    }
                    .onAppear {
                        isFocused = true
                    }
                    .onChangeCompat(of: challenge) { challenge in
                        if challenge?.lastAttemptIncorrect == true {
                            isFocused = true
                        }
                    }
                }
            }
        }

        private func submit() {
            guard pin.count == 6 else { return }
            prompt.submit(pin)
            pin = ""
        }
    }

    private enum PairingDeviceKind: CaseIterable {
        case mobile
        case appleTV
        case visionPro

        var systemImage: String {
            switch self {
            case .mobile:
                if #available(iOS 18, *) {
                    return "ipad.landscape.and.iphone"
                }
                return "ipad.and.iphone"
            case .appleTV:
                return "appletv"
            case .visionPro:
                if #available(iOS 18, *) {
                    return "vision.pro"
                }
                if #available(iOS 17, *) {
                    return "visionpro"
                }
                return "eyeglasses"
            }
        }

        var accessibilityLabel: LocalizedStringKey {
            switch self {
            case .mobile: "iPhone, iPad, or Apple Watch"
            case .appleTV: "Apple TV"
            case .visionPro: "Apple Vision Pro"
            }
        }

        func matchesNearbyDevice(_ device: ManagedDevice) -> Bool {
            guard device.isWirelesslyPairable else { return false }
            switch self {
            case .mobile:
                return false
            case .appleTV:
                return device.model == nil || device.model?.hasPrefix("AppleTV") == true
            case .visionPro:
                return device.model == nil || device.model?.hasPrefix("RealityDevice") == true
            }
        }
    }

    private struct PairingCancelButton: View {
        let action: () -> Void

        var body: some View {
            if #available(iOS 26, *) {
                Button(action: action) {
                    Text("Cancel")
                        .fontWeight(.medium)
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
            } else {
                Button(action: action) {
                    Text("Cancel")
                        .fontWeight(.medium)
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .tint(.secondary)
            }
        }
    }

    private struct PairingBulletRow: View {
        let text: Text

        var body: some View {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: "•")
                    .accessibilityHidden(true)
                text
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private struct PairingCategoryPicker: View {
        @Binding var selectedKind: PairingDeviceKind

        var body: some View {
            HStack(spacing: 12) {
                ForEach(PairingDeviceKind.allCases, id: \.self) { kind in
                    let isSelected = selectedKind == kind
                    Button {
                        withAnimation(.snappyCompat(duration: 0.2)) {
                            selectedKind = kind
                        }
                    } label: {
                        Image(systemName: kind.systemImage)
                            .font(.system(size: 32, weight: .regular))
                            .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                            .frame(maxWidth: .infinity)
                            .frame(height: 78)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(
                                        isSelected
                                            ? Color.accentColor.opacity(0.14)
                                            : Color(uiColor: .tertiarySystemFill)
                                    )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? Color.accentColor : Color(uiColor: .separator).opacity(0.45),
                                        lineWidth: isSelected ? 1.5 : 1
                                    )
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(kind.accessibilityLabel)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
    }

    private struct PairingNearbyDevicesCard: View {
        let store: DeviceStore
        let kind: PairingDeviceKind
        let onSelect: (ManagedDevice) -> Void

        var body: some View {
            WithPerceptionTracking {
                let candidates = store.externalDevices.filter { kind.matchesNearbyDevice($0) }
                VStack(spacing: 0) {
                    if candidates.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Searching…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                    } else {
                        ForEach(Array(candidates.enumerated()), id: \.element.id) { index, device in
                            if index > 0 {
                                Divider()
                                    .padding(.leading, 16)
                            }
                            Button {
                                onSelect(device)
                            } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: device.name)
                                            .lineLimit(1)
                                        if let detail = device.subtitle {
                                            Text(verbatim: detail)
                                                .font(.footnote)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                    Text("Pair")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.tint)
                                        .layoutPriority(1)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(uiColor: .tertiarySystemFill))
                )
            }
        }
    }

    private struct BeaconingWaitingView: View {
        let store: DeviceStore
        @Binding var selectedKind: PairingDeviceKind
        let onPairDevice: (ManagedDevice) -> Void
        let onCancel: () -> Void

        var body: some View {
            VStack(spacing: 24) {
                VStack(spacing: 14) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 52, weight: .medium))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text("Waiting to pair.")
                        .font(.title2.bold())
                }
                .padding(.bottom, 4)

                PairingCategoryPicker(selectedKind: $selectedKind)

                VStack(alignment: .leading, spacing: 14) {
                    switch selectedKind {
                    case .mobile:
                        PairingBulletRow(
                            text: Text("On the device you’d like to pair, go to Settings ❯ Privacy & Security ❯ Developer Mode.")
                        )
                        PairingBulletRow(
                            text: Text("Make sure Developer Mode [is turned on.](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)")
                        )
                    case .appleTV:
                        PairingBulletRow(
                            text: Text("On the device you’d like to pair, go to Settings ❯ Remotes and Devices ❯ Remote App and Devices.")
                        )
                        PairingBulletRow(
                            text: Text("Select your \("Apple TV") below.")
                        )
                    case .visionPro:
                        PairingBulletRow(
                            text: Text("On the device you’d like to pair, go to Settings ❯ General ❯ Remote Devices.")
                        )
                        PairingBulletRow(
                            text: Text("Make sure Developer Mode [is turned on.](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)")
                        )
                        PairingBulletRow(
                            text: Text("Select your \("Apple Vision Pro") below.")
                        )
                    }
                }
                .font(.callout)

                if selectedKind != .mobile {
                    PairingNearbyDevicesCard(store: store, kind: selectedKind, onSelect: onPairDevice)
                }

                VStack(alignment: .leading, spacing: 16) {
                    PairingCancelButton(action: onCancel)
                    if selectedKind == .mobile {
                        Text("For devices running iOS 26 or watchOS 26 (or earlier), see [WWDC 2022: Get to know Developer Mode.](https://developer.apple.com/videos/play/wwdc2022/110344/)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private struct BeaconingPINView: View {
        let pin: String
        let sendingDevice: String
        let onCancel: () -> Void

        var body: some View {
            VStack(spacing: 24) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 52, weight: .medium))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)

                Text("Enter the code on \"\(sendingDevice)\" to complete pairing.")
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)

                Text(verbatim: pin)
                    .font(.system(size: 44, weight: .bold, design: .monospaced))
                    .tracking(6)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .textSelection(.enabled)
                    .accessibilityLabel(Text(verbatim: pin.map(String.init).joined(separator: " ")))
                    .padding(.horizontal, 24)
                    .padding(.vertical, 16)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(uiColor: .tertiarySystemFill))
                    )

                PairingCancelButton(action: onCancel)
            }
        }
    }

    private struct DeviceBeaconingView: View {
        let store: DeviceStore
        let onPairDevice: (ManagedDevice) -> Void
        let onFinished: () -> Void

        @State private var selectedKind: PairingDeviceKind = .mobile
        @State private var pin: String?
        @State private var sendingDevice = ""
        @State private var alert: AlertState?

        var body: some View {
            WithPerceptionTracking {
                GeometryReader { proxy in
                    ScrollView {
                        Group {
                            if let pin {
                                BeaconingPINView(pin: pin, sendingDevice: sendingDevice, onCancel: onFinished)
                            } else {
                                BeaconingWaitingView(
                                    store: store,
                                    selectedKind: $selectedKind,
                                    onPairDevice: onPairDevice,
                                    onCancel: onFinished
                                )
                            }
                        }
                        .frame(maxWidth: 420)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 32)
                        .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                    }
                    .scrollBounceBasedOnSizeCompat()
                }
                .alert($alert)
                .onChangeCompat(of: store.localNetworkDenied, initial: true) { denied in
                    guard denied else { return }
                    store.localNetworkDenied = false
                    alert = AlertState(
                        title: String(localized: "No Local Network Access"),
                        actions: [
                            AlertState.Action(label: String(localized: "Open Settings"), role: nil) {
                                UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                                onFinished()
                            },
                            AlertState.Action(label: String(localized: "Close"), role: .cancel) {
                                onFinished()
                            },
                        ]
                    )
                }
                .task {
                    do {
                        let stream = try store.startBeaconing()
                        for await event in stream {
                            switch event {
                            case let .showPIN(code, device):
                                pin = code
                                sendingDevice = device.isEmpty ? String(localized: "device") : device
                            case .paired:
                                onFinished()
                                return
                            case let .failed(message):
                                guard alert == nil, !store.localNetworkDenied else { return }
                                alert = AlertState(
                                    String(localized: "Unable to Pair"),
                                    errorMessage: message,
                                    recoveryActions: [
                                        AlertState.Action(label: String(localized: "Close"), role: nil) {
                                            onFinished()
                                        },
                                    ]
                                )
                                return
                            case .ended:
                                return
                            }
                        }
                    } catch {
                        guard alert == nil, !store.localNetworkDenied else { return }
                        alert = AlertState(
                            String(localized: "Unable to Pair"),
                            errorMessage: error.diagnosticMessage,
                            recoveryActions: [
                                AlertState.Action(label: String(localized: "Close"), role: nil) {
                                    onFinished()
                                },
                            ]
                        )
                    }
                }
            }
        }
    }

    private extension ManagedDevice {
        var subtitle: String? {
            var parts: [String] = []
            if let model {
                parts.append(marketingName ?? model)
            }
            if let osVersion, !osVersion.isEmpty {
                parts.append(osVersion)
            }
            if !isSelf {
                if isWired {
                    parts.append(String(localized: "Wired"))
                } else if isWireless {
                    parts.append(String(localized: "Local Network"))
                }
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }
#endif
