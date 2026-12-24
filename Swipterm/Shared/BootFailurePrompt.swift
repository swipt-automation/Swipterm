import Perception
import SwiftUI
import SwiptermKit

struct BootFailurePromptModifier: ViewModifier {
    @Environment(ContainerSystem.self) private var system

    func body(content: Content) -> some View {
        WithPerceptionTracking {
            let failure: ContainerSystem.BootFailure? = if case let .failed(failure) = system.state {
                failure
            } else {
                nil
            }
            content
                .sheet(item: Binding {
                    failure
                } set: { _ in }) { failure in
                    BootFailureSheet(failure: failure)
                }
        }
    }
}

private struct BootFailureSheet: View {
    private enum Route: Hashable {
        case kernels
        case containers
        case createContainer
        case creation(String)
        #if DEBUG || SIDELOAD
            case developerCertificate
        #endif
    }

    let failure: ContainerSystem.BootFailure

    @Environment(ContainerSystem.self) private var system
    @Environment(ContainerStore.self) private var store

    @State private var path: [Route] = []
    @State private var formHeight: CGFloat?
    @State private var kernelsHeight: CGFloat?
    @State private var containersHeight: CGFloat?
    @State private var createContainerHeight: CGFloat?
    #if DEBUG || SIDELOAD
        @State private var developerCertificateHeight: CGFloat?
    #endif
    @State private var navBarHeight: CGFloat = 56
    @State private var newContainerDraft = SetupDraft()
    @State private var isImportingContainer = false

    private var title: Text {
        switch failure.platform {
        case .linux: Text("Couldn’t Start Linux")
        case .macOS: Text("Couldn’t Start macOS")
        }
    }

    private var activeDetents: Set<SheetDetent> {
        let height: CGFloat? = switch path.last {
        case .kernels: kernelsHeight
        case .containers: containersHeight
        case .createContainer: createContainerHeight
        case .creation: UIScreen.main.bounds.height
        #if DEBUG || SIDELOAD
            case .developerCertificate: developerCertificateHeight
        #endif
        case nil: formHeight
        }
        if let height {
            return [.height(height)]
        }
        return [.medium]
    }

    var body: some View {
        WithPerceptionTracking {
            NavigationStackCompat(path: $path) {
                Form {
                    Section {
                        Text(failure.message)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }

                    Section("Actions") {
                        Button {
                            system.restart()
                        } label: {
                            Label("Retry", systemImage: "arrow.clockwise")
                        }

                        #if DEBUG || SIDELOAD
                            if failure.platform == .macOS, DarwinSupport.shared?.extensions != nil {
                                NavigationLinkCompat(value: Route.developerCertificate, path: $path) {
                                    Label("Developer Certificate", systemImage: "signature")
                                }
                            }
                        #endif

                        if !failure.kernelAlternatives.isEmpty {
                            NavigationLinkCompat(value: Route.kernels, path: $path) {
                                Label("Other Kernels…", systemImage: "cpu")
                            }
                        }

                        NavigationLinkCompat(value: Route.containers, path: $path) {
                            Label("Other Containers…", systemImage: "shippingbox")
                        }
                    }
                }
                .scrollContentMarginsCompat(.top, 0)
                .listSectionSpacingCompat(12)
                .scrollBounceBasedOnSizeCompat()
                .modifier(FormHeightReaderModifier(formHeight: $formHeight, navBarHeight: $navBarHeight))
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestinationCompat(for: Route.self, path: $path) { route in
                    WithPerceptionTracking {
                        switch route {
                        case .kernels:
                            BootRecoveryKernelsView(kernels: failure.kernelAlternatives)
                                .modifier(FormHeightReaderModifier(formHeight: $kernelsHeight, navBarHeight: $navBarHeight))
                        case .containers:
                            BootRecoveryContainersView {
                                path.append(.createContainer)
                            } onImport: {
                                isImportingContainer = true
                            } onOpenCreation: { creation in
                                path.append(.creation(creation.id))
                            }
                            .modifier(FormHeightReaderModifier(formHeight: $containersHeight, navBarHeight: $navBarHeight))
                            .modifier(ContainerImporterModifier(isPresented: $isImportingContainer) { creation in
                                path.append(.creation(creation.id))
                            })
                        case .createContainer:
                            SetupView(draft: $newContainerDraft) { creation in
                                newContainerDraft = SetupDraft()
                                path = path.dropLast() + [.creation(creation.id)]
                            }
                            .modifier(FormHeightReaderModifier(formHeight: $createContainerHeight, navBarHeight: $navBarHeight))
                        case let .creation(id):
                            if let creation = store.creations.first(where: { $0.id == id }) {
                                ProvisioningView(creation: creation)
                                    .id(creation.attempt)
                            }
                        #if DEBUG || SIDELOAD
                            case .developerCertificate:
                                DeveloperCertificateView()
                                    .modifier(FormHeightReaderModifier(formHeight: $developerCertificateHeight, navBarHeight: $navBarHeight))
                        #endif
                        }
                    }
                }
                .onChangeCompat(of: store.creations.map(\.id)) { ids in
                    if case let .creation(id) = path.last, !ids.contains(id) {
                        path.removeLast()
                    }
                }
            }
            .presentationDetentsCompat(activeDetents, dragIndicator: .hidden)
            .interactiveDismissDisabled()
            #if DEBUG || SIDELOAD
                .modifier(CertificateImportFailureModifier(isEnabled: true))
            #endif
        }
    }
}

private struct BootRecoveryKernelsView: View {
    let kernels: [ContainerKernel]

    @Environment(ContainerSystem.self) private var system
    @Environment(ContainerStore.self) private var store

    var body: some View {
        Form {
            ForEach(kernels, id: \.self) { kernel in
                Button {
                    if var container = store.activeContainer, var linux = container.metadata.linux, linux.effectiveKernel != kernel {
                        linux.kernel = kernel
                        container.metadata.configuration = .linux(linux)
                        store.update(container)
                    }
                    system.restart(kernel: kernel)
                } label: {
                    switch kernel {
                    case .swipterm:
                        Text(verbatim: "Swipterm")
                    case .container:
                        Text("Container")
                    case let .release(release):
                        Text(verbatim: release)
                    }
                }
            }
        }
        .scrollContentMarginsCompat(.top, 0)
        .scrollBounceBasedOnSizeCompat()
        .navigationTitle("Other Kernels")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct BootRecoveryContainersView: View {
    let onCreate: () -> Void
    let onImport: () -> Void
    let onOpenCreation: (ContainerCreation) -> Void

    @Environment(ContainerSystem.self) private var system
    @Environment(ContainerStore.self) private var store

    var body: some View {
        Form {
            ContainerListSection(onCreate: onCreate, onImport: onImport) { container in
                WithPerceptionTracking {
                    Button {
                        system.activate(container)
                    } label: {
                        Text(container.metadata.name)
                    }
                    .disabled(container.id == store.activeContainerID)
                }
            } creationRow: { creation in
                Button {
                    onOpenCreation(creation)
                } label: {
                    ContainerCreationLabel(creation: creation)
                }
                .foregroundStyle(.primary)
            }
        }
        .scrollContentMarginsCompat(.top, 0)
        .scrollBounceBasedOnSizeCompat()
        .navigationTitle("Other Containers")
        .navigationBarTitleDisplayMode(.inline)
    }
}
