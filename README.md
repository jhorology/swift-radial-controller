# swift-radial-controller

Swift package (`RadialController`) for reading and driving **Windows Radial Controller Protocol** HID devices on macOS through IOKit HID — including the **Microsoft Surface Dial**, custom **QMK / ZMK** keyboards, and any HID device exposing `Usage Page 0x01 / Usage 0x0E` (*System Multi-Axis Controller*).

- Matches any Windows Radial Controller by HID usage (`0x01/0x0E`), or filter to Surface Dial / specific VID+PID
- Supports multiple simultaneously connected controllers (e.g. Surface Dial + QMK/ZMK keyboard)
- Element-based HID input decoding (`IOHIDElement`): handles arbitrary report IDs, bit-packed fields (such as 1-bit button + 15-bit dial), and both physical angular units (`Unit 0x14` degrees / `0x12` radians) and Resolution Multiplier (`0x01/0x48`)
- Capability-based haptics (`0x0E/0x21` Manual Trigger, dynamic Waveform List resolution) and Surface Dial resolution configuration (`0x01/0x48`) — optional features gracefully skip on non-haptic devices
- Degree-based gesture recognizer (`RadialControllerGestureRecognizer`) with independent state machines per device, supporting rotation, tap, hold, hold-and-turn (`cancel` / `alternate`), and double-tap

## Installation (Swift Package Manager)

```swift
dependencies: [
  .package(path: "../swift-radial-controller"),
],
targets: [
  .executableTarget(
    name: "MyApp",
    dependencies: [
      .product(name: "RadialController", package: "swift-radial-controller"),
    ]
  ),
]
```

## Usage

### Raw events

```swift
import RadialController

let controller = RadialController()  // matches all Windows Radial Controllers by default
try controller.start()

for await item in controller.deviceEvents() {
  switch item.event {
  case .connected(let info): print("connected", info.product ?? "", info.capabilities)
  case .disconnected: print("disconnected")
  case .buttonDown: try? controller.playHaptic(.click, on: item.deviceID)   // ignored on non-haptic devices
  case .buttonUp: try? controller.playHaptic(.click, on: item.deviceID)
  case .rotated(let delta, let degrees): print(delta, degrees)
  case .touchChanged, .positionChanged, .rawInput: break
  }
}
```

Use `deviceEvents()` / `deviceGestures()` to distinguish multiple simultaneously connected devices by `RadialControllerDeviceID`.

Both `currentResolution(on:)` and `isButtonPressed(on:)` return `nil` for a disconnected ID. Decoded events use the first matching Radial Controller application collection on each HID device. With `emitsRawReports` enabled, raw reports can also contain input from other collections sharing that interface.

`stop()` emits `.disconnected` for each device but keeps streams open, so they resume after another `start()`. Streams finish when the controller is deallocated; cancel the iterating task to end one earlier.

### Gestures

```swift
let config = RadialControllerGestureRecognizer.Configuration(
  holdThreshold: .milliseconds(300),
  doubleTapInterval: .milliseconds(300),  // e.g. reserve double-tap for a radial menu
  cancelDegrees: 30,
  alternateDegrees: nil,                  // disable clockwise-while-pressed if unused
  selectDegrees: 20
)

for await item in controller.deviceGestures(configuration: config) {
  switch item.gesture {
  case .select(let steps): break                    // rotate while released
  case .pressBegan(let modifiers, _): break         // button pressed
  case .holdBegan: break                            // held past holdThreshold (or rotated)
  case .intentChanged: break                        // haptics played on haptic-capable devices
  case .pressEnded(let result):
    switch (result.kind, result.intent) {
    case (.interrupted, _): break                   // disconnected before release, discard the action
    case (.tap, _): break                           // short press
    case (.hold, .commit): break                    // released normally
    case (.hold, .cancel): break                    // turned left while pressed
    case (.hold, .alternate): break                 // turned right while pressed
    }
  case .doubleTap(let modifiers): break             // e.g. open preset menu
  default: break
  }
}
```

`RadialControllerGestureRecognizer` is a pure state machine (events + timestamps in, gestures out),
so it can be unit-tested or driven by other input sources.
All rotation thresholds are expressed in physical degrees (`selectDegrees`, `cancelDegrees`, `alternateDegrees`) so every Radial Controller shares the same physical feel regardless of its HID resolution or unit encoding.

### Haptics & configuration (optional capabilities)

The following example requires a Surface Dial. Check `supportsResolutionConfiguration` before reading or writing Feature Report 1. Other devices can provide a Resolution Multiplier for angle conversion. Fixed-layout configuration, `sendHaptic` and `readHapticInfo` are restricted to Surface Dial. Use `playHaptic` for generic haptic devices; it throws `unsupported` when the device's Waveform List lacks the requested waveform (check with `capabilities.supports(_:)`).

```swift
var config = try controller.readConfiguration()   // default: resolution 36, autoTrigger 1 (none)
config.resolution = 72                            // steps per revolution (0...3600)
config.autoTrigger = HapticWaveform.click.rawValue
try controller.writeConfiguration(config)
```

## Demo

```sh
swift run dial-demo                     # all Radial Controllers + click haptics on haptic devices
swift run dial-demo --surface-dial-only # match Microsoft Surface Dial (045E:091B) only
swift run dial-demo --raw               # also dump raw input reports
swift run dial-demo --seize             # open exclusively (use caution on composite USB keyboards)
```

```sh
swift run gesture-demo                  # gesture prototype
swift run gesture-demo --no-alternate   # disable clockwise-while-pressed intent
swift run gesture-demo --double-tap     # enable double-tap (single taps are then delayed)
```

Type `help` in `dial-demo` while it runs for the haptic, status, and configuration commands.

The first time it runs, macOS may ask for Input Monitoring permission
(System Settings › Privacy & Security › Input Monitoring).

## Tests

Run `swift test` for the hardware-independent suite. With one Surface Dial connected, run `TEST_SURFACE_DIAL=1 swift test` to also check repeated start/stop, connection replay, stale IDs, and configuration reads. The test does not write device settings.

## Protocol Support

Implements the [Windows Radial Controller Protocol](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/radial-controller-protocol-implementation):

| Usage Page | Usage ID | Type | Role |
| --- | --- | --- | --- |
| `0x01` Generic Desktop | `0x0E` System Multi-Axis Controller | Application Collection | Mandatory top-level collection |
| `0x09` Button | `0x01` Button 1 | Input (1 bit) | Mandatory primary button |
| `0x01` Generic Desktop | `0x37` Dial | Input (Relative) | Mandatory rotation (angular Unit or Resolution Multiplier) |
| `0x01` Generic Desktop | `0x48` Resolution Multiplier | Feature | Optional steps/rev (Surface Dial) |
| `0x0D` Digitizer | `0x33` Touch | Input | Optional touch state (Surface Dial) |
| `0x01` Generic Desktop | `0x30` / `0x31` X / Y | Input | Optional contact position |
| `0x0E` Haptics | `0x21` Manual Trigger, `0x20` Auto Trigger, `0x10` Waveform List, `0x23`–`0x28` | Output / Feature | Optional haptics |

## Minimal HID Report Descriptor

The minimum HID Report Descriptor required for both Windows and this library (1-bit button + 15-bit relative dial at 0.1° per unit, 2-byte input report, no haptics or touch):

```c
static const uint8_t radial_controller_report_desc[] = {
    0x05, 0x01,        // Usage Page (Generic Desktop)
    0x09, 0x0E,        // Usage (System Multi-Axis Controller)
    0xA1, 0x01,        // Collection (Application)
 // 0x85, 0x01,        //   Report ID (1) — required if sharing a HID interface with other reports
    0x05, 0x0D,        //   Usage Page (Digitizers)
    0x09, 0x21,        //   Usage (Puck)
    0xA1, 0x00,        //   Collection (Physical)
    0x05, 0x09,        //     Usage Page (Button)
    0x09, 0x01,        //     Usage (Button 1)
    0x15, 0x00,        //     Logical Minimum (0)
    0x25, 0x01,        //     Logical Maximum (1)
    0x95, 0x01,        //     Report Count (1)
    0x75, 0x01,        //     Report Size (1)
    0x81, 0x02,        //     Input (Data, Var, Abs)
    0x05, 0x01,        //     Usage Page (Generic Desktop)
    0x09, 0x37,        //     Usage (Dial)
    0x55, 0x0F,        //     Unit Exponent (-1)           -> 0.1° per unit
    0x65, 0x14,        //     Unit (English Rotation: deg) -> degrees
    0x36, 0xF0, 0xF1,  //     Physical Minimum (-3600)     -> -360.0°
    0x46, 0x10, 0x0E,  //     Physical Maximum (3600)      -> +360.0°
    0x16, 0xF0, 0xF1,  //     Logical Minimum (-3600)
    0x26, 0x10, 0x0E,  //     Logical Maximum (3600)
    0x95, 0x01,        //     Report Count (1)
    0x75, 0x0F,        //     Report Size (15)
    0x81, 0x06,        //     Input (Data, Var, Rel)
    0xC0,              //   End Collection (Physical)
    0xC0,              // End Collection (Application)
};
```

Corresponding 2-byte input report payload (prepend the Report ID byte if declared):

```c
typedef struct __attribute__((packed)) {
    uint16_t button : 1;  // 1 = pressed, 0 = released
    int16_t  dial   : 15; // relative rotation in 0.1° units (+ = CW, - = CCW; e.g. ±150 = ±15.0°)
} radial_controller_report_t;
```
