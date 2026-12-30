import IOKit.hid
import XCTest
@testable import LogiBar

private typealias Port = LogiBar.Port   // Foundation has one too

/// Answers requests in place of the hardware.
private final class FakeTransport: Transport {
    /// The reply data of a request, after its header.
    var answers: [ObjectIdentifier: (Request) async throws -> [UInt8]] = [:]

    override func start() {}

    override func request(_ make: (UInt8) -> Request, on port: Port, timeout: TimeInterval = 2) async throws -> [UInt8] {
        guard let answer = answers[ObjectIdentifier(port)] else { throw HIDError.timeout }
        return try await answer(make(1))
    }

    func attach(_ port: Port, answer: @escaping (Request) async throws -> [UInt8]) {
        answers[ObjectIdentifier(port)] = answer
        onAttach?(port)
    }
}

/// A device that speaks HID++ 2.0 with UNIFIED_BATTERY, or HID++ 1.0.
private struct FakeDevice {
    var wpid: UInt16 = 0x40a9
    var serial: UInt32 = 0
    var unit: UInt32 = 0
    var percent: UInt8 = 80
    var isLegacy = false
    var isAwake = true

    func answer(_ r: [UInt8]) throws -> [UInt8] {
        guard isAwake else { throw HIDError.offline }
        if isLegacy {
            guard r[2] == 0x81 else { throw HIDError.legacy }
            // Like a device with register 0x07 only: "invalid address" for 0x0d.
            guard r[3] == HIDPP.Register.batteryLevel else {
                throw Transport.error(code: 0x02, fromReceiver: true, centurion: false)
            }
            return [5, 0, 0]
        }
        switch (r[2], r[3] >> 4) {
        case (0, 0):   // ROOT.getFeature: DEVICE_INFO at 2, UNIFIED_BATTERY at 6
            let feature = UInt16(r[4]) << 8 | UInt16(r[5])
            return [[HIDPP.Feature.deviceInfo: 2, HIDPP.Feature.unifiedBattery: 6][feature] ?? 0, 0, 0]
        case (2, 0):
            return [1] + Self.bytes(unit) + [0, 0x0c, UInt8(wpid >> 8), UInt8(wpid & 0xff), 0xc0, 0x9b, 0, 0]
        case (6, 1):
            return [percent, 8, 0, 0]
        default:
            throw HIDError.unsupported
        }
    }

    static func bytes(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(value >> (24 - 8 * UInt32($0)) & 0xff) } }
}

@MainActor
private final class FakeReceiver {
    var slots: [UInt8: FakeDevice]
    /// Slots whose pairing register gives no answer.
    var mute: Set<UInt8> = []
    let port: Port

    init(_ slots: [UInt8: FakeDevice], productID: Int = 0xc52b) {
        self.slots = slots
        port = Port(device: nil, productID: productID, usagePage: HIDPP.hidppPage)
    }

    func answer(_ request: Request) throws -> [UInt8] {
        let r = request.bytes
        guard r[1] == HIDPP.directIndex else {
            guard let device = slots[r[1]] else { throw HIDError.offline }
            return try device.answer(r)
        }
        guard r[3] == HIDPP.Register.receiverInfo else { return [0, 9, 0] }   // notification flags
        let slot = r[4] % 16 + 1
        if mute.contains(slot) { throw HIDError.timeout }
        guard let device = slots[slot] else { throw HIDError.offline }
        switch r[4] >> 4 {
        case 2: return [r[4], 8, 8, UInt8(device.wpid >> 8), UInt8(device.wpid & 0xff), 0, 0, 2]
        case 3: return [r[4]] + FakeDevice.bytes(device.serial)
        default: return [r[4], 5] + Array("Mouse".utf8)
        }
    }

    func link(_ slot: UInt8, up: Bool) -> [UInt8] {
        let wpid = slots[slot]?.wpid ?? 0
        return [0x10, slot, 0x41, 0x04, up ? 0x21 : 0x61, UInt8(wpid & 0xff), UInt8(wpid >> 8)]
    }
}

@MainActor
final class TrackerTests: XCTestCase {
    private let transport = FakeTransport()
    private lazy var tracker = Tracker(defaults: nil, transport: transport)
    private var devices: [Device] { tracker.snapshot.devices }

    private func attach(_ receiver: FakeReceiver) {
        transport.attach(receiver.port) { try receiver.answer($0) }
    }

    private func wait(_ what: String, line: UInt = #line, until condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "\(what): \(tracker.snapshot)", line: line)
    }

    func testDeviceThatIsSilentAtFirstAppearsLater() async {
        tracker.start()
        let port = Port(device: nil, productID: 0x0ab5, usagePage: HIDPP.hidppWirelessPage, productName: "G733")
        var isOn = false
        transport.attach(port) { request in
            guard isOn else { throw HIDError.timeout }
            return try FakeDevice(percent: 64).answer(request.bytes)
        }
        await wait("gave up for now") { !tracker.isBusy && tracker.snapshot.state == .ready }
        XCTAssertEqual(devices, [])
        isOn = true
        tracker.refresh()
        await wait("appears") { devices.first?.battery?.percent == 64 }
    }

    func testSilentCenturionReceiverIsTriedAgain() async {
        tracker.start()
        let port = Port(device: nil, productID: 0x0af7, usagePage: HIDPP.centurionPage, productName: "PRO X 2 Receiver")
        var isOn = false
        transport.attach(port) { request in
            guard isOn else { throw HIDError.timeout }
            if request.shape == .centurion { return [3, 0] }
            return request.bytes[8] == 0 ? [4, 0] : [55, 55, 0]
        }
        await wait("gave up for now") { !tracker.isBusy }
        isOn = true
        tracker.refresh()
        await wait("appears") { devices.first?.battery?.percent == 55 }
    }

    func testHeadsetThatIsOffShowsAsOff() async {
        tracker.start()
        let port = Port(device: nil, productID: 0x0ab5, usagePage: HIDPP.hidppWirelessPage, productName: "G733")
        var payload: [UInt8] = [0, 0, 0]
        transport.attach(port) { request in
            let r = request.bytes
            if r[2] == 0 { return [r[4] == 0x1f && r[5] == 0x20 ? 7 : 0, 0, 0] }
            return payload
        }
        await wait("known, but off") { devices.first?.status == .asleep }
        payload = [0x0f, 0x52, 0x01]
        tracker.refresh()
        await wait("on") { devices.first?.status == .live && devices.first?.battery?.percent == 70 }
    }

    func testWiredDeviceWithoutBatteryStaysOut() async {
        tracker.start()
        var requests = 0
        transport.attach(Port(device: nil, productID: 0xc33f, usagePage: HIDPP.hidppPage)) { _ in
            requests += 1
            return [0, 0, 0]
        }
        await wait("done") { !tracker.isBusy }
        let before = requests
        tracker.refresh()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(devices, [])
        XCTAssertEqual(requests, before, "it has answered and is not asked again")
    }

    func testLegacyDeviceWithTheLevelRegisterOnly() async {
        tracker.start()
        attach(FakeReceiver([1: FakeDevice(wpid: 0x1025, isLegacy: true)]))
        await wait("level from 0x07") { devices.first?.battery?.percent == 50 && devices.first?.status == .live }
    }

    func testScanKeepsADeviceWhoseSlotGivesNoAnswer() async {
        tracker.start()
        let receiver = FakeReceiver([1: FakeDevice(wpid: 0x4001), 2: FakeDevice(wpid: 0x4002)])
        attach(receiver)
        await wait("both") { devices.count == 2 && !tracker.isBusy }
        receiver.mute = [1]
        receiver.slots[3] = FakeDevice(wpid: 0x4003)
        transport.onReport?(receiver.port, receiver.link(3, up: true))   // starts a scan
        await wait("third") { devices.count == 3 && !tracker.isBusy }
        // The receiver says that the slot is empty: now it goes.
        receiver.mute = []
        receiver.slots[1] = nil
        receiver.slots[4] = FakeDevice(wpid: 0x4004)
        transport.onReport?(receiver.port, receiver.link(4, up: true))
        await wait("fourth, without the first") { devices.map(\.id) == ["4002", "4003", "4004"] }
    }

    func testAnotherDeviceInTheSameSlot() async {
        tracker.start()
        let receiver = FakeReceiver([1: FakeDevice(wpid: 0x4001, percent: 80)])
        attach(receiver)
        await wait("first") { devices.first?.battery?.percent == 80 }
        receiver.slots[1] = FakeDevice(wpid: 0x4002, percent: 30)
        transport.onReport?(receiver.port, receiver.link(1, up: true))
        await wait("second") { devices.map(\.id) == ["4002"] && devices.first?.battery?.percent == 30 }
    }

    func testTwoDevicesOfTheSameModel() async {
        tracker.start()
        let first = FakeReceiver([1: FakeDevice(serial: 0xa1, unit: 0xb1, percent: 80)])
        let second = FakeReceiver([1: FakeDevice(serial: 0xa2, unit: 0xb2, percent: 12)])
        attach(first)
        attach(second)
        await wait("a row each") {
            devices.first { $0.id == "40a9-000000a1" }?.battery?.percent == 80
                && devices.first { $0.id == "40a9-000000a2" }?.battery?.percent == 12
        }
        // The second one on its cable joins its own row.
        second.slots[1]?.isAwake = false
        transport.onReport?(second.port, second.link(1, up: false))
        let cable = Port(device: nil, productID: 0xc09b, usagePage: HIDPP.hidppPage)
        transport.attach(cable) { try FakeDevice(unit: 0xb2, percent: 15).answer($0.bytes) }
        await wait("cable") { devices.first { $0.id == "40a9-000000a2" }?.wired == true }
        XCTAssertEqual(devices.count, 2)
        XCTAssertEqual(devices.first { $0.id == "40a9-000000a2" }?.battery?.percent, 15)
        XCTAssertEqual(devices.first { $0.id == "40a9-000000a1" }?.battery?.percent, 80)
        // Off the cable it goes back to its receiver.
        second.slots[1]?.isAwake = true
        transport.onDetach?(cable)
        await wait("wireless again") {
            devices.first { $0.id == "40a9-000000a2" }.map { !$0.wired && $0.status == .live } == true
        }
        XCTAssertEqual(devices.count, 2)
    }

    func testCableJoinsASlotWhoseUnitIsNotKnownYet() async {
        tracker.start()
        // The mouse is on its cable from the start, so its slot never answered.
        attach(FakeReceiver([1: FakeDevice(serial: 0xa1, unit: 0xb1, isAwake: false)]))
        transport.attach(Port(device: nil, productID: 0xc09b, usagePage: HIDPP.hidppPage)) {
            try FakeDevice(unit: 0xb1, percent: 42).answer($0.bytes)
        }
        await wait("one row") { devices.map(\.id) == ["40a9-000000a1"] && devices.first?.wired == true }
        XCTAssertEqual(devices.first?.battery?.percent, 42)
    }

    func testReceiverWithoutDevicesIsNotSearchedForever() async {
        tracker.start()
        attach(FakeReceiver([:]))
        await wait("nothing found") { tracker.snapshot.state == .ready }
        var states: [Snapshot.State] = []
        tracker.onChange = { states.append($0.state) }
        tracker.refresh()   // the menu opens
        await wait("scanned once more") { states.last == .ready }
        XCTAssertEqual(states, [.searching, .ready])
    }

    func testBusyWhileAPortIsStillBeingProbed() async {
        tracker.start()
        attach(FakeReceiver([1: FakeDevice()]))
        transport.attach(Port(device: nil, productID: 0x0ab5, usagePage: HIDPP.hidppWirelessPage)) {
            if $0.bytes[2] == 0 { try? await Task.sleep(nanoseconds: 300_000_000) }
            return try FakeDevice(wpid: 0x0ab5, unit: 1).answer($0.bytes)
        }
        await wait("the mouse") { devices.first?.status == .live }
        XCTAssertTrue(tracker.isBusy, "--status must wait for the second device")
        await wait("both") { !tracker.isBusy }
        XCTAssertEqual(devices.count, 2)
    }

    func testBlockedDeviceDoesNotHideTheOthers() async {
        tracker.start()
        attach(FakeReceiver([1: FakeDevice()]))
        await wait("the mouse") { devices.first?.status == .live }
        let blocked = Port(device: nil, productID: 0xb35b, usagePage: HIDPP.hidppWirelessPage,
                           transport: "Bluetooth Low Energy", isDenied: true)
        transport.attach(blocked) { _ in XCTFail("not asked"); return [] }
        XCTAssertEqual(tracker.snapshot.state, .denied)
        XCTAssertEqual(tracker.snapshot.menuBarDevice(preferring: nil)?.battery?.percent, 80)
        transport.onDetach?(blocked)
        XCTAssertEqual(tracker.snapshot.state, .ready)
    }
}
