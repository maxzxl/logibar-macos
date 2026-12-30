import AppKit

/// The last battery reading of a device. It survives sleep and restarts for a day.
struct Reading: Codable, Equatable {
    var battery: Battery
    var date: Date
}

/// One way to reach a device. The same device can have two: its receiver
/// slot and its cable. `Tracker.key(of:)` joins them to one row.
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
    var key: String
    /// The wireless PID, the same in the receiver slot and on the cable.
    var model: UInt16?
    /// The serial number that the receiver has for its slot.
    var serial: UInt32?
    /// The unit ID that the device itself reports.
    var unit: UInt32?
    /// The device was asked for its unit ID.
    var identified = false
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

    init(port: Port, route: Route, key: String, name: String?, kind: Kind, model: UInt16? = nil, serial: UInt32? = nil) {
        self.port = port
        self.route = route
        self.key = key
        self.name = name ?? Device.fallbackName(kind)
        self.named = name != nil
        self.kind = kind
        self.model = model
        self.serial = serial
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
        /// The last scan got an answer for every slot.
        var complete = false
        init(port: Port, family: ReceiverFamily) {
            self.port = port
            self.family = family
        }
    }

    private let transport: Transport
    private let defaults: UserDefaults?
    private var ports: Set<ObjectIdentifier> = []
    /// Ports that macOS does not let LogiBar open.
    private var denied: Set<ObjectIdentifier> = []
    /// Ports that gave no answer yet, like the dongle of a headset that is
    /// off. They are tried again.
    private var silent: [ObjectIdentifier: (port: Port, tried: Date)] = [:]
    private var setUps = 0
    private var receivers: [ObjectIdentifier: Receiver] = [:]
    private var peers: [Peer] = []
    private var readings: [String: Reading] = [:]
    private var wakeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var settled = false
    private var timer: Timer?
    private var ticks = 0

    /// `defaults` nil keeps nothing between launches.
    init(defaults: UserDefaults? = .standard, transport: Transport? = nil) {
        self.defaults = defaults
        self.transport = transport ?? Transport()
        if let data = defaults?.data(forKey: "readings"),
           let saved = try? JSONDecoder().decode([String: Reading].self, from: data) {
            readings = saved.filter { Date().timeIntervalSince($0.value.date) < Self.readingLifetime }
        }
    }

    func start() {
        transport.onAttach = { [weak self] in self?.attached($0) }
        transport.onDetach = { [weak self] in self?.detached($0) }
        transport.onReport = { [weak self] port, report in self?.handle(report, from: port) }
        transport.start()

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

    /// Devices may still be on their way.
    var isBusy: Bool {
        setUps > 0 || receivers.values.contains { $0.scanning } || (!settled && peers.isEmpty)
    }

    /// When the menu opens: read again what is not live and fresh.
    func refresh() {
        for peer in peers {
            if peer.status == .live, let reading = readings[key(of: peer)],
               Date().timeIntervalSince(reading.date) < 30 { continue }
            Task { await read(peer) }
        }
        scanIncompleteReceivers()
        retrySilentPorts()
    }

    // MARK: Ports

    private func attached(_ port: Port) {
        ports.insert(ObjectIdentifier(port))
        if port.isDenied {
            denied.insert(ObjectIdentifier(port))
            publish()
        } else {
            setUp(port)
        }
    }

    /// Finds out what is behind a port. Only the first try counts as busy, so
    /// a port that never answers does not keep the menu searching.
    private func setUp(_ port: Port) {
        let id = ObjectIdentifier(port)
        let isFirst = silent.removeValue(forKey: id) == nil
        if isFirst {
            setUps += 1
            publish()
        }
        Task {
            var answered = true
            if port.isCenturion {
                answered = await setUpCenturion(port)
            } else if let family = HIDPP.receivers[port.productID] {
                await setUpReceiver(port, family: family)
            } else {
                answered = await probeDirect(port)
            }
            if !answered, isAttached(port) { silent[id] = (port, Date()) }
            if isFirst { setUps -= 1 }
            publish()
        }
    }

    private func retrySilentPorts() {
        for entry in silent.values { setUp(entry.port) }
    }

    private func detached(_ port: Port) {
        let id = ObjectIdentifier(port)
        ports.remove(id)
        denied.remove(id)
        silent[id] = nil
        receivers[id] = nil
        let gone = peers.filter { $0.port === port }
        let cables = Set(gone.filter(\.isDirect).map(key(of:)))
        peers.removeAll { $0.port === port }
        for peer in gone { wakeTasks.removeValue(forKey: ObjectIdentifier(peer))?.cancel() }
        // Off its cable, a device goes back to its receiver link.
        for peer in peers where cables.contains(key(of: peer)) {
            peer.generation += 1
            peer.status = .waking
            wake(peer)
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
        defer {
            receiver.scanning = false
            publish()
        }
        let port = receiver.port
        repeat {
            receiver.rescan = false
            var found: [Peer] = []
            var complete = true
            // A receiver that is not in the table is tried with both layouts.
            let layouts: [ReceiverFamily] = receiver.family == .unknown ? [.unifying, .bolt] : [receiver.family]
            for family in layouts {
                for slot in 1...family.slots {
                    let known = peer(in: slot, of: port)
                    let pairing: Pairing?
                    do {
                        pairing = try await receiverInfo(family.pairingRegister(slot: slot), of: port)
                            .flatMap { HIDPP.pairing($0, family: family) }
                    } catch {
                        // Without an answer the slot may well be in use: what is known stays.
                        log?("slot \(slot): \(error)")
                        complete = false
                        if let known { found.append(known) }
                        continue
                    }
                    guard let pairing else { continue }
                    var serial = pairing.serial
                    if let register = family.serialRegister(slot: slot) {
                        serial = (try? await receiverInfo(register, of: port)).flatMap(HIDPP.serial)
                    }
                    if let known, known.model == pairing.wpid, serial == nil || known.serial == serial {
                        found.append(known)
                        continue
                    }
                    let codename = family.codenameRegister(slot: slot)
                    let name = (try? await receiverInfo(codename.sub, parameter: codename.parameter, of: port))
                        .flatMap { HIDPP.codename($0, family: family) }
                    var key = HIDPP.key(model: pairing.wpid, unit: serial)
                    // Two devices without a serial number still get a row each.
                    if found.contains(where: { $0.key == key }) { key += "-\(slot)" }
                    log?(String(format: "slot %d: %@ %@ \"%@\"", slot, pairing.kind.rawValue, key, name ?? "?"))
                    found.append(Peer(port: port, route: .receiver(slot: slot, family: family), key: key,
                                      name: name, kind: pairing.kind, model: pairing.wpid, serial: serial))
                }
                if !found.isEmpty {
                    receiver.family = family
                    break
                }
            }
            guard receivers[ObjectIdentifier(port)] === receiver else { return }
            receiver.complete = complete
            peers.removeAll { peer in peer.port === port && !found.contains { $0 === peer } }
            peers += found.filter { peer in !peers.contains { $0 === peer } }
            publish()
            for peer in found { await read(peer) }
        } while receiver.rescan
    }

    /// Reads a sub-register of the receiver info. nil when the receiver says
    /// that there is nothing; it throws when the receiver gives no answer.
    private func receiverInfo(_ sub: UInt8, parameter: UInt8 = 0, of port: Port) async throws -> [UInt8]? {
        let request = Request.readRegister(HIDPP.Register.receiverInfo, long: true, sub: sub, parameter: parameter)
        do {
            return try await transport.request({ _ in request }, on: port)
        } catch HIDError.offline, HIDError.unsupported, HIDError.legacy {
            return nil
        }
    }

    /// Receivers without a device, and those where a slot gave no answer.
    private func scanIncompleteReceivers() {
        for receiver in receivers.values where !receiver.scanning {
            if !receiver.complete || !peers.contains(where: { $0.port === receiver.port }) {
                Task { await scan(receiver) }
            }
        }
    }

    private func peer(in slot: UInt8, of port: Port) -> Peer? {
        peers.first { $0.port === port && $0.index == slot }
    }

    // MARK: Direct devices and headsets

    /// A device at index 0xff: on its cable, on Bluetooth, or a headset
    /// dongle. A receiver that is not in the table answers as HID++ 1.0
    /// there, and is scanned like the known ones. False when nothing answers.
    private func probeDirect(_ port: Port) async -> Bool {
        let peer = Peer(port: port, route: .direct, key: fallbackKey("usb", port), name: port.productName, kind: .other)
        do {
            try await describe(peer)
        } catch HIDError.legacy {
            log?(String(format: "%04x answers like a receiver", port.productID))
            await setUpReceiver(port, family: .unknown)
            return true
        } catch {
            log?(String(format: "%04x: no HID++ 2.0 answer (%@)", port.productID, "\(error)"))
            return false
        }
        await identify(peer)
        let result = await readBattery(peer)
        guard isAttached(port) else { return true }
        log?("\(peer.name) (\(peer.kind.rawValue), key \(peer.key)) on \(port.transport): \(result)")
        switch result {
        case .success(let battery):
            peers.append(peer)
            record(battery, from: peer)
        case .failure(.noBattery):
            break   // Wired keyboards and the like stay out of the menu.
        case .failure(let error):
            // It has a battery and cannot tell the charge now, like a headset that is off.
            guard peer.battery != nil else { return false }
            peer.status = Self.status(after: error)
            peers.append(peer)
            publish()
        }
        return true
    }

    /// The headset sits behind its receiver's bridge, which forwards every
    /// message. The receiver answers even while the headset is off. False when
    /// it does not.
    private func setUpCenturion(_ port: Port) async -> Bool {
        let bridge: UInt8
        do {
            bridge = try await transport.request({
                .centurion(index: 0, function: 0, swid: $0, parameters: [0x00, 0x03])
            }, on: port).first ?? 0
        } catch {
            log?(String(format: "%04x: no Centurion answer (%@)", port.productID, "\(error)"))
            return false
        }
        guard bridge != 0, isAttached(port) else {
            log?(String(format: "%04x: no Centurion bridge", port.productID))
            return true
        }
        let peer = Peer(port: port, route: .centurion(bridge: bridge), key: fallbackKey("cent", port),
                        name: Self.headsetName(port.productName), kind: .headset)
        log?("\(peer.name): Centurion headset, bridge at \(bridge)")
        peers.append(peer)
        publish()
        await read(peer)
        return true
    }

    /// The key of a device without a model ID. A second one of the same model
    /// at another USB port gets its own.
    private func fallbackKey(_ prefix: String, _ port: Port) -> String {
        let key = String(format: "%@-%04x", prefix, port.productID)
        let isTaken = peers.contains { $0.key == key && $0.port.location != port.location }
        return isTaken ? key + String(format: "-%08x", port.location) : key
    }

    /// DEVICE_NAME (0x0005) for name and kind.
    private func describe(_ peer: Peer) async throws {
        guard let index = try await featureIndex(HIDPP.Feature.deviceName, of: peer) else { return }
        if let type = try? await call(peer, index, 2).first { peer.kind = Kind(deviceType: type) }
        guard let length = try? await call(peer, index, 0).first else { return }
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

    /// DEVICE_INFO (0x0003) for the unit ID and, on a cable or Bluetooth, the
    /// wireless PID. Together they tell which receiver slot is the same device.
    private func identify(_ peer: Peer) async {
        do {
            if let index = try await featureIndex(HIDPP.Feature.deviceInfo, of: peer) {
                let info = try await call(peer, index, 0)
                peer.unit = HIDPP.unitID(info)
                if peer.isDirect, let model = HIDPP.modelID(info) {
                    peer.model = model
                    peer.key = HIDPP.key(model: model, unit: peer.unit)
                }
            }
            peer.identified = true
        } catch HIDError.unsupported {
            peer.identified = true
        } catch {
            log?("\(peer.name): no unit ID yet (\(error))")   // asked again with the next reading
        }
    }

    /// The key of the row that a peer belongs to. A cable or a Bluetooth link
    /// belongs to the receiver slot of the same device: the slot with its unit
    /// ID, else the only slot of its model that can be it. The receiver's own
    /// serial number is no help here, some devices report another unit ID.
    private func key(of peer: Peer) -> String {
        guard peer.isDirect, let model = peer.model else { return peer.key }
        let slots = peers.filter { !$0.isDirect && $0.model == model }
        if let unit = peer.unit, let same = slots.first(where: { $0.unit == unit }) { return same.key }
        let possible = Set(slots.filter { $0.unit == nil || peer.unit == nil }.map(\.key))
        return possible.count == 1 ? possible.first! : peer.key
    }

    // MARK: Events

    private func handle(_ report: [UInt8], from port: Port) {
        if let entry = silent[ObjectIdentifier(port)] {
            // Something woke up behind it. The pause keeps a port that reports a
            // lot and never answers from being tried all the time.
            if Date().timeIntervalSince(entry.tried) > 10 { setUp(port) }
            return
        }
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
        case let .link(slot, up, wpid):
            guard let receiver = receivers[ObjectIdentifier(port)] else { return }
            let known = peer(in: slot, of: port)
            if let known { linkChanged(known, up: up) }
            // A device that was paired after the last scan, maybe in place of another.
            guard up, known == nil || (wpid != 0 && wpid != known?.model) else { return }
            Task {
                await scan(receiver)
                if let peer = peer(in: slot, of: port), peer.status != .live { linkChanged(peer, up: true) }
            }
        case let .feature(device, index, function, payload):
            // Battery features report changes as their event 0.
            guard function == 0, let peer = peer(in: device, of: port),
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
                self.retrySilentPorts()
            }
        }
    }

    private func tickNow() {
        ticks += 1
        let everything = ticks % Self.fullReadTicks == 0
        for peer in peers where everything || readsOften(peer) {
            Task { await read(peer) }
        }
        if everything { scanIncompleteReceivers() }
        retrySilentPorts()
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
                peer.status = Self.status(after: error)
                publish()
            }
            return false
        }
    }

    private static func status(after error: HIDError) -> Device.Status {
        error == .unsupported || error == .noBattery ? .unreadable : .asleep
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
                guard let feature = peer.battery else { return .failure(.noBattery) }
                // UNIFIED_BATTERY getStatus is function 1; the others use 0.
                let function: UInt8 = feature.feature == HIDPP.Feature.unifiedBattery ? 1 : 0
                let reply = try await call(peer, feature.index, function)
                guard let battery = HIDPP.battery(feature: feature.feature, payload: reply) else {
                    // ADC_MEASUREMENT without its "measured" flag: the headset is off.
                    return .failure(feature.feature == HIDPP.Feature.adcMeasurement ? .offline : .unsupported)
                }
                if !peer.named { try? await describe(peer) }
                if !peer.identified { await identify(peer) }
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
            } catch HIDError.unsupported, HIDError.legacy {
                continue   // The device does not have this register.
            } catch {
                return .failure(error as? HIDError ?? .unsupported)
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
        readings[key(of: peer)] = Reading(battery: battery, date: Date())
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
        for peer in ordered {
            let key = key(of: peer)
            if devices.contains(where: { $0.id == key }) { continue }
            let reading = readings[key].flatMap {
                Date().timeIntervalSince($0.date) < Self.readingLifetime ? $0 : nil
            }
            devices.append(Device(id: key, name: Self.displayName(peer.name, kind: peer.kind), kind: peer.kind,
                                  status: peer.status, transport: Self.transportLabel(peer),
                                  wired: peer.isDirect && !peer.port.isBluetooth && peer.kind != .headset,
                                  battery: reading?.battery, measured: reading?.date))
        }
        let order = Kind.allCases
        devices.sort { (order.firstIndex(of: $0.kind)!, $0.name) < (order.firstIndex(of: $1.kind)!, $1.name) }

        let state: Snapshot.State = !denied.isEmpty ? .denied : (devices.isEmpty && isBusy ? .searching : .ready)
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
