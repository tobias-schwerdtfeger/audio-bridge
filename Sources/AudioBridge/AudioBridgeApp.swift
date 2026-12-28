import SwiftUI

@main
struct AudioBridgeApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @ObservedObject private var icon = AppDelegate.icon

    var body: some Scene {
        MenuBarExtra {
            BridgeView(model: AppDelegate.model)
        } label: {
            Image(nsImage: icon.image).accessibilityLabel(icon.label)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Shows the panel as a window too: on the first launch, and whenever the app is opened again. A full
/// menu bar can hide the icon.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let model = BridgeModel()
    static let icon = MenuBarIcon(model: model)
    private var window: NSWindow?
    private var contextMenu: ContextMenu?
    private var activity: NSObjectProtocol?

    func applicationDidFinishLaunching(_: Notification) {
        // Without this, macOS slows down the timers of an app without windows and the connection would drop.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Waiting for the other Mac"
        )
        contextMenu = ContextMenu(model: Self.model) { [weak self] in self?.showWindow() }
        if !Self.model.hasSession, !Self.model.isSharing { showWindow() }
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        showWindow()
        return false
    }

    private func showWindow() {
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: BridgeView(model: Self.model)))
            window.title = "Audio Bridge"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        Self.model.refresh()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
