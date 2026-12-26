import CoreGraphics
import Foundation

// MARK: - Public types

/// Keyboard modifier keys held when the dial was pressed.
public struct ModifierFlags: OptionSet, Hashable, Sendable, CustomStringConvertible {
  public let rawValue: UInt8
  public init(rawValue: UInt8) { self.rawValue = rawValue }

  public static let shift = ModifierFlags(rawValue: 1 << 0)
  public static let control = ModifierFlags(rawValue: 1 << 1)
  public static let option = ModifierFlags(rawValue: 1 << 2)
  public static let command = ModifierFlags(rawValue: 1 << 3)
  public static let function = ModifierFlags(rawValue: 1 << 4)

  public init(_ flags: CGEventFlags) {
    var m: ModifierFlags = []
    if flags.contains(.maskShift) { m.insert(.shift) }
    if flags.contains(.maskControl) { m.insert(.control) }
    if flags.contains(.maskAlternate) { m.insert(.option) }
    if flags.contains(.maskCommand) { m.insert(.command) }
    if flags.contains(.maskSecondaryFn) { m.insert(.function) }
    self = m
  }

  /// Modifier keys currently held, system-wide. Needs no special permission.
  public static var current: ModifierFlags {
    ModifierFlags(CGEventSource.flagsState(.combinedSessionState))
  }

  public var description: String {
    let names: [(ModifierFlags, String)] = [
      (.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘"), (.function, "fn"),
    ]
    let s = names.filter { contains($0.0) }.map(\.1).joined()
    return s.isEmpty ? "-" : s
  }
}

/// What releasing the dial will do, decided by how far it was turned while pressed.
public enum ReleaseIntent: Equatable, Sendable {
  /// Released without (net) rotation past a threshold: confirm / send.
  case commit
  /// Turned counter-clockwise by at least `cancelDegrees`: discard.
  case cancel
  /// Turned clockwise by at least `alternateDegrees`: alternate action (e.g. other destination).
  case alternate
}

/// Summary of one press, delivered on release.
public struct PressResult: Equatable, Sendable {
  public enum Kind: Equatable, Sendable {
    /// Short press without rotation.
    case tap
    /// Held past the hold threshold, or rotated while pressed.
    case hold
    /// The device disconnected before release.
    case interrupted
  }

  public var kind: Kind
  public var intent: ReleaseIntent
  public var duration: Duration
  /// Modifier keys held when the press began.
  public var modifiers: ModifierFlags
  /// Net rotation while pressed, in degrees (positive = clockwise).
  public var rotationDegrees: Double
  /// True when this press started within the double-tap interval after a tap
  /// (only with ``RadialControllerGestureRecognizer/Configuration/doubleTapInterval`` set).
  public var followsTap: Bool
  /// True when the press ended because the device disconnected.
  public var interrupted: Bool

  public init(
    kind: Kind,
    intent: ReleaseIntent,
    duration: Duration,
    modifiers: ModifierFlags,
    rotationDegrees: Double,
    followsTap: Bool,
    interrupted: Bool
  ) {
    self.kind = kind
    self.intent = intent
    self.duration = duration
    self.modifiers = modifiers
    self.rotationDegrees = rotationDegrees
    self.followsTap = followsTap
    self.interrupted = interrupted
  }
}

/// High-level gestures produced by ``RadialControllerGestureRecognizer``.
public enum RadialControllerGesture: Equatable, Sendable {
  case connected(RadialControllerDeviceInfo)
  case disconnected
  /// Finger on / off the dial. Useful to warm up the microphone before a press.
  case touchChanged(Bool)
  /// Rotation while not pressed (e.g. choose a mode), in selection steps: one step per
  /// ``RadialControllerGestureRecognizer/Configuration/selectDegrees`` degrees. Positive = clockwise.
  case select(steps: Int)
  /// Button went down. Delivered immediately so recording can start without delay.
  case pressBegan(modifiers: ModifierFlags, followsTap: Bool)
  /// The press became a hold (held past the threshold, or rotated while pressed).
  case holdBegan
  /// Rotation while pressed, in degrees. `totalDegrees` is the net rotation since the press began.
  case pressRotated(degrees: Double, totalDegrees: Double)
  /// The release intent changed because of rotation while pressed.
  case intentChanged(ReleaseIntent)
  /// Button released (or the press was interrupted by a disconnect).
  case pressEnded(PressResult)
  /// Two taps in a row (only with a double-tap interval configured).
  case doubleTap(modifiers: ModifierFlags)
}

/// A gesture tagged with the ``RadialControllerDeviceID`` that produced it.
public struct RadialControllerDeviceGesture: Equatable, Sendable {
  public var deviceID: RadialControllerDeviceID
  public var gesture: RadialControllerGesture

  public init(deviceID: RadialControllerDeviceID, gesture: RadialControllerGesture) {
    self.deviceID = deviceID
    self.gesture = gesture
  }
}

// MARK: - Recognizer (pure state machine)

/// Turns raw ``RadialControllerEvent``s into ``RadialControllerGesture``s.
///
/// Rotation thresholds are expressed in physical degrees so all Windows Radial Controller devices
/// (Surface Dial at any resolution, QMK/ZMK encoders, fine-tune mode, etc.) share the same feel.
///
/// This is a pure state machine: feed it events with timestamps via ``handle(_:at:modifiers:)``,
/// and call ``advance(to:)`` when ``nextDeadline`` passes. ``RadialController/gestures(configuration:haptics:modifiers:)``
/// does both for you.
public struct RadialControllerGestureRecognizer: Sendable {
  public typealias Instant = ContinuousClock.Instant

  public struct Configuration: Equatable, Sendable {
    /// A press longer than this is a hold. Real taps measure about 240–300 ms.
    public var holdThreshold: Duration
    /// Enables double-tap detection. A single tap is then reported only after this interval
    /// passes without a second press. `nil` (default) reports taps immediately.
    public var doubleTapInterval: Duration?
    /// Counter-clockwise rotation while pressed (in degrees) that turns the release into cancel.
    /// Set to `nil` to disable cancel-by-rotation.
    public var cancelDegrees: Double? {
      didSet { cancelDegrees = cancelDegrees.map(Self.threshold) }
    }
    /// Clockwise rotation while pressed (in degrees) that turns the release into alternate.
    /// Set to `nil` to disable alternate-by-rotation.
    public var alternateDegrees: Double? {
      didSet { alternateDegrees = alternateDegrees.map(Self.threshold) }
    }
    /// Degrees of rotation while released that make one ``RadialControllerGesture/select(steps:)`` step.
    /// Default is 20° (2 detents on a Surface Dial at its default 36 steps/rev).
    public var selectDegrees: Double { didSet { selectDegrees = Self.threshold(selectDegrees) } }

    private static func threshold(_ value: Double) -> Double {
      value.isFinite ? max(value, 1e-6) : 20
    }
    /// Partial selection rotation is discarded after this much idle time, so a slight bump
    /// does not add up with a later turn.
    public var selectResetInterval: Duration

    public init(
      holdThreshold: Duration = .milliseconds(300),
      doubleTapInterval: Duration? = nil,
      cancelDegrees: Double? = 30,
      alternateDegrees: Double? = 30,
      selectDegrees: Double = 20,
      selectResetInterval: Duration = .milliseconds(500)
    ) {
      self.holdThreshold = holdThreshold
      self.doubleTapInterval = doubleTapInterval
      self.cancelDegrees = cancelDegrees.map(Self.threshold)
      self.alternateDegrees = alternateDegrees.map(Self.threshold)
      self.selectDegrees = Self.threshold(selectDegrees)
      self.selectResetInterval = selectResetInterval
    }
  }

  private struct Press {
    var start: Instant
    var modifiers: ModifierFlags
    var followsTap: Bool
    var rotationDegrees = 0.0
    var rotated = false
    var isHold = false
    var intent = ReleaseIntent.commit
  }

  private struct PendingTap {
    var result: PressResult
    var deadline: Instant
  }

  private static let epsilon = 1e-9

  public var configuration: Configuration
  private var press: Press?
  private var pendingTap: PendingTap?
  private var selectAccumulator = 0.0
  private var lastSelectRotation: Instant?

  public init(configuration: Configuration = Configuration()) { self.configuration = configuration }

  public var isPressed: Bool { press != nil }

  /// When ``advance(to:)`` must next be called, if ever.
  public var nextDeadline: Instant? {
    if let press, !press.isHold { return press.start + configuration.holdThreshold }
    return pendingTap?.deadline
  }

  /// Processes timers that expired at or before `now`.
  public mutating func advance(to now: Instant) -> [RadialControllerGesture] {
    var out: [RadialControllerGesture] = []
    if var p = press, !p.isHold, now >= p.start + configuration.holdThreshold {
      p.isHold = true
      press = p
      out.append(.holdBegan)
    }
    if let pending = pendingTap, now >= pending.deadline {
      pendingTap = nil
      out.append(.pressEnded(pending.result))
    }
    return out
  }

  /// Processes one dial event. `modifiers` should be sampled when the event arrived.
  public mutating func handle(
    _ event: RadialControllerEvent,
    at now: Instant,
    modifiers: ModifierFlags = []
  ) -> [RadialControllerGesture] {
    var out = advance(to: now)
    switch event {
    case .connected(let info): out.append(.connected(info))

    case .disconnected:
      if let p = press {
        press = nil
        var result = makeResult(p, at: now)
        result.intent = .cancel
        result.kind = .interrupted
        result.interrupted = true
        out.append(.pressEnded(result))
      }
      if let pending = pendingTap {
        pendingTap = nil
        out.append(.pressEnded(pending.result))
      }
      out.append(.disconnected)

    case .touchChanged(let touching): out.append(.touchChanged(touching))

    case .buttonDown:
      guard press == nil else { break }
      selectAccumulator = 0
      let followsTap = pendingTap != nil
      pendingTap = nil
      press = Press(start: now, modifiers: modifiers, followsTap: followsTap)
      out.append(.pressBegan(modifiers: modifiers, followsTap: followsTap))

    case .buttonUp:
      guard let p = press else { break }
      press = nil
      let result = makeResult(p, at: now)
      if result.kind == .tap, p.followsTap {
        out.append(.doubleTap(modifiers: p.modifiers))
      } else if result.kind == .tap, let interval = configuration.doubleTapInterval {
        pendingTap = PendingTap(result: result, deadline: now + interval)
      } else {
        out.append(.pressEnded(result))
      }

    case .rotated(_, let degrees):
      guard degrees.isFinite, degrees != 0 else { break }
      guard var p = press else {
        if let steps = accumulateSelect(degrees, at: now) { out.append(.select(steps: steps)) }
        break
      }
      p.rotationDegrees += degrees
      if abs(p.rotationDegrees) < Self.epsilon { p.rotationDegrees = 0 }
      p.rotated = true
      if !p.isHold {
        p.isHold = true
        out.append(.holdBegan)
      }
      out.append(.pressRotated(degrees: degrees, totalDegrees: p.rotationDegrees))
      let intent = intent(for: p.rotationDegrees)
      if intent != p.intent {
        p.intent = intent
        out.append(.intentChanged(intent))
      }
      press = p

    case .positionChanged, .rawInput: break
    }
    return out
  }

  private mutating func accumulateSelect(_ degrees: Double, at now: Instant) -> Int? {
    let idle = lastSelectRotation.map { now - $0 > configuration.selectResetInterval } ?? true
    let reversed = selectAccumulator != 0 && (selectAccumulator > 0) != (degrees > 0)
    if idle || reversed { selectAccumulator = 0 }
    lastSelectRotation = now
    selectAccumulator += degrees
    let count = (abs(selectAccumulator) + Self.epsilon) / configuration.selectDegrees
    guard let magnitude = Int(exactly: count.rounded(.down)) else {
      selectAccumulator = 0
      return nil
    }
    guard magnitude > 0 else { return nil }
    let steps = selectAccumulator > 0 ? magnitude : -magnitude
    selectAccumulator -= Double(steps) * configuration.selectDegrees
    if abs(selectAccumulator) < Self.epsilon { selectAccumulator = 0 }
    return steps
  }

  private func intent(for degrees: Double) -> ReleaseIntent {
    if let cancel = configuration.cancelDegrees, degrees <= -(cancel - Self.epsilon) {
      return .cancel
    }
    if let alternate = configuration.alternateDegrees, degrees >= (alternate - Self.epsilon) {
      return .alternate
    }
    return .commit
  }

  private func makeResult(_ p: Press, at now: Instant) -> PressResult {
    let duration = now - p.start
    let isTap = !p.rotated && duration < configuration.holdThreshold
    return PressResult(
      kind: isTap ? .tap : .hold,
      intent: p.intent,
      duration: duration,
      modifiers: p.modifiers,
      rotationDegrees: p.rotationDegrees,
      followsTap: p.followsTap,
      interrupted: false
    )
  }
}

// MARK: - Async driver

extension RadialController {
  /// A stream of device-tagged high-level gestures, with independent state machines and timers
  /// per connected Radial Controller.
  ///
  /// - Parameters:
  ///   - haptics: plays feedback on the triggering device (if haptic-capable) when the release
  ///     intent changes while pressed (cancel → triple click, alternate → double click,
  ///     back to commit → click).
  ///   - modifiers: samples keyboard modifiers on button down on the HID queue.
  public func deviceGestures(
    configuration: RadialControllerGestureRecognizer.Configuration = .init(),
    haptics: Bool = true,
    modifiers: @escaping @Sendable () -> ModifierFlags = { ModifierFlags.current }
  ) -> AsyncStream<RadialControllerDeviceGesture> {
    enum Input: Sendable {
      case event(RadialControllerDeviceEvent, ModifierFlags, ContinuousClock.Instant)
      case tick(RadialControllerDeviceID, ContinuousClock.Instant)
    }

    struct PerDevice {
      var recognizer: RadialControllerGestureRecognizer
      var timer: Task<Void, Never>?
      var scheduled: ContinuousClock.Instant?
    }

    let (output, outputContinuation) = AsyncStream<RadialControllerDeviceGesture>.makeStream(
      bufferingPolicy: .bufferingNewest(256)
    )
    let (inputs, inputContinuation) = AsyncStream<Input>.makeStream()
    subscribe(inputContinuation) { item, time in
      .event(item, item.event == .buttonDown ? modifiers() : [], time)
    }

    let processor = Task { [weak self] in
      var states: [RadialControllerDeviceID: PerDevice] = [:]

      for await input in inputs {
        let deviceID: RadialControllerDeviceID
        let gestures: [RadialControllerGesture]
        let isDisconnect: Bool

        switch input {
        case .event(let item, let mods, let now):
          deviceID = item.deviceID
          isDisconnect = (item.event == .disconnected)
          var state =
            states[deviceID]
            ?? PerDevice(
              recognizer: RadialControllerGestureRecognizer(configuration: configuration)
            )
          gestures = state.recognizer.handle(item.event, at: now, modifiers: mods)
          states[deviceID] = state

        case .tick(let id, let now):
          deviceID = id
          isDisconnect = false
          guard var state = states[id] else { continue }
          gestures = state.recognizer.advance(to: now)
          states[id] = state
        }

        for gesture in gestures {
          if haptics, case .intentChanged(let intent) = gesture {
            switch intent {
            case .cancel: try? self?.playHaptic(HapticPattern.tripleClick, on: deviceID)
            case .alternate: try? self?.playHaptic(HapticPattern.doubleClick, on: deviceID)
            case .commit: try? self?.playHaptic(HapticPattern.click, on: deviceID)
            }
          }
          outputContinuation.yield(
            RadialControllerDeviceGesture(deviceID: deviceID, gesture: gesture)
          )
        }

        if isDisconnect {
          states[deviceID]?.timer?.cancel()
          states.removeValue(forKey: deviceID)
        } else if var state = states[deviceID] {
          let deadline = state.recognizer.nextDeadline
          if deadline != state.scheduled {
            state.timer?.cancel()
            state.scheduled = deadline
            state.timer = deadline.map { d in
              Task { [weak self] in
                try? await Task.sleep(until: d, clock: .continuous)
                if !Task.isCancelled {
                  self?.enqueueTick { inputContinuation.yield(.tick(deviceID, .now)) }
                }
              }
            }
            states[deviceID] = state
          }
        }
      }

      for state in states.values { state.timer?.cancel() }
      outputContinuation.finish()
    }

    outputContinuation.onTermination = { _ in
      inputContinuation.finish()
      processor.cancel()
    }
    return output
  }

  /// A merged stream of high-level gestures across all connected Radial Controllers.
  public func gestures(
    configuration: RadialControllerGestureRecognizer.Configuration = .init(),
    haptics: Bool = true,
    modifiers: @escaping @Sendable () -> ModifierFlags = { ModifierFlags.current }
  ) -> AsyncStream<RadialControllerGesture> {
    let source = deviceGestures(
      configuration: configuration,
      haptics: haptics,
      modifiers: modifiers
    )
    let (output, continuation) = AsyncStream<RadialControllerGesture>.makeStream(
      bufferingPolicy: .bufferingNewest(256)
    )
    let task = Task {
      for await item in source { continuation.yield(item.gesture) }
      continuation.finish()
    }
    continuation.onTermination = { _ in task.cancel() }
    return output
  }
}
