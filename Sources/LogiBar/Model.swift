import AppKit

/// Localized text. The keys are the English strings; Resources/de.lproj has German.
func L(_ key: String) -> String { NSLocalizedString(key, comment: "") }
func L(_ key: String, _ argument: String) -> String { String(format: L(key), argument) }

/// One device as the menu shows it.
struct Device: Equatable {
    enum Status: Equatable {
        /// Found; its first answer is on the way.
        case reading
        case live, asleep, waking, unreadable
    }

    var id: String
    var name: String
    var kind: Kind
    var status: Status
    /// "LIGHTSPEED", "Bolt", "Unifying", "USB", "Bluetooth", …
    var transport: String
    /// On its own cable.
    var wired = false
    var battery: Battery?
    /// When `battery` was read. A reading survives sleep and restarts.
    var measured: Date?

    /// A reading that is not live and older than half an hour is shown dimmed.
    func isStale(at now: Date = Date()) -> Bool {
        guard battery != nil, let measured else { return true }
        return status != .live && now.timeIntervalSince(measured) > 30 * 60
    }

    var isLow: Bool {
        guard let battery else { return false }
        return battery.charge == .fault || (battery.charge == .discharging && battery.percent <= 10)
    }

    var subtitle: String {
        switch status {
        case .reading: return L("Reading…")
        case .waking: return L("Connecting…")
        case .asleep: return kind == .headset ? L("Off") : L("Sleeping")
        case .unreadable: return L("Battery not readable")
        case .live:
            switch battery?.charge {
            case .charging: return transport + " · " + L("Charging")
            case .full: return transport + " · " + L("Fully charged")
            case .fault: return transport + " · " + L("Charging error")
            case .discharging, nil: return wired ? transport : transport + " · " + L("Connected")
            }
        }
    }

    func footer(at now: Date = Date()) -> String {
        if battery != nil, let measured {
            let time = Self.time(measured, now: now)
            return status == .live ? L("Updated %@", time) : L("Last measured %@", time)
        }
        switch status {
        case .reading, .waking, .asleep:
            switch kind {
            case .mouse: return L("Move the mouse to wake it")
            case .headset: return L("Turn the headset on")
            case .keyboard, .other: return L("Use the device to wake it")
            }
        case .live, .unreadable:
            return L("The device reports no battery level")
        }
    }

    var dotColor: NSColor {
        switch status {
        case .live: return .systemGreen
        case .waking, .reading: return .systemYellow
        case .unreadable: return .systemRed
        case .asleep: return .systemGray
        }
    }

    /// Green, then orange from 20 %, red from 10 %; green while charging.
    var levelColor: NSColor {
        guard let battery else { return .tertiaryLabelColor }
        if battery.charge == .fault { return .systemRed }
        if battery.charge != .discharging { return .systemGreen }
        if battery.percent <= 10 { return .systemRed }
        if battery.percent <= 20 { return .systemOrange }
        return .systemGreen
    }

    /// One line, for the tooltip, VoiceOver and `--status`.
    var summary: String {
        var parts = [name]
        if let battery { parts.append("\(battery.percent) %") }
        parts.append(subtitle)
        return parts.joined(separator: " · ")
    }

    static func time(_ date: Date, now: Date) -> String {
        let clock = date.formatted(date: .omitted, time: .shortened)
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return L("at %@", clock) }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) { return L("yesterday at %@", clock) }
        return L("on %@", date.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
    }

    static func fallbackName(_ kind: Kind) -> String {
        switch kind {
        case .mouse: return L("Logitech mouse")
        case .keyboard: return L("Logitech keyboard")
        case .headset: return L("Logitech headset")
        case .other: return L("Logitech device")
        }
    }
}

/// Everything the app shows.
struct Snapshot: Equatable {
    /// `denied`: macOS blocks at least one device; the others still work.
    enum State: Equatable { case searching, denied, ready }

    var state: State
    var devices: [Device]

    /// The device the user chose. LogiBar 1.0 saved only the model, without
    /// the number of the unit.
    func device(chosen id: String) -> Device? {
        devices.first { $0.id == id } ?? devices.first { $0.id.hasPrefix(id + "-") }
    }

    /// The device in the menu bar: the chosen one while it is around, else
    /// the one with the lowest charge, so the device that needs attention shows.
    func menuBarDevice(preferring id: String?) -> Device? {
        if let id, let chosen = device(chosen: id) { return chosen }
        let measured = devices.filter { $0.battery != nil }
        return measured.min { ($0.battery!.percent, $0.name) < ($1.battery!.percent, $1.name) } ?? devices.first
    }
}
