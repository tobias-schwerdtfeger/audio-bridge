import AppKit
import AudioBridgeCore
import AVFoundation
import Combine
import ServiceManagement

/// The app's settings and the state of both roles. A Mac opens a session to use a remote microphone, connects its
/// own microphone to such a session, or does neither.
@MainActor
final class BridgeModel: ObservableObject {
    @Published private(set) var receiverStatus = MicrophoneReceiver.Status.off
    @Published private(set) var senderStatus = MicrophoneSender.Status.off
    @Published private(set) var microphones = Microphone.available
    @Published private(set) var driver = DriverInstaller.state
    @Published private(set) var isInstallingDriver = false
    @Published private(set) var sessionAddress: BridgeAddress?
    /// What went wrong with the last thing the person did in the panel. It is shown right there.
    @Published private(set) var problem: String?
    /// The address being tried for the first time. It is only remembered once it has worked.
    @Published private(set) var newAddress: BridgeAddress?
    /// The name of the Mac this one is or was last connected to.
    @Published private(set) var otherMacName: String?
    @Published var pastedAddress = "" {
        didSet { if pastedAddress != oldValue { dismissProblem() } }
    }
    @Published private(set) var microphoneID = BridgeModel.currentMicrophoneID
    private var newAddressDeadline = Date.distantPast
    private var subscriptions: [AnyCancellable] = []

    private enum Key {
        static let microphone = "microphone"
        /// On the Mac that uses the microphone.
        static let sessionSecret = "sessionSecret"
        /// On the Mac with the microphone.
        static let connectedAddress = "connectedAddress"
        static let connectedHostName = "connectedHostName"
        /// On both.
        static let otherMacName = "otherMacName"
    }

    private static let port: UInt16 = 5005
    /// How long a new address may be unreachable: time enough to answer macOS's question about the local network.
    private static let patience = 30.0
    private static let defaultInputProblem = "Choose Audio Bridge as the input in Sound settings."
    private let defaults = UserDefaults.standard

    private lazy var receiver = MicrophoneReceiver(
        onStatus: { [weak self] status in onMain { self?.receiverStatus = status } },
        onOtherMac: { [weak self] name in onMain { self?.remember(otherMac: name) } }
    )
    private lazy var sender = MicrophoneSender(
        makeSource: { MicrophoneCapture(microphoneID: BridgeModel.currentMicrophoneID) },
        onStatus: { [weak self] status in onMain { self?.senderChanged(to: status) } },
        onOtherMac: { [weak self] hostName, name in
            UserDefaults.standard.set(hostName, forKey: Key.connectedHostName)
            onMain { self?.connected(toMacNamed: name) }
        }
    )

    /// The person's choice, or else the best microphone there is right now. Only a choice is stored, so a Mac without a
    /// microphone uses the first one that is connected.
    private nonisolated static var currentMicrophoneID: String {
        let chosen = UserDefaults.standard.string(forKey: Key.microphone) ?? ""
        return chosen.isEmpty ? Microphone.preferred?.id ?? "" : chosen
    }

    var hasSession: Bool { sessionAddress != nil }
    var isSharing: Bool { senderStatus != .off && newAddress == nil }
    /// A new address is being tried and nothing is wrong with it so far.
    var isTryingAddress: Bool { newAddress != nil && problem == nil }
    /// The two Macs are connected right now.
    var isLinked: Bool {
        let receiverIsLinked = switch receiverStatus {
        case .ready, .streaming: true
        case .off, .waiting, .failed: false
        }
        let senderIsLinked = switch senderStatus {
        case .ready, .streaming: true
        case .off, .connecting, .retrying, .failed: false
        }
        return receiverIsLinked || senderIsLinked
    }
    var isMicrophoneOpen: Bool { receiverStatus == .streaming || senderStatus == .streaming }

    /// The state in a word or two, for the icon and its menu.
    var summary: String { isMicrophoneOpen ? "Microphone On" : isLinked ? "Connected" : "Not Connected" }

    /// The state in a sentence, for the panel.
    var detail: String {
        if hasSession, driver == .missing { return "Install the microphone to go on." }
        return switch (receiverStatus, senderStatus) {
        case (.waiting, _): "Waiting for Your Other Mac"
        case (.failed(let reason), _), (_, .failed(let reason)): reason
        case (_, .connecting): "Connecting…"
        case (_, .retrying(let reason, _)): "\(reason) Trying again…"
        default: summary
        }
    }

    init() {
        otherMacName = defaults.string(forKey: Key.otherMacName)

        if let secret = defaults.string(forKey: Key.sessionSecret) { openSession(secret: secret) }
        if let address = defaults.string(forKey: Key.connectedAddress).flatMap(BridgeAddress.init) {
            connectMicrophone(to: address, alternateHost: defaults.string(forKey: Key.connectedHostName))
        }
        subscriptions = [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification].map {
            NotificationCenter.default.publisher(for: $0).receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refresh() }
        }
    }

    /// Also stops trying a new address that has shown a problem: the person has moved on.
    func dismissProblem() {
        if newAddress != nil, problem != nil { giveUpNewAddress() }
        problem = nil
    }

    func choose(_ microphone: Microphone) {
        guard microphone.id != microphoneID else { return }
        defaults.set(microphone.id, forKey: Key.microphone)
        microphoneID = microphone.id
        sender.microphoneChanged()
    }

    /// Picks up what may have changed since the panel was last open.
    func refresh() {
        microphones = Microphone.available
        microphoneID = Self.currentMicrophoneID
        driver = DriverInstaller.state
        sessionAddress?.host = BridgeAddress.localHost
        if problem == Self.defaultInputProblem, AudioDevice.defaultInput == AudioDevice.bridgeMicrophone() { problem = nil }
    }

    /// Installs or updates the virtual microphone. A session that is already open goes on with it.
    func installDriver() {
        guard !isInstallingDriver else { return }
        isInstallingDriver = true
        problem = nil
        Task {
            defer { isInstallingDriver = false }
            do {
                guard try await DriverInstaller.install() else { return }
                // Until Core Audio has quit, the device from before an update is still listed.
                try await Task.sleep(for: .seconds(1))
                for _ in 0..<40 where AudioDevice.bridgeMicrophone() == nil {
                    try await Task.sleep(for: .milliseconds(250))
                }
                refresh()
                guard let device = AudioDevice.bridgeMicrophone() else {
                    problem = "macOS did not load the microphone. Restart this Mac and open Audio Bridge again."
                    return
                }
                if let secret = defaults.string(forKey: Key.sessionSecret) {
                    openSession(secret: secret)
                    do { try device.makeDefaultInput() } catch { problem = Self.defaultInputProblem }
                }
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    /// Opens the session now and at every launch, makes the remote microphone this Mac's input, and copies the address.
    func startSession() {
        refresh()
        guard let device = AudioDevice.bridgeMicrophone() else { return }
        do {
            try device.makeDefaultInput()
        } catch {
            problem = Self.defaultInputProblem
            return
        }
        problem = nil
        let secret = BridgeAddress.newSecret()
        defaults.set(secret, forKey: Key.sessionSecret)
        openSession(secret: secret)
        copyAddress()
    }

    func copyAddress() {
        refresh()
        guard let sessionAddress else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(sessionAddress.text, forType: .string)
    }

    /// The address stops working for good: a new session has a new one.
    func stopSession() {
        defaults.removeObject(forKey: Key.sessionSecret)
        sessionAddress = nil
        problem = nil
        remember(otherMac: nil)
        receiver.stop()
    }

    /// Connects this Mac's microphone now and, once that has worked, at every launch.
    func connect() {
        guard !isTryingAddress else { return }
        guard let address = BridgeAddress(pastedAddress) else {
            problem = "This address is incomplete. Copy it again."
            return
        }
        problem = nil
        newAddress = address
        newAddressDeadline = Date(timeIntervalSinceNow: Self.patience)
        defaults.removeObject(forKey: Key.connectedHostName)
        connectMicrophone(to: address, alternateHost: nil)
    }

    private func connected(toMacNamed name: String) {
        remember(otherMac: name)
        guard let address = newAddress else { return }
        defaults.set(address.text, forKey: Key.connectedAddress)
        newAddress = nil
        problem = nil
        pastedAddress = ""
    }

    private func senderChanged(to status: MicrophoneSender.Status) {
        guard newAddress != nil, case .retrying(let reason, let isUnreachable) = status else {
            senderStatus = status
            return
        }
        // An address that has never worked is more likely wrong than unlucky: let the person correct it. Only an
        // unreachable Mac is tried for a while longer, meanwhile the reason is already shown.
        let isFinal = !isUnreachable || Date() > newAddressDeadline
        problem = isFinal ? reason : "\(reason) Trying again…"
        if isFinal { giveUpNewAddress() }
    }

    private func giveUpNewAddress() {
        newAddress = nil
        senderStatus = .off
        sender.disconnect()
    }

    func disconnect() {
        defaults.removeObject(forKey: Key.connectedAddress)
        defaults.removeObject(forKey: Key.connectedHostName)
        remember(otherMac: nil)
        sender.disconnect()
    }

    var opensAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            objectWillChange.send()
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                // This is chosen in the menu, which is closed by now.
                let alert = NSAlert()
                alert.messageText = "Open at Login could not be changed."
                alert.informativeText = error.localizedDescription
                NSApp.activate()
                alert.runModal()
            }
        }
    }

    private func remember(otherMac name: String?) {
        otherMacName = name
        defaults.set(name, forKey: Key.otherMacName)
    }

    private func openSession(secret: String) {
        sessionAddress = BridgeAddress(host: BridgeAddress.localHost, port: Self.port, secret: secret)
        receiver.start(port: Self.port, secret: secret)
    }

    private func connectMicrophone(to address: BridgeAddress, alternateHost: String?) {
        // Known at once, so that nobody takes this Mac for one that is not set up.
        senderStatus = .connecting
        sender.connect(to: address, alternateHost: alternateHost)
        // Asked for now, while someone is at this Mac, and not when the other Mac first needs it. macOS
        // asks only until there is an answer, so a launch after an interrupted question asks again.
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
    }
}

/// Unlike separate tasks, these run in the order in which they were passed on.
private func onMain(_ work: @escaping @MainActor () -> Void) {
    DispatchQueue.main.async { MainActor.assumeIsolated(work) }
}
