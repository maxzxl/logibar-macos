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
        var isOn: Bool { service.status == .enabled || service.status == .requiresApproval }
        do {
            switch value {
            case "on": try service.register()
            case "off": try service.unregister()
            default: break
            }
        } catch where isOn != (value == "on") {
            print("Open at login: \(error.localizedDescription)")
            exit(1)
        } catch {
            // It was on or off already, which macOS reports as an error.
        }
        if value == "off" {
            print("Open at login: off")
            exit(0)
        }
        switch service.status {
        case .enabled: print("Open at login: on")
        case .requiresApproval: print("Open at login: waiting for approval in System Settings › General › Login Items")
        case .notRegistered: print("Open at login: off")
        default: print("Open at login: not available (run the binary inside LogiBar.app)")
        }
        exit(service.status == .enabled ? 0 : 1)
    }

    if arguments.contains("--status") {
        let tracker = Tracker(defaults: nil)
        if debug { tracker.log = log }
        func finish(_ snapshot: Snapshot) -> Never {
            for device in snapshot.devices { print(device.summary) }
            if snapshot.state == .denied {
                print("No access to a Logitech device; allow it under Privacy & Security › Input Monitoring")
            } else if snapshot.devices.isEmpty {
                print("No Logitech device found")
            }
            exit(snapshot.devices.contains { $0.status == .live } ? 0 : 1)
        }
        // Done when every device has answered, one way or the other.
        let check = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                let snapshot = tracker.snapshot
                let isWaiting = snapshot.devices.contains { $0.status == .reading || $0.status == .waking }
                if !tracker.isBusy, !isWaiting { finish(snapshot) }
            }
        }
        RunLoop.main.add(check, forMode: .common)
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
