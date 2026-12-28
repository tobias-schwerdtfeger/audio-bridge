import Darwin
import Foundation
import SystemConfiguration

/// What one Mac shows and the other pastes: `192.168.1.20:5005/<secret>`.
///
/// The secret is the key of the encrypted connection, so only a Mac that was given the address can
/// join the session.
public struct BridgeAddress: Equatable {
    public var host: String
    public var port: UInt16
    public var secret: String

    public init(host: String, port: UInt16, secret: String) {
        self.host = host
        self.port = port
        self.secret = secret
    }

    public init?(_ text: String) {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1].count == Self.secretLength else { return nil }
        let endpoint = parts[0].split(separator: ":", omittingEmptySubsequences: false)
        guard endpoint.count == 2, !endpoint[0].isEmpty, let port = UInt16(endpoint[1]), port > 0 else { return nil }
        self.init(host: String(endpoint[0]), port: port, secret: String(parts[1]))
    }

    public var text: String { "\(host):\(port)/\(secret)" }

    private static let secretLength = 24

    /// 24 characters out of 32 are 120 random bits.
    public static func newSecret() -> String {
        let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<secretLength).map { _ in alphabet.randomElement(using: &generator)! })
    }

    /// This Mac's name on the local network. It keeps working when the router hands out a new IP address.
    public static var localHostName: String {
        guard let name = SCDynamicStoreCopyLocalHostName(nil) as String? else { return ProcessInfo.processInfo.hostName }
        return name + ".local"
    }

    /// This Mac's name as shown in System Settings.
    public static var computerName: String {
        SCDynamicStoreCopyComputerName(nil, nil) as String? ?? localHostName
    }

    /// The IPv4 address of the first active Ethernet or Wi-Fi interface, or the local name without one.
    public static var localHost: String { reachableHost(of: localInterfaces) ?? localHostName }

    /// A bridge comes last: virtual machines and Internet Sharing use one for a network that other Macs cannot reach.
    static func reachableHost(of interfaces: [(interface: String, host: String)]) -> String? {
        let candidates = interfaces.filter { !$0.host.hasPrefix("169.254.") }
            .sorted { $0.interface.localizedStandardCompare($1.interface) == .orderedAscending }
        return (candidates.first { !$0.interface.hasPrefix("bridge") } ?? candidates.first)?.host
    }

    /// Every active Ethernet, Wi-Fi or Thunderbolt interface with its IPv4 address. A direct cable to
    /// another Mac has a self-assigned address, which starts with 169.254.
    static var localInterfaces: [(interface: String, host: String)] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var found: [(interface: String, host: String)] = []
        for entry in sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap({ $0?.pointee }) {
            let interface = String(cString: entry.ifa_name)
            guard interface.hasPrefix("en") || interface.hasPrefix("bridge"), Int32(entry.ifa_flags) & IFF_RUNNING != 0,
                  let address = entry.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            found.append((interface, String(cString: text)))
        }
        return found
    }
}
