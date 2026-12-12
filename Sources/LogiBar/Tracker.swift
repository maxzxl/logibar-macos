import AppKit

/// The last battery reading of a device. It survives sleep and restarts for a day.
struct Reading: Codable, Equatable {
    var battery: Battery
    var date: Date
}

/// One way to reach a device. The same device can have two: its receiver
/// slot and its cable. They share a key, and the menu shows one row.
@MainActor
final class Peer {
    enum Route: Equatable {
        /// A pairing slot of a receiver; `family` is the register layout.
        case receiver(slot: UInt8, family: ReceiverFamily)
        /// HID++ at index 0xff: on its cable, on Bluetooth, or a headset dongle.
        case direct
        /// A Centurion headset behind its receiver's bridge.
        case centurion(bridge: UInt8)
    }

    let port: Port
    let route: Route
    let wpid: UInt16?
    var key: String
    var name: String
    var kind: Kind
    /// The name came from the device or its receiver, not a fallback.
    var named: Bool
    /// HID++ 1.0: the charge is in a register.
    var legacy = false
    var battery: (feature: UInt16, index: UInt8)?
    var status = Device.Status.reading
    /// Bumped by every link event, so an answer that was on its way before
    /// the event cannot overwrite what the event says.
    var generation = 0

    init(port: Port, route: Route, key: String, name: String?, kind: Kind, wpid: UInt16? = nil) {
        self.port = port
        self.route = route
        self.key = key
        self.name = name ?? Device.fallbackName(kind)
        self.named = name != nil
        self.kind = kind
        self.wpid = wpid
    }

    var index: UInt8 {
        if case let .receiver(slot, _) = route { return slot }
        return HIDPP.directIndex
    }

    var isDirect: Bool { route == .direct }
}

/// Finds every Logitech device and keeps its battery reading current. It
/// listens for link and battery events, like G HUB and logibar, so it talks
/// to the hardware only when something happens, plus a check every few
/// minutes as a safety net.
@MainActor
final class Tracker {
    static let tick: TimeInterval = 60
    /// Every this many ticks, every device is read.
    static let fullReadTicks = 5
    static let readingLifetime: TimeInterval = 24 * 60 * 60

    var onChange: ((Snapshot) -> Void)?
    var log: ((String) -> Void)? { didSet { transport.log = log } }
    private(set) var snapshot = Snapshot(state: .searching, devices: [])

    private final class Receiver {
        let port: Port
        var family: ReceiverFamily
        var notifying = false
        var scanning = false
        var rescan = false
        init(port: Port, family: ReceiverFamily) {
            self.port = port
            self.family = family
        }
    }

    private let transport = Transport()
    private let defaults: UserDefaults?
    private var ports: Set<ObjectIdentifier> = []
    private var setUps = 0
    private var receivers: [ObjectIdentifier: Receiver] = [:]
    private var peers: [Peer] = []
    private var readings: [String: Reading] = [:]
    private var wakeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var denied = false
    private var settled = false
    private var timer: Timer?
    private var ticks = 0

    /// `defaults` nil keeps nothing between launches.
    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        if let data = defaults?.data(forKey: "readings"),
           let saved = try? JSONDecoder().decode([String: Reading].self, from: data) {
            readings = saved.filter { Date().timeIntervalSince($0.value.date) < Self.readingLifetime }
        }
    }

    func start() {
        transport.onAttach = { [weak self] in self?.attached($0) }
        transport.onDetach = { [weak self] in self?.detached($0) }
        transport.onReport = { [weak self] port, report in self?.handle(report, from: port) }
        let result = transport.start()
        denied = result == kIOReturnNotPermitted || result == kIOReturnNotPrivileged
        if result != kIOReturnSuccess { log?(String(format: "IOHIDManagerOpen: 0x%08x", result)) }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemDidWake() }
        }
        // Devices already plugged in are matched right away; give them a moment.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            MainActor.assumeIsolated {
                self?.settled = true
                self?.publish()
            }
        }
        let timer = Timer(timeInterval: Self.tick, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickNow() }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        publish()
    }

    /// When the menu opens: read again what is not live and fresh.
    func refresh() {
        for peer in peers {
            if peer.status == .live, let reading = readings[peer.key],
               Date().timeIntervalSince(reading.date) < 30 { continue }
            Task { await read(peer) }
        }
        for receiver in receivers.values where !peers.contains(where: { $0.port === receiver.port }) {
            Task { await scan(receiver) }
        }
    }

    // MARK: Ports

    private func attached(_ port: Port) {
        ports.insert(ObjectIdentifier(port))
        setUps += 1
        publish()
        Task {
            if port.isCenturion {
                await setUpCenturion(port)
            } else if let family = HIDPP.receivers[port.productID] {
                await setUpReceiver(port, family: family)
            } else {
                await probeDirect(port)
            }
            setUps -= 1
            publish()
        }
    }

    private func detached(_ port: Port) {
        ports.remove(ObjectIdentifier(port))
        receivers[ObjectIdentifier(port)] = nil
        let gone = peers.filter { $0.port === port }
        peers.removeAll { $0.port === port }
        for peer in gone { wakeTasks.removeValue(forKey: ObjectIdentifier(peer))?.cancel() }
        // Off its cable, a device goes back to its receiver link.
        for cable in gone where cable.isDirect {
            for peer in peers where peer.key == cable.key {
                peer.generation += 1
                peer.status = .waking
                wake(peer)
            }
        }
        publish()
    }

    private func isAttached(_ port: Port) -> Bool { ports.contains(ObjectIdentifier(port)) }

    // MARK: Receivers

    private func setUpReceiver(_ port: Port, family: ReceiverFamily) async {
        let receiver = Receiver(port: port, family: family)
        receivers[ObjectIdentifier(port)] = receiver
        await configure(receiver)
    }

    private func configure(_ receiver: Receiver) async {
        receiver.notifying = await enableNotifications(receiver.port)
        if !receiver.notifying { log?("receiver sends no link events; reading its devices every minute") }
        await scan(receiver)
    }

    /// Turns on link notifications. It reads the register first and only adds
    /// the two flags, so flags that other software set stay as they are.
    private func enableNotifications(_ port: Port) async -> Bool {
        guard let reply = try? await transport.request({ _ in .readRegister(HIDPP.Register.notifications) }, on: port),
              reply.count >= 3 else { return false }
        let current = UInt32(reply[0]) << 16 | UInt32(reply[1]) << 8 | UInt32(reply[2])
        let wanted = HIDPP.notificationFlags
        if current & wanted == wanted { return true }
        let write = Request.writeRegister(HIDPP.Register.notifications, current | wanted)
        return (try? await transport.request({ _ in write }, on: port)) != nil
    }

    /// Reads the pairing slots and reads every paired device. The receiver
    /// answers for its slots even while the devices sleep.
    private func scan(_ receiver: Receiver) async {
        guard !receiver.scanning else {
            receiver.rescan = true
            return
        }
        receiver.scanning = true
        defer { receiver.scanning = false }
        let port = receiver.port
        repeat {
            receiver.rescan = false
            var found: [Peer] = []
            // A receiver that is not in the table is tried with both layouts.
            let layouts: [ReceiverFamily] = receiver.family == .unknown ? [.unifying, .bolt] : [receiver.family]
            for family in layouts {
                for slot in 1...family.slots {
                    let info = Request.readRegister(HIDPP.Register.receiverInfo, long: true,
                                                    sub: family.pairingRegister(slot: slot))
                    guard let reply = try? await transport.request({ _ in info }, on: port),
                          let pairing = HIDPP.pairing(reply, family: family) else { continue }
                    if let known = peers.first(where: { $0.port === port && $0.index == slot && $0.wpid == pairing.wpid }) {
                        found.append(known)
                        continue
                    }
                    let codename = family.codenameRegister(slot: slot)
                    let request = Request.readRegister(HIDPP.Register.receiverInfo, long: true,
                                                       sub: codename.sub, parameter: codename.parameter)
                    let name = (try? await transport.request({ _ in request }, on: port))
                        .flatMap { HIDPP.codename($0, family: family) }
                    var key = String(format: "%04x", pairing.wpid)
                    // Two identical devices on one receiver get a row each.
                    if found.contains(where: { $0.key == key }) { key += "-\(slot)" }
                    log?(String(format: "slot %d: %@ %04x \"%@\"", slot, pairing.kind.rawValue, pairing.wpid, name ?? "?"))
                    found.append(Peer(port: port, route: .receiver(slot: slot, family: family), key: key,
                                      name: name, kind: pairing.kind, wpid: pairing.wpid))
                }
                if !found.isEmpty {
                    receiver.family = family
                    break
                }
            }
            guard receivers[ObjectIdentifier(port)] === receiver else { return }
            peers.removeAll { peer in peer.port === port && !found.contains { $0 === peer } }
            peers += found.filter { peer in !peers.contains { $0 === peer } }
            publish()
            for peer in found { await read(peer) }
        } while receiver.rescan
    }

    // MARK: Direct devices and headsets

    /// A device at index 0xff: on its cable, on Bluetooth, or a headset
    /// dongle. A receiver that is not in the table answers as HID++ 1.0
    /// there, and is scanned like the known ones.
    private func probeDirect(_ port: Port) async {
        let peer = Peer(port: port, route: .direct, key: String(format: "usb-%04x", port.productID),
                        name: port.productName, kind: .other)
        do {
            try await describe(peer, updatingKey: true)
        } catch HIDError.legacy {
            log?(String(format: "%04x answers like a receiver", port.productID))
            await setUpReceiver(port, family: .unknown)
            return
        } catch {
            log?(String(format: "%04x: no HID++ 2.0 device (%@)", port.productID, "\(error)"))
            return
        }
        // Wired keyboards and other devices without a battery stay out of the menu.
        guard case .success(let battery) = await readBattery(peer), isAttached(port) else {
            log?("\(peer.name): no battery")
            return
        }
        log?("\(peer.name) (\(peer.kind.rawValue), key \(peer.key)) on \(port.transport)")
        peers.append(peer)
        record(battery, from: peer)
    }

    /// The headset sits behind its receiver's bridge, which forwards every
    /// message. The receiver answers even while the headset is off.
    private func setUpCenturion(_ port: Port) async {
        guard let reply = try? await transport.request({
                  .centurion(index: 0, function: 0, swid: $0, parameters: [0x00, 0x03])
              }, on: port),
              let bridge = reply.first, bridge != 0, isAttached(port) else {
            log?(String(format: "%04x: no Centurion bridge", port.productID))
            return
        }
        let peer = Peer(port: port, route: .centurion(bridge: bridge), key: String(format: "cent-%04x", port.productID),
                        name: Self.headsetName(port.productName), kind: .headset)
        log?("\(peer.name): Centurion headset, bridge at \(bridge)")
        peers.append(peer)
        publish()
        await read(peer)
    }

    /// DEVICE_NAME (0x0005) for name and kind, DEVICE_INFO (0x0003) for the
    /// wireless PID, which a device on its cable shares with its receiver slot.
    private func describe(_ peer: Peer, updatingKey: Bool) async throws {
        if let index = try await featureIndex(HIDPP.Feature.deviceName, of: peer) {
            if let type = try? await call(peer, index, 2).first { peer.kind = Kind(deviceType: type) }
            if let length = try? await call(peer, index, 0).first {
                var bytes: [UInt8] = []
                while bytes.count < min(Int(length), 48),
                      let part = try? await call(peer, index, 1, [UInt8(bytes.count)]), !part.isEmpty {
                    bytes += part.prefix(Int(length) - bytes.count)
                }
                if let name = HIDPP.text(bytes) {
                    peer.name = name
                    peer.named = true
                }
            }
        }
        if updatingKey, let index = try? await featureIndex(HIDPP.Feature.deviceInfo, of: peer),
           let info = try? await call(peer, index, 0), let model = HIDPP.modelID(info) {
            peer.key = String(format: "%04x", model)
        }
    }

    // MARK: Events

    private func handle(_ report: [UInt8], from port: Port) {
        if port.isCenturion {
            guard let peer = peers.first(where: { $0.port === port }),
                  case let .centurion(bridge) = peer.route,
                  let event = Centurion.Event(report: report, bridge: bridge) else { return }
            switch event {
            case .power(let on):
                linkChanged(peer, up: on)
            case let .headset(index, function, payload):
                // Its battery reading: our own late answers, other apps' and its own reports.
                guard index == peer.battery?.index, function == 0,
                      let battery = Centurion.battery(payload) else { return }
                record(battery, from: peer)
            }
            return
        }
        guard let event = Event(report: report) else { return }
        switch event {
        case let .link(slot, up):
            guard let receiver = receivers[ObjectIdentifier(port)] else { return }
            if let peer = peers.first(where: { $0.port === port && $0.index == slot }) {
                linkChanged(peer, up: up)
            } else if up {
                // A device that was paired after the last scan.
                Task { await scan(receiver) }
            }
        case let .feature(device, index, function, payload):
            // Battery features report changes as their event 0.
            guard function == 0, let peer = peers.first(where: { $0.port === port && $0.index == device }),
                  let feature = peer.battery, feature.index == index,
                  let battery = HIDPP.battery(feature: feature.feature, payload: payload) else { return }
            log?("\(peer.name): battery event \(battery.percent) % \(battery.charge)")
            record(battery, from: peer)
        }
    }

    private func linkChanged(_ peer: Peer, up: Bool) {
        log?("\(peer.name): link \(up ? "up" : "down")")
        peer.generation += 1
        if up {
            peer.status = .waking
            wake(peer)
        } else {
            wakeTasks.removeValue(forKey: ObjectIdentifier(peer))?.cancel()
            peer.status = .asleep
        }
        publish()
    }

    /// After its link comes up a device needs a moment before it answers.
    private func wake(_ peer: Peer) {
        let id = ObjectIdentifier(peer)
        wakeTasks[id]?.cancel()
        let generation = peer.generation
        wakeTasks[id] = Task {
            for (attempt, seconds) in [1.0, 4.0].enumerated() {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                guard !Task.isCancelled, peer.generation == generation else { return }
                if await read(peer, failQuietly: attempt == 0) { return }
            }
        }
    }

    private func systemDidWake() {
        // A receiver may have lost its notification flags while the Mac slept.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                for receiver in self.receivers.values { Task { await self.configure(receiver) } }
                for peer in self.peers where peer.route == .direct || peer.port.isCenturion {
                    Task { await self.read(peer) }
                }
            }
        }
    }

    private func tickNow() {
        ticks += 1
        let everything = ticks % Self.fullReadTicks == 0
        for peer in peers where everything || readsOften(peer) {
            Task { await read(peer) }
        }
        if everything {
            for receiver in receivers.values where !peers.contains(where: { $0.port === receiver.port }) {
                Task { await scan(receiver) }
            }
        }
        // An old reading turns stale with time, also when nothing else changed.
        onChange?(snapshot)
    }

    /// Who is read every minute rather than every five.
    private func readsOften(_ peer: Peer) -> Bool {
        switch peer.route {
        case .receiver: return receivers[ObjectIdentifier(peer.port)]?.notifying != true
        case .direct: return peer.kind == .headset   // a headset dongle reports no power changes
        case .centurion: return peer.status == .live // it reports a new charge only when asked
        }
    }

    // MARK: Reading

    /// Reads the battery and publishes the result. True when it got a reading.
    @discardableResult
    private func read(_ peer: Peer, failQuietly: Bool = false) async -> Bool {
        let generation = peer.generation
        let result = await readBattery(peer)
        guard peers.contains(where: { $0 === peer }), peer.generation == generation else { return false }
        switch result {
        case .success(let battery):
            record(battery, from: peer)
            return true
        case .failure(let error):
            log?("\(peer.name): \(error)")
            if !failQuietly {
                peer.status = error == .unsupported ? .unreadable : .asleep
                publish()
            }
            return false
        }
    }

    private func readBattery(_ peer: Peer) async -> Result<Battery, HIDError> {
        do {
            switch peer.route {
            case let .centurion(bridge):
                if peer.battery == nil {
                    // Ask the headset where its battery feature is. The PRO X 2
                    // has it at 4, which logibar uses as is; that is the fallback.
                    var index: UInt8 = 4
                    do {
                        let reply = try await transport.request({
                            .bridged(bridge: bridge, index: 0, function: 0, swid: $0, parameters: [0x01, 0x04])
                        }, on: peer.port)
                        if let found = reply.first, found != 0 { index = found }
                    } catch HIDError.unsupported {}
                    peer.battery = (Centurion.Feature.battery, index)
                }
                let index = peer.battery?.index ?? 0
                let reply = try await transport.request({
                    .bridged(bridge: bridge, index: index, function: 0, swid: $0)
                }, on: peer.port)
                return Centurion.battery(reply).map { .success($0) } ?? .failure(.unsupported)

            case .receiver, .direct:
                if peer.legacy { return await legacyBattery(peer) }
                if peer.battery == nil {
                    for feature in HIDPP.Feature.batteries {
                        if let index = try await featureIndex(feature, of: peer) {
                            peer.battery = (feature, index)
                            break
                        }
                    }
                }
                guard let feature = peer.battery else { return .failure(.unsupported) }
                // UNIFIED_BATTERY getStatus is function 1; the others use 0.
                let function: UInt8 = feature.feature == HIDPP.Feature.unifiedBattery ? 1 : 0
                let reply = try await call(peer, feature.index, function)
                guard let battery = HIDPP.battery(feature: feature.feature, payload: reply) else {
                    // ADC_MEASUREMENT without its "measured" flag: the headset is off.
                    return .failure(feature.feature == HIDPP.Feature.adcMeasurement ? .offline : .unsupported)
                }
                if !peer.named { try? await describe(peer, updatingKey: false) }
                return .success(battery)
            }
        } catch HIDError.legacy {
            peer.legacy = true
            return await legacyBattery(peer)
        } catch {
            return .failure(error as? HIDError ?? .unsupported)
        }
    }

    /// HID++ 1.0 devices keep their charge in a register.
    private func legacyBattery(_ peer: Peer) async -> Result<Battery, HIDError> {
        for register in [HIDPP.Register.batteryPercent, HIDPP.Register.batteryLevel] {
            do {
                let reply = try await transport.request({ _ in .readRegister(register, device: peer.index) }, on: peer.port)
                if let battery = HIDPP.legacyBattery(register: register, payload: reply) { return .success(battery) }
            } catch let error as HIDError where error == .offline || error == .timeout {
                return .failure(error)
            } catch {
                continue
            }
        }
        return .failure(.unsupported)
    }

    private func featureIndex(_ feature: UInt16, of peer: Peer) async throws -> UInt8? {
        let reply = try await transport.request({
            .featureIndex(device: peer.index, feature: feature, swid: $0)
        }, on: peer.port)
        // 0 means absent; from 0x80 up the byte would address a HID++ 1.0 register.
        guard let index = reply.first, (1..<0x80).contains(index) else { return nil }
        return index
    }

    private func call(_ peer: Peer, _ index: UInt8, _ function: UInt8, _ parameters: [UInt8] = []) async throws -> [UInt8] {
        try await transport.request({
            .call(device: peer.index, index: index, function: function, swid: $0, parameters: parameters)
        }, on: peer.port)
    }

    // MARK: State

    private func record(_ battery: Battery, from peer: Peer) {
        peer.status = .live
        readings[peer.key] = Reading(battery: battery, date: Date())
        if let defaults, let data = try? JSONEncoder().encode(readings) {
            defaults.set(data, forKey: "readings")
        }
        publish()
    }

    private func publish() {
        let next = compose()
        guard next != snapshot else { return }
        snapshot = next
        onChange?(next)
    }

    private func compose() -> Snapshot {
        // One row per device: a live route wins, and a cable wins over a receiver.
        func rank(_ peer: Peer) -> Int { (peer.status == .live ? 0 : 2) + (peer.isDirect ? 0 : 1) }
        let ordered = peers.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
        var devices: [Device] = []
        for peer in ordered where !devices.contains(where: { $0.id == peer.key }) {
            let reading = readings[peer.key].flatMap {
                Date().timeIntervalSince($0.date) < Self.readingLifetime ? $0 : nil
            }
            devices.append(Device(id: peer.key, name: Self.displayName(peer.name, kind: peer.kind), kind: peer.kind,
                                  status: peer.status, transport: Self.transportLabel(peer),
                                  wired: peer.isDirect && !peer.port.isBluetooth && peer.kind != .headset,
                                  battery: reading?.battery, measured: reading?.date))
        }
        let order = Kind.allCases
        devices.sort { (order.firstIndex(of: $0.kind)!, $0.name) < (order.firstIndex(of: $1.kind)!, $1.name) }

        let busy = !settled || setUps > 0 || receivers.values.contains { $0.scanning }
        let state: Snapshot.State = denied ? .denied : (devices.isEmpty && busy ? .searching : .ready)
        return Snapshot(state: state, devices: devices)
    }

    private static func transportLabel(_ peer: Peer) -> String {
        switch peer.route {
        case .receiver:
            switch HIDPP.receivers[peer.port.productID] {
            case .unifying?: return "Unifying"
            case .lightspeed?: return "LIGHTSPEED"
            case .bolt?: return "Bolt"
            default: return L("Receiver")
            }
        case .centurion:
            return "LIGHTSPEED"
        case .direct:
            if peer.port.isBluetooth { return "Bluetooth" }
            return peer.kind == .headset ? L("Wireless") : "USB"
        }
    }

    /// The marketing name where the device's own name is ambiguous.
    nonisolated static func displayName(_ name: String, kind: Kind) -> String {
        if kind == .mouse, name == "PRO X 2" { return "PRO X Superlight 2" }
        return name
    }

    /// A headset dongle's USB name, without "Receiver" or "Dongle".
    nonisolated static func headsetName(_ product: String?) -> String? {
        guard let product else { return nil }
        let name = product.replacingOccurrences(of: "(?i)\\s*(usb\\s*)?(receiver|dongle)\\s*", with: " ",
                                                options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }
}
