import AudioBridgeCore
import SwiftUI

/// Built like the system's own menu bar panels, such as Displays: a bold title with a grey line below, grey
/// headings, rows with a round icon that is filled while the row is active, and plain text commands at the end.
/// Settings of the app itself are in the icon's context menu.
struct BridgeView: View {
    @ObservedObject var model: BridgeModel
    @State private var chosenRole: Role?
    @State private var justCopied = false

    enum Role: Hashable { case use, share }

    private var role: Role { chosenRole ?? (model.driver == .missing ? .share : .use) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Audio Bridge").font(.headline)
            Text(model.detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.hasSession {
                sessionSections
            } else if model.isSharing {
                sharingSections
            } else {
                setupSections
            }
        }
        .padding(EdgeInsets(top: 14, leading: 14, bottom: 8, trailing: 14))
        .frame(width: 308)
        .onAppear { model.refresh() }
        // The panel and the window can stay loaded while they are out of sight.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in model.refresh() }
    }

    // MARK: On the Mac that uses the microphone

    @ViewBuilder private var sessionSections: some View {
        PanelSection("Microphone From:") {
            DeviceRow(
                model.otherMacName ?? "No Mac Yet", icon: Self.icon(forMacNamed: model.otherMacName),
                tint: model.isMicrophoneOpen ? .orange : model.isLinked ? .accentColor : nil
            )
        }
        PanelDivider()
        if model.driver != .installed {
            CommandRow(installTitle ?? (model.driver == .missing ? "Install Microphone…" : "Update Microphone…")) { model.installDriver() }
        }
        problem
        CommandRow(justCopied ? "Address Copied" : "Copy Address") {
            model.copyAddress()
            showCopied()
        }
        CommandRow("Stop Session") { model.stopSession() }
    }

    // MARK: On the Mac with the microphone

    @ViewBuilder private var sharingSections: some View {
        PanelSection("Other Mac:") {
            DeviceRow(
                model.otherMacName ?? "Not Found Yet", icon: Self.icon(forMacNamed: model.otherMacName),
                tint: model.isLinked ? .accentColor : nil
            )
        }
        PanelSection("Microphone:") {
            ForEach(model.microphones) { microphone in
                let isChosen = microphone.id == model.microphoneID
                DeviceRow(
                    microphone.name, icon: "mic.fill",
                    tint: isChosen ? (model.isMicrophoneOpen ? .orange : .accentColor) : nil
                ) { model.choose(microphone) }
                    .accessibilityAddTraits(isChosen ? .isSelected : [])
            }
            if !model.microphones.contains(where: { $0.id == model.microphoneID }) {
                DeviceRow("Chosen Microphone Not Connected", icon: "mic.slash.fill", tint: nil)
            }
        }
        PanelDivider()
        CommandRow("Disconnect") { model.disconnect() }
    }

    // MARK: Before the first connection

    /// Both roles need one line of the same height, so choosing one moves nothing.
    @ViewBuilder private var setupSections: some View {
        PanelSection("This Mac:") {
            DeviceRow("Uses Another Mac’s Microphone", icon: "desktopcomputer", tint: role == .use ? .accentColor : nil) {
                choose(.use)
            }
            .accessibilityAddTraits(role == .use ? .isSelected : [])
            DeviceRow("Shares Its Microphone", icon: "mic.fill", tint: role == .share ? .accentColor : nil) {
                choose(.share)
            }
            .accessibilityAddTraits(role == .share ? .isSelected : [])
        }
        PanelDivider()
        HStack(spacing: 8) {
            switch role {
            case .share:
                TextField("Address", text: $model.pastedAddress, prompt: Text("Address from the other Mac"))
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.connect() }
                    .disabled(model.isTryingAddress)
                Button("Connect") { model.connect() }
                    .disabled(model.pastedAddress.isEmpty || model.isTryingAddress)
            case .use where model.driver == .installed:
                Text("Also copies the address.").font(.subheadline).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("Start Session") {
                    model.startSession()
                    if model.hasSession { showCopied() }
                }
            case .use:
                Text(model.driver == .missing ? "Needs its own microphone." : "Its microphone has an update.").font(.subheadline).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button(installTitle ?? (model.driver == .missing ? "Install…" : "Update…")) { model.installDriver() }.disabled(model.isInstallingDriver)
            }
        }
        .frame(height: 28)
        .padding(.bottom, 4)
        problem
    }

    /// Below the control it is about, so it moves nothing above it.
    @ViewBuilder private var problem: some View {
        if let problem = model.problem {
            Text(problem)
                .font(.subheadline)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 6)
        }
    }

    private var installTitle: String? { model.isInstallingDriver ? "Installing…" : nil }

    private func choose(_ role: Role) {
        guard !model.isTryingAddress, role != self.role else { return }
        chosenRole = role
        model.dismissProblem()
    }

    private func showCopied() {
        justCopied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            justCopied = false
        }
    }

    private static func icon(forMacNamed name: String?) -> String {
        let name = name?.lowercased() ?? ""
        if name.contains("mini") { return "macmini.fill" }
        if name.contains("studio") { return "macstudio.fill" }
        return name.contains("book") ? "laptopcomputer" : "desktopcomputer"
    }
}

/// Measured from the system's Displays panel.
private struct PanelDivider: View {
    var body: some View { Divider().padding(.top, 7).padding(.bottom, 6) }
}

private struct PanelSection<Rows: View>: View {
    private let title: String
    private let rows: Rows

    init(_ title: String, @ViewBuilder rows: () -> Rows) {
        self.title = title
        self.rows = rows()
    }

    var body: some View {
        PanelDivider()
        Text(title)
            .fontWeight(.semibold)
            .foregroundStyle(.secondary)
            .padding(.vertical, 4)
            .accessibilityAddTraits(.isHeader)
        rows
    }
}

/// A row with a round icon, filled with `tint` while it is active. Without an action it only shows a state.
private struct DeviceRow: View {
    private let title: String
    private let icon: String
    private let tint: Color?
    private let action: (() -> Void)?

    init(_ title: String, icon: String, tint: Color?, action: (() -> Void)? = nil) {
        self.title = title
        self.icon = icon
        self.tint = tint
        self.action = action
    }

    var body: some View {
        if let action {
            Button(action: action) { content }.buttonStyle(PanelRowStyle())
        } else {
            content
        }
    }

    private var content: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tint == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.white))
                .frame(width: 26, height: 26)
                .background(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary.opacity(0.1)), in: .circle)
            Text(title).lineLimit(1)
            Spacer(minLength: 0)
        }
        .frame(height: 32)
    }
}

private struct CommandRow: View {
    private let title: String
    private let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title).frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
        }
        .buttonStyle(PanelRowStyle())
    }
}

/// Highlights the row under the pointer, a little wider than its content, like a menu item.
private struct PanelRowStyle: ButtonStyle {
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(.rect)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.primary.opacity(configuration.isPressed ? 0.15 : isHovered ? 0.08 : 0))
                    .padding(.horizontal, -8)
            }
            .onHover { isHovered = $0 }
    }
}
