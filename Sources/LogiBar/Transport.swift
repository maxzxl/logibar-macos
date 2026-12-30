import Foundation
@preconcurrency import IOKit.hid

enum HIDError: Error, Equatable {
    /// Nothing answered in time.
    case timeout
    /// The receiver cannot reach the device: asleep, off or out of range.
    case offline
    case busy
    /// The device speaks HID++ 1.0 and rejects HID++ 2.0 requests.
    case legacy
    /// The device rejects the request, or the reply makes no sense.
    case unsupported
    /// The device answers, but it has none of the battery features.
    case noBattery
    case io(IOReturn)
}

/// One vendor HID collection: a receiver, a device on its own cable or on
/// Bluetooth, or a headset dongle. Requests on a port run one at a time.
@MainActor
final class Port {
    /// nil only in the tests.
    let device: IOHIDDevice?
    let productID: Int
    let usagePage: Int
    /// "USB", "Bluetooth", "Bluetooth Low Energy", …
    let transport: String
    let productName: String?
    /// Where it is plugged in; tells two dongles of the same model apart.
    let location: Int
    /// macOS did not let LogiBar open it.
    let isDenied: Bool

    /// The write blocks until the device took it. Each port has its own queue,
    /// so a stuck device holds up neither the menu bar nor the other devices.
    fileprivate let writer = DispatchQueue(label: "LogiBar.hid.write", qos: .userInitiated)
    fileprivate var pending: Pending?
    fileprivate var locked = false
    fileprivate var waiting: [CheckedContinuation<Void, Never>] = []
    private var lastSWID: UInt8 = 0

    init(device: IOHIDDevice?, productID: Int, usagePage: Int, transport: String = "USB", productName: String? = nil,
         location: Int = 0, isDenied: Bool = false) {
        self.device = device
        self.productID = productID
        self.usagePage = usagePage
        self.transport = transport
        self.productName = productName
        self.location = location
        self.isDenied = isDenied
    }

    var isCenturion: Bool { usagePage == HIDPP.centurionPage }
    var isBluetooth: Bool { transport.localizedCaseInsensitiveContains("bluetooth") }

    func nextSWID() -> UInt8 {
        lastSWID = lastSWID % 15 + 1
        return lastSWID
    }

    fileprivate func lock() async {
        if locked {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            locked = true
        }
    }

    fileprivate func unlock() {
        if waiting.isEmpty { locked = false } else { waiting.removeFirst().resume() }
    }
}

// Created and resumed on the main actor; the writer queue only passes it back.
fileprivate final class Pending: @unchecked Sendable {
    let request: Request
    let continuation: CheckedContinuation<[UInt8], Error>
    init(_ request: Request, _ continuation: CheckedContinuation<[UInt8], Error>) {
        self.request = request
        self.continuation = continuation
    }
}

/// Finds Logitech's vendor HID collections and talks to them. Everything
/// runs on the main run loop except the writes. The tests replace `start`
/// and `request`.
@MainActor
class Transport {
    var onAttach: ((Port) -> Void)?
    var onDetach: ((Port) -> Void)?
    /// Every report that does not answer a pending request.
    var onReport: ((Port, [UInt8]) -> Void)?
    var log: ((String) -> Void)?

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private var ports: [IOHIDDevice: Port] = [:]

    /// The interfaces to open. On USB these are the vendor interfaces, also
    /// behind the media keys of a headset dongle, but never one that types or
    /// points. On Bluetooth a device has a single interface with all its
    /// collections, so that one is opened; `normalize` drops what is not HID++.
    private static var matching: [[String: Any]] {
        let bluetooth = [kIOHIDTransportBluetoothValue, kIOHIDTransportBluetoothLowEnergyValue, "Bluetooth Low Energy"]
        return [HIDPP.hidppPage, HIDPP.hidppWirelessPage, HIDPP.centurionPage].flatMap { page -> [[String: Any]] in
            [[kIOHIDPrimaryUsagePageKey: page],
             [kIOHIDPrimaryUsagePageKey: kHIDPage_Consumer, kIOHIDDeviceUsagePageKey: page]]
                + bluetooth.map { [kIOHIDTransportKey: $0, kIOHIDDeviceUsagePageKey: page] }
        }.map { $0.merging([kIOHIDVendorIDKey: HIDPP.vendorID]) { first, _ in first } }
    }

    /// Starts matching. Every device arrives at `onAttach`, also a blocked one.
    func start() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, result, _, device in
            guard let context else { return }
            MainActor.assumeIsolated { Transport.from(context).attach(device, opened: result) }
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            MainActor.assumeIsolated { Transport.from(context).detach(device) }
        }, context)
        IOHIDManagerRegisterInputReportCallback(manager, { context, result, sender, _, id, data, length in
            guard result == kIOReturnSuccess, let context, let sender,
                  let report = Transport.normalize(id: id, data: data, length: length) else { return }
            let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
            MainActor.assumeIsolated { Transport.from(context).receive(report, from: device) }
        }, context)
        // Opened before it knows any device, the manager opens each one as it
        // finds it and hands the result to the matching callback.
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if result != kIOReturnSuccess { log?(String(format: "IOHIDManagerOpen: 0x%08x", result)) }
        IOHIDManagerSetDeviceMatchingMultiple(manager, Self.matching as CFArray)
        // Common modes: replies keep arriving while the menu is open.
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
    }

    /// Sends a request and waits for its reply data. A busy or silent device
    /// gets one more try: after a few idle minutes the first answer can take
    /// well over a second (seen: 1.7 s from a PRO X Superlight 2).
    func request(_ make: (UInt8) -> Request, on port: Port, timeout: TimeInterval = 2) async throws -> [UInt8] {
        await port.lock()
        defer { port.unlock() }
        for attempt in 0...1 {
            do {
                // A new software ID each time, so a late reply to the first try is ignored.
                return try await exchange(make(port.nextSWID()), on: port, timeout: timeout)
            } catch HIDError.busy where attempt == 0 {
                try? await Task.sleep(nanoseconds: 150_000_000)
            } catch HIDError.timeout where attempt == 0 {
                continue
            }
        }
        throw HIDError.timeout
    }

    // MARK: Private

    private static func from(_ context: UnsafeMutableRawPointer) -> Transport {
        Unmanaged<Transport>.fromOpaque(context).takeUnretainedValue()
    }

    /// Reports with their report ID in front, whether or not the transport
    /// left it in the buffer. HID++ short (7) and long (20), Centurion (64).
    nonisolated private static func normalize(id: UInt32, data: UnsafeMutablePointer<UInt8>,
                                              length: CFIndex) -> [UInt8]? {
        let full: Int
        switch id {
        case 0x10: full = 7
        case 0x11: full = 20
        case UInt32(Centurion.reportID): full = Centurion.frameLength
        default: return nil
        }
        let bytes = Array(UnsafeBufferPointer(start: data, count: length))
        if length == full, bytes.first == UInt8(id) { return bytes }
        if length == full - 1 { return [UInt8(id)] + bytes }
        return nil
    }

    private func attach(_ device: IOHIDDevice, opened: IOReturn) {
        // An interface that fits two of the rules arrives twice, as two objects.
        let entry = Self.registryID(device)
        guard !ports.keys.contains(where: { Self.registryID($0) == entry }) else { return }
        func number(_ key: String) -> Int {
            (IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber)?.intValue ?? 0
        }
        func text(_ key: String) -> String? {
            IOHIDDeviceGetProperty(device, key as CFString) as? String
        }
        let pairs = IOHIDDeviceGetProperty(device, kIOHIDDeviceUsagePairsKey as CFString) as? [[String: Any]] ?? []
        guard let page = HIDPP.vendorPage(primary: number(kIOHIDPrimaryUsagePageKey),
                                          others: pairs.compactMap { $0[kIOHIDDeviceUsagePageKey] as? Int }) else { return }
        // HID++ needs long reports (20 bytes), Centurion its 64-byte frames.
        let needed = page == HIDPP.centurionPage ? Centurion.frameLength : 20
        guard number(kIOHIDMaxOutputReportSizeKey) >= needed else { return }
        let port = Port(device: device, productID: number(kIOHIDProductIDKey), usagePage: page,
                        transport: text(kIOHIDTransportKey) ?? "USB", productName: text(kIOHIDProductKey),
                        location: number(kIOHIDLocationIDKey),
                        isDenied: opened == kIOReturnNotPermitted || opened == kIOReturnNotPrivileged)
        ports[device] = port
        log?(String(format: "+ %04x page %04x %@ \"%@\"", port.productID, page, port.transport, port.productName ?? ""))
        if opened != kIOReturnSuccess { log?(String(format: "%04x: could not be opened: 0x%08x", port.productID, opened)) }
        onAttach?(port)
    }

    private static func registryID(_ device: IOHIDDevice) -> UInt64 {
        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &id)
        return id
    }

    private func detach(_ device: IOHIDDevice) {
        guard let port = ports.removeValue(forKey: device) else { return }
        log?(String(format: "- %04x", port.productID))
        if let pending = port.pending { finish(port, pending, .failure(.offline)) }
        onDetach?(port)
    }

    private func receive(_ report: [UInt8], from device: IOHIDDevice) {
        guard let port = ports[device] else { return }
        log?("← " + Self.hex(report))
        if let pending = port.pending, let outcome = pending.request.outcome(of: report) {
            switch outcome {
            case .reply(let data):
                finish(port, pending, .success(data))
            case .error(let code, let fromReceiver):
                finish(port, pending, .failure(Self.error(code: code, fromReceiver: fromReceiver,
                                                          centurion: port.isCenturion)))
            }
        } else {
            onReport?(port, report)
        }
    }

    nonisolated static func error(code: UInt8, fromReceiver: Bool, centurion: Bool) -> HIDError {
        if centurion { return fromReceiver ? .offline : .unsupported }
        if fromReceiver {
            switch code {
            case HIDPP.ReceiverError.busy: return .busy
            case HIDPP.ReceiverError.invalidSubID: return .legacy
            default: return HIDPP.ReceiverError.unreachable.contains(code) ? .offline : .unsupported
            }
        }
        return code == 0x08 ? .busy : .unsupported   // HID++ 2.0: 8 is busy
    }

    private func exchange(_ request: Request, on port: Port, timeout: TimeInterval) async throws -> [UInt8] {
        guard let device = port.device else { throw HIDError.offline }
        log?("→ " + Self.hex(request.bytes))
        return try await withCheckedThrowingContinuation { continuation in
            let pending = Pending(request, continuation)
            port.pending = pending
            let bytes = request.bytes
            port.writer.async {
                let result = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(bytes[0]),
                                                  bytes, bytes.count)
                guard result != kIOReturnSuccess else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self.finish(port, pending, .failure(.io(result))) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                MainActor.assumeIsolated { self.finish(port, pending, .failure(.timeout)) }
            }
        }
    }

    private func finish(_ port: Port, _ pending: Pending, _ result: Result<[UInt8], HIDError>) {
        guard port.pending === pending else { return }
        port.pending = nil
        pending.continuation.resume(with: result.mapError { $0 as Error })
    }

    static func hex(_ bytes: [UInt8]) -> String {
        // Centurion frames are mostly padding; the log shows up to the last non-zero byte.
        let end = (bytes.lastIndex(where: { $0 != 0 }) ?? 0) + 1
        let shown = bytes.count > 20 ? Array(bytes.prefix(max(end, 8))) : bytes
        return shown.map { String(format: "%02x", $0) }.joined(separator: " ")
    }
}
