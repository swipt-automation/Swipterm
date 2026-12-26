import SwiftUI

struct NavigationStackCompat<Route: Hashable, Content: View>: View {
    private let path: Binding<[Route]>?
    private let content: Content

    init(path: Binding<[Route]>, @ViewBuilder content: () -> Content) {
        self.path = path
        self.content = content()
    }

    var body: some View {
        if #available(iOS 17, *) {
            if let path {
                NavigationStack(path: path) {
                    content
                }
            } else {
                NavigationStack {
                    content
                }
            }
        } else {
            NavigationView {
                content
            }
            .navigationViewStyle(.stack)
        }
    }
}

extension NavigationStackCompat where Route == Never {
    init(@ViewBuilder content: () -> Content) {
        path = nil
        self.content = content()
    }
}

private struct NavigationPathLink<Route: Hashable, Destination: View>: View {
    @Binding var path: [Route]
    let depth: Int
    let destination: (Route) -> Destination

    @State private var pushed: Route?

    var body: some View {
        let current = path.count > depth ? path[depth] : nil
        NavigationLink(isActive: Binding {
            path.count > depth
        } set: { isActive in
            if !isActive, path.count > depth {
                path.removeSubrange(depth...)
            }
        }) {
            if let route = current ?? pushed {
                destination(route)
                    .background {
                        NavigationPathLink(path: $path, depth: depth + 1, destination: destination)
                    }
            }
        } label: {
            EmptyView()
        }
        .onChangeCompat(of: current, initial: true) { current in
            if let current {
                pushed = current
            }
        }
    }
}

struct NavigationLinkCompat<Route: Hashable, Label: View>: View {
    private let value: Route
    @Binding private var path: [Route]
    private let label: Label

    init(value: Route, path: Binding<[Route]>, @ViewBuilder label: () -> Label) {
        self.value = value
        _path = path
        self.label = label()
    }

    var body: some View {
        if #available(iOS 17, *) {
            NavigationLink(value: value) {
                label
            }
        } else {
            Button {
                path.append(value)
            } label: {
                HStack {
                    label
                    Spacer()
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

struct LabeledContentCompat<Label: View, Content: View>: View {
    private let label: Label
    private let content: Content

    init(@ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {
        self.content = content()
        self.label = label()
    }

    var body: some View {
        if #available(iOS 16, *) {
            LabeledContent {
                content
            } label: {
                label
            }
        } else {
            HStack {
                label
                Spacer()
                content
                    .foregroundStyle(.secondary)
            }
        }
    }
}

extension LabeledContentCompat where Label == Text {
    init(_ titleKey: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.init(content: content) { Text(titleKey) }
    }
}

extension LabeledContentCompat where Label == Text, Content == Text {
    init(_ titleKey: LocalizedStringKey, value: String) {
        self.init(titleKey) { Text(value) }
    }
}

struct ContentUnavailableViewCompat: View {
    let title: LocalizedStringKey
    let systemImage: String

    var body: some View {
        if #available(iOS 17, *) {
            ContentUnavailableView(title, systemImage: systemImage)
        } else {
            VStack(spacing: 16) {
                Image(systemName: systemImage)
                    .font(.system(size: 48))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.title2.bold())
            }
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

enum SheetDetent: Hashable {
    case medium
    case large
    case height(CGFloat)

    @available(iOS 16, *)
    fileprivate var presentationDetent: PresentationDetent {
        switch self {
        case .medium: .medium
        case .large: .large
        case let .height(height): .height(height)
        }
    }
}

private struct LegacyFileMover: ViewModifier {
    @Binding var isPresented: Bool
    let file: URL?
    let onCompletion: (Result<URL, any Error>) -> Void
    let onCancellation: () -> Void

    @State private var isCompleted = false

    func body(content: Content) -> some View {
        content
            .fileMover(isPresented: $isPresented, file: file) { result in
                isCompleted = true
                onCompletion(result)
            }
            .onChange(of: isPresented) { isPresented in
                if isPresented {
                    isCompleted = false
                } else if !isCompleted {
                    onCancellation()
                }
            }
    }
}

extension View {
    @ViewBuilder
    func navigationDestinationCompat<Route: Hashable>(
        for _: Route.Type,
        path: Binding<[Route]>,
        @ViewBuilder destination: @escaping (Route) -> some View
    ) -> some View {
        if #available(iOS 17, *) {
            navigationDestination(for: Route.self, destination: destination)
        } else {
            background {
                NavigationPathLink(path: path, depth: 0, destination: destination)
            }
        }
    }

    @ViewBuilder
    func toolbarItemCompat(isPresent: Bool, placement: ToolbarItemPlacement, @ViewBuilder content: () -> some View) -> some View {
        let content = content()
        if #available(iOS 16, *) {
            toolbar {
                if isPresent {
                    ToolbarItem(placement: placement) {
                        content
                    }
                }
            }
        } else {
            toolbar {
                ToolbarItemGroup(placement: placement) {
                    if isPresent {
                        content
                    }
                }
            }
        }
    }

    @ViewBuilder
    func onChangeCompat(of value: some Equatable, _ action: @escaping () -> Void) -> some View {
        if #available(iOS 17, *) {
            onChange(of: value, action)
        } else {
            onChange(of: value) { _ in
                action()
            }
        }
    }

    @ViewBuilder
    func onChangeCompat<V: Equatable>(of value: V, initial: Bool = false, _ action: @escaping (_ newValue: V) -> Void) -> some View {
        if #available(iOS 17, *) {
            onChange(of: value, initial: initial) { _, newValue in
                action(newValue)
            }
        } else {
            onAppear {
                if initial {
                    action(value)
                }
            }
            .onChange(of: value, perform: action)
        }
    }

    func onGeometryChangeCompat<T: Equatable & Sendable>(
        for type: T.Type, of transform: @escaping @Sendable (GeometryProxy) -> T, action: @escaping (_ newValue: T) -> Void
    ) -> some View {
        if #available(iOS 16, *) {
            return onGeometryChange(for: type, of: transform, action: action)
        } else {
            return background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { action(transform(proxy)) }
                        .onChange(of: transform(proxy), perform: action)
                }
            }
        }
    }

    @ViewBuilder
    func presentationDetentsCompat(_ detents: Set<SheetDetent>, dragIndicator: Visibility) -> some View {
        if #available(iOS 16, *) {
            presentationDetents(Set(detents.map(\.presentationDetent)))
                .presentationDragIndicator(dragIndicator)
        } else {
            self
        }
    }

    @ViewBuilder
    func scrollContentMarginsCompat(_ edges: Edge.Set, _ length: CGFloat?) -> some View {
        if #available(iOS 17, *) {
            contentMargins(edges, length, for: .scrollContent)
        } else {
            self
        }
    }

    @ViewBuilder
    func listSectionSpacingCompat(_ spacing: CGFloat) -> some View {
        if #available(iOS 17, *) {
            listSectionSpacing(spacing)
        } else {
            self
        }
    }

    @ViewBuilder
    func scrollBounceBasedOnSizeCompat(axes: Axis.Set = .vertical) -> some View {
        if #available(iOS 16.4, *) {
            scrollBounceBehavior(.basedOnSize, axes: axes)
        } else {
            self
        }
    }

    @ViewBuilder
    func scrollDismissesKeyboardInteractivelyCompat() -> some View {
        if #available(iOS 16, *) {
            scrollDismissesKeyboard(.interactively)
        } else {
            self
        }
    }

    @ViewBuilder
    func fileMoverCompat(
        isPresented: Binding<Bool>,
        file: URL?,
        onCompletion: @escaping (Result<URL, any Error>) -> Void,
        onCancellation: @escaping () -> Void
    ) -> some View {
        if #available(iOS 17, *) {
            fileMover(isPresented: isPresented, file: file, onCompletion: onCompletion, onCancellation: onCancellation)
        } else {
            modifier(LegacyFileMover(isPresented: isPresented, file: file, onCompletion: onCompletion, onCancellation: onCancellation))
        }
    }
}

extension Animation {
    static func snappyCompat(duration: TimeInterval = 0.5) -> Animation {
        if #available(iOS 17, *) {
            .snappy(duration: duration)
        } else {
            .spring(response: duration, dampingFraction: 0.85)
        }
    }
}
