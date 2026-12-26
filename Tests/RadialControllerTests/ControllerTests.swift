import Foundation
import Testing
import os

@testable import RadialController

@Suite struct ControllerTests {
  // Match no real hardware while exercising IOKit scheduling and cancellation.
  private func makeController() -> RadialController {
    RadialController(options: .init(vendorID: -1, productID: -1))
  }

  @Test func restartAndDoubleStart() throws {
    let controller = makeController()
    for _ in 0..<10 {
      try controller.start()
      #expect(throws: RadialControllerError.alreadyStarted) { try controller.start() }
      controller.stop()
      controller.stop()
    }
  }

  @Test func releaseWhileRunningFinishesStreams() async throws {
    var controller: RadialController? = makeController()
    let reference = { [weak controller] in controller }
    var events = controller!.deviceEvents().makeAsyncIterator()
    var gestures = controller!.deviceGestures().makeAsyncIterator()
    try controller!.start()
    controller = nil
    #expect(reference() == nil)
    #expect(await events.next() == nil)
    #expect(await gestures.next() == nil)
  }

  @Test(.timeLimit(.minutes(1))) func stopKeepsStreamsOpen() async throws {
    var controller: RadialController? = makeController()
    let stream = controller!.deviceEvents()
    let finished = OSAllocatedUnfairLock(initialState: false)
    let task = Task {
      for await _ in stream {}
      finished.withLock { $0 = true }
    }
    try controller!.start()
    controller!.stop()
    try await Task.sleep(for: .milliseconds(100))
    #expect(!finished.withLock { $0 })
    try controller!.start()
    controller = nil
    await task.value
    #expect(finished.withLock { $0 })
  }

  @Test func disconnectedDevice() {
    let controller = makeController()
    let id = RadialControllerDeviceID(rawValue: 42)
    #expect(controller.currentResolution(on: id) == nil)
    #expect(controller.isButtonPressed(on: id) == nil)
    #expect(!controller.isButtonPressed)
    #expect(throws: RadialControllerError.notConnected) { try controller.readConfiguration(on: id) }
  }

  @Test func surfaceReportRequiresBothIdentityAndReportID() {
    let dial = RadialControllerDeviceInfo(vendorID: 0x045E, productID: 0x091B)
    let generic = RadialControllerDeviceInfo(vendorID: 0x1234, productID: 0x091B)
    #expect(dial.usesSurfaceDialReport(1))
    #expect(!dial.usesSurfaceDialReport(5))
    #expect(!dial.usesSurfaceDialReport(nil))
    #expect(!generic.usesSurfaceDialReport(1))
  }

  @Test(
    .timeLimit(.minutes(1)),
    .enabled(if: ProcessInfo.processInfo.environment["TEST_SURFACE_DIAL"] == "1")
  ) func surfaceDialReconnect() async throws {
    let controller = RadialController(options: .init(matching: .surfaceDial))
    defer { controller.stop() }
    var lastID: RadialControllerDeviceID?
    for _ in 0..<3 {
      let events = controller.deviceEvents(bufferingPolicy: .unbounded)
      try controller.start()
      for _ in 0..<100 where !controller.isConnected {
        try await Task.sleep(for: .milliseconds(25))
      }
      let device = try #require(controller.connectedDevice)
      #expect(device.id != lastID)
      if let lastID {
        #expect(controller.currentResolution(on: lastID) == nil)
        #expect(controller.isButtonPressed(on: lastID) == nil)
      }
      let replay = controller.deviceEvents(bufferingPolicy: .unbounded)
      #expect(device.capabilities.hapticWaveformOrdinals == [0x1003: 3, 0x1004: 4])
      let config = try controller.readConfiguration(on: device.id)
      if config.resolution > 0 {
        #expect(controller.currentResolution(on: device.id) == config.resolution)
      }
      controller.stop()
      for stream in [events, replay] {
        var connections = 0
        for await item in stream where item.deviceID == device.id {
          if case .connected = item.event { connections += 1 }
          if case .disconnected = item.event { break }
        }
        #expect(connections == 1)
      }
      lastID = device.id
    }
  }
}
