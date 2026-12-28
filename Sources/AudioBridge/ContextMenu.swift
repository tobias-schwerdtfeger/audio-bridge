import AppKit

/// The menu for a right click or Control-click on the menu bar icon. SwiftUI's `MenuBarExtra` offers only
/// one of panel and menu, so this catches the click before the panel sees it.
@MainActor
final class ContextMenu: NSObject {
    private let model: BridgeModel
    private let openWindow: () -> Void
    private var monitor: Any?

    init(model: BridgeModel, openWindow: @escaping () -> Void) {
        self.model = model
        self.openWindow = openWindow
        super.init()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            let isHandled = MainActor.assumeIsolated {
                guard let self, let window = event.window, window.className.contains("StatusBar"),
                      event.type == .rightMouseDown || event.modifierFlags.contains(.control) else { return false }
                self.show(below: window)
                return true
            }
            return isHandled ? nil : event
        }
    }

    private func show(below window: NSWindow) {
        model.refresh()
        makeMenu().popUp(positioning: nil, at: NSPoint(x: window.frame.minX, y: window.frame.minY - 4), in: nil)
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(.sectionHeader(title: model.summary))
        if model.hasSession {
            menu.addItem(ActionItem("Copy Address") { [model] in model.copyAddress() })
            menu.addItem(ActionItem("Stop Session") { [model] in model.stopSession() })
        } else if model.isSharing {
            let input = NSMenuItem(title: "Input", action: nil, keyEquivalent: "")
            let microphones = NSMenu()
            for microphone in model.microphones {
                microphones.addItem(ActionItem(microphone.name, isOn: microphone.id == model.microphoneID) { [model] in
                    model.choose(microphone)
                })
            }
            input.submenu = microphones
            menu.addItem(input)
            menu.addItem(ActionItem("Disconnect") { [model] in model.disconnect() })
        } else {
            menu.addItem(ActionItem("Set Up…", action: openWindow))
        }
        menu.addItem(.separator())
        menu.addItem(ActionItem("Open at Login", isOn: model.opensAtLogin) { [model] in model.opensAtLogin.toggle() })
        menu.addItem(.separator())
        menu.addItem(ActionItem("Quit Audio Bridge") { NSApp.terminate(nil) })
        return menu
    }
}

private final class ActionItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, isOn: Bool = false, action: @escaping () -> Void) {
        run = action
        super.init(title: title, action: #selector(choose), keyEquivalent: "")
        target = self
        state = isOn ? .on : .off
    }

    @available(*, unavailable) required init(coder _: NSCoder) { fatalError("not used") }

    @objc private func choose() { run() }
}
