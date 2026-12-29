#if targetEnvironment(macCatalyst)
import AppKit
import SwiftUI
import UIKit

enum MacMailCommand: String {
    case sidebar, refresh, settings, compose, delete, move, reply, replyAll, forward, search

    var title: String {
        switch self {
        case .sidebar: String(localized: "Seitenleiste ein- oder ausblenden")
        case .refresh: String(localized: "Postfächer aktualisieren")
        case .settings: String(localized: "Einstellungen")
        case .compose: String(localized: "Neue E-Mail")
        case .delete: String(localized: "Löschen")
        case .move: String(localized: "Bewegen")
        case .reply: String(localized: "Antworten")
        case .replyAll: String(localized: "Allen antworten")
        case .forward: String(localized: "Weiterleiten")
        case .search: String(localized: "Suchen")
        }
    }

    var symbol: String {
        switch self {
        case .sidebar: "sidebar.left"
        case .refresh: "arrow.clockwise"
        case .settings: "gearshape"
        case .compose: "square.and.pencil"
        case .delete: "trash"
        case .move: "folder"
        case .reply: "arrowshape.turn.up.left"
        case .replyAll: "arrowshape.turn.up.left.2"
        case .forward: "arrowshape.turn.up.right"
        case .search: "magnifyingglass"
        }
    }

    var needsMessage: Bool {
        switch self {
        case .delete, .move, .reply, .replyAll, .forward: true
        default: false
        }
    }
}

@Observable
final class MacMailCommands {
    struct Request: Equatable {
        let id = UUID()
        let command: MacMailCommand
    }

    var request: Request?
}

extension EnvironmentValues {
    @Entry var macMailCommands: MacMailCommands? = nil
}

extension FocusedValues {
    @Entry var macMailCommands: MacMailCommands?
}

struct MacMailMenu: Commands {
    @FocusedValue(\.macMailCommands) private var commands

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            item(.compose, shortcut: "n")
        }
        CommandGroup(after: .appSettings) {
            item(.settings, shortcut: ",")
        }
        CommandGroup(after: .textEditing) {
            item(.search, shortcut: "f")
        }
    }

    private func item(_ command: MacMailCommand, shortcut: KeyEquivalent) -> some View {
        Button(command.title) { commands?.request = .init(command: command) }
            .keyboardShortcut(shortcut, modifiers: .command)
            .disabled(commands == nil)
    }
}

struct MacPaneDivider: View {
    let width: CGFloat
    let limits: ClosedRange<CGFloat>
    let label: String
    let resize: (CGFloat) -> Void

    @State private var dragStartWidth: CGFloat?
    @State private var isHovered = false

    var body: some View {
        Rectangle()
            .fill(isHovered ? Color.accentColor : Color(uiColor: .separator))
            .frame(width: 1)
            .overlay {
                Rectangle()
                    .fill(.clear)
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .onHover { isHovered = $0 }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = dragStartWidth ?? width
                                dragStartWidth = start
                                setWidth(start + value.translation.width)
                            }
                            .onEnded { _ in dragStartWidth = nil }
                    )
            }
            .accessibilityLabel(label)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: setWidth(width + 16)
                case .decrement: setWidth(width - 16)
                @unknown default: break
                }
            }
    }

    private func setWidth(_ newWidth: CGFloat) {
        resize(min(max(newWidth, limits.lowerBound), limits.upperBound))
    }
}

/// Installs a system toolbar on this Catalyst window's title bar.
struct MacMailToolbar: UIViewRepresentable {
    var hasMailbox: Bool
    var hasAccount: Bool
    var hasMessage: Bool
    var perform: (MacMailCommand) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MacWindowAnchor {
        let anchor = MacWindowAnchor()
        anchor.isUserInteractionEnabled = false
        anchor.windowChanged = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window?.windowScene)
        }
        return anchor
    }

    func updateUIView(_ view: MacWindowAnchor, context: Context) {
        context.coordinator.configuration = self
        context.coordinator.refreshItems()
    }

    static func dismantleUIView(_ view: MacWindowAnchor, coordinator: Coordinator) {
        coordinator.attach(to: nil)
    }

    @MainActor
    final class Coordinator: NSObject, NSToolbarDelegate {
        var configuration: MacMailToolbar?
        private weak var scene: UIWindowScene?
        private lazy var toolbar: NSToolbar = {
            let toolbar = NSToolbar(identifier: "Barker.Mail")
            toolbar.delegate = self
            toolbar.displayMode = .iconOnly
            return toolbar
        }()

        func attach(to next: UIWindowScene?) {
            guard next !== scene else { return }
            if let titlebar = scene?.titlebar, titlebar.toolbar === toolbar {
                titlebar.toolbar = nil
                titlebar.titleVisibility = .visible
                titlebar.toolbarStyle = .automatic
            }
            scene = next
            if let titlebar = next?.titlebar {
                titlebar.titleVisibility = .hidden
                titlebar.toolbarStyle = .unified
                titlebar.toolbar = toolbar
            }
            refreshItems()
        }

        private let items: [NSToolbarItem.Identifier] = [
            .init(MacMailCommand.sidebar.rawValue), .init(MacMailCommand.refresh.rawValue),
            .init(MacMailCommand.compose.rawValue), .flexibleSpace,
            .init(MacMailCommand.delete.rawValue), .init(MacMailCommand.move.rawValue),
            .init(MacMailCommand.reply.rawValue), .init(MacMailCommand.replyAll.rawValue),
            .init(MacMailCommand.forward.rawValue), .space,
            .init(MacMailCommand.search.rawValue), .init(MacMailCommand.settings.rawValue),
        ]

        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { items }
        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { items }

        func toolbar(
            _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
            willBeInsertedIntoToolbar: Bool
        ) -> NSToolbarItem? {
            guard let command = MacMailCommand(rawValue: id.rawValue) else { return nil }
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = command.title
            item.paletteLabel = command.title
            item.toolTip = command.title
            item.image = UIImage(systemName: command.symbol)
            item.target = self
            item.action = #selector(run(_:))
            item.autovalidates = false
            item.isEnabled = isEnabled(command)
            return item
        }

        func refreshItems() {
            guard scene != nil else { return }
            for item in toolbar.items {
                if let command = MacMailCommand(rawValue: item.itemIdentifier.rawValue) {
                    item.isEnabled = isEnabled(command)
                }
            }
        }

        private func isEnabled(_ command: MacMailCommand) -> Bool {
            guard let configuration else { return false }
            if command.needsMessage { return configuration.hasMessage }
            switch command {
            case .compose: return configuration.hasAccount
            case .search: return configuration.hasMailbox
            default: return true
            }
        }

        @objc private func run(_ sender: NSToolbarItem) {
            guard let command = MacMailCommand(rawValue: sender.itemIdentifier.rawValue),
                  isEnabled(command) else { return }
            configuration?.perform(command)
        }
    }
}

final class MacWindowAnchor: UIView {
    var windowChanged: ((UIWindow?) -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        windowChanged?(window)
    }
}
#endif
