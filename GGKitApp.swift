import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

@main
struct GGKitApp: App {
    @NSApplicationDelegateAdaptor(FirmwareWriteLifetime.self) private var appDelegate

    var body: some Scene {
        Window("GGKit Pedals", id: "pedals") {
            PedalWindow()
                .frame(minWidth: 740, minHeight: 565)
        }
        .defaultSize(width: 790, height: 590)
    }
}

@MainActor
final class FirmwareWriteLifetime: NSObject, NSApplicationDelegate {
    static var programming = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Self.programming ? .terminateCancel : .terminateNow
    }
}

@MainActor
final class PedalWindowModel: ObservableObject {
    enum Phase {
        case disconnected, connecting, live, disconnecting
    }

    struct Notice {
        let message: String
        var isError = false
    }

    @Published var selectedPort = ""
    @Published var inputs = PedalProfile.defaults.values.map(String.init)
    @Published private(set) var ports: [String] = []
    @Published private(set) var boardDetected = false
    @Published private(set) var startupID: UInt64?
    @Published private(set) var phase = Phase.disconnected
    @Published private(set) var positions: PedalPositions?
    @Published private(set) var firmware: String?
    @Published private(set) var notice: Notice?
    @Published private(set) var applying = false
    @Published private(set) var startupProgress: GGKitFirmwareProgress?
    @Published private(set) var verifiedStartupID: UInt64?
    var waitingForRestart: Bool { verifiedStartupID != nil }
    @Published private(set) var hasInterruptedStartupWrite = false

    private struct StartupJob {
        let location: UInt32
        let image: Data
        let backupFolder: URL
    }

    private let firmwareWriter = GGKitFirmwareWriter()
    private var startupTask: Task<Void, Never>?
    private var retryJob: StartupJob?
    private var reconnectOnArrival = false
    private let connection = GGKitConnection()
    private var monitoring: Task<Void, Never>?
    private var pendingProfile: PedalProfile?

    var scanStep: PedalScanStep? {
        if let startupProgress {
            switch startupProgress {
            case .waitingForUSB: return .unplugToWrite
            case .waitingForStartup: return .findingUpdatePort
            case .missedStartup: return .missedUpdatePort
            case .readingFlash, .erasing, .writing, .verifying: return nil
            }
        }
        guard phase == .disconnected, ports.isEmpty else { return nil }
        if let startupID {
            return startupID == verifiedStartupID ? .unplugToDrive : .starting(startupID)
        }
        if boardDetected { return .waitingForSerial }
        return .searching
    }

    var connectionStatus: String {
        if let startupProgress {
            switch startupProgress {
            case .waitingForUSB, .waitingForStartup, .missedStartup:
                return "Waiting for the GGKit update port."
            case .readingFlash:
                return "Keep the cable connected. Checking the board and reading its flash before saving."
            case .erasing:
                return "Preparing the controller’s flash. Keep the GGKit connected."
            case .writing(let current, let total):
                return "Writing the startup profile · \(current * 100 / total)%. Keep the cable connected until verification finishes."
            case .verifying:
                return "Comparing the complete flash readback. Keep the GGKit connected."
            }
        }
        switch phase {
        case .connecting:
            return "Waiting for the pedals to respond…"
        case .disconnecting:
            return "Closing the serial connection…"
        case .live:
            if let firmware { return "Live · Firmware \(firmware)" }
            return "Live"
        case .disconnected:
            if waitingForRestart {
                return "Select the restarted GGKit and click Connect to check its live readings."
            }
            return "GGKit detected. Click Connect for live readings."
        }
    }

    func refresh() {
        guard phase == .disconnected, startupTask == nil else { return }
        do {
            let scan = try GGKitDiscovery.scan()
            let wasMissing = ports.isEmpty
            if ports != scan.paths { ports = scan.paths }
            if boardDetected != scan.boardDetected { boardDetected = scan.boardDetected }
            if startupID != scan.startupID { startupID = scan.startupID }
            if !ports.contains(selectedPort) {
                let selection = ports.count == 1 ? ports[0] : ""
                if selectedPort != selection { selectedPort = selection }
            }
            if reconnectOnArrival && ports.count == 1 && (waitingForRestart || wasMissing) {
                connect()
            }
        } catch {
            ports = []
            selectedPort = ""
            boardDetected = false
            startupID = nil
            notice = Notice(message: error.localizedDescription, isError: true)
        }
    }

    func connect() {
        guard startupTask == nil, monitoring == nil, ports.contains(selectedPort) else { return }
        let port = selectedPort
        reconnectOnArrival = false
        phase = .connecting
        if !waitingForRestart { notice = nil }
        monitoring = Task { await self.monitor(port: port) }
    }

    func disconnect() {
        guard let monitoring else { return }
        phase = .disconnecting
        positions = nil
        notice = nil
        monitoring.cancel()
    }

    func apply() {
        guard startupTask == nil, phase == .live, !applying else { return }
        do {
            pendingProfile = try PedalProfile(inputs: inputs)
            applying = true
            notice = Notice(message: "Waiting for the GGKit to confirm the settings…")
        } catch {
            notice = Notice(message: error.localizedDescription, isError: true)
        }
    }

    func writeStartupProfile() {
        guard startupTask == nil, phase == .live, !applying else { return }
        do {
            let profile = try PedalProfile(inputs: inputs)
            guard let stock = Bundle.main.url(forResource: "blueLogitechRevC", withExtension: "bin") else {
                throw FirmwareImageError.unexpectedReference
            }
            let image = try GGKitRevCFirmware.withStartupProfile(profile, stock: Data(contentsOf: stock))
            let location = try GGKitDiscovery.physicalLocation(of: selectedPort)
            let backupFolder = Bundle.main.bundleURL.deletingLastPathComponent()
                .appendingPathComponent("Firmware reference", isDirectory: true)
            let dialog = NSAlert()
            dialog.messageText = "Save to the pedals with two USB power cycles?"
            dialog.informativeText = """
            For GGKit PCB001C, firmware 1.0.4. Each cycle means unplugging until the light goes out, then reconnecting. Click Allow if asked.

            1. After confirming, cycle once to enter update mode. Give it 20 seconds after plugging in. If the board is missed, repeat this step. You can use another socket.

            Keep the cable connected during writing and verification. If interrupted, keep the app open and use Retry Startup Write.

            2. When verification succeeds, cycle once to start the pedals. The app checks live readings automatically. If needed, repeat only this last cycle.
            """
            dialog.addButton(withTitle: "Write Startup Profile")
            dialog.addButton(withTitle: "Cancel")
            guard dialog.runModal() == .alertFirstButtonReturn else { return }
            startWriting(StartupJob(location: location, image: image, backupFolder: backupFolder))
        } catch {
            notice = Notice(message: error.localizedDescription, isError: true)
        }
    }

    func retryStartupWrite() {
        guard startupTask == nil, let retryJob else { return }
        startWriting(retryJob)
    }

    func cancelStartupWrite() {
        guard startupProgress?.canCancel == true else { return }
        startupTask?.cancel()
    }

    private func startWriting(_ job: StartupJob) {
        let previousMonitor = monitoring
        let singleBoard = ports.count <= 1
        startupProgress = .waitingForUSB
        hasInterruptedStartupWrite = false
        notice = nil
        positions = nil
        previousMonitor?.cancel()
        startupTask = Task {
            await previousMonitor?.value
            defer {
                FirmwareWriteLifetime.programming = false
                startupProgress = nil
                startupTask = nil
                refresh()
            }
            do {
                try Task.checkCancellation()
                let verified = try await firmwareWriter.write(
                    job.image, at: job.location, backupFolder: job.backupFolder
                ) { [self] progress in
                    startupProgress = progress
                    FirmwareWriteLifetime.programming = !progress.canCancel
                }
                retryJob = nil
                verifiedStartupID = verified.startupID
                reconnectOnArrival = singleBoard
                let result = verified.written ? "The complete flash readback matched." : "The requested profile is already in flash."
                notice = Notice(message: "\(result) No further write is needed.")
            } catch is CancellationError {
                hasInterruptedStartupWrite = retryJob != nil
                notice = Notice(message: retryJob == nil
                    ? "Cancelled before erase. If the GGKit is in update mode, unplug it until the light goes out, reconnect and click Connect."
                    : "Retry cancelled. The previous write may be incomplete. Keep the app open and use Retry Startup Write.")
            } catch {
                if FirmwareWriteLifetime.programming {
                    retryJob = job
                }
                if retryJob != nil {
                    notice = Notice(
                        message: "Firmware may be incomplete. \(error.localizedDescription) Keep the app open. Click Retry Startup Write and follow both cycles with the original board.",
                        isError: true
                    )
                } else {
                    notice = Notice(
                        message: "Stopped before erase. \(error.localizedDescription) Reconnect, click Connect and start the write again. Your draft is still here.",
                        isError: true
                    )
                }
                hasInterruptedStartupWrite = retryJob != nil
            }
        }
    }

    func loadProfile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Load"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            let profile = try PedalProfile(profileData: Data(contentsOf: file, options: .mappedIfSafe))
            inputs = profile.values.map(String.init)
            notice = Notice(message: "Loaded \(file.lastPathComponent) into the draft.")
        } catch {
            notice = Notice(message: "Could not load the profile. \(error.localizedDescription)", isError: true)
        }
    }

    func saveProfile() {
        do {
            let profile = try PedalProfile(inputs: inputs)
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = "GGKit Profile.json"
            panel.prompt = "Save"
            guard panel.runModal() == .OK, let file = panel.url else { return }
            try profile.profileData().write(to: file, options: .atomic)
            notice = Notice(message: "Profile saved to \(file.lastPathComponent).")
        } catch {
            notice = Notice(message: "Could not save the profile. \(error.localizedDescription)", isError: true)
        }
    }

    private func monitor(port: String) async {
        do {
            try await connection.open(path: port)
            while !Task.isCancelled {
                if let requested = pendingProfile {
                    let reply = try await connection.apply(requested)
                    try Task.checkCancellation()
                    guard !reply.recalibrated else {
                        throw GGKitError.unexpectedReply(
                            expected: "an apply acknowledgement",
                            actual: "Recalibration acknowledgement (RA1)"
                        )
                    }
                    inputs = reply.profile.values.map(String.init)
                    firmware = reply.firmwareVersion
                    pendingProfile = nil
                    applying = false
                    if requested == reply.profile {
                        notice = Notice(message: "Temporary settings confirmed. Test the pedals now. No power cycle is needed. To keep them after power-off, use Write Startup Profile.")
                    } else {
                        notice = Notice(message: "The GGKit returned different settings. The draft now shows its reply.", isError: true)
                    }
                }
                let values = try await connection.readPositions()
                try Task.checkCancellation()
                positions = values
                phase = .live
                if waitingForRestart {
                    verifiedStartupID = nil
                    notice = Notice(message: "Startup profile verified. The pedals are live after restart. Test each pedal now.")
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch is CancellationError {
            if applying { notice = Notice(message: "Apply ended before the board’s reply was confirmed.", isError: true) }
        } catch {
            if !Task.isCancelled || applying {
                let message: String
                if waitingForRestart {
                    message = "Flash verified. \(error.localizedDescription) Reconnect and click Connect to check live readings. No new write is needed."
                } else if applying {
                    message = "Apply could not be confirmed. \(error.localizedDescription) Reconnect, check your draft and apply again."
                } else {
                    message = error.localizedDescription
                    reconnectOnArrival = phase == .live && ports.count == 1
                }
                notice = Notice(message: message, isError: true)
            }
        }
        await connection.close()
        verifiedStartupID = nil
        positions = nil
        firmware = nil
        pendingProfile = nil
        applying = false
        monitoring = nil
        phase = .disconnected
        refresh()
    }
}

enum PedalScanStep: Hashable {
    case unplugToWrite, findingUpdatePort, missedUpdatePort, unplugToDrive
    case searching, starting(UInt64), waitingForSerial

    var title: String {
        switch self {
        case .unplugToWrite: "Waiting for you to unplug the pedals"
        case .findingUpdatePort: "Scanning USB for update mode"
        case .missedUpdatePort: "Pedals detected · Update window missed"
        case .unplugToDrive: "Write verified · Waiting for you to unplug"
        case .searching: "Scanning USB for the GGKit"
        case .starting: "Update mode detected · Waiting for pedal mode"
        case .waitingForSerial: "GGKit detected · Waiting for the serial port"
        }
    }

    var waitingForUnplug: Bool {
        self == .unplugToWrite || self == .unplugToDrive || self == .missedUpdatePort
    }

    func guidance(retry: Bool, restarting: Bool) -> String {
        switch self {
        case .unplugToWrite:
            return "Unplug until the light goes out, then reconnect. Use the same socket or another one. Click Allow if asked."
        case .unplugToDrive:
            return "Safe to unplug now. Wait for the light to go out, then reconnect. The app will check live readings automatically."
        case .missedUpdatePort:
            return "Repeat cycle 1 now. Unplug until the light goes out, reconnect and click Allow promptly. The app is still listening."
        default:
            if retry {
                if self == .findingUpdatePort {
                    return "Connected for 20 seconds? Repeat cycle 1. Unplug until the light goes out and try another socket. The app keeps scanning for five minutes in total."
                }
                let action = restarting ? " Repeat cycle 2 only." : ""
                return "If the GGKit has been plugged in for 20 seconds, unplug until the light goes out and try another socket.\(action) Scanning continues."
            }
            if self == .findingUpdatePort {
                return "Reconnect the GGKit and click Allow promptly. If it has been plugged in for 20 seconds, repeat cycle 1 or try another socket."
            }
            if self == .searching {
                return "Plug in the GGKit and click Allow if asked. Give it 20 seconds after reconnecting. If it stays offline, try another USB socket."
            }
            return "Keep the cable connected. Click Allow if asked. Give the pedals 20 seconds to appear before trying another socket."
        }
    }
}

private struct PedalScanStatus: View {
    let step: PedalScanStep
    let restarting: Bool
    @State private var started = Date.now

    var body: some View {
        TimelineView(.periodic(from: started, by: 1)) { tick in
            let elapsed = max(0, Int(tick.date.timeIntervalSince(started)))
            let retry = !step.waitingForUnplug && elapsed >= 20
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(step.title).font(.headline)
                    Spacer()
                    if step.waitingForUnplug {
                        Text("Waiting · \(elapsed)s")
                    } else if retry {
                        Text("Still scanning · \(elapsed)s").foregroundStyle(.orange)
                    } else {
                        Text("Scanning · \(20 - elapsed)s until retry")
                    }
                }
                .monospacedDigit()
                Text(step.guidance(retry: retry, restarting: restarting))
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier("connectionStatus")
        }
        .onChange(of: step) { previous, next in
            // Between update mode and pedal mode USB can disappear briefly.
            if case .starting = previous, next == .searching { return }
            if next != .waitingForSerial { started = .now }
        }
    }
}

struct PedalWindow: View {
    @StateObject private var model = PedalWindowModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            connectionControls
            if let step = model.scanStep {
                PedalScanStatus(step: step, restarting: model.waitingForRestart)
            } else {
                HStack(spacing: 8) {
                    if model.startupProgress != nil || model.phase == .connecting || model.phase == .disconnecting {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    Text(model.connectionStatus)
                        .font(.subheadline.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("connectionStatus")
                }
            }
            Divider()
            HStack(alignment: .top, spacing: 14) {
                ForEach(Pedal.allCases, id: \.self) { pedal in
                    pedalControls(pedal)
                }
            }
            Text("Apply to Pedals lasts until power-off and needs no restart. Write Startup Profile takes two USB power cycles, one to save and one to start driving.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let notice = model.notice {
                Text(notice.message)
                    .foregroundStyle(notice.isError ? Color.red : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("operationStatus")
            }
            HStack(spacing: 10) {
                Button("Load Profile…", action: model.loadProfile)
                    .disabled(model.applying || model.startupProgress != nil)
                Button("Save Profile…", action: model.saveProfile)
                    .disabled(model.applying || model.startupProgress != nil)
                Spacer()
                if let progress = model.startupProgress {
                    if progress.canCancel {
                        Button("Cancel Startup Write", action: model.cancelStartupWrite)
                    }
                } else {
                    if model.hasInterruptedStartupWrite {
                        Button("Retry Startup Write", action: model.retryStartupWrite)
                    } else {
                        Button("Write Startup Profile…", action: model.writeStartupProfile)
                            .disabled(model.phase != .live || model.applying)
                    }
                    Button("Apply to Pedals", action: model.apply)
                        .buttonStyle(.borderedProminent)
                        .disabled(model.phase != .live || model.applying)
                }
            }
        }
        .padding(24)
        .onAppear(perform: model.refresh)
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            model.refresh()
        }
        .onDisappear {
            model.cancelStartupWrite()
            model.disconnect()
        }
    }

    @ViewBuilder private var connectionControls: some View {
        if model.startupProgress != nil {
            Text("Power cycle 1 of 2 · Save the startup profile").font(.headline)
        } else if model.waitingForRestart && model.ports.isEmpty {
            Text("Power cycle 2 of 2 · Start the pedals").font(.headline)
        } else {
            portControls
        }
    }

    private var portControls: some View {
        HStack(spacing: 10) {
            Picker("USB port", selection: $model.selectedPort) {
                if model.selectedPort.isEmpty {
                    Text(model.ports.isEmpty ? "No GGKit port" : "Select a port").tag("")
                }
                ForEach(model.ports, id: \.self) { path in
                    Text(path).tag(path)
                }
            }
            .disabled(model.phase != .disconnected)
            Button("Refresh", action: model.refresh)
                .disabled(model.phase != .disconnected || model.startupProgress != nil)
            if model.phase == .disconnected {
                Button("Connect", action: model.connect)
                    .disabled(model.selectedPort.isEmpty || model.startupProgress != nil)
            } else {
                Button("Disconnect", action: model.disconnect)
                    .disabled(model.phase == .disconnecting || model.applying || model.startupProgress != nil)
            }
        }
    }

    private func pedalControls(_ pedal: Pedal) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Live")
                    Spacer()
                    if let value = model.positions?.value(for: pedal) {
                        Text("\(value)%")
                            .font(.title3.monospacedDigit().weight(.medium))
                            .accessibilityIdentifier("live\(pedal.rawValue)")
                    } else {
                        Text(model.ports.isEmpty || model.startupProgress != nil ? "Offline" : "Idle")
                            .foregroundStyle(.secondary)
                    }
                }
                if let value = model.positions?.value(for: pedal) {
                    ProgressView(value: Double(value), total: 100)
                        .accessibilityLabel("\(pedal.rawValue) output")
                }
                Divider()
                ForEach(PedalProfile.settings.indices.filter { PedalProfile.settings[$0].pedal == pedal }, id: \.self) { index in
                    settingControl(index)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } label: {
            Text(pedal.rawValue).font(.headline)
        }
    }

    private func settingControl(_ index: Int) -> some View {
        let setting = PedalProfile.settings[index]
        return HStack {
            Text(setting.name)
                .help("Range \(setting.range.lowerBound) to \(setting.range.upperBound)")
            Spacer()
            TextField(setting.name, text: $model.inputs[index])
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .font(.body.monospacedDigit())
                .frame(width: 62)
                .accessibilityLabel("\(setting.pedal.rawValue) \(setting.name)")
                .accessibilityIdentifier(setting.code)
                .disabled(model.applying || model.startupProgress != nil)
        }
    }
}
