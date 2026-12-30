import AppKit
import ServiceManagement

/// The status item and its menu. A plain NSMenu: macOS places it right under
/// the icon, like its own menu extras, and it costs nothing while closed.
@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let tracker = Tracker()
    private var item: NSStatusItem!
    private let menu = NSMenu()
    /// The rows at the top of the menu, one per device, reused by device ID.
    private var rows: [NSMenuItem] = []
    private let pickItem = NSMenuItem(title: L("Show in Menu Bar"), action: nil, keyEquivalent: "")
    private let percentItem = NSMenuItem(title: L("Show Percentage"), action: nil, keyEquivalent: "")
    private let loginItem = NSMenuItem(title: L("Open at Login"), action: nil, keyEquivalent: "")
    private var isOpen = false

    init(log: ((String) -> Void)? = nil) {
        super.init()
        tracker.log = log
    }

    private var showPercent: Bool {
        get { UserDefaults.standard.object(forKey: "showPercent") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "showPercent") }
    }

    /// The device the user put in the menu bar; nil picks the lowest charge.
    private var pinned: String? {
        get { UserDefaults.standard.string(forKey: "menuBarDevice") }
        set { UserDefaults.standard.set(newValue, forKey: "menuBarDevice") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "LogiBar"
        item.button?.imagePosition = .imageLeading

        menu.delegate = self
        menu.autoenablesItems = false
        menu.addItem(.separator())
        pickItem.submenu = NSMenu()
        menu.addItem(pickItem)
        for (entry, action) in [(percentItem, #selector(togglePercent)), (loginItem, #selector(toggleLogin))] {
            entry.target = self
            entry.action = action
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: L("Quit LogiBar"), action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))
        item.menu = menu

        tracker.onChange = { [weak self] _ in self?.render() }
        render()
        tracker.start()
    }

    func menuWillOpen(_ menu: NSMenu) {
        isOpen = true
        percentItem.state = showPercent ? .on : .off
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        let now = Date()
        for row in rows { (row.view as? DeviceView)?.now = now }
        tracker.refresh()
    }

    func menuDidClose(_ menu: NSMenu) { isOpen = false }

    private func render() {
        let snapshot = tracker.snapshot
        updateRows(snapshot)
        updatePicker(snapshot)

        guard let button = item?.button else { return }
        let device = snapshot.menuBarDevice(preferring: pinned)
        let battery = device?.battery
        button.image = Icons.status(kind: device?.kind ?? .mouse, percent: battery?.percent,
                                    charging: battery?.charge == .charging)
        if showPercent, let battery {
            button.attributedTitle = NSAttributedString(string: "\(battery.percent)%", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
                .foregroundColor: device?.isLow == true ? NSColor.systemRed : NSColor.labelColor,
                .baselineOffset: 0.5,
            ])
        } else {
            button.title = ""
        }
        button.appearsDisabled = device?.isStale() ?? true
        var lines = snapshot.devices.map(\.summary)
        if Self.showsMessage(snapshot) { lines.append(Self.message(snapshot).title) }
        let summary = lines.joined(separator: "\n")
        button.toolTip = summary
        button.setAccessibilityLabel(summary)
    }

    /// One row per device, and a message row while there is none or one is blocked.
    private func updateRows(_ snapshot: Snapshot) {
        var contents: [DeviceView.Content] = snapshot.devices.map { .device($0) }
        if Self.showsMessage(snapshot) {
            let message = Self.message(snapshot)
            contents.append(.message(title: message.title, detail: message.detail))
        }
        while rows.count > contents.count { menu.removeItem(rows.removeLast()) }
        let now = Date()
        for (i, content) in contents.enumerated() {
            if i < rows.count, let view = rows[i].view as? DeviceView {
                view.content = content
                if !isOpen { view.now = now }
            } else {
                let row = NSMenuItem()
                row.view = DeviceView(content)
                menu.insertItem(row, at: i)
                rows.append(row)
            }
        }
    }

    private func updatePicker(_ snapshot: Snapshot) {
        guard let submenu = pickItem.submenu else { return }
        submenu.removeAllItems()
        let automatic = NSMenuItem(title: L("Lowest Charge"), action: #selector(pick(_:)), keyEquivalent: "")
        automatic.target = self
        let chosen = pinned.flatMap(snapshot.device(chosen:))
        automatic.state = chosen == nil ? .on : .off
        submenu.addItem(automatic)
        submenu.addItem(.separator())
        for device in snapshot.devices {
            let entry = NSMenuItem(title: device.name, action: #selector(pick(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = device.id
            entry.image = NSImage(systemSymbolName: Icons.symbol(device.kind), accessibilityDescription: nil)
            entry.state = device.id == chosen?.id ? .on : .off
            submenu.addItem(entry)
        }
        // Choosing only makes sense with more than one device.
        pickItem.isHidden = snapshot.devices.count < 2
    }

    private static func showsMessage(_ snapshot: Snapshot) -> Bool {
        snapshot.devices.isEmpty || snapshot.state == .denied
    }

    private static func message(_ snapshot: Snapshot) -> (title: String, detail: String) {
        switch snapshot.state {
        case .searching: return (L("Looking for devices…"), L("Logitech receivers, cables and headsets"))
        case .denied: return (L("No access to a Logitech device"), L("Allow LogiBar under Privacy & Security › Input Monitoring"))
        case .ready: return (L("No Logitech device found"), L("Plug in a receiver, cable or headset"))
        }
    }

    @objc private func pick(_ sender: NSMenuItem) {
        pinned = sender.representedObject as? String
        render()
    }

    @objc private func togglePercent() {
        showPercent.toggle()
        render()
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            NSLog("LogiBar: login item: %@", error.localizedDescription)
        }
        if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }
}
