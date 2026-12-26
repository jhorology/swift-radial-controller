import Foundation
import RadialController

// Gesture recognizer prototype for any Windows Radial Controller
// (Surface Dial, QMK/ZMK keyboards, etc.).
//
//   swift run gesture-demo [--double-tap] [--hold-ms N] [--select-deg N]
//                          [--cancel-deg N] [--alternate-deg N] [--no-alternate]
//                          [--surface-dial-only]
//
//   rotate (released)       choose mode (click per step, double click when wrapping to the first)
//   hold                    "record" with the selected mode
//   release                 send
//   hold + turn left        cancel  (triple click on haptic devices)
//   hold + turn right       alternate destination (double click, unless --no-alternate)
//   tap                     toggle hands-free recording
//   ⌘ / ⌥ + press           translate / summarize, regardless of the selected mode
//   double tap              menu / resend (with --double-tap)

setvbuf(stdout, nil, _IOLBF, 0)

let args = CommandLine.arguments
extension Array {
  subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
func intArg(_ name: String) -> Int? {
  args.firstIndex(of: name).flatMap { Int(args[safe: $0 + 1] ?? "") }
}
func doubleArg(_ name: String) -> Double? {
  args.firstIndex(of: name).flatMap { Double(args[safe: $0 + 1] ?? "") }
}

if args.contains("-h") || args.contains("--help") {
  print(
    "usage: gesture-demo [--double-tap] [--hold-ms N] [--select-deg N] "
      + "[--cancel-deg N] [--alternate-deg N] [--no-alternate] [--surface-dial-only]")
  exit(0)
}

let holdMs = intArg("--hold-ms") ?? 300
let selectDeg = doubleArg("--select-deg") ?? 20
let cancelDeg = doubleArg("--cancel-deg") ?? 30
let alternateDeg: Double? =
  args.contains("--no-alternate") ? nil : (doubleArg("--alternate-deg") ?? 30)

let config = RadialControllerGestureRecognizer.Configuration(
  holdThreshold: .milliseconds(holdMs),
  doubleTapInterval: args.contains("--double-tap") ? .milliseconds(300) : nil,
  cancelDegrees: cancelDeg,
  alternateDegrees: alternateDeg,
  selectDegrees: selectDeg
)

let modes = ["文字入力", "Talk-to-Window", "質問", "翻訳", "要約"]

func log(_ s: String) {
  let f = DateFormatter()
  f.dateFormat = "HH:mm:ss.SSS"
  print("[\(f.string(from: Date()))] \(s)")
}

func ms(_ d: Duration) -> String {
  let (s, atto) = d.components
  return "\(s * 1000 + atto / 1_000_000_000_000_000) ms"
}

func mode(for modifiers: ModifierFlags, selected: Int) -> String {
  if modifiers.contains(.command) { return "翻訳" }
  if modifiers.contains(.option) { return "要約" }
  return modes[selected]
}

let matching: RadialControllerMatching =
  args.contains("--surface-dial-only") ? .surfaceDial : .radialController
let controller = RadialController(options: .init(matching: matching))
do {
  try controller.start()
} catch {
  log("start failed: \(error)")
  exit(1)
}
let altDesc = alternateDeg.map { "\(Int($0))°" } ?? "off"
log(
  "waiting for Radial Controllers… (hold \(holdMs) ms, select \(Int(selectDeg))°, "
    + "cancel \(Int(cancelDeg))°, alternate \(altDesc), double tap \(config.doubleTapInterval != nil))"
)

Task {
  var selected = 0
  var handsFree = false
  var lastSent: String?

  for await item in controller.deviceGestures(configuration: config) {
    let tag = "[\(item.deviceID)]"
    switch item.gesture {
    case .connected(let info):
      log("\(tag) connected: \(info.product ?? "?") — mode: \(modes[selected])")
    case .disconnected:
      log("\(tag) disconnected")
    case .touchChanged(let touching):
      log("\(tag) \(touching ? "touch → マイク準備" : "touch off")")

    case .select(let steps):
      let next = ((selected + steps) % modes.count + modes.count) % modes.count
      let wrapped = (steps > 0 && next < selected) || (steps < 0 && next > selected)
      selected = next
      try? controller.playHaptic(wrapped ? HapticPattern.doubleClick : .click, on: item.deviceID)
      log("\(tag) mode: \(modes[selected])\(wrapped ? " (wrap)" : "")")

    case .pressBegan(let mods, let followsTap):
      log(
        "\(tag) press [\(mods)]\(followsTap ? " after tap" : "") → 録音開始 (\(mode(for: mods, selected: selected)))"
      )
    case .holdBegan:
      try? controller.playHaptic(.click, on: item.deviceID)
      log("\(tag) hold — 録音中…")
    case .pressRotated(_, let totalDegrees):
      log(String(format: "\(tag)   rotated while pressed: total %+.1f°", totalDegrees))
    case .intentChanged(let intent):
      log("\(tag)   intent → \(intent)")

    case .pressEnded(let r):
      let target = mode(for: r.modifiers, selected: selected)
      switch (r.kind, r.intent) {
      case (.interrupted, _):
        log("\(tag) 切断 → キャンセル")
      case (.tap, _):
        handsFree.toggle()
        try? controller.playHaptic(
          handsFree ? HapticPattern.click : .doubleClick, on: item.deviceID)
        log("\(tag) tap (\(ms(r.duration))) → ハンズフリー録音 \(handsFree ? "ON" : "OFF")")
      case (.hold, .commit):
        lastSent = target
        try? controller.playHaptic(HapticPattern.click, on: item.deviceID)
        log("\(tag) release (\(ms(r.duration))) → 送信: \(target)")
      case (.hold, .alternate):
        lastSent = target
        log("\(tag) release (\(ms(r.duration))) → AI に送信: \(target)")
      case (.hold, .cancel):
        log("\(tag) release (\(ms(r.duration))) → キャンセル")
      }

    case .doubleTap(let mods):
      try? controller.playHaptic(HapticPattern.tripleClick, on: item.deviceID)
      log("\(tag) double tap [\(mods)] → メニュー / 再送: \(lastSent ?? "(なし)")")
    }
  }
}

signal(SIGINT) { _ in
  print("")
  exit(0)
}
dispatchMain()
