import XCTest
@testable import LogiBar

private func bytes(_ hex: String) -> [UInt8] {
    hex.split(separator: " ").map { UInt8($0, radix: 16)! }
}

/// Unless a test says otherwise, the bytes come from a PRO X Superlight 2 on
/// a LIGHTSPEED receiver (c54d), as `LogiBar --debug` logged them.
final class ProtocolTests: XCTestCase {
    func testFeatureLookupMatchesItsReply() {
        let request = Request.featureIndex(device: 1, feature: HIDPP.Feature.unifiedBattery, swid: 4)
        XCTAssertEqual(request.bytes, bytes("11 01 00 04 10 04 00 00 00 00 00 00 00 00 00 00 00 00 00 00"))
        let reply = bytes("11 01 00 04 06 00 05 00 00 00 00 00 00 00 00 00 00 00 00 00")
        XCTAssertEqual(request.outcome(of: reply), .reply([0x06, 0x00, 0x05] + Array(repeating: 0, count: 13)))
    }

    func testReplyWithAnotherSoftwareIDIsNotOurs() {
        // Another program's lookup on the same receiver, or a late reply.
        let request = Request.featureIndex(device: 1, feature: HIDPP.Feature.unifiedBattery, swid: 4)
        XCTAssertNil(request.outcome(of: bytes("11 01 00 06 06 00 05 00 00 00 00 00 00 00 00 00 00 00 00 00")))
        XCTAssertNil(request.outcome(of: bytes("11 02 00 04 06 00 05 00 00 00 00 00 00 00 00 00 00 00 00 00")))
    }

    func testErrorsSayWhoAnswered() {
        let request = Request.call(device: 1, index: 6, function: 1, swid: 5)
        XCTAssertEqual(request.outcome(of: bytes("10 01 8f 06 15 09 00")), .error(code: 9, fromReceiver: true))
        XCTAssertEqual(request.outcome(of: bytes("11 01 ff 06 15 08 00 00 00 00 00 00 00 00 00 00 00 00 00 00")),
                       .error(code: 8, fromReceiver: false))
        // The empty slot 2 of the receiver.
        let empty = Request.readRegister(HIDPP.Register.receiverInfo, long: true, sub: 0x21)
        XCTAssertEqual(empty.outcome(of: bytes("10 ff 8f 83 b5 09 00")), .error(code: 9, fromReceiver: true))
    }

    func testReceiverErrors() {
        // Unreachable: connection failed, unknown device, resource error.
        for code in [0x04, 0x08, 0x09] as [UInt8] {
            XCTAssertEqual(Transport.error(code: code, fromReceiver: true, centurion: false), .offline)
        }
        // An older device without register 0x0d: "invalid address".
        XCTAssertEqual(Transport.error(code: 0x02, fromReceiver: true, centurion: false), .unsupported)
        XCTAssertEqual(Transport.error(code: 0x01, fromReceiver: true, centurion: false), .legacy)
        XCTAssertEqual(Transport.error(code: 0x07, fromReceiver: true, centurion: false), .busy)
    }

    func testVendorPage() {
        XCTAssertEqual(HIDPP.vendorPage(primary: 0xff00, others: [0xff00]), 0xff00)
        // A mouse on Bluetooth, and a headset dongle with its media keys first.
        XCTAssertEqual(HIDPP.vendorPage(primary: 0x01, others: [0x01, 0x01, 0xff43]), 0xff43)
        XCTAssertEqual(HIDPP.vendorPage(primary: 0x0c, others: [0x0c, 0xffa0]), 0xffa0)
        XCTAssertNil(HIDPP.vendorPage(primary: 0x01, others: [0x01, 0x0c]))
    }

    func testUnifiedBattery() {
        let reply = bytes("11 01 06 15 53 08 00 00 00 00 00 00 00 00 00 00 00 00 00 00")
        let request = Request.call(device: 1, index: 6, function: 1, swid: 5)
        guard case .reply(let payload) = request.outcome(of: reply) else { return XCTFail("no reply") }
        XCTAssertEqual(HIDPP.battery(feature: HIDPP.Feature.unifiedBattery, payload: payload),
                       Battery(percent: 83, charge: .discharging))
        XCTAssertEqual(HIDPP.battery(feature: HIDPP.Feature.unifiedBattery, payload: [57, 4, 1, 1]),
                       Battery(percent: 57, charge: .charging))
        XCTAssertEqual(HIDPP.battery(feature: HIDPP.Feature.unifiedBattery, payload: [100, 8, 3, 1]),
                       Battery(percent: 100, charge: .full))
        // Only level flags: "low".
        XCTAssertEqual(HIDPP.battery(feature: HIDPP.Feature.unifiedBattery, payload: [0, 2, 0, 0]),
                       Battery(percent: 20, charge: .discharging))
        XCTAssertNil(HIDPP.battery(feature: HIDPP.Feature.unifiedBattery, payload: [101, 8, 0, 0]))
        XCTAssertNil(HIDPP.battery(feature: HIDPP.Feature.unifiedBattery, payload: [0, 0, 0, 0]))
    }

    func testOlderBatteryFeatures() {
        XCTAssertEqual(HIDPP.battery(feature: HIDPP.Feature.batteryStatus, payload: [70, 50, 0]),
                       Battery(percent: 70, charge: .discharging))
        XCTAssertEqual(HIDPP.battery(feature: HIDPP.Feature.batteryStatus, payload: [0, 0, 3]),
                       Battery(percent: 90, charge: .full))
        XCTAssertEqual(HIDPP.battery(feature: HIDPP.Feature.batteryVoltage, payload: [0x0e, 0xe3, 0x00]),
                       Battery(percent: 50, charge: .discharging)) // 3811 mV
        XCTAssertEqual(HIDPP.battery(feature: HIDPP.Feature.batteryVoltage, payload: [0x10, 0x5a, 0x81]),
                       Battery(percent: 100, charge: .full))       // 4186 mV, end of charge
        XCTAssertEqual(HIDPP.percent(millivolts: 3400), 0)
        XCTAssertEqual(HIDPP.percent(millivolts: 3764), 35)
    }

    func testHeadsetVoltage() {
        // ADC_MEASUREMENT (G533, G733, …): 3922 mV, measured; then charging; then off.
        XCTAssertEqual(HIDPP.battery(feature: HIDPP.Feature.adcMeasurement, payload: [0x0f, 0x52, 0x01]),
                       Battery(percent: 70, charge: .discharging))
        XCTAssertEqual(HIDPP.battery(feature: HIDPP.Feature.adcMeasurement, payload: [0x0f, 0x52, 0x03]),
                       Battery(percent: 70, charge: .charging))
        XCTAssertNil(HIDPP.battery(feature: HIDPP.Feature.adcMeasurement, payload: [0x00, 0x00, 0x00]))
    }

    func testLegacyRegisters() {
        // HID++ 1.0 devices on a Unifying receiver, layouts as in Solaar.
        let request = Request.readRegister(HIDPP.Register.batteryPercent, device: 2)
        XCTAssertEqual(request.bytes, bytes("10 02 81 0d 00 00 00"))
        guard case .reply(let payload) = request.outcome(of: bytes("10 02 81 0d 40 00 50")) else {
            return XCTFail("no reply")
        }
        XCTAssertEqual(HIDPP.legacyBattery(register: HIDPP.Register.batteryPercent, payload: payload),
                       Battery(percent: 64, charge: .charging))
        XCTAssertEqual(HIDPP.legacyBattery(register: HIDPP.Register.batteryLevel, payload: [5, 0, 0]),
                       Battery(percent: 50, charge: .discharging))
        XCTAssertEqual(HIDPP.legacyBattery(register: HIDPP.Register.batteryLevel, payload: [7, 0x21, 0]),
                       Battery(percent: 90, charge: .charging))
        XCTAssertNil(HIDPP.legacyBattery(register: HIDPP.Register.batteryLevel, payload: [2, 0, 0]))
        // A HID++ 1.0 device rejects a HID++ 2.0 call with "invalid sub-ID".
        let call = Request.featureIndex(device: 2, feature: HIDPP.Feature.unifiedBattery, swid: 1)
        XCTAssertEqual(call.outcome(of: bytes("10 02 8f 00 01 01 00")), .error(code: 1, fromReceiver: true))
    }

    func testPairingAndCodename() {
        let family = ReceiverFamily.lightspeed
        let pairingRequest = Request.readRegister(HIDPP.Register.receiverInfo, long: true,
                                                  sub: family.pairingRegister(slot: 1))
        XCTAssertEqual(pairingRequest.bytes, bytes("10 ff 83 b5 20 00 00"))
        let reply = bytes("11 ff 83 b5 20 08 08 40 a9 11 00 02 b1 01 00 00 7f 24 00 00")
        guard case .reply(let payload) = pairingRequest.outcome(of: reply) else { return XCTFail("no reply") }
        XCTAssertEqual(HIDPP.pairing(payload, family: family), Pairing(wpid: 0x40a9, kind: .mouse))
        // The codename reply of slot 1 must not be taken for the pairing reply.
        let codename = bytes("11 ff 83 b5 40 07 50 52 4f 20 58 20 32 00 00 00 00 00 00 00")
        XCTAssertNil(pairingRequest.outcome(of: codename))
        let sub = family.codenameRegister(slot: 1)
        let codenameRequest = Request.readRegister(HIDPP.Register.receiverInfo, long: true,
                                                   sub: sub.sub, parameter: sub.parameter)
        guard case .reply(let name) = codenameRequest.outcome(of: codename) else { return XCTFail("no reply") }
        XCTAssertEqual(HIDPP.codename(name, family: family), "PRO X 2")
        XCTAssertEqual(Tracker.displayName("PRO X 2", kind: .mouse), "PRO X Superlight 2")
        XCTAssertEqual(Tracker.displayName("G502 X", kind: .mouse), "G502 X")
    }

    func testBoltLayout() {
        // Bolt keeps pairings at 0x50 + slot with a little-endian WPID, as in Solaar.
        let family = ReceiverFamily.bolt
        XCTAssertEqual(family.slots, 6)
        let request = Request.readRegister(HIDPP.Register.receiverInfo, long: true, sub: family.pairingRegister(slot: 1))
        XCTAssertEqual(request.bytes, bytes("10 ff 83 b5 51 00 00"))
        guard case .reply(let payload) = request.outcome(of: bytes("11 ff 83 b5 51 01 34 b3 00 00 00 00 00 00 00 00 00 00 00 00"))
        else { return XCTFail("no reply") }
        XCTAssertEqual(HIDPP.pairing(payload, family: family), Pairing(wpid: 0xb334, kind: .keyboard))
        let sub = family.codenameRegister(slot: 1)
        XCTAssertEqual(Request.readRegister(HIDPP.Register.receiverInfo, long: true, sub: sub.sub,
                                            parameter: sub.parameter).bytes, bytes("10 ff 83 b5 61 01 00"))
        XCTAssertEqual(HIDPP.codename(bytes("61 01 07 4d 58 20 4b 65 79 73 00 00 00 00 00 00"), family: family),
                       "MX Keys")
    }

    func testModelIDJoinsCableAndReceiver() {
        // DEVICE_INFO of the mouse on its cable: receiver (40a9) and USB (c09b).
        let info = bytes("03 12 34 56 78 00 0c 40 a9 c0 9b 00 00 00 00 00")
        XCTAssertEqual(HIDPP.modelID(info), 0x40a9)
        // A Bluetooth-only keyboard: its one ID.
        XCTAssertEqual(HIDPP.modelID(bytes("01 00 00 00 00 00 01 b3 5b 00 00 00 00 00 00 00")), 0xb35b)
    }

    func testSerialAndUnit() {
        XCTAssertEqual(ReceiverFamily.lightspeed.serialRegister(slot: 1), 0x30)
        XCTAssertNil(ReceiverFamily.bolt.serialRegister(slot: 1))
        XCTAssertEqual(HIDPP.serial(bytes("30 1a 2b 3c 4d 00 00 00")), 0x1a2b3c4d)
        XCTAssertNil(HIDPP.serial(bytes("30 00 00 00 00 00 00 00")))
        XCTAssertEqual(HIDPP.unitID(bytes("03 12 34 56 78 00 0c 40 a9 c0 9b 00 00")), 0x12345678)
        // Bolt sends the serial number with the pairing.
        XCTAssertEqual(HIDPP.pairing(bytes("51 01 34 b3 1a 2b 3c 4d 00 00"), family: .bolt)?.serial, 0x1a2b3c4d)
        XCTAssertEqual(HIDPP.key(model: 0x40a9, unit: 0x1a2b3c4d), "40a9-1a2b3c4d")
        XCTAssertEqual(HIDPP.key(model: 0x40a9, unit: nil), "40a9")
    }

    func testKinds() {
        XCTAssertEqual(Kind(pairing: 2), .mouse)
        XCTAssertEqual(Kind(pairing: 9), .mouse)
        XCTAssertEqual(Kind(pairing: 1), .keyboard)
        XCTAssertEqual(Kind(pairing: 13), .headset)
        XCTAssertEqual(Kind(deviceType: 3), .mouse)
        XCTAssertEqual(Kind(deviceType: 0), .keyboard)
        XCTAssertEqual(Kind(deviceType: 8), .headset)
        XCTAssertEqual(Kind(deviceType: 7), .other)
    }

    func testNotificationRegister() {
        XCTAssertEqual(Request.readRegister(HIDPP.Register.notifications).bytes, bytes("10 ff 81 00 00 00 00"))
        XCTAssertEqual(Request.writeRegister(HIDPP.Register.notifications, HIDPP.notificationFlags).bytes,
                       bytes("10 ff 80 00 00 09 00"))
    }

    func testEvents() {
        XCTAssertEqual(Event(report: bytes("10 01 41 04 61 a9 40")), .link(slot: 1, up: false, wpid: 0x40a9))
        XCTAssertEqual(Event(report: bytes("10 01 41 04 21 a9 40")), .link(slot: 1, up: true, wpid: 0x40a9))
        XCTAssertEqual(Event(report: bytes("11 01 06 00 52 08 00 00 00 00 00 00 00 00 00 00 00 00 00 00")),
                       .feature(device: 1, index: 6, function: 0,
                                payload: [0x52, 0x08] + Array(repeating: 0, count: 14)))
        // A reply carries a software ID and is never an event.
        XCTAssertNil(Event(report: bytes("11 01 00 06 02 00 07 00 00 00 00 00 00 00 00 00 00 00 00 00")))
        XCTAssertNil(Event(report: bytes("11 ff 83 b5 20 08 08 40 a9 11 00 02 b1 01 00 00 7f 24 00 00")))
    }
}

/// Centurion frames of the PRO X 2 LIGHTSPEED headset, as logibar's headset
/// monitor sends and expects them.
final class CenturionTests: XCTestCase {
    private func frame(_ hex: String) -> [UInt8] {
        let head = bytes(hex)
        return head + Array(repeating: 0, count: 64 - head.count)
    }

    func testBatteryRequestMatchesLogibar() {
        let request = Request.bridged(bridge: 3, index: 4, function: 0, swid: 0x0a)
        XCTAssertEqual(request.bytes, frame("51 08 00 03 1a 00 03 00 04 0a"))
        XCTAssertEqual(request.bytes.count, 64)
    }

    func testBatteryReply() {
        let request = Request.bridged(bridge: 3, index: 4, function: 0, swid: 0x0a)
        guard case .reply(let payload) = request.outcome(of: frame("51 0b 00 03 1a 00 06 00 04 0a 4b 4b 00")) else {
            return XCTFail("no reply")
        }
        XCTAssertEqual(Centurion.battery(payload), Battery(percent: 75, charge: .discharging))
        XCTAssertEqual(Centurion.battery([40, 40, 2]), Battery(percent: 40, charge: .charging))
        XCTAssertEqual(Centurion.battery([100, 100, 3]), Battery(percent: 100, charge: .full))
        XCTAssertNil(Centurion.battery([0, 0, 0]))
        // Another app's request to the same feature is not ours.
        XCTAssertNil(request.outcome(of: frame("51 0b 00 03 1b 00 06 00 04 0b 4b 4b 00")))
    }

    func testBridgeLookupOnTheReceiver() {
        let request = Request.centurion(index: 0, function: 0, swid: 1, parameters: [0x00, 0x03])
        XCTAssertEqual(request.bytes, frame("51 05 00 00 01 00 03"))
        XCTAssertEqual(request.outcome(of: frame("51 05 00 00 01 03 00")), .reply([0x03, 0x00] + Array(repeating: 0, count: 57)))
    }

    func testEvents() {
        XCTAssertEqual(Centurion.Event(report: frame("51 05 00 03 00 00 01 00"), bridge: 3), .power(on: true))
        XCTAssertEqual(Centurion.Event(report: frame("51 05 00 03 00 00 00 00"), bridge: 3), .power(on: false))
        let report = Centurion.Event(report: frame("51 0b 00 03 00 00 06 00 04 00 3c 3c 01"), bridge: 3)
        guard case let .headset(index, function, payload)? = report else { return XCTFail("no event") }
        XCTAssertEqual(index, 4)
        XCTAssertEqual(function, 0)
        XCTAssertEqual(Centurion.battery(payload), Battery(percent: 60, charge: .charging))
        XCTAssertNil(Centurion.Event(report: frame("51 05 00 02 00 00 01 00"), bridge: 3))
    }

    func testHeadsetNames() {
        XCTAssertEqual(Tracker.headsetName("PRO X 2 LIGHTSPEED Receiver"), "PRO X 2 LIGHTSPEED")
        XCTAssertEqual(Tracker.headsetName("G733 Gaming Headset"), "G733 Gaming Headset")
        XCTAssertNil(Tracker.headsetName("USB Receiver"))
    }
}

/// Texts are the English keys here; the app shows German from de.lproj.
final class DeviceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let battery = Battery(percent: 83, charge: .discharging)

    private func mouse(_ status: Device.Status, battery: Battery? = nil, measured: Date? = nil) -> Device {
        Device(id: "40a9", name: "PRO X Superlight 2", kind: .mouse, status: status, transport: "LIGHTSPEED",
               battery: battery, measured: measured)
    }

    func testSleepKeepsTheReading() {
        let asleep = mouse(.asleep, battery: battery, measured: now.addingTimeInterval(-600))
        XCTAssertFalse(asleep.isStale(at: now))
        XCTAssertEqual(asleep.subtitle, "Sleeping")
        XCTAssertTrue(asleep.footer(at: now).hasPrefix("Last measured at "))
        XCTAssertTrue(mouse(.asleep, battery: battery, measured: now.addingTimeInterval(-3600)).isStale(at: now))
        var headset = asleep
        headset.kind = .headset
        XCTAssertEqual(headset.subtitle, "Off")
    }

    func testLiveStates() {
        let live = mouse(.live, battery: battery, measured: now)
        XCTAssertEqual(live.subtitle, "LIGHTSPEED · Connected")
        XCTAssertEqual(live.summary, "PRO X Superlight 2 · 83 % · LIGHTSPEED · Connected")
        XCTAssertFalse(live.isStale(at: now.addingTimeInterval(7200)))
        var cable = mouse(.live, battery: Battery(percent: 9, charge: .charging), measured: now)
        cable.transport = "USB"
        cable.wired = true
        XCTAssertEqual(cable.subtitle, "USB · Charging")
        XCTAssertFalse(cable.isLow)
        XCTAssertTrue(mouse(.live, battery: Battery(percent: 9, charge: .discharging), measured: now).isLow)
    }

    func testNoReading() {
        let none = mouse(.reading)
        XCTAssertTrue(none.isStale(at: now))
        XCTAssertEqual(none.footer(at: now), "Move the mouse to wake it")
        XCTAssertEqual(mouse(.unreadable).subtitle, "Battery not readable")
    }

    func testMenuBarShowsTheLowestUnlessOneIsChosen() {
        var keyboard = mouse(.live, battery: Battery(percent: 41, charge: .discharging), measured: now)
        keyboard.id = "b35b"
        keyboard.kind = .keyboard
        var headset = mouse(.asleep)
        headset.id = "cent-0af7"
        headset.kind = .headset
        let snapshot = Snapshot(state: .ready, devices: [mouse(.live, battery: battery, measured: now), keyboard, headset])
        XCTAssertEqual(snapshot.menuBarDevice(preferring: nil)?.id, "b35b")
        XCTAssertEqual(snapshot.menuBarDevice(preferring: "40a9")?.id, "40a9")
        XCTAssertEqual(snapshot.menuBarDevice(preferring: "gone")?.id, "b35b")
        XCTAssertEqual(Snapshot(state: .ready, devices: [headset]).menuBarDevice(preferring: nil)?.id, "cent-0af7")
        XCTAssertNil(Snapshot(state: .ready, devices: []).menuBarDevice(preferring: nil))
        // LogiBar 1.0 saved the choice without the number of the unit.
        headset.id = "40a9-1a2b3c4d"
        XCTAssertEqual(Snapshot(state: .ready, devices: [keyboard, headset]).menuBarDevice(preferring: "40a9")?.id,
                       "40a9-1a2b3c4d")
    }
}
