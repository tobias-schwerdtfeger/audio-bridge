import AudioBridgeCore
import Foundation

/// Puts the virtual microphone, which comes inside this app, where Core Audio looks for it.
enum DriverInstaller {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    enum State { case missing, outdated, installed }

    private static let folder = "/Library/Audio/Plug-Ins/HAL"
    private static let bundled = Bundle.main.url(forResource: "AudioBridge", withExtension: "driver")
    /// The signatures of the driver this app was built with. `Bundle` keeps what it read when the app started, so a
    /// driver that is exchanged later is noticed.
    private static let requirement = Bundle.main.object(forInfoDictionaryKey: "AudioBridgeDriverRequirement") as? String

    static var state: State {
        guard AudioDevice.bridgeMicrophone() != nil else { return .missing }
        guard let bundled, let new = version(of: bundled) else { return .installed }
        let old = version(of: URL(fileURLWithPath: "\(folder)/AudioBridge.driver")) ?? 0
        return old < new ? .outdated : .installed
    }

    /// Reads the file each time: `Bundle` would remember the version from before an update.
    private static func version(of driver: URL) -> Int? {
        let info = NSDictionary(contentsOf: driver.appendingPathComponent("Contents/Info.plist"))
        return (info?["CFBundleVersion"] as? String).flatMap(Int.init)
    }

    /// Runs as root. The app's folder can be changed by any program of this user, so the driver is first copied to where
    /// only root can write, and checked there. A driver that is already installed stays until then.
    static let script = """
        set -e; cd /; umask 022
        safe=$(mktemp -d "$3/audio-bridge.XXXXXX"); trap 'rm -rf "$safe"' EXIT
        ditto --norsrc --noextattr --noqtn "$1" "$safe/AudioBridge.driver"
        codesign --verify --strict --all-architectures -R "=$2" "$safe/AudioBridge.driver"
        chown -R root:wheel "$safe/AudioBridge.driver"
        mkdir -p "$4"; rm -rf "$4/AudioBridge.driver"; mv "$safe/AudioBridge.driver" "$4/"
        killall coreaudiod
        """

    private static let appleScript = """
        on run argv
            set command to "/bin/sh -c"
            repeat with argument in argv
                set command to command & " " & quoted form of argument
            end repeat
            do shell script command ¬
                with prompt "Audio Bridge wants to install its microphone. Sound on this Mac stops for a moment." ¬
                with administrator privileges
        end run
        """

    /// macOS asks for an administrator's password. Returns false when that was cancelled. Core Audio restarts,
    /// so the microphone appears a moment after this returns.
    static func install() async throws -> Bool {
        guard let bundled, let requirement else {
            throw Failure(errorDescription: "This copy of Audio Bridge is incomplete.")
        }
        return try await Task.detached {
            let process = Process(), errors = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", appleScript, script, "install", bundled.path, requirement, "/private/var/root", folder]
            process.standardError = errors
            try process.run()
            let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            if process.terminationStatus == 0 { return true }
            if message.contains("-128") { return false }
            throw Failure(errorDescription: "The microphone could not be installed: \(message)")
        }.value
    }
}
