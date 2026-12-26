import Foundation

// Windows Radial Controller HID protocol constants, capability model, and rotation angle scaling.
// Reference: https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/radial-controller-protocol-implementation

// MARK: - HID Usage constants

/// HID Usage Page and Usage IDs defined by the Windows Radial Controller Protocol specification.
public enum RadialControllerHIDUsage {
  // Usage Pages
  public static let pageGenericDesktop: UInt32 = 0x01
  public static let pageButton: UInt32 = 0x09
  public static let pageOrdinal: UInt32 = 0x0A
  public static let pageDigitizer: UInt32 = 0x0D
  public static let pageHaptics: UInt32 = 0x0E

  // Generic Desktop (0x01)
  public static let systemMultiAxisController: UInt32 = 0x0E
  public static let x: UInt32 = 0x30
  public static let y: UInt32 = 0x31
  public static let dial: UInt32 = 0x37
  public static let resolutionMultiplier: UInt32 = 0x48

  // Button (0x09)
  public static let primaryButton: UInt32 = 0x01

  // Digitizer (0x0D)
  public static let puck: UInt32 = 0x21
  public static let touch: UInt32 = 0x33
  public static let width: UInt32 = 0x48
  public static let height: UInt32 = 0x49

  // Haptics (0x0E)
  public static let simpleHapticController: UInt32 = 0x01
  public static let waveformList: UInt32 = 0x10
  public static let durationList: UInt32 = 0x11
  public static let autoTrigger: UInt32 = 0x20
  public static let manualTrigger: UInt32 = 0x21
  public static let autoTriggerAssociatedControl: UInt32 = 0x22
  public static let intensity: UInt32 = 0x23
  public static let repeatCount: UInt32 = 0x24
  public static let retriggerPeriod: UInt32 = 0x25
  public static let waveformCutoffTime: UInt32 = 0x28

  // Standard Haptics Waveform physical usages (Page 0x0E)
  public static let waveformNone: UInt16 = 0x1001
  public static let waveformStop: UInt16 = 0x1002
  public static let waveformClick: UInt16 = 0x1003
  public static let waveformBuzzContinuous: UInt16 = 0x1004
}

// MARK: - Device identification & capabilities

/// Unique identifier for a connected Radial Controller device within a ``RadialController`` session.
public struct RadialControllerDeviceID: Hashable, Sendable, CustomStringConvertible {
  public let rawValue: UInt64

  public init(rawValue: UInt64) {
    self.rawValue = rawValue
  }

  public var description: String { String(format: "#%llu", rawValue) }
}

/// Optional features detected from a Radial Controller's HID report descriptor.
public struct RadialControllerCapabilities: Equatable, Sendable {
  /// Supports host-triggered haptics (Output report with Haptics Manual Trigger `0x0E/0x21`).
  public var supportsHaptics: Bool
  /// Supports configuring automatic detent haptics (Feature report with Auto Trigger `0x0E/0x20`).
  public var supportsAutoTriggerHaptics: Bool
  /// Supports reading/writing dial resolution (Feature report with Resolution Multiplier `0x01/0x48`).
  public var supportsResolutionConfiguration: Bool
  /// Reports touch contact state (Digitizer Touch `0x0D/0x33`).
  public var supportsTouch: Bool
  /// Reports on-screen contact position (Generic Desktop X `0x01/0x30` / Y `0x01/0x31`).
  public var supportsPosition: Bool
  /// Haptic waveform physical usage (e.g. `0x1003` CLICK) to ordinal value reported by the device.
  public var hapticWaveformOrdinals: [UInt16: UInt8]

  public init(
    supportsHaptics: Bool = false,
    supportsAutoTriggerHaptics: Bool = false,
    supportsResolutionConfiguration: Bool = false,
    supportsTouch: Bool = false,
    supportsPosition: Bool = false,
    hapticWaveformOrdinals: [UInt16: UInt8] = [:]
  ) {
    self.supportsHaptics = supportsHaptics
    self.supportsAutoTriggerHaptics = supportsAutoTriggerHaptics
    self.supportsResolutionConfiguration = supportsResolutionConfiguration
    self.supportsTouch = supportsTouch
    self.supportsPosition = supportsPosition
    self.hapticWaveformOrdinals = hapticWaveformOrdinals
  }

  /// Resolves a ``HapticWaveform`` to the device's ordinal, falling back to the raw value.
  public func ordinal(for waveform: HapticWaveform) -> UInt8 {
    switch waveform {
    case .none:
      return 1
    case .stop:
      return 2
    case .click:
      return hapticWaveformOrdinals[RadialControllerHIDUsage.waveformClick] ?? waveform.rawValue
    case .buzz:
      return hapticWaveformOrdinals[RadialControllerHIDUsage.waveformBuzzContinuous]
        ?? waveform.rawValue
    case .buzzAlt:
      return waveform.rawValue
    }
  }
}

// MARK: - Rotation angle scaling

/// Converts a raw HID `Dial` (`0x01/0x37`) relative delta into degrees.
///
/// Supports both styles defined by the Windows Radial Controller Protocol:
/// 1. Physical angular units in the HID descriptor (`Unit = 0x14` degrees or `0x12` radians,
///    with `Unit Exponent` and physical/logical bounds) — used by the Microsoft sample descriptor
///    and custom QMK/ZMK keyboards.
/// 2. Resolution Multiplier (`0x01/0x48`) defining logical units per full 360° revolution —
///    used by the Microsoft Surface Dial.
public struct DialRotationScale: Equatable, Sendable {
  /// HID Unit field from the Dial element (0 if unspecified).
  public var unit: UInt32
  /// Raw HID Unit Exponent field from the Dial element.
  public var unitExponent: UInt32
  public var logicalMin: Int
  public var logicalMax: Int
  public var physicalMin: Int
  public var physicalMax: Int

  public init(
    unit: UInt32 = 0,
    unitExponent: UInt32 = 0,
    logicalMin: Int = 0,
    logicalMax: Int = 0,
    physicalMin: Int = 0,
    physicalMax: Int = 0
  ) {
    self.unit = unit
    self.unitExponent = unitExponent
    self.logicalMin = logicalMin
    self.logicalMax = logicalMax
    self.physicalMin = physicalMin
    self.physicalMax = physicalMax
  }

  /// Decodes a HID Unit Exponent into a signed base-10 exponent (`-8...7`).
  ///
  /// Handles both raw 4-bit HID nibbles (e.g. `0x0F` → `-1`) and sign-extended 32-bit integers
  /// (e.g. `0xFFFFFFFF` → `-1`) returned by IOKit.
  public static func decodeUnitExponent(_ raw: UInt32) -> Int {
    let signed = Int32(bitPattern: raw)
    if signed >= -8 && signed <= 7 { return Int(signed) }
    let nibble = Int(raw & 0x0F)
    return nibble >= 8 ? nibble - 16 : nibble
  }

  /// Degrees represented by one logical delta unit when the descriptor declares angular units,
  /// or `nil` when the device relies on Resolution Multiplier instead.
  public var fixedDegreesPerUnit: Double? {
    let system = unit & 0x0F
    let lengthExponent = (unit >> 4) & 0x0F
    guard lengthExponent == 1, system == 0x04 || system == 0x02 else { return nil }

    let logicalSpan = Double(logicalMax - logicalMin)
    let physicalSpan = Double(physicalMax - physicalMin)
    let physicalPerLogical =
      (logicalSpan > 0 && physicalSpan > 0) ? (physicalSpan / logicalSpan) : 1.0
    let scale = pow(10.0, Double(Self.decodeUnitExponent(unitExponent)))
    let toDegrees = (system == 0x02) ? (180.0 / .pi) : 1.0  // 0x02 = radians, 0x04 = degrees
    return physicalPerLogical * scale * toDegrees
  }

  /// Converts a raw relative `delta` into degrees, using `resolution` (units per 360°) when
  /// the descriptor does not declare angular physical units.
  public func degrees(for delta: Int, resolution: UInt16) -> Double {
    if let perUnit = fixedDegreesPerUnit {
      return Double(delta) * perUnit
    }
    return Double(delta) * 360.0 / Double(max(resolution, 1))
  }
}
