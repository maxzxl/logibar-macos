import Foundation

/// Pure encoding and decoding of Logitech's HID++ and Centurion protocols.
/// Nothing here touches IOKit, so the tests can feed it the byte sequences
/// seen on real hardware.
enum HIDPP {
    static let vendorID = 0x046d
    /// Device index of the receiver itself, and of a device on its own cable,
    /// on Bluetooth, or behind a headset dongle.
    static let directIndex: UInt8 = 0xff

    /// Usage pages of the vendor collections: HID++ on receivers and cables,
    /// HID++ on Bluetooth and headset dongles, and Centurion headsets.
    static let hidppPage = 0xff00
    static let hidppWirelessPage = 0xff43
    static let centurionPage = 0xffa0

    /// The vendor page of an interface, nil when it has none. The page comes
    /// first on receivers and cables. A headset dongle can have its media keys
    /// first, and Bluetooth has one interface for everything a device does.
    static func vendorPage(primary: Int, others: [Int]) -> Int? {
        let pages = [centurionPage, hidppPage, hidppWirelessPage]
        return pages.contains(primary) ? primary : pages.first(where: others.contains)
    }

    /// Known receivers. Anything else that answers like a receiver is scanned
    /// as `.unknown`, so a new receiver model needs no entry here.
    static let receivers: [Int: ReceiverFamily] = [
        0xc52b: .unifying, 0xc532: .unifying,
        0xc539: .lightspeed, 0xc545: .lightspeed, 0xc547: .lightspeed, 0xc54d: .lightspeed,
        0xc548: .bolt,
    ]

    enum Feature {
        static let deviceInfo: UInt16 = 0x0003
        static let deviceName: UInt16 = 0x0005
        static let batteryStatus: UInt16 = 0x1000
        static let batteryVoltage: UInt16 = 0x1001
        static let unifiedBattery: UInt16 = 0x1004
        static let adcMeasurement: UInt16 = 0x1f20
        /// In the order a device is asked for them.
        static let batteries = [unifiedBattery, batteryStatus, batteryVoltage, adcMeasurement]
    }

    enum Register {
        static let notifications: UInt8 = 0x00
        static let receiverInfo: UInt8 = 0xb5
        /// HID++ 1.0 battery registers of older devices.
        static let batteryPercent: UInt8 = 0x0d
        static let batteryLevel: UInt8 = 0x07
    }

    /// Receiver notification flags, as Solaar and logibar set them: wireless
    /// link changes (0x41 reports) and "software present".
    static let notificationFlags: UInt32 = 0x000100 | 0x000800

    /// HID++ 1.0 error codes from a receiver (report 0x8f).
    enum ReceiverError {
        static let invalidSubID: UInt8 = 0x01  // the device speaks HID++ 1.0
        static let busy: UInt8 = 0x07
        /// Connection failed, unknown device, resource error: the device is
        /// asleep, off or not paired. The other codes reject the request.
        static let unreachable: Set<UInt8> = [0x04, 0x08, 0x09]
    }
}

enum ReceiverFamily: Equatable {
    case unifying, lightspeed, bolt, unknown

    var slots: UInt8 { self == .lightspeed ? 2 : 6 }

    /// Sub-register of receiver info 0xb5 with the pairing of `slot`.
    func pairingRegister(slot: UInt8) -> UInt8 { self == .bolt ? 0x50 + slot : 0x20 + slot - 1 }

    /// Sub-register with the serial number of the device in `slot`; Bolt
    /// sends it along with the pairing.
    func serialRegister(slot: UInt8) -> UInt8? { self == .bolt ? nil : 0x30 + slot - 1 }

    /// The codename read: sub-register and its parameter byte.
    func codenameRegister(slot: UInt8) -> (sub: UInt8, parameter: UInt8) {
        self == .bolt ? (0x60 + slot, 0x01) : (0x40 + slot - 1, 0x00)
    }
}

enum Kind: String, Codable, CaseIterable {
    case mouse, keyboard, headset, other

    /// Device kind nibble of a receiver's pairing register.
    init(pairing nibble: UInt8) {
        switch nibble {
        case 1, 3: self = .keyboard   // keyboard, numpad
        case 2, 8, 9: self = .mouse   // mouse, trackball, touchpad
        case 13: self = .headset
        default: self = .other
        }
    }

    /// DEVICE_NAME getDeviceType.
    init(deviceType: UInt8) {
        switch deviceType {
        case 0, 2: self = .keyboard   // keyboard, numpad
        case 3, 4, 5: self = .mouse   // mouse, trackpad, trackball
        case 8: self = .headset
        default: self = .other
        }
    }
}

// MARK: - Requests

struct Request: Equatable {
    enum Shape: Equatable {
        /// A HID++ request; a long-register read also echoes its sub-register.
        case hidpp(echoesSubRegister: Bool)
        /// A Centurion request to the receiver or dongle itself.
        case centurion
        /// A Centurion request that the receiver's bridge passes to the headset.
        case bridged(bridge: UInt8)
    }

    let bytes: [UInt8]
    let shape: Shape

    /// A HID++ 2.0 call as a long report. `swid` (1...15) signs the request.
    /// Events carry 0, so a reply can never be taken for an event.
    static func call(device: UInt8, index: UInt8, function: UInt8, swid: UInt8,
                     parameters: [UInt8] = []) -> Request {
        precondition(index < 0x80 && function < 16 && (1...15).contains(swid) && parameters.count <= 16)
        let header: [UInt8] = [0x11, device, index, function << 4 | swid]
        return Request(bytes: header + parameters + Array(repeating: 0, count: 16 - parameters.count),
                       shape: .hidpp(echoesSubRegister: false))
    }

    /// ROOT.getFeature (index 0, function 0). The reply holds the feature's
    /// index, 0 when the device does not have it.
    static func featureIndex(device: UInt8, feature: UInt16, swid: UInt8) -> Request {
        call(device: device, index: 0, function: 0, swid: swid, parameters: [UInt8(feature >> 8), UInt8(feature & 0xff)])
    }

    /// HID++ 1.0 register read: 0x81 short, 0x83 long. The receiver is
    /// device 0xff; an older device behind it answers on its slot.
    static func readRegister(_ register: UInt8, device: UInt8 = HIDPP.directIndex, long: Bool = false,
                             sub: UInt8 = 0, parameter: UInt8 = 0) -> Request {
        Request(bytes: [0x10, device, long ? 0x83 : 0x81, register, sub, parameter, 0],
                shape: .hidpp(echoesSubRegister: long))
    }

    /// HID++ 1.0 short-register write (0x80) on the receiver.
    static func writeRegister(_ register: UInt8, _ value: UInt32) -> Request {
        Request(bytes: [0x10, HIDPP.directIndex, 0x80, register,
                        UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)],
                shape: .hidpp(echoesSubRegister: false))
    }

    /// A Centurion call to the receiver: [feature index, function | swid, parameters].
    static func centurion(index: UInt8, function: UInt8, swid: UInt8, parameters: [UInt8] = []) -> Request {
        Request(bytes: Centurion.frame([index, function << 4 | swid] + parameters), shape: .centurion)
    }

    /// A Centurion call to the headset, wrapped in the bridge's send function
    /// (1) with a 12-bit length of the inner message.
    static func bridged(bridge: UInt8, index: UInt8, function: UInt8, swid: UInt8,
                        parameters: [UInt8] = []) -> Request {
        let inner: [UInt8] = [0x00, index, function << 4 | swid] + parameters
        let payload: [UInt8] = [bridge, 0x10 | swid, UInt8(inner.count >> 8 & 0x0f), UInt8(inner.count & 0xff)] + inner
        return Request(bytes: Centurion.frame(payload), shape: .bridged(bridge: bridge))
    }

    enum Outcome: Equatable {
        /// The reply's data, after its header.
        case reply([UInt8])
        /// `fromReceiver`: the receiver answered for the device (HID++ 0x8f,
        /// or a Centurion bridge error), else the device itself.
        case error(code: UInt8, fromReceiver: Bool)
    }

    /// The outcome when `report` answers this request, nil for any other report.
    func outcome(of r: [UInt8]) -> Outcome? {
        switch shape {
        case .hidpp(let echoesSubRegister):
            guard r.count >= 7, r[0] == 0x10 || r[0] == 0x11, r[1] == bytes[1] else { return nil }
            if r[2] == 0x8f || r[2] == 0xff {
                guard r[3] == bytes[2], r[4] == bytes[3] else { return nil }
                return .error(code: r[5], fromReceiver: r[2] == 0x8f)
            }
            guard r[2] == bytes[2], r[3] == bytes[3], !echoesSubRegister || r[4] == bytes[4] else { return nil }
            return .reply(Array(r.dropFirst(4)))

        case .centurion:
            guard r.count >= 7, r[0] == Centurion.reportID else { return nil }
            if r[3] == 0xff, r[4] == bytes[3], r[5] == bytes[4] { return .error(code: r[6], fromReceiver: false) }
            guard r[3] == bytes[3], r[4] == bytes[4] else { return nil }
            return .reply(Array(r.dropFirst(5)))

        case .bridged(let bridge):
            guard r.count >= 12, r[0] == Centurion.reportID else { return nil }
            // The bridge itself refuses, for one when the headset is off.
            if r[3] == 0xff, r[4] == bridge, r[5] == bytes[4] { return .error(code: r[6], fromReceiver: true) }
            // The headset's answer comes back as a bridge message: its length,
            // a status byte (0, notifications 0xff), then the inner reply.
            guard r[1] > 0x05, r[3] == bridge, r[7] == 0x00 else { return nil }
            if r[8] == 0xff, r[9] == bytes[8], r[10] == bytes[9] { return .error(code: r[11], fromReceiver: false) }
            guard r[8] == bytes[8], r[9] == bytes[9] else { return nil }
            return .reply(Array(r.dropFirst(10)))
        }
    }
}

// MARK: - Centurion

/// Logitech's newer headset transport (PRO X 2 LIGHTSPEED and later):
/// 64-byte reports 0x51 of [report ID, length, flags, payload…].
enum Centurion {
    static let reportID: UInt8 = 0x51
    static let frameLength = 64

    enum Feature {
        /// On the receiver: forwards messages to the headset.
        static let bridge: UInt16 = 0x0003
        /// On the headset.
        static let battery: UInt16 = 0x0104
    }

    static func frame(_ payload: [UInt8]) -> [UInt8] {
        let head: [UInt8] = [reportID, UInt8(payload.count + 1), 0x00]
        return head + payload + Array(repeating: 0, count: max(0, frameLength - 3 - payload.count))
    }

    /// The battery data: percentage, percentage again, charging state.
    static func battery(_ p: [UInt8]) -> Battery? {
        guard p.count >= 3, (1...100).contains(p[0]) else { return nil }
        let charge: Battery.Charge
        switch p[2] {
        case 1, 2: charge = .charging
        case 3: charge = .full
        default: charge = .discharging
        }
        return Battery(percent: Int(p[0]), charge: charge)
    }

    enum Event: Equatable {
        /// The receiver reports the headset switching on or off.
        case power(on: Bool)
        /// A message from function `function` of the headset's feature `index`.
        case headset(index: UInt8, function: UInt8, payload: [UInt8])

        init?(report r: [UInt8], bridge: UInt8) {
            guard r.count >= 12, r[0] == Centurion.reportID, r[3] == bridge else { return nil }
            if r[1] == 0x05, r[4] == 0x00 {
                self = .power(on: r[6] != 0)
            } else if r[1] > 0x05 {
                self = .headset(index: r[8], function: r[9] >> 4, payload: Array(r.dropFirst(10)))
            } else {
                return nil
            }
        }
    }
}

// MARK: - HID++ events

enum Event: Equatable {
    /// HID++ 1.0 notification 0x41 from a receiver: the link of the device in
    /// `slot` went up (woke, switched on) or down (asleep, off, out of range).
    /// `wpid` tells which device it is, also when it was paired just now.
    case link(slot: UInt8, up: Bool, wpid: UInt16)
    /// A HID++ 2.0 event (software ID 0) from feature `index` of `device`.
    case feature(device: UInt8, index: UInt8, function: UInt8, payload: [UInt8])

    init?(report r: [UInt8]) {
        guard r.count >= 7 else { return nil }
        if r[0] == 0x10, r[2] == 0x41 {
            self = .link(slot: r[1], up: r[4] & 0x40 == 0, wpid: UInt16(r[6]) << 8 | UInt16(r[5]))
        } else if r[0] == 0x11, r[2] < 0x80, r[3] & 0x0f == 0 {
            self = .feature(device: r[1], index: r[2], function: r[3] >> 4, payload: Array(r.dropFirst(4)))
        } else {
            return nil
        }
    }
}

// MARK: - Payloads

struct Battery: Equatable, Codable {
    enum Charge: String, Codable { case discharging, charging, full, fault }
    var percent: Int
    var charge: Charge
}

struct Pairing: Equatable {
    let wpid: UInt16
    let kind: Kind
    /// Only from a Bolt receiver; the others have a register for it.
    var serial: UInt32?
}

extension HIDPP {
    /// Decodes a battery reply or event. `p` starts after the four-byte header.
    static func battery(feature: UInt16, payload p: [UInt8]) -> Battery? {
        guard p.count >= 3 else { return nil }
        switch feature {
        case Feature.unifiedBattery:
            // getStatus: state of charge, level flags, charging status, external power.
            let charge: Battery.Charge
            switch p[2] {
            case 0: charge = .discharging
            case 1, 2: charge = .charging
            case 3: charge = .full
            default: charge = .fault
            }
            if (1...100).contains(p[0]) { return Battery(percent: Int(p[0]), charge: charge) }
            // A device without a percentage reports only its level flags.
            guard p[0] == 0, let level = [(0x08, 100), (0x04, 50), (0x02, 20), (0x01, 5)]
                .first(where: { Int(p[1]) & $0.0 != 0 }) else { return nil }
            return Battery(percent: level.1, charge: charge)

        case Feature.batteryStatus:
            // getBatteryLevelStatus: level, next level, status.
            let charge: Battery.Charge
            switch p[2] {
            case 0: charge = .discharging
            case 1, 2, 4: charge = .charging
            case 3: charge = .full
            default: charge = .fault
            }
            guard p[0] <= 100 else { return nil }
            if p[0] > 0 { return Battery(percent: Int(p[0]), charge: charge) }
            // Some devices report no level while charging; Solaar's estimates.
            guard let estimate = [1: 50, 2: 50, 3: 90, 4: 20][Int(p[2])] else { return nil }
            return Battery(percent: estimate, charge: charge)

        case Feature.batteryVoltage:
            // getBatteryInfo: millivolts (big-endian), flags.
            let millivolts = Int(p[0]) << 8 | Int(p[1])
            guard millivolts > 0 else { return nil }
            var charge = Battery.Charge.discharging
            if p[2] & 0x80 != 0 {
                switch p[2] & 0x03 {
                case 0: charge = .charging
                case 1: charge = .full
                case 2: charge = .discharging
                default: charge = .fault
                }
            }
            return Battery(percent: percent(millivolts: millivolts), charge: charge)

        case Feature.adcMeasurement:
            // Headsets: millivolts, then flags: bit 0 measured (headset on), bit 1 charging.
            let millivolts = Int(p[0]) << 8 | Int(p[1])
            guard p[2] & 0x01 != 0, millivolts > 0 else { return nil }
            return Battery(percent: percent(millivolts: millivolts),
                           charge: p[2] & 0x02 != 0 ? .charging : .discharging)

        default:
            return nil
        }
    }

    /// HID++ 1.0 battery registers: 0x0d holds a percentage, 0x07 a level.
    static func legacyBattery(register: UInt8, payload p: [UInt8]) -> Battery? {
        guard p.count >= 3 else { return nil }
        if register == Register.batteryPercent, p[0] <= 100, p[0] > 0 {
            return Battery(percent: Int(p[0]), charge: p[2] & 0xf0 == 0x50 ? .charging : .discharging)
        }
        if register == Register.batteryLevel, let percent = [1: 5, 3: 20, 5: 50, 7: 90][Int(p[0])] {
            return Battery(percent: percent, charge: p[1] & 0x21 == 0x21 ? .charging : .discharging)
        }
        return nil
    }

    /// Solaar's discharge curve of a single lithium cell.
    static func percent(millivolts: Int) -> Int {
        let curve = [(4186, 100), (4067, 90), (3989, 80), (3922, 70), (3859, 60), (3811, 50),
                     (3778, 40), (3751, 30), (3717, 20), (3671, 10), (3646, 5), (3579, 2), (3500, 0)]
        if millivolts >= curve[0].0 { return 100 }
        for (high, low) in zip(curve, curve.dropFirst()) where millivolts >= low.0 {
            let fraction = Double(millivolts - low.0) / Double(high.0 - low.0)
            return Int((Double(low.1) + Double(high.1 - low.1) * fraction).rounded())
        }
        return 0
    }

    /// Reply to a pairing read of receiver info 0xb5.
    static func pairing(_ p: [UInt8], family: ReceiverFamily) -> Pairing? {
        let wpid: UInt16
        let nibble: UInt8
        var serial: UInt32?
        if family == .bolt {
            guard p.count >= 8 else { return nil }
            wpid = UInt16(p[3]) << 8 | UInt16(p[2])
            nibble = p[1] & 0x0f
            serial = identifier(p[4..<8])
        } else {
            guard p.count >= 8 else { return nil }
            wpid = UInt16(p[3]) << 8 | UInt16(p[4])
            nibble = p[7] & 0x0f
        }
        guard wpid != 0 else { return nil }
        return Pairing(wpid: wpid, kind: Kind(pairing: nibble), serial: serial)
    }

    /// Reply to a serial number read of receiver info 0xb5.
    static func serial(_ p: [UInt8]) -> UInt32? { p.count >= 5 ? identifier(p[1..<5]) : nil }

    /// DEVICE_INFO getDeviceInfo: the unit ID, which tells two devices of the
    /// same model apart. It is often, but not always, the serial number that
    /// the receiver has.
    static func unitID(_ p: [UInt8]) -> UInt32? { p.count >= 5 ? identifier(p[1..<5]) : nil }

    /// Four bytes as a number; nil for the placeholders 0 and 0xffffffff.
    private static func identifier(_ bytes: ArraySlice<UInt8>) -> UInt32? {
        let value = bytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return value == 0 || value == .max ? nil : value
    }

    /// The key of a device: its model and, when it is known, the number of
    /// this one unit.
    static func key(model: UInt16, unit: UInt32?) -> String {
        String(format: "%04x", model) + (unit.map { String(format: "-%08x", $0) } ?? "")
    }

    /// Reply to a codename read of receiver info 0xb5.
    static func codename(_ p: [UInt8], family: ReceiverFamily) -> String? {
        let start = family == .bolt ? 3 : 2
        guard p.count > start else { return nil }
        return text(p.dropFirst(start).prefix(min(Int(p[start - 1]), 14)))
    }

    /// DEVICE_INFO getDeviceInfo: the model ID of each transport, in the
    /// order of the transport bits (Bluetooth, BLE, receiver, USB). Returns
    /// the receiver's wireless PID when there is one, else the first ID.
    static func modelID(_ p: [UInt8]) -> UInt16? {
        guard p.count >= 13 else { return nil }
        let transports = UInt16(p[5]) << 8 | UInt16(p[6])
        var ids: [(bit: Int, id: UInt16)] = []
        var offset = 7
        for bit in 0..<4 where transports & (1 << bit) != 0 && offset + 1 < 13 {
            ids.append((bit, UInt16(p[offset]) << 8 | UInt16(p[offset + 1])))
            offset += 2
        }
        let usable = ids.filter { $0.id != 0 }
        return (usable.first(where: { $0.bit == 2 }) ?? usable.first)?.id
    }

    /// Printable ASCII up to the first NUL, trimmed; nil when nothing is left.
    static func text<S: Sequence>(_ bytes: S) -> String? where S.Element == UInt8 {
        let printable = bytes.prefix(while: { $0 != 0 }).filter { (0x20..<0x7f).contains($0) }
        let string = String(decoding: printable, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return string.isEmpty ? nil : string
    }
}
