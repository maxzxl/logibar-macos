import AppKit
import ServiceManagement

// LogiBar                        the menu bar app
// LogiBar --status               prints a line per device and exits: 0 when one has a live reading
// LogiBar --debug                logs every report to stderr (also with --status)
// LogiBar --open-at-login on|off  turns the login item on or off, like the menu item, and exits

let arguments = CommandLine.arguments
let debug = arguments.contains("--debug")

func log(_ message: String) {
    FileHandle.standardError.write(Data("\(Date().formatted(.iso8601.time(includingFractionalSeconds: true))) \(message)\n".utf8))
}

MainActor.assumeIsolated {
    if let flag = arguments.firstIndex(of: "--open-at-login") {
        // Registers this app bundle, so run the binary inside LogiBar.app.
        let service = SMAppService.mainApp
        let value = arguments.dropFirst(flag + 1).first
        do {
            switch value {
            case "on": try service.register()
            case "off": try service.unregister()
            default: break
            }
        } catch {
            print("Open at login: \(error.localizedDescription)")
            exit(1)
        }
        switch service.status {
        case .enabled: print("Open at login: on")
        case .requiresApproval: print("Open at login: waiting for approval in System Settings › General › Login Items")
        case .notRegistered: print("Open at login: off")
        default: print("Open at login: not available (run the binary inside LogiBar.app)")
        }
        exit(value == "off" || service.status == .enabled ? 0 : 1)
    }

    if arguments.contains("--status") {
        let tracker = Tracker(defaults: nil)
        if debug { tracker.log = log }
        func finish(_ snapshot: Snapshot) -> Never {
            if snapshot.devices.isEmpty {
                print(snapshot.state == .denied ? "No access to USB devices" : "No Logitech device found")
            }
            for device in snapshot.devices { print(device.summary) }
            exit(snapshot.devices.contains { $0.status == .live } ? 0 : 1)
        }
        // Done when every device has answered, one way or the other.
        tracker.onChange = { snapshot in
            if snapshot.state == .denied { finish(snapshot) }
            if snapshot.state == .ready,
               !snapshot.devices.contains(where: { $0.status == .reading || $0.status == .waking }) {
                // Another device may still be on its way; wait a moment for it.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    let latest = tracker.snapshot
                    if !latest.devices.contains(where: { $0.status == .reading || $0.status == .waking }) {
                        finish(latest)
                    }
                }
            }
        }
        tracker.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { finish(tracker.snapshot) }
        RunLoop.main.run()
    }

    let app = NSApplication.shared
    let controller = AppController(log: debug ? log : nil)
    app.setActivationPolicy(.accessory)
    app.delegate = controller
    if debug { log("debug logging is on") }
    withExtendedLifetime(controller) { app.run() }
}
