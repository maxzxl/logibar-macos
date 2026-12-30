# LogiBar for macOS

[![Download](https://img.shields.io/github/v/release/maxzxl/logibar-macos?label=Download&logo=apple&color=2ea44f)](https://github.com/maxzxl/logibar-macos/releases/latest)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-555555)](#install)
[![License: MIT](https://img.shields.io/github/license/maxzxl/logibar-macos?color=blue)](LICENSE)

A tiny macOS menu bar app that shows the battery of your Logitech mice, keyboards and headsets.
It needs no G HUB, no Logi Options+, no background daemon and no dependencies.

LogiBar talks to the devices directly over HID++, the protocol Logitech's own software uses. It
is pure AppKit: a 1.8 MB universal app that uses about 11 MB of memory and no CPU while idle.

<p align="center"><img src="docs/menu.png" width="632" alt="The LogiBar menu with a mouse, a keyboard and a headset, in light and dark mode"></p>

> The technique comes from **[mryll/logibar](https://github.com/mryll/logibar)**, a Waybar module
> for Linux by [@mryll](https://github.com/mryll). See [Credits](#credits).

## Features

- **Every device at once.** Each device gets its own row in the menu with its name, connection,
  charge, a gauge and the time of its last reading. LogiBar finds mice, keyboards and headsets
  by itself and needs no list of models.
- **Battery in the menu bar.** By default the menu bar shows the device with the lowest charge,
  so the one that needs a cable shows first. To always show one device, pick it under *Show in
  Menu Bar*. A mouse icon fills up with its charge; other devices show their symbol and a small
  level bar. A bolt appears while charging, and the number turns red at 10 %.
- **Native menu.** It is a plain `NSMenu`, so macOS places it right under the icon like its own
  menu bar items.
- **Sleep without glitches.** When a device sleeps or is switched off, its last reading stays
  ("Sleeping · Last measured at 14:11"). Every state uses the same layout, so nothing jumps.
  Readings survive a restart for 24 hours.
- **Event driven.** The receiver reports when a device wakes up or falls asleep, and devices
  report their own battery changes, so LogiBar does not need to poll. As a safety net it reads
  every device every 5 minutes, and every minute where a device sends no events.
- **USB cable support.** When a mouse charges on its cable, LogiBar reads it over USB. The menu
  still shows one row for it, not two.
- **English and German**, light and dark mode, VoiceOver labels.
- **Open at Login** from the menu (via `SMAppService`).

## Supported devices

LogiBar does not keep a list of models. It asks every Logitech HID++ device which features it has
and reads the battery feature it finds. In practice:

| Connection | Examples | Battery source | Status |
|---|---|---|---|
| LIGHTSPEED receiver (`c539`, `c545`, `c547`, `c54d`) | PRO X Superlight 2, G Pro Wireless, G502 X, G915 X | HID++ 2.0 `0x1004`, `0x1000`, `0x1001` | **Tested** with PRO X Superlight 2 on `c54d` |
| USB cable | The same devices while they charge | as above | Implemented |
| Unifying receiver (`c52b`, `c532`) | MX Master 2S, M720, K series | HID++ 2.0, or HID++ 1.0 registers `0x0d`/`0x07` | Implemented, untested |
| Bolt receiver (`c548`) | MX Master 3S, MX Keys S | HID++ 2.0 | Implemented, untested |
| Bluetooth | Devices that expose HID++ over Bluetooth ([needs a permission](#permissions)) | HID++ 2.0 | Implemented, untested |
| HID++ headset dongles | G533, G733, G935, G535, PRO X Wireless | `0x1004`, `0x1000`, `0x1f20` (voltage) | Implemented, untested |
| Centurion headsets | PRO X 2 LIGHTSPEED (`0af7`) and newer models on the same protocol | Battery feature `0x0104` through the receiver's bridge | Implemented, untested |

LogiBar also scans a receiver that is not in this table if it answers like a receiver. If your
device does not show up or shows a wrong value, please open an issue and attach the output of
`LogiBar --status --debug` (see [Command line](#command-line)).

## Install

LogiBar needs macOS 14 or later and runs natively on Apple silicon and Intel Macs.

### Download

1. Download `LogiBar-<version>.zip` from the [latest release](https://github.com/maxzxl/logibar-macos/releases/latest).
2. Unzip it and move `LogiBar.app` to your Applications folder.
3. Open it. The first time, macOS blocks it, because the app is not notarized by Apple (that
   needs a paid Apple Developer account). Open *System Settings › Privacy & Security*, scroll
   down to the message about LogiBar and click **Open Anyway**.

If you prefer the Terminal, this removes the download flag instead:

```bash
xattr -dr com.apple.quarantine /Applications/LogiBar.app
```

### Build from source

You need Xcode or the Xcode command line tools (`xcode-select --install`).

```bash
git clone https://github.com/maxzxl/logibar-macos.git
cd logibar-macos
./build.sh
mv dist/LogiBar.app /Applications/
open /Applications/LogiBar.app
```

`build.sh` creates a universal, ad-hoc signed `dist/LogiBar.app`. It downloads nothing. An app
you build yourself opens without the Gatekeeper prompt.

### Permissions

On receivers, cables and headset dongles, LogiBar opens only the interfaces with Logitech's vendor
collections (usage pages `0xff00`, `0xff43` and `0xffa0`). It leaves the keyboard and pointer
interfaces alone, so it does not see what you type or where you move the mouse, and macOS normally
does not ask for Input Monitoring.

A **Bluetooth** device has a single interface for everything, so LogiBar has to open that one.
macOS may ask for Input Monitoring then. LogiBar looks only at the HID++ reports and drops all
others unread. If you decline, your other devices still work.

If your Mac blocks a device, the menu tells you. Allow LogiBar under *Privacy & Security › Input
Monitoring* and start it again.

On a receiver, LogiBar turns on two notification flags, "wireless link changes" and "software
present". Solaar and logibar set the same flags. LogiBar reads the register first and keeps
any flags that other software set. The receiver forgets the flags when it is unplugged. LogiBar
changes nothing else on your devices.

## Command line

```bash
/Applications/LogiBar.app/Contents/MacOS/LogiBar --status          # one line per device
/Applications/LogiBar.app/Contents/MacOS/LogiBar --status --debug  # plus every HID report
```

```text
PRO X Superlight 2 · 84 % · LIGHTSPEED · Connected
```

`--status` exits with 0 when at least one device gave a live reading. `--debug` also works with
the menu bar app and logs to stderr.

To start LogiBar at login without opening the menu, for example from a setup script:

```bash
/Applications/LogiBar.app/Contents/MacOS/LogiBar --open-at-login on    # or off
```

## Compared to logibar

| | [logibar](https://github.com/mryll/logibar) (Linux) | LogiBar (macOS) |
|---|---|---|
| Interface | Waybar module, Omarchy shell | Menu bar app |
| Devices | All keyboards and mice on a receiver or cable, plus the PRO X 2 headset | All mice, keyboards and headsets, any number |
| Receivers | LIGHTSPEED, Unifying | LIGHTSPEED, Unifying, Bolt |
| Battery sources | `0x1004`, `0x1000`, `0x1001`, HID++ 1.0 registers, Centurion | The same, plus `0x1f20` for HID++ headsets |
| Events | Link changes (0x41) and battery | Link changes (0x41), battery, headset power |
| Last value while asleep | Optional (`--last-known`) | Always, for up to 24 h |
| Themes, JSON output | Yes | No |
| Written in | Python | Swift |

## How it works

- `Transport.swift` finds Logitech's vendor HID interfaces with `IOHIDManager`, sends requests on
  a worker queue and matches each reply by its software ID. That way LogiBar can share a receiver
  with G HUB or other tools.
- `Tracker.swift` reads the pairing slots of each receiver and probes cables, Bluetooth devices
  and headset dongles directly. It finds the battery feature of each device and listens for link
  and battery events. A device on its cable and in its receiver slot report the same model and
  unit ID, so they become one row, while two devices of the same model keep a row each. A port
  that does not answer, like the dongle of a headset that is off, is tried again every minute.
- `Protocol.swift` only encodes and decodes. `swift test` checks it with byte sequences captured
  from real hardware.
- `AppController.swift` and `DeviceView.swift` draw the status item and the menu.

## Credits

- **[mryll/logibar](https://github.com/mryll/logibar)** (MIT License, © 2025 mryll): LogiBar
  takes its event-driven HID++ approach, the receiver notification setup and the Centurion
  protocol of the PRO X 2 LIGHTSPEED headset from logibar's monitors. LogiBar is a separate Swift
  implementation for macOS and contains no code from logibar.
- **[Solaar](https://github.com/pwr-Solaar/Solaar)**: its HID++ documentation helped with the
  Bolt registers, the HID++ 1.0 battery registers and the battery voltage curve.
- Logitech, LIGHTSPEED, Unifying, Bolt and the device names are trademarks of Logitech. This
  project is not affiliated with or endorsed by Logitech.

## License

[MIT](LICENSE)
