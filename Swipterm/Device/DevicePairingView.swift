#if (DEBUG || SIDELOAD) && !targetEnvironment(simulator)
    import Perception
    import SwiftUI
    import UniformTypeIdentifiers

    /// What `swipterm device pair`, `import` and `list` do, in Settings.
    struct DevicePairingView: View {
        @Environment(HostLocation.self) private var location

        @State private var isPaired = DeviceSupport.isPaired
        @State private var pairing: Task<Void, Never>?
        @State private var pin: String?
        @State private var isChecking = false
        @State private var isImporting = false
        @State private var status: String?

        var body: some View {
            WithPerceptionTracking {
                Form {
                    Section {
                        HStack {
                            Text("Pairing")
                            Spacer()
                            Text(isPaired ? "Paired" : "Not Paired")
                                .foregroundColor(.secondary)
                        }
                        if isPaired {
                            Button("Check Connection", action: check)
                                .disabled(isChecking)
                        }
                        if let status {
                            Text(status)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    } footer: {
                        Text("Paired devices can install their own apps with swipterm device install. Connect LocalDevVPN to use it.")
                    }
                    if DevicePairing.isSupported {
                        Section {
                            if pairing == nil {
                                Button(isPaired ? "Pair Again" : "Pair This Device", action: pair)
                            } else {
                                if let pin {
                                    HStack {
                                        Text("PIN")
                                        Spacer()
                                        Text(pin)
                                            .font(.title2.monospacedDigit())
                                    }
                                } else {
                                    HStack {
                                        Text("Waiting for Settings…")
                                        Spacer()
                                        ProgressView()
                                    }
                                }
                                Button("Stop", role: .destructive) {
                                    pairing?.cancel()
                                }
                            }
                        } footer: {
                            Text("Tap Pair This Device, then open the Settings app, go to Privacy & Security, then Developer Mode, and tap Pair with Swipterm.")
                        }
                    }
                    Section {
                        Button("Import Pairing File") {
                            isImporting = true
                        }
                        .disabled(pairing != nil)
                        if isPaired {
                            Button("Remove Pairing", role: .destructive, action: remove)
                                .disabled(pairing != nil)
                        }
                    }
                }
                .navigationTitle("This Device")
                .navigationBarTitleDisplayMode(.inline)
                .fileImporter(isPresented: $isImporting, allowedContentTypes: [.data]) { result in
                    importFile(result)
                }
                .onDisappear {
                    pairing?.cancel()
                }
            }
        }

        private func pair() {
            status = nil
            pin = nil
            pairing = Task {
                do {
                    try await DevicePairing.pair(location: location) { pin = $0 }
                    status = "Paired."
                } catch is CancellationError {
                } catch {
                    if !Task.isCancelled {
                        status = error.localizedDescription
                    }
                }
                isPaired = DeviceSupport.isPaired
                pairing = nil
            }
        }

        private func check() {
            isChecking = true
            status = "Connecting…"
            Task {
                do {
                    try await DeviceSupport.perform { _ = try DeviceTunnel() }
                    status = "This device is reachable."
                } catch {
                    status = error.localizedDescription
                }
                isChecking = false
            }
        }

        private func importFile(_ result: Result<URL, any Error>) {
            do {
                let url = try result.get()
                let isScoped = url.startAccessingSecurityScopedResource()
                defer {
                    if isScoped {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                try DeviceSupport.importRecord(from: url)
                status = "Imported the pairing file."
            } catch {
                status = error.localizedDescription
            }
            isPaired = DeviceSupport.isPaired
        }

        private func remove() {
            do {
                try FileManager.default.removeItem(at: DeviceSupport.recordURL)
                status = nil
            } catch {
                status = error.localizedDescription
            }
            isPaired = DeviceSupport.isPaired
        }
    }
#endif
