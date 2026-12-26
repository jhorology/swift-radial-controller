import Foundation
import IOKit.hid
import RadialController

// Radial Controller demo & manual test tool.
//
//   swift run dial-demo [--raw] [--seize] [--no-haptic] [--surface-dial-only] [--probe]
//
// Prints events from all connected Windows Radial Controllers (HID Usage Page 0x01, Usage 0x0E),
// including the Microsoft Surface Dial and custom QMK/ZMK keyboards. Type `help` on stdin.

setvbuf(stdout, nil, _IOLBF, 0)

let args = Set(CommandLine.arguments.dropFirst())
if args.contains("-h") || args.contains("--help") {
  print("usage: dial-demo [--raw] [--seize] [--no-haptic] [--surface-dial-only] [--probe]")
  exit(0)
}

let matching: RadialControllerMatching =
  args.contains("--surface-dial-only") ? .surfaceDial : .radialController
let controller = RadialController(
  options: .init(
    matching: matching,
    seize: args.contains("--seize"),
    emitsRawReports: args.contains("--raw")
  )
)
let hapticOnButton = !args.contains("--no-haptic")

func hex(_ bytes: [UInt8]) -> String {
  bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
}

func timestamp() -> String {
  let f = DateFormatter()
  f.dateFormat = "HH:mm:ss.SSS"
  return f.string(from: Date())
}

func log(_ s: String) { print("[\(timestamp())] \(s)") }

func describeCapabilities(_ c: RadialControllerCapabilities) -> String {
  var flags: [String] = []
  if c.supportsHaptics { flags.append("haptics") }
  if c.supportsAutoTriggerHaptics { flags.append("auto-haptic") }
  if c.supportsResolutionConfiguration { flags.append("res-config") }
  if c.supportsTouch { flags.append("touch") }
  if c.supportsPosition { flags.append("position") }
  return flags.isEmpty ? "basic" : flags.joined(separator: ",")
}

let help = """
  commands:
    click | c            play click haptic
    buzz  | b [n] [ms]   play buzz (repeat n, period ms)
    wave <1-7> [n] [ms]  play waveform ordinal
    config               read Feature Report 1 (resolution & auto-haptic)
    info                 read Feature Report 2 (haptic info)
    res <0-3600>         set dial resolution (keeps other settings)
    auto <1-7>           set auto-trigger waveform on detents (1 = none)
    status               show connected Radial Controllers and capabilities
    help                 this text
    quit | q             exit
  """

if !RadialController.hasInputMonitoringAccess {
  log("Input Monitoring access not granted yet; requesting… (System Settings › Privacy & Security)")
  RadialController.requestInputMonitoringAccess()
}

do { try controller.start() } catch {
  log("start failed: \(error)")
  exit(1)
}
log(
  "waiting for Radial Controllers (\(matching == .surfaceDial ? "Surface Dial only" : "Usage 0x01/0x0E"))… type `help` for commands"
)

// Haptic probe: plays candidate patterns one by one and lets you rate each with the dial.
//   rotate right = crisp click, rotate left = long / buzzy / nothing, press = replay
if args.contains("--probe") {
  struct Candidate: Sendable {
    let name: String
    let waveform: UInt8
    let repeatCount: UInt8
    let period: UInt16
  }
  let candidates: [Candidate] = [
    .init(name: "manual 3", waveform: 3, repeatCount: 0, period: 0),
    .init(name: "manual 4", waveform: 4, repeatCount: 0, period: 0),
    .init(name: "manual 5", waveform: 5, repeatCount: 0, period: 0),
    .init(name: "manual 6", waveform: 6, repeatCount: 0, period: 0),
    .init(name: "manual 7", waveform: 7, repeatCount: 0, period: 0),
    .init(name: "manual 3 x2 / 80ms", waveform: 3, repeatCount: 1, period: 80),
    .init(name: "manual 3 x2 / 150ms", waveform: 3, repeatCount: 1, period: 150),
    .init(name: "manual 3 x3 / 120ms", waveform: 3, repeatCount: 2, period: 120),
  ]
  func play(_ c: Candidate, on id: RadialControllerDeviceID) {
    let report: [UInt8] = [
      1, c.repeatCount, c.waveform, UInt8(c.period & 0xFF), UInt8(c.period >> 8),
    ]
    do { try controller.setReport(type: kIOHIDReportTypeOutput, bytes: report, on: id) } catch {
      log("  send failed: \(error)")
    }
  }
  Task { @MainActor in
    var targetID: RadialControllerDeviceID?
    var index = 0
    var results: [String] = []
    var readyAt = ContinuousClock.now + .seconds(3600)
    func next(_ id: RadialControllerDeviceID) {
      let c = candidates[index]
      let label = "probe \(index + 1)/\(candidates.count): \(c.name)"
      readyAt = ContinuousClock.now + .milliseconds(1500)
      Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(1200))
        log(label)
        play(c, on: id)
      }
    }
    for await item in controller.deviceEvents() {
      switch item.event {
      case .connected(let info)
      where info.vendorID == RadialController.surfaceDialVendorID
        && info.productID == RadialController.surfaceDialProductID
        && info.capabilities.supportsHaptics && targetID == nil:
        targetID = item.deviceID
        log("probing \(item.deviceID) \(info.product ?? "?")")
        next(item.deviceID)
      case .buttonDown where item.deviceID == targetID:
        log("  replay")
        play(candidates[index], on: item.deviceID)
      case .rotated(let delta, _) where item.deviceID == targetID && ContinuousClock.now >= readyAt:
        let verdict = delta > 0 ? "CLICK" : "not click"
        results.append("\(candidates[index].name): \(verdict)")
        log("  -> \(verdict)")
        index += 1
        if index == candidates.count {
          print("\nresults:")
          results.forEach { print("  \($0)") }
          exit(0)
        }
        next(item.deviceID)
      default: break
      }
    }
  }
  dispatchMain()
}

let eventTask = Task {
  var totalDegrees: [RadialControllerDeviceID: Double] = [:]
  var pressedAt: [RadialControllerDeviceID: Date] = [:]
  for await item in controller.deviceEvents() {
    let tag = "[\(item.deviceID)]"
    switch item.event {
    case .connected(let info):
      let vidPid = String(format: "%04X:%04X", info.vendorID, info.productID)
      log(
        "\(tag) connected: \(info.product ?? "?") (\(vidPid)) transport=\(info.transport ?? "-") "
          + "res=\(controller.currentResolution(on: item.deviceID).map(String.init) ?? "-") caps=[\(describeCapabilities(info.capabilities))]"
      )
    case .disconnected:
      totalDegrees.removeValue(forKey: item.deviceID)
      pressedAt.removeValue(forKey: item.deviceID)
      log("\(tag) disconnected")
    case .buttonDown:
      pressedAt[item.deviceID] = Date()
      log("\(tag) button DOWN")
      if hapticOnButton { try? controller.playHaptic(.click, on: item.deviceID) }
    case .buttonUp:
      let held = pressedAt[item.deviceID].map {
        String(format: "%.0f ms", Date().timeIntervalSince($0) * 1000)
      }
      log("\(tag) button UP (held \(held ?? "?"))")
      if hapticOnButton { try? controller.playHaptic(.click, on: item.deviceID) }
    case .touchChanged(let touching): log("\(tag) touch \(touching)")
    case .rotated(let delta, let degrees):
      let total = (totalDegrees[item.deviceID] ?? 0) + degrees
      totalDegrees[item.deviceID] = total
      log(String(format: "\(tag) rotate delta=%+d (%+.2f°) total=%+.1f°", delta, degrees, total))
    case .positionChanged(let x, let y): log("\(tag) position x=\(x) y=\(y)")
    case .rawInput(let id, let bytes): log("\(tag) raw id=\(id) [\(hex(bytes))]")
    }
  }
}

func run(_ line: String) {
  let parts = line.split(separator: " ").map(String.init)
  guard let cmd = parts.first else { return }
  func int(_ i: Int, _ d: Int) -> Int { parts.count > i ? Int(parts[i]) ?? d : d }
  do {
    switch cmd {
    case "click", "c":
      try controller.playHaptic(.click)
      log("sent click")
    case "buzz", "b":
      try controller.playHaptic(
        .buzz,
        repeatCount: UInt8(clamping: int(1, 0)),
        retriggerPeriod: UInt16(clamping: int(2, 0))
      )
      log("sent buzz")
    case "wave", "w":
      guard let w = HapticWaveform(rawValue: UInt8(clamping: int(1, 0))) else {
        log("waveform must be 1-5")
        return
      }
      try controller.playHaptic(
        w,
        repeatCount: UInt8(clamping: int(2, 0)),
        retriggerPeriod: UInt16(clamping: int(3, 0))
      )
      log("sent waveform \(w)")
    case "config":
      let c = try controller.readConfiguration()
      log(
        "config: resolution=\(c.resolution) repeat=\(c.repeatCount) autoTrigger=\(c.autoTrigger) "
          + "cutoff=\(c.waveformCutoffTime) retrigger=\(c.retriggerPeriod) [\(hex(c.bytes))]"
      )
    case "info":
      let i = try controller.readHapticInfo()
      log(
        String(format: "info: assocControl=0x%08X", i.autoTriggerAssociatedControl)
          + " durations=\(i.durations) waveforms=\(i.waveformBytes)"
      )
    case "res":
      var c = try controller.readConfiguration()
      c.resolution = UInt16(clamping: min(int(1, 3600), 3600))
      try controller.writeConfiguration(c)
      log("resolution -> \(try controller.readConfiguration().resolution)")
    case "auto":
      var c = try controller.readConfiguration()
      c.autoTrigger = UInt8(clamping: int(1, 3))
      try controller.writeConfiguration(c)
      log("autoTrigger -> \(try controller.readConfiguration().autoTrigger)")
    case "status":
      let list = controller.connectedDevices
      if list.isEmpty {
        log("no Radial Controllers connected")
      } else {
        for info in list {
          let vidPid = String(format: "%04X:%04X", info.vendorID, info.productID)
          log(
            "  [\(info.id)] \(info.product ?? "?") (\(vidPid)) "
              + "pressed=\(controller.isButtonPressed(on: info.id).map(String.init) ?? "-") "
              + "res=\(controller.currentResolution(on: info.id).map(String.init) ?? "-") "
              + "caps=[\(describeCapabilities(info.capabilities))]"
          )
        }
      }
    case "help", "?": print(help)
    case "quit", "q", "exit":
      controller.stop()
      exit(0)
    default: log("unknown command: \(cmd) (try `help`)")
    }
  } catch { log("error: \(error)") }
}

Task {
  do {
    for try await line in FileHandle.standardInput.bytes.lines {
      run(line.trimmingCharacters(in: .whitespaces))
    }
  } catch { log("stdin error: \(error)") }
}

signal(SIGINT) { _ in
  print("")
  exit(0)
}

dispatchMain()
