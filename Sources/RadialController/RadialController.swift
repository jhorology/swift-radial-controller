import Foundation
import IOKit
import IOKit.hid

// MARK: - Public types

/// Which HID devices ``RadialController`` matches.
public enum RadialControllerMatching: Equatable, Sendable {
  /// Any Windows Radial Controller (`Usage Page 0x01`, `Usage 0x0E`: System Multi-Axis Controller).
  /// Matches the Microsoft Surface Dial as well as custom QMK/ZMK keyboards and other compliant devices.
  case radialController
  /// Microsoft Surface Dial only (VID `0x045E`, PID `0x091B`, System Multi-Axis Controller collection).
  case surfaceDial
  /// A specific USB/Bluetooth device identified by Vendor ID and Product ID.
  case device(vendorID: Int, productID: Int, requireRadialControllerUsage: Bool = true)
}

/// Information about a connected Radial Controller device.
public struct RadialControllerDeviceInfo: Equatable, Sendable {
  public var id: RadialControllerDeviceID
  public var vendorID: Int
  public var productID: Int
  public var product: String?
  public var manufacturer: String?
  public var serialNumber: String?
  public var transport: String?
  public var capabilities: RadialControllerCapabilities

  var isSurfaceDial: Bool {
    vendorID == RadialController.surfaceDialVendorID
      && productID == RadialController.surfaceDialProductID
  }

  func usesSurfaceDialReport(_ reportID: UInt32?) -> Bool {
    isSurfaceDial && reportID == UInt32(SurfaceDialReportID.main)
  }

  public init(
    id: RadialControllerDeviceID = .init(rawValue: 0),
    vendorID: Int,
    productID: Int,
    product: String? = nil,
    manufacturer: String? = nil,
    serialNumber: String? = nil,
    transport: String? = nil,
    capabilities: RadialControllerCapabilities = .init()
  ) {
    self.id = id
    self.vendorID = vendorID
    self.productID = productID
    self.product = product
    self.manufacturer = manufacturer
    self.serialNumber = serialNumber
    self.transport = transport
    self.capabilities = capabilities
  }
}

/// Events emitted by a Radial Controller device.
public enum RadialControllerEvent: Equatable, Sendable {
  case connected(RadialControllerDeviceInfo)
  case disconnected
  case buttonDown
  case buttonUp
  /// Change of the Digitizer "Touch" bit (`0x0D/0x33`). Only emitted by devices that report touch.
  case touchChanged(Bool)
  /// Relative rotation. `delta` is in device units (positive = clockwise); `degrees` is normalized
  /// from the descriptor's angular physical units or the device's Resolution Multiplier.
  case rotated(delta: Int, degrees: Double)
  /// On-screen contact position (`0x01/0x30`, `0x01/0x31`), if reported by the device.
  case positionChanged(x: Int, y: Int)
  /// Every raw input report, unparsed (only when ``RadialController/Options/emitsRawReports`` is true).
  case rawInput(reportID: UInt8, bytes: [UInt8])
}

/// An event tagged with the ``RadialControllerDeviceID`` that produced it.
public struct RadialControllerDeviceEvent: Equatable, Sendable {
  public var deviceID: RadialControllerDeviceID
  public var event: RadialControllerEvent

  public init(deviceID: RadialControllerDeviceID, event: RadialControllerEvent) {
    self.deviceID = deviceID
    self.event = event
  }
}

public enum RadialControllerError: Error, Equatable, CustomStringConvertible {
  case alreadyStarted
  case notConnected
  case unsupported
  case managerOpenFailed(IOReturn)
  case ioError(IOReturn)
  case invalidReport([UInt8])

  public var description: String {
    switch self {
    case .alreadyStarted: return "RadialController is already started"
    case .notConnected: return "Radial Controller is not connected"
    case .unsupported: return "This Radial Controller does not support the requested feature"
    case .managerOpenFailed(let r):
      return "IOHIDManagerOpen failed: \(RadialControllerError.hex(r))"
    case .ioError(let r): return "IOKit error: \(RadialControllerError.hex(r))"
    case .invalidReport(let b): return "invalid report: \(b.map { String(format: "%02X", $0) })"
    }
  }

  static func hex(_ r: IOReturn) -> String { String(format: "0x%08X", UInt32(bitPattern: r)) }
}

// MARK: - RadialController (Windows Radial Controller HID)

/// macOS IOKit HID driver for Windows Radial Controller Protocol devices
/// (HID Usage Page `0x01`, Usage `0x0E`: System Multi-Axis Controller), including the
/// Microsoft Surface Dial and custom QMK/ZMK keyboards.
///
/// Supports multiple simultaneously connected Radial Controllers, element-based input decoding
/// across arbitrary report layouts, automatic angle scaling, and capability-based haptics.
///
/// ```swift
/// let controller = RadialController()
/// try controller.start()
/// for await item in controller.deviceEvents() {
///   switch item.event {
///   case .buttonDown: try? controller.playHaptic(.click, on: item.deviceID)
///   case .rotated(_, let degrees): print(degrees)
///   default: break
///   }
/// }
/// ```
///
/// All IOKit callbacks run on an internal serial queue. Public methods are thread-safe.
public final class RadialController: @unchecked Sendable {
  public struct Options: Sendable {
    /// Device matching criteria. Defaults to `.radialController` (any compliant Radial Controller).
    public var matching: RadialControllerMatching
    /// Opens matched devices exclusively so macOS does not receive their events.
    /// Note: on composite devices that share a HID interface with a keyboard (e.g. ZMK over USB),
    /// keep this `false` unless you have verified keyboard input is unaffected.
    public var seize: Bool
    /// Emits ``RadialControllerEvent/rawInput(reportID:bytes:)`` for every input report.
    public var emitsRawReports: Bool

    public init(
      matching: RadialControllerMatching = .radialController,
      seize: Bool = false,
      emitsRawReports: Bool = false
    ) {
      self.matching = matching
      self.seize = seize
      self.emitsRawReports = emitsRawReports
    }

    /// Convenience initializer matching a specific Vendor ID and Product ID.
    public init(vendorID: Int, productID: Int, seize: Bool = false, emitsRawReports: Bool = false) {
      self.matching = .device(vendorID: vendorID, productID: productID)
      self.seize = seize
      self.emitsRawReports = emitsRawReports
    }
  }

  public static let surfaceDialVendorID = 0x045E  // Microsoft
  public static let surfaceDialProductID = 0x091B  // Surface Dial

  public let options: Options

  private struct DeviceElements {
    func accepts(_ element: IOHIDElement) -> Bool {
      [button, dial, touch, x, y].contains { candidate in
        guard let candidate else { return false }
        return IOHIDElementGetCookie(candidate) == IOHIDElementGetCookie(element)
      }
    }

    var button: IOHIDElement?
    var dial: IOHIDElement?
    var touch: IOHIDElement?
    var x: IOHIDElement?
    var y: IOHIDElement?
    var resolution: IOHIDElement?
    var manualTrigger: IOHIDElement?
    var outputRepeatCount: IOHIDElement?
    var outputRetriggerPeriod: IOHIDElement?
    var outputIntensity: IOHIDElement?
    var autoTrigger: IOHIDElement?
    var featureRepeatCount: IOHIDElement?
    var featureRetriggerPeriod: IOHIDElement?
    var featureCutoffTime: IOHIDElement?
  }

  private struct DeviceState {
    var id: RadialControllerDeviceID
    var device: IOHIDDevice
    var info: RadialControllerDeviceInfo
    var elements: DeviceElements
    var dialScale: DialRotationScale
    var resolution: UInt16
    var isButtonPressed = false
    var isTouching = false
    var lastX: Int?
    var lastY: Int?
  }

  // The manager retains this context via its cancellation handler until callbacks drain.
  private final class CallbackContext: @unchecked Sendable {
    weak var owner: RadialController?
    init(_ owner: RadialController) { self.owner = owner }

    static func active(_ pointer: UnsafeMutableRawPointer) -> RadialController? {
      let context = Unmanaged<CallbackContext>.fromOpaque(pointer).takeUnretainedValue()
      guard let owner = context.owner, owner.context === context else { return nil }
      return owner
    }
  }

  // Lifecycle and callbacks share one serial queue, including the last release in a callback.
  private let queueKey = DispatchSpecificKey<Void>()
  private var context: CallbackContext?
  private var manager: IOHIDManager?
  private let queue = DispatchQueue(label: "RadialController.hid")
  private let lock = NSLock()

  // Guarded by `lock`.
  private var nextDeviceRawID: UInt64 = 1
  private var deviceOrder: [RadialControllerDeviceID] = []
  private var devices: [RadialControllerDeviceID: DeviceState] = [:]
  private struct Subscriber {
    let receive: @Sendable (RadialControllerDeviceEvent, ContinuousClock.Instant) -> Void
    let finish: @Sendable () -> Void
  }
  private var continuations: [UUID: Subscriber] = [:]

  public init(options: Options = Options()) {
    self.options = options
    queue.setSpecific(key: queueKey, value: ())
  }

  deinit {
    stop()
    continuations.values.forEach { $0.finish() }
  }

  // MARK: Permissions

  /// Whether this process may receive HID input (System Settings › Privacy & Security › Input Monitoring).
  public static var hasInputMonitoringAccess: Bool {
    IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
  }

  /// Prompts for Input Monitoring access if it has not been decided yet.
  @discardableResult public static func requestInputMonitoringAccess() -> Bool {
    IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
  }

  // MARK: Lifecycle

  /// Starts watching for matching Radial Controllers. Connection/disconnection is reported via
  /// ``events(bufferingPolicy:)`` and ``deviceEvents(bufferingPolicy:)``.
  public func start() throws {
    try onQueue {
      guard manager == nil else { throw RadialControllerError.alreadyStarted }
      let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
      let session = CallbackContext(self)
      let matching = matchingDictionary(for: options.matching)
      IOHIDManagerSetDeviceMatching(mgr, matching as CFDictionary)

      let ctx = Unmanaged.passUnretained(session).toOpaque()
      IOHIDManagerRegisterDeviceMatchingCallback(
        mgr,
        { ctx, _, _, device in
          guard let ctx else { return }
          CallbackContext.active(ctx)?.deviceAttached(device)
        },
        ctx
      )
      IOHIDManagerRegisterDeviceRemovalCallback(
        mgr,
        { ctx, _, _, device in
          guard let ctx else { return }
          CallbackContext.active(ctx)?.deviceRemoved(device)
        },
        ctx
      )
      IOHIDManagerRegisterInputValueCallback(
        mgr,
        { ctx, _, _, value in
          guard let ctx else { return }
          CallbackContext.active(ctx)?.inputValue(value)
        },
        ctx
      )
      if options.emitsRawReports {
        IOHIDManagerRegisterInputReportCallback(
          mgr,
          { ctx, _, sender, type, reportID, report, length in
            guard let ctx, type == kIOHIDReportTypeInput else { return }
            let bytes = Array(UnsafeBufferPointer(start: report, count: length))
            let dev = sender.map { Unmanaged<IOHIDDevice>.fromOpaque($0).takeUnretainedValue() }
            CallbackContext.active(ctx)?.rawInputReport(
              device: dev,
              id: UInt8(truncatingIfNeeded: reportID),
              bytes: bytes
            )
          },
          ctx
        )
      }

      IOHIDManagerSetDispatchQueue(mgr, queue)
      IOHIDManagerSetCancelHandler(mgr) { withExtendedLifetime((mgr, session)) {} }
      let openOptions = options.seize ? kIOHIDOptionsTypeSeizeDevice : kIOHIDOptionsTypeNone
      let result = IOHIDManagerOpen(mgr, IOOptionBits(openOptions))
      guard result == kIOReturnSuccess else {
        IOHIDManagerActivate(mgr)
        IOHIDManagerCancel(mgr)
        IOHIDManagerClose(mgr, 0)
        throw RadialControllerError.managerOpenFailed(result)
      }
      manager = mgr
      context = session
      IOHIDManagerActivate(mgr)
    }
  }

  func enqueueTick(_ tick: @escaping @Sendable () -> Void) { queue.async(execute: tick) }

  private func onQueue<T>(_ work: () throws -> T) rethrows -> T {
    if DispatchQueue.getSpecific(key: queueKey) != nil { return try work() }
    return try queue.sync(execute: work)
  }

  /// Stops watching and releases all devices, emitting `.disconnected` for each.
  ///
  /// Event and gesture streams stay open and resume after another ``start()``. They finish when
  /// this controller is deallocated; to end one earlier, cancel the task that iterates it.
  public func stop() {
    onQueue {
      guard let mgr = manager else { return }
      context = nil
      manager = nil
      IOHIDManagerCancel(mgr)
      IOHIDManagerClose(mgr, 0)
      let disconnectedIDs = lock.withLock {
        defer {
          deviceOrder.removeAll()
          devices.removeAll()
        }
        return deviceOrder
      }
      for id in disconnectedIDs {
        emit(RadialControllerDeviceEvent(deviceID: id, event: .disconnected))
      }
    }
  }

  // MARK: Events

  /// A stream of device-tagged events from all connected Radial Controllers.
  /// Any already-connected devices are announced immediately with `.connected`.
  public func deviceEvents(
    bufferingPolicy: AsyncStream<RadialControllerDeviceEvent>.Continuation.BufferingPolicy =
      .bufferingNewest(256)
  ) -> AsyncStream<RadialControllerDeviceEvent> {
    eventStream(bufferingPolicy: bufferingPolicy) { item, _ in item }
  }

  // Timestamp and enqueue directly at the source, before any task scheduling delay.
  private func eventStream<T: Sendable>(
    bufferingPolicy: AsyncStream<T>.Continuation.BufferingPolicy,
    transform: @escaping @Sendable (RadialControllerDeviceEvent, ContinuousClock.Instant) -> T
  ) -> AsyncStream<T> {
    let (stream, continuation) = AsyncStream<T>.makeStream(bufferingPolicy: bufferingPolicy)
    subscribe(continuation, transform: transform)
    return stream
  }

  func subscribe<T: Sendable>(
    _ continuation: AsyncStream<T>.Continuation,
    transform: @escaping @Sendable (RadialControllerDeviceEvent, ContinuousClock.Instant) -> T
  ) {
    let subscriber = Subscriber(
      receive: { item, instant in continuation.yield(transform(item, instant)) },
      finish: { continuation.finish() }
    )
    let token = UUID()
    continuation.onTermination = { [weak self] _ in
      guard let self else { return }
      self.lock.withLock { _ = self.continuations.removeValue(forKey: token) }
    }
    lock.withLock {
      continuations[token] = subscriber
      for id in deviceOrder {
        if let info = devices[id]?.info {
          subscriber.receive(
            RadialControllerDeviceEvent(deviceID: id, event: .connected(info)),
            .now
          )
        }
      }
    }
  }

  /// A merged stream of events from all connected Radial Controllers.
  /// If devices are already connected, the stream starts with `.connected` for each.
  public func events(
    bufferingPolicy: AsyncStream<RadialControllerEvent>.Continuation.BufferingPolicy =
      .bufferingNewest(256)
  ) -> AsyncStream<RadialControllerEvent> {
    eventStream(bufferingPolicy: bufferingPolicy) { item, _ in item.event }
  }

  // MARK: Status

  public var isConnected: Bool { lock.withLock { !devices.isEmpty } }

  /// All currently connected Radial Controllers, in connection order.
  public var connectedDevices: [RadialControllerDeviceInfo] {
    lock.withLock { deviceOrder.compactMap { devices[$0]?.info } }
  }

  /// First connected Radial Controller (convenience for single-device usage).
  public var connectedDevice: RadialControllerDeviceInfo? {
    lock.withLock { deviceOrder.first.flatMap { devices[$0]?.info } }
  }

  /// Whether any button is pressed. Returns nil for an explicitly requested disconnected device.
  public func isButtonPressed(on deviceID: RadialControllerDeviceID? = nil) -> Bool? {
    lock.withLock {
      if let deviceID { return devices[deviceID]?.isButtonPressed }
      return devices.values.contains { $0.isButtonPressed }
    }
  }

  public var isButtonPressed: Bool { isButtonPressed(on: nil) ?? false }

  /// Effective units per revolution, or nil if the requested device is disconnected.
  public func currentResolution(on deviceID: RadialControllerDeviceID? = nil) -> UInt16? {
    lock.withLock {
      guard let id = deviceID ?? deviceOrder.first, let state = devices[id] else { return nil }
      if let degPerUnit = state.dialScale.fixedDegreesPerUnit, degPerUnit > 0 {
        return UInt16(min(Double(UInt16.max), (360.0 / degPerUnit).rounded()))
      }
      return state.resolution
    }
  }

  public var currentResolution: UInt16 { currentResolution(on: nil) ?? 3600 }

  // MARK: Output & Configuration

  /// Plays a haptic waveform immediately on a haptic-capable device.
  ///
  /// - Parameters:
  ///   - waveform: Haptic waveform to play. Resolved against the device's Waveform List.
  ///   - repeatCount: Additional repetitions after the first play.
  ///   - retriggerPeriod: Interval between repetitions in ms (`0...2000`).
  ///   - intensity: Optional intensity percentage (`0...100`) for devices with an Intensity element.
  ///   - deviceID: Target device, or `nil` to select the first haptic-capable connected device.
  /// - Throws: ``RadialControllerError/unsupported`` if the Waveform List lacks `waveform`.
  public func playHaptic(
    _ waveform: HapticWaveform,
    repeatCount: UInt8 = 0,
    retriggerPeriod: UInt16 = 0,
    intensity: UInt8? = nil,
    on deviceID: RadialControllerDeviceID? = nil
  ) throws {
    let state = try resolveDevice(deviceID, requiring: \.capabilities.supportsHaptics)
    guard state.info.capabilities.supports(waveform) else {
      throw RadialControllerError.unsupported
    }
    let ordinal = state.info.capabilities.ordinal(for: waveform)
    let clampedPeriod = min(retriggerPeriod, 2000)

    // Fast path for the Surface Dial / standard Report ID 1 layout (tested on real hardware).
    if state.info.usesSurfaceDialReport(state.elements.manualTrigger.map(IOHIDElementGetReportID)),
      state.elements.outputIntensity == nil
    {
      let bytes =
        [SurfaceDialReportID.main, repeatCount, ordinal] + clampedPeriod.littleEndianBytes
      try setReport(type: kIOHIDReportTypeOutput, bytes: bytes, on: state.device)
      return
    }

    // Generic HID Haptics Output transaction for other compliant Radial Controllers.
    guard let manual = state.elements.manualTrigger else { throw RadialControllerError.unsupported }
    guard let tx = IOHIDTransactionCreate(kCFAllocatorDefault, state.device, .output, 0) else {
      throw RadialControllerError.ioError(kIOReturnNoMemory)
    }
    func add(_ element: IOHIDElement?, value: Int) {
      guard let element else { return }
      IOHIDTransactionAddElement(tx, element)
      let hidVal = IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, element, 0, value)
      IOHIDTransactionSetValue(tx, element, hidVal, 0)
    }
    add(manual, value: Int(ordinal))
    add(state.elements.outputRepeatCount, value: Int(repeatCount))
    add(state.elements.outputRetriggerPeriod, value: Int(clampedPeriod))
    if let intensity { add(state.elements.outputIntensity, value: Int(min(intensity, 100))) }
    let result = IOHIDTransactionCommit(tx)
    guard result == kIOReturnSuccess else { throw RadialControllerError.ioError(result) }
  }

  /// Plays a ready-made pattern (``HapticPattern``) on a haptic-capable device.
  public func playHaptic(
    _ pattern: HapticPattern,
    on deviceID: RadialControllerDeviceID? = nil
  ) throws {
    let r = pattern.report
    try playHaptic(
      r.waveform,
      repeatCount: r.repeatCount,
      retriggerPeriod: r.retriggerPeriod,
      on: deviceID
    )
  }

  /// Sends a raw Surface Dial haptic output report.
  public func sendHaptic(
    _ report: HapticOutputReport,
    on deviceID: RadialControllerDeviceID? = nil
  ) throws {
    let state = try resolveDevice(
      deviceID,
      requiring: { $0.capabilities.supportsHaptics && $0.isSurfaceDial }
    )
    guard
      state.info.usesSurfaceDialReport(state.elements.manualTrigger.map(IOHIDElementGetReportID))
    else { throw RadialControllerError.unsupported }
    try setReport(type: kIOHIDReportTypeOutput, bytes: report.bytes, on: state.device)
  }

  /// Reads Feature Report 1 (resolution and automatic haptic settings) on a device that supports it.
  public func readConfiguration(
    on deviceID: RadialControllerDeviceID? = nil
  ) throws -> RadialControllerConfiguration {
    let state = try resolveDevice(
      deviceID,
      requiring: \.capabilities.supportsResolutionConfiguration
    )
    let reportID = SurfaceDialReportID.main
    let bytes = try getReport(
      type: kIOHIDReportTypeFeature,
      id: reportID,
      length: RadialControllerConfiguration.payloadLength + 1,
      on: state.device
    )
    guard let config = RadialControllerConfiguration(bytes: bytes, hasReportID: true) else {
      throw RadialControllerError.invalidReport(bytes)
    }
    if config.resolution > 0 { lock.withLock { devices[state.id]?.resolution = config.resolution } }
    return config
  }

  /// Writes Feature Report 1 (resolution and automatic haptic settings).
  public func writeConfiguration(
    _ config: RadialControllerConfiguration,
    on deviceID: RadialControllerDeviceID? = nil
  ) throws {
    let state = try resolveDevice(
      deviceID,
      requiring: \.capabilities.supportsResolutionConfiguration
    )
    try setReport(type: kIOHIDReportTypeFeature, bytes: config.bytes, on: state.device)
    if config.resolution > 0 { lock.withLock { devices[state.id]?.resolution = config.resolution } }
  }

  /// Reads Feature Report 2 (Surface Dial haptic capability lists).
  public func readHapticInfo(
    on deviceID: RadialControllerDeviceID? = nil
  ) throws -> HapticInfoReport {
    let state = try resolveDevice(
      deviceID,
      requiring: { $0.capabilities.supportsHaptics && $0.isSurfaceDial }
    )
    guard
      state.info.usesSurfaceDialReport(state.elements.manualTrigger.map(IOHIDElementGetReportID))
    else { throw RadialControllerError.unsupported }
    let bytes = try getReport(
      type: kIOHIDReportTypeFeature,
      id: SurfaceDialReportID.hapticInfo,
      length: HapticInfoReport.payloadLength + 1,
      on: state.device
    )
    guard let info = HapticInfoReport(bytes: bytes, hasReportID: true) else {
      throw RadialControllerError.invalidReport(bytes)
    }
    return info
  }

  /// Low-level: sends a HID report. `bytes[0]` must be the report ID.
  public func setReport(
    type: IOHIDReportType,
    bytes: [UInt8],
    on deviceID: RadialControllerDeviceID? = nil
  ) throws {
    let state = try resolveDevice(deviceID)
    try setReport(type: type, bytes: bytes, on: state.device)
  }

  /// Low-level: reads a HID report.
  public func getReport(
    type: IOHIDReportType,
    id: UInt8,
    length: Int,
    on deviceID: RadialControllerDeviceID? = nil
  ) throws -> [UInt8] {
    let state = try resolveDevice(deviceID)
    return try getReport(type: type, id: id, length: length, on: state.device)
  }

  // MARK: Internal HID I/O

  private func resolveDevice(
    _ deviceID: RadialControllerDeviceID?,
    requiring predicate: ((RadialControllerDeviceInfo) -> Bool)? = nil
  ) throws -> DeviceState {
    try lock.withLock {
      if let deviceID {
        guard let state = devices[deviceID] else { throw RadialControllerError.notConnected }
        if let predicate, !predicate(state.info) { throw RadialControllerError.unsupported }
        return state
      }
      guard !deviceOrder.isEmpty else { throw RadialControllerError.notConnected }
      if let predicate {
        for id in deviceOrder { if let state = devices[id], predicate(state.info) { return state } }
        throw RadialControllerError.unsupported
      }
      guard let firstID = deviceOrder.first, let state = devices[firstID] else {
        throw RadialControllerError.notConnected
      }
      return state
    }
  }

  private func setReport(type: IOHIDReportType, bytes: [UInt8], on device: IOHIDDevice) throws {
    guard let id = bytes.first else { throw RadialControllerError.invalidReport(bytes) }
    let result = bytes.withUnsafeBufferPointer {
      IOHIDDeviceSetReport(device, type, CFIndex(id), $0.baseAddress!, $0.count)
    }
    guard result == kIOReturnSuccess else { throw RadialControllerError.ioError(result) }
  }

  private func getReport(
    type: IOHIDReportType,
    id: UInt8,
    length: Int,
    on device: IOHIDDevice
  ) throws -> [UInt8] {
    var buffer = [UInt8](repeating: 0, count: max(length, 1))
    buffer[0] = id
    var count = CFIndex(buffer.count)
    let result = buffer.withUnsafeMutableBufferPointer {
      IOHIDDeviceGetReport(device, type, CFIndex(id), $0.baseAddress!, &count)
    }
    guard result == kIOReturnSuccess else { throw RadialControllerError.ioError(result) }
    return Array(buffer.prefix(count))
  }

  private func matchingDictionary(for matching: RadialControllerMatching) -> [String: Any] {
    switch matching {
    case .radialController:
      return [
        kIOHIDDeviceUsagePageKey: Int(RadialControllerHIDUsage.pageGenericDesktop),
        kIOHIDDeviceUsageKey: Int(RadialControllerHIDUsage.systemMultiAxisController),
      ]
    case .surfaceDial:
      return [
        kIOHIDVendorIDKey: Self.surfaceDialVendorID, kIOHIDProductIDKey: Self.surfaceDialProductID,
        kIOHIDDeviceUsagePageKey: Int(RadialControllerHIDUsage.pageGenericDesktop),
        kIOHIDDeviceUsageKey: Int(RadialControllerHIDUsage.systemMultiAxisController),
      ]
    case .device(let vendorID, let productID, let requireUsage):
      var dict: [String: Any] = [kIOHIDVendorIDKey: vendorID, kIOHIDProductIDKey: productID]
      if requireUsage {
        dict[kIOHIDDeviceUsagePageKey] = Int(RadialControllerHIDUsage.pageGenericDesktop)
        dict[kIOHIDDeviceUsageKey] = Int(RadialControllerHIDUsage.systemMultiAxisController)
      }
      return dict
    }
  }

  // MARK: IOKit callbacks (on `queue`)

  private func deviceAttached(_ newDevice: IOHIDDevice) {
    guard !lock.withLock({ devices.values.contains { CFEqual($0.device, newDevice) } }) else {
      return
    }
    let id = RadialControllerDeviceID(rawValue: nextDeviceRawID)
    var info = RadialControllerDeviceInfo(
      id: id,
      vendorID: newDevice.intProperty(kIOHIDVendorIDKey) ?? 0,
      productID: newDevice.intProperty(kIOHIDProductIDKey) ?? 0,
      product: newDevice.stringProperty(kIOHIDProductKey),
      manufacturer: newDevice.stringProperty(kIOHIDManufacturerKey),
      serialNumber: newDevice.stringProperty(kIOHIDSerialNumberKey),
      transport: newDevice.stringProperty(kIOHIDTransportKey)
    )
    let (elements, dialScale, capabilities) = inspectElements(of: newDevice, identity: info)
    guard elements.button != nil && elements.dial != nil else { return }
    info.capabilities = capabilities
    nextDeviceRawID += 1
    var resolution: UInt16 = 36
    if capabilities.supportsResolutionConfiguration,
      let bytes = try? getReport(
        type: kIOHIDReportTypeFeature,
        id: SurfaceDialReportID.main,
        length: RadialControllerConfiguration.payloadLength + 1,
        on: newDevice
      ), let config = RadialControllerConfiguration(bytes: bytes, hasReportID: true),
      config.resolution > 0
    {
      resolution = config.resolution
    } else if let element = elements.resolution {
      withUnsafeTemporaryAllocation(of: Unmanaged<IOHIDValue>.self, capacity: 1) { storage in
        guard IOHIDDeviceGetValue(newDevice, element, storage.baseAddress!) == kIOReturnSuccess
        else { return }
        let raw = IOHIDValueGetIntegerValue(storage[0].takeUnretainedValue())
        if let current = UInt16(exactly: raw), current > 0 { resolution = current }
      }
    }
    // Publish the initialized device and snapshot subscribers atomically with initial replay.
    let targets = lock.withLock {
      deviceOrder.append(id)
      devices[id] = DeviceState(
        id: id,
        device: newDevice,
        info: info,
        elements: elements,
        dialScale: dialScale,
        resolution: resolution
      )
      return Array(continuations.values)
    }
    let now = ContinuousClock.now
    for target in targets { target.receive(.init(deviceID: id, event: .connected(info)), now) }
  }

  private func deviceRemoved(_ removed: IOHIDDevice) {
    let removedID: RadialControllerDeviceID? = lock.withLock {
      guard let match = devices.first(where: { CFEqual($0.value.device, removed) }) else {
        return nil
      }
      devices.removeValue(forKey: match.key)
      deviceOrder.removeAll { $0 == match.key }
      return match.key
    }
    if let removedID {
      emit(RadialControllerDeviceEvent(deviceID: removedID, event: .disconnected))
    }
  }

  private func inputValue(_ value: IOHIDValue) {
    let element = IOHIDValueGetElement(value)
    let hidDevice = IOHIDElementGetDevice(element)
    let usagePage = IOHIDElementGetUsagePage(element)
    let usage = IOHIDElementGetUsage(element)
    let intValue = IOHIDValueGetIntegerValue(value)

    let produced: RadialControllerDeviceEvent? = lock.withLock {
      guard let id = devices.first(where: { CFEqual($0.value.device, hidDevice) })?.key,
        var state = devices[id], state.elements.accepts(element)
      else { return nil }

      switch (usagePage, usage) {
      case (RadialControllerHIDUsage.pageButton, RadialControllerHIDUsage.primaryButton):
        let pressed = intValue != 0
        guard pressed != state.isButtonPressed else { return nil }
        state.isButtonPressed = pressed
        devices[id] = state
        return RadialControllerDeviceEvent(deviceID: id, event: pressed ? .buttonDown : .buttonUp)

      case (RadialControllerHIDUsage.pageDigitizer, RadialControllerHIDUsage.touch):
        let touching = intValue != 0
        guard touching != state.isTouching else { return nil }
        state.isTouching = touching
        devices[id] = state
        return RadialControllerDeviceEvent(deviceID: id, event: .touchChanged(touching))

      case (RadialControllerHIDUsage.pageGenericDesktop, RadialControllerHIDUsage.dial):
        let delta = Int(intValue)
        guard delta != 0 else { return nil }
        let degrees = state.dialScale.degrees(for: delta, resolution: state.resolution)
        return RadialControllerDeviceEvent(
          deviceID: id,
          event: .rotated(delta: delta, degrees: degrees)
        )

      case (RadialControllerHIDUsage.pageGenericDesktop, RadialControllerHIDUsage.x):
        let x = Int(intValue)
        guard state.lastX != x else { return nil }
        state.lastX = x
        devices[id] = state
        return RadialControllerDeviceEvent(
          deviceID: id,
          event: .positionChanged(x: x, y: state.lastY ?? 0)
        )

      case (RadialControllerHIDUsage.pageGenericDesktop, RadialControllerHIDUsage.y):
        let y = Int(intValue)
        guard state.lastY != y else { return nil }
        state.lastY = y
        devices[id] = state
        return RadialControllerDeviceEvent(
          deviceID: id,
          event: .positionChanged(x: state.lastX ?? 0, y: y)
        )

      default: return nil
      }
    }

    if let produced { emit(produced) }
  }

  private func rawInputReport(device: IOHIDDevice?, id reportID: UInt8, bytes: [UInt8]) {
    let deviceID: RadialControllerDeviceID? = lock.withLock {
      if let device { return devices.first(where: { CFEqual($0.value.device, device) })?.key }
      // Without a sender the source is only known when a single device is connected.
      return deviceOrder.count == 1 ? deviceOrder.first : nil
    }
    guard let deviceID else { return }
    emit(
      RadialControllerDeviceEvent(
        deviceID: deviceID,
        event: .rawInput(reportID: reportID, bytes: bytes)
      )
    )
  }

  private func inspectElements(
    of device: IOHIDDevice,
    identity: RadialControllerDeviceInfo
  ) -> (DeviceElements, DialRotationScale, RadialControllerCapabilities) {
    var elems = DeviceElements()
    var dialScale = DialRotationScale()

    let rawList = IOHIDDeviceCopyMatchingElements(device, nil, 0) as? [IOHIDElement] ?? []
    func application(of element: IOHIDElement) -> IOHIDElement? {
      var parent = IOHIDElementGetParent(element)
      while let current = parent {
        if IOHIDElementGetCollectionType(current) == kIOHIDElementCollectionTypeApplication {
          return current
        }
        parent = IOHIDElementGetParent(current)
      }
      return nil
    }
    let applications = rawList.filter {
      IOHIDElementGetType($0) == kIOHIDElementTypeCollection
        && IOHIDElementGetCollectionType($0) == kIOHIDElementCollectionTypeApplication
    }
    var target = applications.first {
      IOHIDElementGetUsagePage($0) == RadialControllerHIDUsage.pageGenericDesktop
        && IOHIDElementGetUsage($0) == RadialControllerHIDUsage.systemMultiAxisController
    }
    if target == nil, case .device(_, _, false) = options.matching {
      target = rawList.first {
        IOHIDElementGetUsagePage($0) == RadialControllerHIDUsage.pageGenericDesktop
          && IOHIDElementGetUsage($0) == RadialControllerHIDUsage.dial
      }.flatMap(application)
    }
    for element in rawList {
      guard let target, let parent = application(of: element),
        IOHIDElementGetCookie(parent) == IOHIDElementGetCookie(target)
      else { continue }
      let type = IOHIDElementGetType(element)
      let page = IOHIDElementGetUsagePage(element)
      let usage = IOHIDElementGetUsage(element)

      let isInput =
        type == kIOHIDElementTypeInput_Misc || type == kIOHIDElementTypeInput_Button
        || type == kIOHIDElementTypeInput_Axis || type == kIOHIDElementTypeInput_ScanCodes
      let isOutput = type == kIOHIDElementTypeOutput
      let isFeature = type == kIOHIDElementTypeFeature

      if isInput {
        switch (page, usage) {
        case (RadialControllerHIDUsage.pageButton, RadialControllerHIDUsage.primaryButton):
          if elems.button == nil { elems.button = element }
        case (RadialControllerHIDUsage.pageGenericDesktop, RadialControllerHIDUsage.dial):
          if elems.dial == nil {
            elems.dial = element
            dialScale = DialRotationScale(
              unit: IOHIDElementGetUnit(element),
              unitExponent: IOHIDElementGetUnitExponent(element),
              logicalMin: Int(IOHIDElementGetLogicalMin(element)),
              logicalMax: Int(IOHIDElementGetLogicalMax(element)),
              physicalMin: Int(IOHIDElementGetPhysicalMin(element)),
              physicalMax: Int(IOHIDElementGetPhysicalMax(element))
            )
          }
        case (RadialControllerHIDUsage.pageDigitizer, RadialControllerHIDUsage.touch):
          if elems.touch == nil { elems.touch = element }
        case (RadialControllerHIDUsage.pageGenericDesktop, RadialControllerHIDUsage.x):
          if elems.x == nil { elems.x = element }
        case (RadialControllerHIDUsage.pageGenericDesktop, RadialControllerHIDUsage.y):
          if elems.y == nil { elems.y = element }
        default: break
        }
      } else if isOutput {
        switch (page, usage) {
        case (RadialControllerHIDUsage.pageHaptics, RadialControllerHIDUsage.manualTrigger):
          if elems.manualTrigger == nil { elems.manualTrigger = element }
        case (RadialControllerHIDUsage.pageHaptics, RadialControllerHIDUsage.repeatCount):
          if elems.outputRepeatCount == nil { elems.outputRepeatCount = element }
        case (RadialControllerHIDUsage.pageHaptics, RadialControllerHIDUsage.retriggerPeriod):
          if elems.outputRetriggerPeriod == nil { elems.outputRetriggerPeriod = element }
        case (RadialControllerHIDUsage.pageHaptics, RadialControllerHIDUsage.intensity):
          if elems.outputIntensity == nil { elems.outputIntensity = element }
        default: break
        }
      } else if isFeature {
        switch (page, usage) {
        case (
          RadialControllerHIDUsage.pageGenericDesktop, RadialControllerHIDUsage.resolutionMultiplier
        ): if elems.resolution == nil { elems.resolution = element }
        case (RadialControllerHIDUsage.pageHaptics, RadialControllerHIDUsage.autoTrigger):
          if elems.autoTrigger == nil { elems.autoTrigger = element }
        case (RadialControllerHIDUsage.pageHaptics, RadialControllerHIDUsage.repeatCount):
          if elems.featureRepeatCount == nil { elems.featureRepeatCount = element }
        case (RadialControllerHIDUsage.pageHaptics, RadialControllerHIDUsage.retriggerPeriod):
          if elems.featureRetriggerPeriod == nil { elems.featureRetriggerPeriod = element }
        case (RadialControllerHIDUsage.pageHaptics, RadialControllerHIDUsage.waveformCutoffTime):
          if elems.featureCutoffTime == nil { elems.featureCutoffTime = element }
        default: break
        }
      }
    }

    var waveformOrdinals: [UInt16: UInt8] = [:]
    if let target,
      let descriptor = IOHIDDeviceGetProperty(device, kIOHIDReportDescriptorKey as CFString)
        as? Data
    {
      waveformOrdinals = hapticWaveformOrdinals(
        inDescriptor: Array(descriptor),
        applicationPage: IOHIDElementGetUsagePage(target),
        applicationUsage: IOHIDElementGetUsage(target)
      )
    }
    let configurationSupported = identity.usesSurfaceDialReport(
      elems.resolution.map(IOHIDElementGetReportID)
    )
    let capabilities = RadialControllerCapabilities(
      supportsHaptics: elems.manualTrigger != nil,
      supportsAutoTriggerHaptics: configurationSupported && elems.autoTrigger != nil,
      supportsResolutionConfiguration: configurationSupported,
      supportsTouch: elems.touch != nil,
      supportsPosition: elems.x != nil && elems.y != nil,
      hapticWaveformOrdinals: waveformOrdinals
    )
    return (elems, dialScale, capabilities)
  }

  private func emit(_ event: RadialControllerDeviceEvent) {
    let targets = lock.withLock { Array(continuations.values) }
    let now = ContinuousClock.now
    for c in targets { c.receive(event, now) }
  }
}

// MARK: - IOHIDDevice helpers

extension IOHIDDevice {
  fileprivate func intProperty(_ key: String) -> Int? {
    (IOHIDDeviceGetProperty(self, key as CFString) as? NSNumber)?.intValue
  }

  fileprivate func stringProperty(_ key: String) -> String? {
    IOHIDDeviceGetProperty(self, key as CFString) as? String
  }
}
