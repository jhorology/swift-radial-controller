import Foundation
import Testing

@testable import RadialController

@Suite struct InputReportTests {
  @Test func parsesWithReportID() {
    let r = SurfaceDialInputReport(bytes: [0x01, 0x01, 0x0A, 0x00, 0, 0, 0, 0, 0x3A])
    #expect(r == SurfaceDialInputReport(isButtonPressed: true, isTouching: false, dialDelta: 10))
  }

  @Test func parsesWithoutReportID() {
    let r = SurfaceDialInputReport(bytes: [0x00, 0xF6, 0xFF, 0, 0, 0, 0])
    #expect(r?.dialDelta == -10)
    #expect(r?.isButtonPressed == false)
  }

  @Test func parsesTouchBit() {
    let r = SurfaceDialInputReport(bytes: [0x03, 0x00, 0x00])
    #expect(r?.isTouching == true)
    #expect(r?.isButtonPressed == true)
  }

  @Test func parsesFullPayloadWithoutReportID() {
    // Button only: the first payload byte equals the report ID.
    let r = SurfaceDialInputReport(bytes: [0x01, 0x0A, 0x00, 0, 0, 0, 0, 0x3A])
    #expect(r == SurfaceDialInputReport(isButtonPressed: true, isTouching: false, dialDelta: 10))
  }

  @Test func explicitReportIDResolvesTruncatedReports() {
    let bytes: [UInt8] = [0x01, 0x01, 0x0A, 0x00]
    #expect(SurfaceDialInputReport(bytes: bytes, hasReportID: true)?.dialDelta == 10)
    #expect(SurfaceDialInputReport(bytes: bytes, hasReportID: false)?.dialDelta == 0x0A01)
    #expect(SurfaceDialInputReport(bytes: [0x02, 0x01, 0x0A, 0x00], hasReportID: true) == nil)
    // Seven bytes including the ID: one byte short of a configuration.
    let short: [UInt8] = [0x01, 0x24, 0, 0, 3, 0, 0]
    #expect(RadialControllerConfiguration(bytes: short, hasReportID: true) == nil)
  }

  @Test func rejectsShortReport() { #expect(SurfaceDialInputReport(bytes: [0x01, 0x00]) == nil) }
}

@Suite struct OutputReportTests {
  @Test func hapticBytes() {
    let r = HapticOutputReport(waveform: .buzz, repeatCount: 2, retriggerPeriod: 300)
    #expect(r.bytes == [0x01, 0x02, 0x04, 0x2C, 0x01])
  }

  @Test func clampsRetriggerPeriod() {
    #expect(HapticOutputReport(waveform: .click, retriggerPeriod: 5000).retriggerPeriod == 2000)
  }
}

@Suite struct FeatureReportTests {
  @Test func clampsMutations() {
    var config = RadialControllerConfiguration(resolution: 72)
    config.resolution = .max
    config.retriggerPeriod = .max
    config.waveformCutoffTime = .max
    #expect(config.resolution == 3600)
    #expect(config.retriggerPeriod == 2000)
    #expect(config.waveformCutoffTime == 10)
    var output = HapticOutputReport(waveform: .click)
    output.retriggerPeriod = .max
    #expect(output.retriggerPeriod == 2000)
  }

  @Test func configurationRoundTrip() {
    let c = RadialControllerConfiguration(
      resolution: 3600,
      repeatCount: 0,
      autoTrigger: .click,
      waveformCutoffTime: 5,
      retriggerPeriod: 0
    )
    #expect(c.bytes == [0x01, 0x10, 0x0E, 0x00, 0x03, 0x05, 0x00, 0x00])
    #expect(RadialControllerConfiguration(bytes: c.bytes) == c)
  }

  @Test func hapticInfo() {
    let info = HapticInfoReport(bytes: [0x02, 0x37, 0x00, 0x01, 0x00, 10, 20, 30, 3, 4, 5])
    #expect(info?.autoTriggerAssociatedControl == 0x0001_0037)
    #expect(info?.durations == [10, 20, 30])
    #expect(info?.waveformBytes == [3, 4, 5])
  }
}

@Suite struct RadialControllerHIDTests {
  @Test func decodesUnitExponentNibblesAndSignExtendedValues() {
    #expect(DialRotationScale.decodeUnitExponent(0x00) == 0)
    #expect(DialRotationScale.decodeUnitExponent(0x07) == 7)
    #expect(DialRotationScale.decodeUnitExponent(0x08) == -8)
    #expect(DialRotationScale.decodeUnitExponent(0x0E) == -2)
    #expect(DialRotationScale.decodeUnitExponent(0x0F) == -1)
    #expect(DialRotationScale.decodeUnitExponent(UInt32(bitPattern: -1)) == -1)
    #expect(DialRotationScale.decodeUnitExponent(UInt32(bitPattern: -2)) == -2)
  }

  @Test func scalesQMKAndZMKEnglishRotationDegrees() {
    // Matches QMK/ZMK radial_controller descriptors: Unit=0x14 (degrees), UnitExponent=0x0F (-1),
    // Physical & Logical -3600..3600 (0.1° per logical unit).
    let scale = DialRotationScale(
      unit: 0x14,
      unitExponent: 0x0F,
      logicalMin: -3600,
      logicalMax: 3600,
      physicalMin: -3600,
      physicalMax: 3600
    )
    #expect(abs((scale.fixedDegreesPerUnit ?? 0) - 0.1) < 1e-9)
    // 24-click encoder: 3600 / 24 = 150 units -> 15.0°
    #expect(abs(scale.degrees(for: 150, resolution: 36) - 15.0) < 1e-9)
    #expect(abs(scale.degrees(for: -360, resolution: 36) - (-36.0)) < 1e-9)
    // Fine-tune 1/4 click: 37 units -> 3.7°
    #expect(abs(scale.degrees(for: 37, resolution: 36) - 3.7) < 1e-9)
  }

  @Test func scalesSIRotationRadians() {
    // Unit=0x12 (SI Rotation = radians), UnitExponent=-3 (milliradians), 1:1 logical/physical
    let scale = DialRotationScale(
      unit: 0x12,
      unitExponent: 0x0D,  // -3
      logicalMin: -3142,
      logicalMax: 3142,
      physicalMin: -3142,
      physicalMax: 3142
    )
    let deg = scale.degrees(for: 1000, resolution: 36)  // 1 rad
    #expect(abs(deg - (180.0 / .pi)) < 1e-6)
  }

  @Test func scalesSurfaceDialResolutionMultiplier() {
    // Surface Dial declares no Unit on Dial (0x01/0x37); uses Feature Resolution Multiplier.
    let scale = DialRotationScale(
      unit: 0,
      unitExponent: 0,
      logicalMin: -32767,
      logicalMax: 32767,
      physicalMin: 0,
      physicalMax: 0
    )
    #expect(scale.fixedDegreesPerUnit == nil)
    #expect(abs(scale.degrees(for: 1, resolution: 36) - 10.0) < 1e-9)
    #expect(abs(scale.degrees(for: 1, resolution: 72) - 5.0) < 1e-9)
    #expect(abs(scale.degrees(for: -10, resolution: 3600) - (-1.0)) < 1e-9)
  }

  @Test func resolvesDynamicHapticWaveformOrdinals() {
    let caps = RadialControllerCapabilities(
      supportsHaptics: true,
      hapticWaveformOrdinals: [
        RadialControllerHIDUsage.waveformClick: 5,
        RadialControllerHIDUsage.waveformBuzzContinuous: 6,
      ]
    )
    #expect(caps.ordinal(for: .none) == 1)
    #expect(caps.ordinal(for: .stop) == 2)
    #expect(caps.ordinal(for: .click) == 5)
    #expect(caps.ordinal(for: .buzz) == 6)

    let defaultCaps = RadialControllerCapabilities(supportsHaptics: true)
    #expect(defaultCaps.ordinal(for: .click) == 3)
    #expect(defaultCaps.ordinal(for: .buzz) == 4)
    #expect(HapticWaveform.allCases.allSatisfy(defaultCaps.supports))
  }

  @Test func waveformMissingFromListIsUnsupported() {
    let buzzOnly = RadialControllerCapabilities(
      supportsHaptics: true,
      hapticWaveformOrdinals: [RadialControllerHIDUsage.waveformBuzzContinuous: 3]
    )
    #expect(!buzzOnly.supports(.click))
    #expect(buzzOnly.supports(.buzz))
    #expect(buzzOnly.supports(.stop))
    #expect(!RadialControllerCapabilities().supports(.click))
  }

  // Waveform List section as declared by the Surface Dial, inside the given application usage.
  private func waveformDescriptor(applicationUsage: UInt8) -> [UInt8] {
    [
      0x05, 0x01, 0x09, applicationUsage, 0xA1, 0x01, 0x05, 0x0E, 0x09, 0x01, 0xA1, 0x02, 0x05,
      0x0E, 0x09, 0x10, 0xA1, 0x02, 0x05, 0x0A, 0x95, 0x01, 0x15, 0x03, 0x25, 0x03, 0x36, 0x03,
      0x10, 0x46, 0x03, 0x10, 0x09, 0x03, 0xB1, 0x02, 0x15, 0x04, 0x25, 0x04, 0x36, 0x04, 0x10,
      0x46, 0x04, 0x10, 0x09, 0x04, 0xB1, 0x02, 0x15, 0x05, 0x25, 0x05, 0x36, 0x04, 0x10, 0x46,
      0x04, 0x10, 0x09, 0x05, 0xB1, 0x02, 0xC0, 0xC0, 0xC0,
    ]
  }

  @Test func readsWaveformListFromDescriptor() {
    func parse(_ bytes: [UInt8]) -> [UInt16: UInt8] {
      hapticWaveformOrdinals(inDescriptor: bytes, applicationPage: 0x01, applicationUsage: 0x0E)
    }
    let dial = waveformDescriptor(applicationUsage: 0x0E)
    let other = waveformDescriptor(applicationUsage: 0x06)
    #expect(parse(dial) == [0x1003: 3, 0x1004: 4])
    #expect(parse(other).isEmpty)
    #expect(parse(other + dial) == [0x1003: 3, 0x1004: 4])
    // Malformed descriptors must not trap.
    for length in 0..<dial.count { _ = parse(Array(dial.prefix(length))) }
    #expect(parse([0xFE]).isEmpty)
    #expect(parse([0xFE, 0xFF, 0x00]).isEmpty)
  }
}
