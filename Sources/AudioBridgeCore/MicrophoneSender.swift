import Foundation
import Network
import os

/// Runs on the Mac with the microphone. It connects to the Mac that wants to use it, and opens the
/// microphone only while that Mac asks for audio.
public final class MicrophoneSender {
    public enum Status: Equatable {
        case off
        case connecting
        /// Not connected, trying again by itself. `isUnreachable` is false when the other Mac has answered with a no.
        case retrying(String, isUnreachable: Bool)
        case ready
        case streaming
        /// Connected, but the microphone does not work.
        case failed(String)
    }

    /// One way to reach the other Mac.
    private struct Route {
        let host: String
        let cableOnly: Bool
    }

    private let queue = DispatchQueue(label: "audio-bridge.sender", qos: .userInteractive)
    private let name: String
    private let makeSource: () -> MicrophoneSource
    private let onStatus: (Status) -> Void
    private let onOtherMac: (_ hostName: String, _ computerName: String) -> Void

    private var address: BridgeAddress?
    private var otherHostName: String?
    private var attempt = 0
    private var connection: BridgeConnection?
    /// The other Mac has answered on the current connection.
    private var isAccepted = false
    private var isOnCable = false
    private var cableWatch: DispatchSourceTimer?
    /// The other Mac has asked for audio. It asks only once, also when the microphone then fails.
    private var isWanted = false
    private var source: MicrophoneSource?
    private var delay = StreamDelay()

    private static let retryDelay = 3.0
    private static let cableTimeout = 1.5
    private static let cableCheckInterval = 5.0
    /// The other end of a cable that was just plugged in can take a while to get its address.
    private static let cableAttempts = 4
    private static let log = Logger(subsystem: "local.audio-bridge", category: "stream")

    /// `makeSource` runs each time the microphone is opened, so it can return the current choice.
    /// The callbacks run on a private queue. `onOtherMac` gives the other Mac's names; the first one is to be
    /// passed back as `alternateHost` next time.
    public init(
        name: String = BridgeAddress.localHostName,
        makeSource: @escaping () -> MicrophoneSource,
        onStatus: @escaping (Status) -> Void,
        onOtherMac: @escaping (_ hostName: String, _ computerName: String) -> Void = { _, _ in }
    ) {
        self.name = name
        self.makeSource = makeSource
        self.onStatus = onStatus
        self.onOtherMac = onOtherMac
    }

    /// Stays connected from now on: it retries until `disconnect()`, trying every route in turn.
    public func connect(to address: BridgeAddress, alternateHost: String? = nil) {
        queue.async { [self] in
            disconnectNow()
            self.address = address
            otherHostName = alternateHost
            attempt = 0
            onStatus(.connecting)
            watchForCable()
            open()
        }
    }

    public func disconnect() {
        queue.async { [self] in
            disconnectNow()
            onStatus(.off)
        }
    }

    /// Reopens the microphone if the other Mac is using it, to pick up a new choice.
    public func microphoneChanged() {
        queue.async { [self] in
            guard isWanted else { return }
            closeMicrophone()
            openMicrophone()
        }
    }

    private func disconnectNow() {
        address = nil
        cableWatch?.cancel()
        cableWatch = nil
        dropConnection()
    }

    private func dropConnection() {
        connection?.close()
        connection = nil
        isAccepted = false
        isOnCable = false
        isWanted = false
        closeMicrophone()
    }

    /// A direct cable between the Macs is faster and steadier than Wi-Fi, but has addresses of its own. The
    /// name leads to them, and is known once the other Mac has answered for the first time.
    private var routes: [Route] {
        let byAddress = [address?.host].compactMap { $0 }.map { Route(host: $0, cableOnly: false) }
        guard let otherHostName else { return byAddress }
        return [Route(host: otherHostName, cableOnly: true)] + byAddress + [Route(host: otherHostName, cableOnly: false)]
    }

    /// Looks for new interfaces itself: the system's path monitor leaves out a cable that leads only to another Mac.
    private func watchForCable() {
        var known = Set(BridgeAddress.localInterfaces.map(\.interface)), attempts = 0
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.cableCheckInterval, repeating: Self.cableCheckInterval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            // Never interrupts a recording: the new interface is still new at the next check.
            guard let self, !isWanted else { return }
            let current = Set(BridgeAddress.localInterfaces.map(\.interface))
            if !current.isSubset(of: known) { attempts = Self.cableAttempts }
            known = current
            guard attempts > 0, isAccepted, !isOnCable else { return }
            attempts -= 1
            startOver()
        }
        cableWatch = timer
        timer.resume()
    }

    private func startOver() {
        dropConnection()
        attempt = 0
        open()
    }

    private func open() {
        guard let address else { return }
        let route = routes[attempt % routes.count]
        attempt += 1
        let connection = BridgeConnection(
            NWConnection(
                host: NWEndpoint.Host(route.host), port: NWEndpoint.Port(rawValue: address.port)!,
                using: .bridge(secret: address.secret, cableOnly: route.cableOnly)
            ),
            queue: queue
        )
        let name = name
        connection.onReady = { [weak connection] in connection?.send(.hello(hostName: name, computerName: BridgeAddress.computerName)) }
        connection.onMessage = { [weak self] in self?.handle($0, on: route) }
        connection.onClose = { [weak self, weak connection] end in
            guard let self, let connection, self.connection === connection else { return }
            ended(on: route, because: end)
        }
        self.connection = connection
        connection.start()
        if route.cableOnly {
            queue.asyncAfter(deadline: .now() + Self.cableTimeout) { [weak self, weak connection] in
                guard let self, let connection, self.connection === connection, !isAccepted else { return }
                ended(on: route, because: .init(reason: "", isUnreachable: true))
            }
        }
    }

    private func ended(on route: Route, because end: BridgeConnection.End) {
        let wasAccepted = isAccepted
        dropConnection()
        // Most Macs have no cable between them, so that is no problem to report.
        if route.cableOnly, !wasAccepted { return open() }
        if wasAccepted { attempt = 0 }
        onStatus(.retrying(end.reason, isUnreachable: end.isUnreachable))
        let address = address
        queue.asyncAfter(deadline: .now() + Self.retryDelay) { [weak self] in
            guard let self, connection == nil, self.address == address else { return }
            open()
        }
    }

    private func handle(_ message: Message, on route: Route) {
        switch message {
        case .hello(let hostName, let computerName):
            isAccepted = true
            isOnCable = route.cableOnly
            onOtherMac(hostName, computerName)
            if otherHostName != hostName {
                otherHostName = hostName
                if !isOnCable { return startOver() }
            }
            Self.log.notice("Connected \(route.cableOnly ? "by cable" : "over the network", privacy: .public).")
            onStatus(.ready)
        case .start:
            isWanted = true
            if source == nil { openMicrophone() }
        case .stop:
            isWanted = false
            closeMicrophone()
            onStatus(.ready)
        case .received(let samples, let waiting):
            guard let connection else { return }
            connection.audioArrived(samples)
            delay.add(inTransit: connection.samplesInTransit, waiting: waiting)
        case .failed(let reason): ended(on: route, because: .init(reason: reason))
        default: break
        }
    }

    private func openMicrophone() {
        let source = makeSource()
        self.source = source
        delay = StreamDelay()
        onStatus(.streaming)
        source.start(
            onAudio: { [weak self, weak source] samples in
                self?.queue.async {
                    guard let self, let source, self.source === source else { return }
                    self.delay.started()
                    if self.connection?.sendAudio(samples) == false { self.delay.leftOut(samples.count) }
                }
            },
            onFailure: { [weak self, weak source] reason in
                self?.queue.async {
                    guard let self, let source, self.source === source else { return }
                    self.connection?.send(.failed(reason))
                    self.closeMicrophone()
                    self.onStatus(.failed(reason))
                }
            }
        )
    }

    private func closeMicrophone() {
        guard let source else { return }
        source.stop()
        self.source = nil
        Self.log.notice("\(self.delay.summary, privacy: .public)")
    }
}

/// How late the audio of one stream was, for the system log. See the README for how to read it.
private struct StreamDelay {
    private var dropped = 0
    private var firstDrop: Double?
    private let opened = DispatchTime.now()
    private var firstAudio: Double?
    private var worstTransit = 0
    private var totals: [Int] = []

    mutating func started() {
        if firstAudio == nil { firstAudio = age }
    }

    mutating func leftOut(_ samples: Int) {
        if firstDrop == nil { firstDrop = age }
        dropped += samples
    }

    private var age: Double { Double(DispatchTime.now().uptimeNanoseconds - opened.uptimeNanoseconds) / 1e6 }

    /// `inTransit` was sent and not confirmed yet; `waiting` has arrived and is not played yet.
    mutating func add(inTransit: Int, waiting: Int) {
        worstTransit = max(worstTransit, inTransit)
        totals.append(inTransit + waiting)
    }

    var summary: String {
        func ms(_ samples: Int) -> Int { Int(Double(samples) / bridgeSampleRate * 1000) }
        let sorted = totals.sorted()
        guard let worst = sorted.last else { return "Stream ended before any audio arrived." }
        return "Stream ended. Microphone opened in \(Int(firstAudio ?? 0)) ms. Delay: usually \(ms(sorted[sorted.count / 2])) ms, "
            + "at most \(ms(worst)) ms, of that on the network at most \(ms(worstTransit)) ms. Left out: \(ms(dropped)) ms"
            + (firstDrop.map { ", first after \(Int($0)) ms." } ?? ".")
    }
}
