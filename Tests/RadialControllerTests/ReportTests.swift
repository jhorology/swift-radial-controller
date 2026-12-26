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
  }
}
