import Foundation

// Report layouts derived from the Surface Dial HID report descriptor (surface-dial.txt).
// All multi-byte fields are little-endian. Payloads below exclude the leading report ID byte.

/// Report IDs used by the Microsoft Surface Dial (and compatible layouts).
public enum SurfaceDialReportID {
  /// Input: button/dial/position. Output: manual haptic trigger. Feature: dial + haptic config.
  public static let main: UInt8 = 0x01
  /// Feature: haptic waveform / duration lists (read-only information).
  public static let hapticInfo: UInt8 = 0x02
}

// MARK: - Surface Dial Input Report 1

/// Decoded Surface Dial Input Report 1 (reference / raw report helper).
///
/// ```
/// byte 0 : bit0 = Button 1, bit1 = Digitizer Touch, bits2-7 = padding
/// byte 1-2 : Dial (int16, relative)
/// byte 3-4 : X (int16, always 0 on the Surface Dial)
/// byte 5-6 : Y (int16, always 0 on the Surface Dial)
/// byte 7 : constant (width, 58)
/// ```
public struct SurfaceDialInputReport: Equatable, Sendable {
  /// Full payload length, including the trailing constant byte.
  public static let payloadLength = 8

  public var isButtonPressed: Bool
  public var isTouching: Bool
  /// Relative rotation since the previous report. Positive = clockwise.
  public var dialDelta: Int16
  public var x: Int16
  public var y: Int16

  public init(isButtonPressed: Bool, isTouching: Bool, dialDelta: Int16, x: Int16 = 0, y: Int16 = 0)
  {
    self.isButtonPressed = isButtonPressed
    self.isTouching = isTouching
    self.dialDelta = dialDelta
    self.x = x
    self.y = y
  }

  /// Parses a report.
  ///
  /// - Parameter hasReportID: whether `bytes` starts with the report ID. With `nil`, the ID is
  ///   assumed only when `bytes` is longer than ``payloadLength``; pass a value for truncated reports.
  public init?(bytes: some Collection<UInt8>, hasReportID: Bool? = nil) {
    guard
      let b = reportPayload(
        bytes,
        id: SurfaceDialReportID.main,
        length: Self.payloadLength,
        hasReportID: hasReportID
      )
    else { return nil }
    // The trailing constant byte is optional; the first 3 bytes are what matters.
    guard b.count >= 3 else { return nil }
    isButtonPressed = b[0] & 0x01 != 0
    isTouching = b[0] & 0x02 != 0
    dialDelta = Int16(littleEndianBytes: b[1], b[2])
    x = b.count >= 5 ? Int16(littleEndianBytes: b[3], b[4]) : 0
    y = b.count >= 7 ? Int16(littleEndianBytes: b[5], b[6]) : 0
  }
}

// MARK: - Haptics

/// Haptic waveforms as selectable by the Manual / Auto Trigger fields (logical range 1...7).
///
/// Ordinals 1 and 2 are reserved by the HID Haptics spec as NONE and STOP; ordinals 3-5 map to the
/// device's Waveform List (Feature report 2), which the Surface Dial reports as
/// 3 → 0x1003 (CLICK), 4 → 0x1004 (BUZZ CONTINUOUS), 5 → 0x1004.
///
/// Felt on real hardware: 3 is a crisp click; 4 is a long buzz that hides the moment of change;
/// repeats closer than ~120 ms blur into one vibration. Prefer ``HapticPattern``.
public enum HapticWaveform: UInt8, Sendable, CaseIterable {
  case none = 1
  case stop = 2
  case click = 3
  case buzz = 4
  case buzzAlt = 5
}

/// Ready-made haptic patterns, tuned on real hardware so each click is distinguishable.
public enum HapticPattern: Sendable, CaseIterable {
  /// One crisp click.
  case click
  /// Two clicks, 150 ms apart.
  case doubleClick
  /// Three clicks, 120 ms apart.
  case tripleClick
  /// Long continuous buzz. Hard to tell apart from other feedback; use sparingly.
  case buzz

  public var report: HapticOutputReport {
    switch self {
    case .click: HapticOutputReport(waveform: .click)
    case .doubleClick: HapticOutputReport(waveform: .click, repeatCount: 1, retriggerPeriod: 150)
    case .tripleClick: HapticOutputReport(waveform: .click, repeatCount: 2, retriggerPeriod: 120)
    case .buzz: HapticOutputReport(waveform: .buzz)
    }
  }
}

/// Output Report 1: manual haptic trigger.
///
/// ```
/// byte 0 : Repeat Count (0-255)
/// byte 1 : Manual Trigger (waveform ordinal, 1-7)
/// byte 2-3 : Retrigger Period (uint16, ms, 0-2000)
/// ```
public struct HapticOutputReport: Equatable, Sendable {
  public var waveform: HapticWaveform
  /// Number of additional repetitions after the first play.
  public var repeatCount: UInt8
  /// Interval between repetitions in milliseconds (0...2000).
  public var retriggerPeriod: UInt16 { didSet { retriggerPeriod = min(retriggerPeriod, 2000) } }

  public init(waveform: HapticWaveform, repeatCount: UInt8 = 0, retriggerPeriod: UInt16 = 0) {
    self.waveform = waveform
    self.repeatCount = repeatCount
    self.retriggerPeriod = min(retriggerPeriod, 2000)
  }

  /// Report bytes including the leading report ID.
  public var bytes: [UInt8] {
    [SurfaceDialReportID.main, repeatCount, waveform.rawValue] + retriggerPeriod.littleEndianBytes
  }
}

// MARK: - Feature report 1

/// Feature Report 1: dial resolution + automatic haptic settings.
///
/// ```
/// byte 0-1 : Dial Resolution (uint16, 0-3600)
/// byte 2 : Repeat Count (0-255)
/// byte 3 : Auto Trigger (waveform ordinal, 1-7) — played by the device on each detent
/// byte 4 : Waveform Cutoff Time (0-10)
/// byte 5-6 : Retrigger Period (uint16, ms, 0-2000)
/// ```
public struct RadialControllerConfiguration: Equatable, Sendable {
  public static let payloadLength = 7

  /// Number of logical steps per full revolution (0...3600). The Surface Dial defaults to 36
  /// (10° per step); auto-trigger haptics fire once per step.
  public var resolution: UInt16 { didSet { resolution = min(resolution, 3600) } }
  public var repeatCount: UInt8
  /// Waveform the device plays automatically on each detent while rotating.
  public var autoTrigger: UInt8
  public var waveformCutoffTime: UInt8 {
    didSet { waveformCutoffTime = min(waveformCutoffTime, 10) }
  }
  public var retriggerPeriod: UInt16 { didSet { retriggerPeriod = min(retriggerPeriod, 2000) } }

  public init(
    resolution: UInt16,
    repeatCount: UInt8 = 0,
    autoTrigger: HapticWaveform = .click,
    waveformCutoffTime: UInt8 = 0,
    retriggerPeriod: UInt16 = 0
  ) {
    self.resolution = min(resolution, 3600)
    self.repeatCount = repeatCount
    self.autoTrigger = autoTrigger.rawValue
    self.waveformCutoffTime = min(waveformCutoffTime, 10)
    self.retriggerPeriod = min(retriggerPeriod, 2000)
  }

  public var autoTriggerWaveform: HapticWaveform? { HapticWaveform(rawValue: autoTrigger) }

  /// Parses a report. See ``SurfaceDialInputReport/init(bytes:hasReportID:)`` for `hasReportID`.
  public init?(bytes: some Collection<UInt8>, hasReportID: Bool? = nil) {
    guard
      let b = reportPayload(
        bytes,
        id: SurfaceDialReportID.main,
        length: Self.payloadLength,
        hasReportID: hasReportID
      ), b.count >= Self.payloadLength
    else { return nil }
    resolution = UInt16(littleEndianBytes: b[0], b[1])
    repeatCount = b[2]
    autoTrigger = b[3]
    waveformCutoffTime = b[4]
    retriggerPeriod = UInt16(littleEndianBytes: b[5], b[6])
  }

  /// Report bytes including the leading report ID.
  public var bytes: [UInt8] {
    [SurfaceDialReportID.main] + resolution.littleEndianBytes + [
      repeatCount, autoTrigger, waveformCutoffTime,
    ] + retriggerPeriod.littleEndianBytes
  }
}

// MARK: - Feature report 2

/// Feature Report 2: haptic capability information.
///
/// ```
/// byte 0-3 : Auto Trigger Associated Control (uint32, 0x00010037 = Generic Desktop / Dial)
/// byte 4-6 : Duration List (ordinals 3, 4, 5; ms)
/// byte 7-9 : Waveform List (ordinals 3, 4, 5) — constant in the descriptor
/// ```
///
/// Observed on real Surface Dial hardware: `02 37 00 01 00 0F 00 03 04 05 00`, i.e. the firmware
/// does not follow the descriptor exactly past the first field. Treat everything but
/// `autoTriggerAssociatedControl` as informational.
public struct HapticInfoReport: Equatable, Sendable {
  public static let payloadLength = 10

  public var autoTriggerAssociatedControl: UInt32
  public var durations: [UInt8]
  public var waveformBytes: [UInt8]

  /// Parses a report. See ``SurfaceDialInputReport/init(bytes:hasReportID:)`` for `hasReportID`.
  public init?(bytes: some Collection<UInt8>, hasReportID: Bool? = nil) {
    guard
      let b = reportPayload(
        bytes,
        id: SurfaceDialReportID.hapticInfo,
        length: Self.payloadLength,
        hasReportID: hasReportID
      ), b.count >= 7
    else { return nil }
    autoTriggerAssociatedControl =
      UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
    durations = Array(b[4..<7])
    waveformBytes = b.count >= 10 ? Array(b[7..<10]) : []
  }
}

// MARK: - Helpers

/// Strips the leading report ID. Returns nil if an ID is required but does not match.
private func reportPayload(
  _ bytes: some Collection<UInt8>,
  id: UInt8,
  length: Int,
  hasReportID: Bool?
) -> [UInt8]? {
  let matches = bytes.first == id
  if hasReportID == true, !matches { return nil }
  let strip = hasReportID ?? (matches && bytes.count > length)
  return Array(bytes.dropFirst(strip ? 1 : 0))
}

extension Int16 {
  init(littleEndianBytes lo: UInt8, _ hi: UInt8) {
    self = Int16(bitPattern: UInt16(lo) | UInt16(hi) << 8)
  }
}

extension UInt16 {
  init(littleEndianBytes lo: UInt8, _ hi: UInt8) { self = UInt16(lo) | UInt16(hi) << 8 }

  var littleEndianBytes: [UInt8] { [UInt8(self & 0xFF), UInt8(self >> 8)] }
}
