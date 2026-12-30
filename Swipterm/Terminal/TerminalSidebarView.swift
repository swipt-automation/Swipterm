import GhosttyTerminal
import Perception
import SwiftUI
import UIKit

struct TerminalSidebarView: View {
    let sessionManager: TerminalSessionManager
    let showsHideButton: () -> Bool
    let onHideSidebar: () -> Void
    let onSelectSession: () -> Void
    let onManageShortcuts: () -> Void

    @Environment(\.appServices) private var services

    var body: some View {
        WithPerceptionTracking {
            let theme = sessionManager.activeSession?.extras.backgroundColor
            let newSessionMenu = NewSessionMenu(
                sessionManager: sessionManager,
                onAdd: onSelectSession,
                onManageShortcuts: onManageShortcuts
            )
            let content = sessionList
                .background {
                    (theme.map(Color.init) ?? Color(uiColor: .secondarySystemBackground))
                        .ignoresSafeArea()
                }
                .modifier(ThemeColorSchemeModifier(colorScheme: theme?.colorScheme))
                .navigationBarTitleDisplayMode(.inline)
            if #available(iOS 26.0, *) {
                content
                    .navigationTitle(Text(verbatim: "Swipterm"))
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            newSessionMenu
                        }
                    }
            } else {
                let showsHide = showsHideButton()
                content
                    .navigationTitle(showsHide ? Text(verbatim: "") : Text(verbatim: "Swipterm"))
                    .toolbar {
                        ToolbarItemGroup(placement: .navigationBarLeading) {
                            if showsHide {
                                sidebarTitle
                            }
                        }
                        ToolbarItem(placement: .navigationBarTrailing) {
                            HStack(spacing: 12) {
                                newSessionMenu
                                if showsHide {
                                    Button(action: onHideSidebar) {
                                        ToolbarSymbolLabel(title: "Close", symbol: "sidebar.leading")
                                    }
                                    .toolbarSymbolTint()
                                }
                            }
                            .modifier(PlainToolbarControlsModifier())
                        }
                    }
            }
        }
    }

    private var sidebarTitle: some View {
        Text(verbatim: "Swipterm")
            .font(.headline)
            .foregroundStyle(.primary)
    }

    private var sessionList: some View {
        let services = services
        return ScrollView {
            ReorderableSessionStack(sessionManager: sessionManager, axis: .vertical, spacing: 4) { session in
                WithPerceptionTracking {
                    TerminalSidebarRow(
                        session: session,
                        isSelected: session.id == sessionManager.activeSessionID,
                        onSelect: {
                            Task {
                                _ = try? await services.perform(
                                    TabSelectOperation.self,
                                    input: .init(target: .selector(.id(session.id)))
                                )
                            }
                            onSelectSession()
                        },
                        onClose: {
                            Task {
                                _ = try? await services.perform(
                                    TabCloseOperation.self,
                                    input: .init(target: .single(.id(session.id)))
                                )
                            }
                        }
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }
}

struct NewSessionMenu: View {
    let sessionManager: TerminalSessionManager
    let onAdd: () -> Void
    let onManageShortcuts: () -> Void

    var body: some View {
        Menu {
            Section {
                NewSessionMenuItems(sessionManager: sessionManager, onAdd: onAdd)
            }
            Section {
                Button(action: onManageShortcuts) {
                    Label("Manage Shortcuts", systemImage: "slider.horizontal.3")
                }
            }
        } label: {
            ToolbarSymbolLabel(title: "New Session", symbol: "plus")
        }
        .toolbarSymbolTint()
    }
}

struct NewSessionMenuItems: View {
    let sessionManager: TerminalSessionManager
    let onAdd: () -> Void

    @Environment(\.appServices) private var services

    var body: some View {
        WithPerceptionTracking {
            let services = services
            Button {
                Task {
                    _ = try? await services.perform(TabNewOperation.self, input: .init(waitUntilStarted: false))
                }
                onAdd()
            } label: {
                Label("New Terminal", systemImage: "plus")
            }
            ForEach(sessionManager.shortcuts) { shortcut in
                Button {
                    Task {
                        _ = try? await services.perform(
                            TabNewOperation.self,
                            input: .init(shortcutValue: shortcut, waitUntilStarted: false)
                        )
                    }
                    onAdd()
                } label: {
                    Label {
                        Text(verbatim: shortcut.name)
                    } icon: {
                        Image(systemName: shortcut.symbolName)
                    }
                }
            }
        }
    }
}

/// Toolbar button chrome pads each control; drop it so controls grouped in one item are spaced only by their stack.
private struct PlainToolbarControlsModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content
                .menuStyle(.button)
                .buttonStyle(.plain)
        } else {
            content.buttonStyle(.plain)
        }
    }
}

private struct ThemeColorSchemeModifier: ViewModifier {
    let colorScheme: ColorScheme?

    func body(content: Content) -> some View {
        if let colorScheme {
            if #available(iOS 16.0, *) {
                content
                    .environment(\.colorScheme, colorScheme)
                    .toolbarColorScheme(colorScheme, for: .navigationBar)
            } else {
                content.environment(\.colorScheme, colorScheme)
            }
        } else {
            content
        }
    }
}

private struct TerminalSidebarRow: View {
    let session: TerminalSession
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        WithPerceptionTracking {
            HStack(spacing: 4) {
                Button(action: onSelect) {
                    Text(session.title)
                        .font(.body.weight(isSelected ? .medium : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 12)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 4)
                .accessibilityLabel(Text("Close Session"))
            }
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(0.11))
                }
            }
            .drawingGroup()
            .contentShape(.dragPreview, RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}
