import AppKit
import Combine

/// The icon in the menu bar: dimmed while the Macs are not connected, and orange on a dark pill while the
/// microphone is open. The pill grows out of the icon and shrinks back, like the system's own microphone indicator.
@MainActor
final class MenuBarIcon: ObservableObject {
    @Published private(set) var image: NSImage
    @Published private(set) var label = "Audio Bridge"

    /// 0 without a pill, 1 with the full pill.
    private var progress = 0.0
    private var isLinked = false
    private var isLive = false
    private var timer: Timer?
    private var subscription: AnyCancellable?

    private static let duration = 0.35

    init(model: BridgeModel) {
        image = Self.notConnected
        // Delivered after the change, when the model's own properties are up to date.
        subscription = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self, weak model] in
            guard let self, let model else { return }
            label = "Audio Bridge, \(model.summary)"
            update(isLinked: model.isLinked, isLive: model.isMicrophoneOpen)
        }
    }

    func update(isLinked: Bool, isLive: Bool) {
        guard isLinked != self.isLinked || isLive != self.isLive else { return }
        self.isLinked = isLinked
        guard isLive != self.isLive else {
            if timer == nil { show() }
            return
        }
        self.isLive = isLive
        animate(to: isLive ? 1 : 0)
    }

    private func animate(to end: Double) {
        timer?.invalidate()
        timer = nil
        let start = progress, began = CACurrentMediaTime()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            progress = end
            return show()
        }
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                let time = min((CACurrentMediaTime() - began) / Self.duration, 1)
                self.progress = start + (end - start) * (1 - pow(1 - time, 3))
                if time == 1 {
                    timer.invalidate()
                    self.timer = nil
                }
                self.show()
            }
        }
        self.timer = timer
        // Also while a menu is open.
        RunLoop.main.add(timer, forMode: .common)
    }

    private func show() {
        if progress == 0 {
            image = isLinked ? Self.connected : Self.notConnected
        } else {
            image = Self.pill(progress, menuBarColor: menuBarColor)
        }
    }

    /// The colour the system gives the plain icon, which depends on the wallpaper behind the menu bar.
    private var menuBarColor: NSColor {
        let window = NSApp.windows.first { $0.className.contains("StatusBar") }
        return window?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua ? .black : .white
    }

    /// Follows the colour of the menu bar.
    static let connected: NSImage = {
        let image = Bundle.main.image(forResource: "MenuBarIcon") ?? NSImage()
        image.isTemplate = true
        return image
    }()

    /// Dimmed, like the system's icons for what is switched off.
    static let notConnected: NSImage = {
        let image = NSImage(size: connected.size, flipped: false) { rect in
            connected.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 0.4)
            return true
        }
        image.isTemplate = true
        return image
    }()

    /// The size and colours of the system's own microphone indicator.
    private static let pillSize = NSSize(width: 46, height: 23)
    private static let pillColor = NSColor.black.withAlphaComponent(0.7)
    /// On its dark pill the system uses the dark variant, whatever the appearance of the Mac.
    private static let orange: NSColor = {
        var color = NSColor.orange
        NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
            color = NSColor.systemOrange.usingColorSpace(.sRGB) ?? color
        }
        return color
    }()

    static func pill(_ progress: Double, menuBarColor: NSColor) -> NSImage {
        let icon = connected.size
        // The height stays, so that the icon in the middle never moves up or down.
        let size = NSSize(width: icon.width + (pillSize.width - icon.width) * progress, height: pillSize.height)
        let glyph = NSImage(size: icon, flipped: false) { rect in
            connected.draw(in: rect)
            (menuBarColor.blended(withFraction: progress, of: orange) ?? orange).set()
            rect.fill(using: .sourceAtop)
            return true
        }
        return NSImage(size: size, flipped: false) { rect in
            let height = icon.height + (pillSize.height - icon.height) * progress
            let shape = NSRect(x: 0, y: (rect.height - height) / 2, width: rect.width, height: height)
            pillColor.withAlphaComponent(pillColor.alphaComponent * progress).set()
            NSBezierPath(roundedRect: shape, xRadius: height / 2, yRadius: height / 2).fill()
            glyph.draw(in: NSRect(
                x: (rect.width - icon.width) / 2, y: (rect.height - icon.height) / 2, width: icon.width, height: icon.height
            ))
            return true
        }
    }
}
