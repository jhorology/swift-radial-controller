import Testing

@testable import RadialController

@Suite struct GestureRecognizerTests {
  let t0 = ContinuousClock.now
  func at(_ ms: Int) -> ContinuousClock.Instant { t0 + .milliseconds(ms) }

  func results(_ gestures: [RadialControllerGesture]) -> [PressResult] {
    gestures.compactMap { if case .pressEnded(let r) = $0 { r } else { nil } }
  }

  /// Simulates Surface Dial at default resolution (36 steps/rev = 10°/unit).
  func rot(_ units: Int) -> RadialControllerEvent {
    .rotated(delta: units, degrees: Double(units) * 10)
  }

  /// Simulates a QMK/ZMK 24-click encoder (150 raw units = 15° per click).
  func qmkClick(_ clicks: Int) -> RadialControllerEvent {
    .rotated(delta: clicks * 150, degrees: Double(clicks) * 15.0)
  }

  @Test func selectNeedsTwentyDegreesByDefault() {
    var r = RadialControllerGestureRecognizer()
    #expect(r.handle(rot(1), at: at(0)) == [])
    #expect(r.handle(rot(1), at: at(30)) == [.select(steps: 1)])
    #expect(r.handle(rot(-1), at: at(60)) == [])
    #expect(r.handle(rot(-1), at: at(90)) == [.select(steps: -1)])
  }

  @Test func selectWithTenDegrees() {
    var r = RadialControllerGestureRecognizer(configuration: .init(selectDegrees: 10))
    #expect(r.handle(rot(1), at: at(0)) == [.select(steps: 1)])
    #expect(r.handle(rot(-1), at: at(10)) == [.select(steps: -1)])
  }

  @Test func selectBigDeltaKeepsRemainder() {
    var r = RadialControllerGestureRecognizer()
    #expect(r.handle(rot(5), at: at(0)) == [.select(steps: 2)])  // 50° -> 2 steps, 10° remainder
    #expect(r.handle(rot(1), at: at(30)) == [.select(steps: 1)])  // +10° -> 1 step
  }

  @Test func selectWorksWithQMK15DegreeEncoder() {
    var r = RadialControllerGestureRecognizer(configuration: .init(selectDegrees: 20))
    #expect(r.handle(qmkClick(1), at: at(0)) == [])  // 15°
    #expect(r.handle(qmkClick(1), at: at(30)) == [.select(steps: 1)])  // 30° -> 1 step, 10° rem
    #expect(r.handle(qmkClick(1), at: at(60)) == [.select(steps: 1)])  // 25° -> 1 step, 5° rem
  }

  @Test func selectHandlesFloatingPointAccumulationWithoutDrift() {
    var r = RadialControllerGestureRecognizer(configuration: .init(selectDegrees: 20))
    let third = 10.0 / 3.0
    for i in 0..<5 { #expect(r.handle(.rotated(delta: 1, degrees: third), at: at(i * 10)) == []) }
    // 6 * (10 / 3) = 20.0°
    #expect(r.handle(.rotated(delta: 1, degrees: third), at: at(50)) == [.select(steps: 1)])
  }

  @Test func selectBumpIsForgottenAfterIdle() {
    var r = RadialControllerGestureRecognizer()
    #expect(r.handle(rot(1), at: at(0)) == [])
    #expect(r.handle(rot(1), at: at(600)) == [])  // previous bump expired
    #expect(r.handle(rot(1), at: at(650)) == [.select(steps: 1)])
  }

  @Test func selectReversalResets() {
    var r = RadialControllerGestureRecognizer()
    #expect(r.handle(rot(1), at: at(0)) == [])
    #expect(r.handle(rot(-1), at: at(30)) == [])
    #expect(r.handle(rot(-1), at: at(60)) == [.select(steps: -1)])
  }

  @Test func pressClearsPartialSelect() {
    var r = RadialControllerGestureRecognizer()
    _ = r.handle(rot(1), at: at(0))
    _ = r.handle(.buttonDown, at: at(50))
    _ = r.handle(.buttonUp, at: at(100))
    #expect(r.handle(rot(1), at: at(150)) == [])
  }

  @Test func shortPressIsTap() {
    var r = RadialControllerGestureRecognizer()
    #expect(
      r.handle(.buttonDown, at: at(0), modifiers: .command) == [
        .pressBegan(modifiers: .command, followsTap: false)
      ]
    )
    #expect(r.nextDeadline == at(300))
    let end = results(r.handle(.buttonUp, at: at(200)))
    #expect(end.count == 1)
    #expect(end[0].kind == .tap)
    #expect(end[0].intent == .commit)
    #expect(end[0].modifiers == .command)
    #expect(r.nextDeadline == nil)
  }

  @Test func longPressIsHold() {
    var r = RadialControllerGestureRecognizer()
    _ = r.handle(.buttonDown, at: at(0))
    #expect(r.advance(to: at(299)) == [])
    #expect(r.advance(to: at(300)) == [.holdBegan])
    #expect(r.nextDeadline == nil)
    let end = results(r.handle(.buttonUp, at: at(1500)))
    #expect(end.first?.kind == .hold)
    #expect(end.first?.duration == .milliseconds(1500))
  }

  @Test func lateTimerIsFlushedBeforeRelease() {
    var r = RadialControllerGestureRecognizer()
    _ = r.handle(.buttonDown, at: at(0))
    let g = r.handle(.buttonUp, at: at(800))  // advance(to:) never called
    #expect(g.first == .holdBegan)
    #expect(results(g).first?.kind == .hold)
  }

  @Test func rotateCounterClockwiseWhilePressedCancels() {
    var r = RadialControllerGestureRecognizer()
    _ = r.handle(.buttonDown, at: at(0))
    #expect(
      r.handle(.rotated(delta: -1, degrees: -10), at: at(50)) == [
        .holdBegan, .pressRotated(degrees: -10, totalDegrees: -10),
      ]
    )
    #expect(r.handle(rot(-1), at: at(80)) == [.pressRotated(degrees: -10, totalDegrees: -20)])
    #expect(
      r.handle(rot(-1), at: at(110)) == [
        .pressRotated(degrees: -10, totalDegrees: -30), .intentChanged(.cancel),
      ]
    )
    let end = results(r.handle(.buttonUp, at: at(150)))
    #expect(end.first?.kind == .hold)
    #expect(end.first?.intent == .cancel)
    #expect(end.first?.rotationDegrees == -30)
  }

  @Test func qmkTwoClicksLeftWhilePressedCancels() {
    var r = RadialControllerGestureRecognizer()
    _ = r.handle(.buttonDown, at: at(0))
    _ = r.handle(qmkClick(-1), at: at(40))  // -15°
    let g = r.handle(qmkClick(-1), at: at(80))  // -30°
    #expect(g.contains(.intentChanged(.cancel)))
    #expect(results(r.handle(.buttonUp, at: at(120))).first?.intent == .cancel)
  }

  @Test func rotatingBackRestoresCommit() {
    var r = RadialControllerGestureRecognizer()
    _ = r.handle(.buttonDown, at: at(0))
    _ = r.handle(rot(3), at: at(50))
    #expect(
      r.handle(rot(-3), at: at(100)) == [
        .pressRotated(degrees: -30, totalDegrees: 0), .intentChanged(.commit),
      ]
    )
    #expect(results(r.handle(.buttonUp, at: at(400))).first?.intent == .commit)
  }

  @Test func clockwiseWhilePressedIsAlternate() {
    var r = RadialControllerGestureRecognizer()
    _ = r.handle(.buttonDown, at: at(0))
    let g = r.handle(.rotated(delta: 3, degrees: 30), at: at(50))
    #expect(g.contains(.intentChanged(.alternate)))
    #expect(results(r.handle(.buttonUp, at: at(100))).first?.intent == .alternate)
  }

  @Test func disabledAlternateStaysCommit() {
    var r = RadialControllerGestureRecognizer(configuration: .init(alternateDegrees: nil))
    _ = r.handle(.buttonDown, at: at(0))
    let g = r.handle(.rotated(delta: 9, degrees: 90), at: at(50))
    #expect(!g.contains(.intentChanged(.alternate)))
    #expect(results(r.handle(.buttonUp, at: at(100))).first?.intent == .commit)
  }

  @Test func disabledCancelStaysCommit() {
    var r = RadialControllerGestureRecognizer(configuration: .init(cancelDegrees: nil))
    _ = r.handle(.buttonDown, at: at(0))
    let g = r.handle(.rotated(delta: -9, degrees: -90), at: at(50))
    #expect(!g.contains(.intentChanged(.cancel)))
    #expect(results(r.handle(.buttonUp, at: at(100))).first?.intent == .commit)
  }

  @Test func doubleTap() {
    var r = RadialControllerGestureRecognizer(
      configuration: .init(doubleTapInterval: .milliseconds(300))
    )
    _ = r.handle(.buttonDown, at: at(0))
    #expect(r.handle(.buttonUp, at: at(150)) == [])  // tap is held back
    #expect(r.nextDeadline == at(450))
    #expect(r.handle(.buttonDown, at: at(250)) == [.pressBegan(modifiers: [], followsTap: true)])
    #expect(r.handle(.buttonUp, at: at(400)) == [.doubleTap(modifiers: [])])
    #expect(r.nextDeadline == nil)
  }

  @Test func singleTapIsDelayedWithDoubleTapEnabled() {
    var r = RadialControllerGestureRecognizer(
      configuration: .init(doubleTapInterval: .milliseconds(300))
    )
    _ = r.handle(.buttonDown, at: at(0))
    _ = r.handle(.buttonUp, at: at(150))
    #expect(r.advance(to: at(449)) == [])
    #expect(results(r.advance(to: at(450))).first?.kind == .tap)
  }

  @Test func tapThenHold() {
    var r = RadialControllerGestureRecognizer(
      configuration: .init(doubleTapInterval: .milliseconds(300))
    )
    _ = r.handle(.buttonDown, at: at(0))
    _ = r.handle(.buttonUp, at: at(150))
    _ = r.handle(.buttonDown, at: at(250))
    #expect(r.advance(to: at(550)) == [.holdBegan])
    let end = results(r.handle(.buttonUp, at: at(2000)))
    #expect(end.first?.kind == .hold)
    #expect(end.first?.followsTap == true)
  }

  @Test func disconnectWhilePressedCancels() {
    var r = RadialControllerGestureRecognizer()
    _ = r.handle(.buttonDown, at: at(0))
    let g = r.handle(.disconnected, at: at(1000))
    let end = results(g)
    #expect(end.first?.intent == .cancel)
    #expect(end.first?.interrupted == true)
    #expect(g.last == .disconnected)
    #expect(!r.isPressed)
  }

  @Test func shortDisconnectNeverTaps() {
    var r = RadialControllerGestureRecognizer(
      configuration: .init(doubleTapInterval: .milliseconds(300))
    )
    _ = r.handle(.buttonDown, at: at(0))
    let gestures = r.handle(.disconnected, at: at(100))
    let end = results(gestures)
    #expect(end.first?.kind == .interrupted)
    #expect(end.first?.intent == .cancel)
    #expect(end.first?.interrupted == true)
    #expect(r.nextDeadline == nil)
    #expect(r.advance(to: at(500)).isEmpty)
  }

  @Test func invalidThresholdsAndExtremeRotation() {
    var r = RadialControllerGestureRecognizer()
    r.configuration.selectDegrees = 0
    #expect(r.configuration.selectDegrees > 0)
    r.configuration.selectDegrees = .nan
    #expect(r.configuration.selectDegrees == 20)
    for value in [Double.infinity, .nan, .greatestFiniteMagnitude] {
      #expect(r.handle(.rotated(delta: 1, degrees: value), at: at(0)).isEmpty)
    }
    #expect(r.handle(rot(2), at: at(1)) == [.select(steps: 1)])
  }
}
