import AppKit
import FlutterMacOS
import Foundation
import QuartzCore

/// Per-Flutter-engine registry for the native composition host.
///
/// Routes versioned command envelopes by `hostId`, owns the single event
/// channel subscription, merges `(engine, hostId)` from `prepare` and view
/// creation, and enforces one render context owner per mpv core.
final class CompositionRegistry: NSObject, FlutterStreamHandler {
  private let messenger: FlutterBinaryMessenger
  private let stateLock = NSRecursiveLock()

  private var sessions: [String: OutputSession] = [:]
  private var views: [String: PlaybackHostView] = [:]
  private var coreOwners: [UInt: String] = [:]
  private var eventSink: FlutterEventSink?
  private var pendingEvents: [[String: Any]] = []
  private var eventSeqByHost: [String: Int] = [:]
  private var lastEventPayloadByHost: [String: [String: Any]] = [:]
  private var lastSnapshotPayloadByHost: [String: [String: Any]] = [:]
  private var commandChannel: FlutterMethodChannel?
  private var perHostChannels: [String: FlutterMethodChannel] = [:]
  private var bindingCounter: Int64 = 0

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  // MARK: Registration

  func register() {
    let events = FlutterEventChannel(
      name: CompositionProtocol.eventsChannel,
      binaryMessenger: messenger
    )
    events.setStreamHandler(self)

    let commands = FlutterMethodChannel(
      name: CompositionProtocol.commandsChannel,
      binaryMessenger: messenger
    )
    commands.setMethodCallHandler { [weak self] call, result in
      self?.handleCommand(hostId: nil, call: call, result: result)
    }
    commandChannel = commands
  }

  /// Registers a method-call handler for the per-host command channel used by
  /// some host bridges (`.../commands/<hostId>`).
  private func ensurePerHostChannel(hostId: String) {
    guard !hostId.isEmpty, perHostChannels[hostId] == nil else { return }
    let channel = FlutterMethodChannel(
      name: CompositionProtocol.commandsChannel(hostId: hostId),
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handleCommand(hostId: hostId, call: call, result: result)
    }
    perHostChannels[hostId] = channel
  }

  // MARK: FlutterStreamHandler

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    stateLock.lock()
    eventSink = events
    let pending = pendingEvents
    pendingEvents.removeAll()
    stateLock.unlock()
    for event in pending {
      events(event)
    }
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stateLock.lock()
    eventSink = nil
    stateLock.unlock()
    return nil
  }

  // MARK: Events

  func lastEventSeq(hostId: String) -> Int {
    stateLock.lock()
    defer { stateLock.unlock() }
    return eventSeqByHost[hostId] ?? 0
  }

  func emitEvent(
    hostId: String,
    bindingId: Int64,
    outputEpoch: Int,
    mediaGen: Int64,
    timelineGen: Int64,
    event: String,
    payload: [String: Any]
  ) {
    stateLock.lock()
    let seq = (eventSeqByHost[hostId] ?? 0) + 1
    eventSeqByHost[hostId] = seq
    lastEventPayloadByHost[hostId] = payload
    if event == "status" || event == "contextReady" {
      lastSnapshotPayloadByHost[hostId] = payload
    }
    let envelope: [String: Any] = [
      "v": CompositionProtocol.version,
      "hostId": hostId,
      "bindingId": bindingId,
      "outputEpoch": outputEpoch,
      "mediaGen": mediaGen,
      "timelineGen": timelineGen,
      "eventSeq": seq,
      "op": event,
      "event": event,
      "payload": payload,
    ]
    let sink = eventSink
    if sink == nil {
      pendingEvents.append(envelope)
      if pendingEvents.count > 256 {
        pendingEvents.removeFirst(pendingEvents.count - 256)
      }
    }
    stateLock.unlock()
    if let sink = sink {
      DispatchQueue.main.async {
        sink(envelope)
      }
    }
  }

  // MARK: View lifecycle

  func registerView(_ view: PlaybackHostView, hostId: String, viewId: Int64) {
    ensurePerHostChannel(hostId: hostId)
    stateLock.lock()
    let previous = views[hostId]
    views[hostId] = view
    let session = sessions[hostId]
    stateLock.unlock()
    if let previous = previous, previous.viewId != viewId {
      previous.registry = nil
    }
    session?.attachView(view, viewId: viewId)
  }

  func viewGeometryChanged(
    hostId: String,
    viewId: Int64,
    logicalWidth: Double,
    logicalHeight: Double,
    scale: Double,
    pixelWidth: Int,
    pixelHeight: Int,
    screen: NSScreen?
  ) {
    stateLock.lock()
    let session = sessions[hostId]
    let currentView = views[hostId]
    stateLock.unlock()
    guard currentView?.viewId == viewId else { return }
    session?.viewGeometryChanged(
      logicalWidth: logicalWidth,
      logicalHeight: logicalHeight,
      scale: scale,
      pixelWidth: pixelWidth,
      pixelHeight: pixelHeight,
      screen: screen
    )
  }

  func viewDidDraw(
    hostId: String,
    viewId: Int64,
    context: CGLContextObj,
    fbo: GLuint,
    width: Int,
    height: Int
  ) -> PlaybackGLLayer.DrawResult {
    stateLock.lock()
    let session = sessions[hostId]
    let currentView = views[hostId]
    stateLock.unlock()
    guard currentView?.viewId == viewId, let session = session else {
      // A detached/old view must never render into a new owner's context.
      return PlaybackGLLayer.DrawResult(rendered: false, skipped: true, contextChanged: false)
    }
    return session.draw(context: context, fbo: fbo, width: width, height: height)
  }

  func viewCanDraw(hostId: String, viewId: Int64) -> Bool {
    stateLock.lock()
    let session = sessions[hostId]
    let currentView = views[hostId]
    stateLock.unlock()
    guard currentView?.viewId == viewId else { return false }
    return session?.canDrawLayer() ?? true
  }

  // MARK: Commands

  private func handleCommand(
    hostId channelHostId: String?,
    call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    let arguments = call.arguments
    let dict = CompositionWire.dictionary(arguments)
    let version = CompositionWire.int(dict["v"])
    guard version == Int64(CompositionProtocol.version) else {
      result(FlutterError(code: CompositionErrorCode.unsupportedVersion.rawValue, message: nil, details: nil))
      return
    }
    let hostId = CompositionWire.string(dict["hostId"]) ?? channelHostId ?? ""
    if hostId.isEmpty {
      result(FlutterError(code: CompositionErrorCode.invalidArgument.rawValue, message: "hostId", details: nil))
      return
    }
    let op = CompositionWire.string(dict["op"]) ?? call.method

    switch op {
    case "prepare":
      handlePrepare(hostId: hostId, dict: dict, result: result)
    case "snapshot":
      let resetOverlayPerf = CompositionWire.bool(dict["resetPerf"])
        ?? CompositionWire.bool(CompositionWire.payload(dict)["resetPerf"])
        ?? false
      handleSnapshot(hostId: hostId, resetOverlayPerf: resetOverlayPerf, result: result)
    case "detach":
      handleDetach(hostId: hostId, dict: dict, result: result)
    case "cancelPrepare":
      handleCancelPrepare(hostId: hostId, dict: dict, result: result)
    default:
      handleSessionCommand(hostId: hostId, op: op, dict: dict, result: result)
    }
  }

  private func handlePrepare(hostId: String, dict: [String: Any], result: @escaping FlutterResult) {
    let attemptId = CompositionWire.int(dict["attemptId"]) ?? 1
    let payload = CompositionWire.payload(dict)
    let handleRaw = dict["handle"] ?? payload["handle"]
    let handle: Int64? = {
      if let value = CompositionWire.int(handleRaw) { return value }
      if let string = handleRaw as? String { return Int64(string) }
      return nil
    }()
    guard let handleValue = handle, handleValue != 0 else {
      result(FlutterError(code: CompositionErrorCode.invalidArgument.rawValue, message: "handle", details: nil))
      return
    }
    let optionsDict = CompositionWire.dictionary(dict["options"] ?? payload["options"])
    ensurePerHostChannel(hostId: hostId)

    stateLock.lock()
    let existing = sessions[hostId]
    if let existing = existing, existing.attemptId == attemptId, existing.state != .released, existing.state != .failed {
      let response: [String: Any] = [
        "v": CompositionProtocol.version,
        "hostId": hostId,
        "bindingId": existing.bindingId,
        "outputEpoch": existing.outputEpoch,
      ]
      stateLock.unlock()
      result(response)
      return
    }
    let mpvHandle = OpaquePointer(bitPattern: Int(handleValue))
    guard let mpv = mpvHandle else {
      stateLock.unlock()
      result(FlutterError(code: CompositionErrorCode.invalidArgument.rawValue, message: "handle", details: nil))
      return
    }
    let coreKey = UInt(bitPattern: mpv)
    if let owner = coreOwners[coreKey], owner != hostId {
      stateLock.unlock()
      result(FlutterError(code: CompositionErrorCode.busy.rawValue, message: "coreAlreadyOwned", details: nil))
      return
    }
    bindingCounter += 1
    let bindingId = bindingCounter
    let options = OutputSession.Options.from(optionsDict)

    // Release any previous binding for this host before creating a new one.
    if let previous = sessions[hostId] {
      sessions[hostId] = nil
      stateLock.unlock()
      previous.release()
      stateLock.lock()
    }
    if let previousOwner = coreOwners[coreKey], previousOwner != hostId {
      stateLock.unlock()
      result(FlutterError(code: CompositionErrorCode.busy.rawValue, message: "coreAlreadyOwned", details: nil))
      return
    }
    coreOwners[coreKey] = hostId
    let session = OutputSession(
      hostId: hostId,
      attemptId: attemptId,
      bindingId: bindingId,
      mpvHandle: mpv,
      options: options,
      registry: self
    )
    sessions[hostId] = session
    let view = views[hostId]
    let viewId = view?.viewId
    stateLock.unlock()

    if let view = view, let viewId = viewId {
      session.attachView(view, viewId: viewId)
    }

    var response: [String: Any] = [
      "v": CompositionProtocol.version,
      "hostId": hostId,
      "bindingId": bindingId,
      "outputEpoch": session.outputEpoch,
    ]
    if !session.supportsGraphics {
      // Report immediately: the session cannot create a render context.
      response["unsupportedGraphics"] = options.graphics
    }
    result(response)
  }

  private func handleSnapshot(hostId: String, resetOverlayPerf: Bool = false, result: @escaping FlutterResult) {
    stateLock.lock()
    let session = sessions[hostId]
    stateLock.unlock()
    if let session = session {
      result(session.snapshotWire(resetOverlayPerf: resetOverlayPerf))
      return
    }
    stateLock.lock()
    let cached = lastSnapshotPayloadByHost[hostId]
    stateLock.unlock()
    if let cached = cached {
      result(cached)
    } else {
      result([
        "v": CompositionProtocol.version,
        "hostId": hostId,
        "state": "initializing",
        "nativeReady": false,
        "lastEventSeq": 0,
      ])
    }
  }

  private func handleDetach(hostId: String, dict: [String: Any], result: @escaping FlutterResult) {
    stateLock.lock()
    let session = sessions[hostId]
    let coreKey = session.map { UInt(bitPattern: $0.mpvHandle) }
    sessions[hostId] = nil
    if let coreKey = coreKey, coreOwners[coreKey] == hostId {
      coreOwners[coreKey] = nil
    }
    stateLock.unlock()
    if let session = session {
      session.release {
        result(["ack": "accepted"])
      }
      // Also answer if the session was already released (release calls
      // completion synchronously in that case).
    } else {
      result(["ack": "accepted"])
    }
  }

  private func handleCancelPrepare(hostId: String, dict: [String: Any], result: @escaping FlutterResult) {
    let payload = CompositionWire.payload(dict)
    let attemptId = CompositionWire.int(dict["attemptId"] ?? payload["attemptId"])
    stateLock.lock()
    let session = sessions[hostId]
    let matches = session != nil && (attemptId == nil || session?.attemptId == attemptId)
    var shouldRelease = false
    if let session = session, matches, session.state != .ready {
      shouldRelease = true
      sessions[hostId] = nil
      let coreKey = UInt(bitPattern: session.mpvHandle)
      if coreOwners[coreKey] == hostId {
        coreOwners[coreKey] = nil
      }
    }
    stateLock.unlock()
    if shouldRelease, let session = session {
      session.release {
        result(["ack": "accepted", "detached": true])
      }
    } else {
      result(["ack": "accepted", "detached": !matches])
    }
  }

  private func handleSessionCommand(
    hostId: String,
    op: String,
    dict: [String: Any],
    result: @escaping FlutterResult
  ) {
    stateLock.lock()
    let session = sessions[hostId]
    stateLock.unlock()
    guard let session = session else {
      result(["ack": "stale"])
      return
    }
    let payload = CompositionWire.payload(dict)
    let timelineGen = CompositionWire.int(dict["timelineGen"] ?? payload["timelineGen"])

    switch op {
    case "beginMedia":
      let gen = CompositionWire.int(payload["mediaGen"] ?? dict["mediaGen"]) ?? 0
      let token = CompositionWire.int(payload["requestToken"]) ?? 0
      result(session.beginMedia(mediaGen: gen, requestToken: token))
    case "resetTimeline":
      let gen = CompositionWire.int(payload["timelineGen"] ?? dict["timelineGen"]) ?? 0
      let reason = CompositionWire.string(payload["reason"]) ?? ""
      let targetUs = CompositionWire.int(payload["targetUs"], min: 0) ?? -1
      result(session.resetTimeline(timelineGen: gen, reason: reason, targetUs: targetUs))
    case "viewport":
      let revision = CompositionWire.int(payload["revision"]) ?? CompositionWire.int(dict["seq"]) ?? 0
      let fit = CompositionWire.string(payload["fit"]) ?? "contain"
      let aspect = CompositionWire.double(payload["aspectOverride"])
      let insets = CompositionWire.dictionary(payload["safeInsets"])
      result(session.setViewport(
        revision: Int(revision),
        fit: fit,
        aspectOverride: aspect,
        safeTop: CompositionWire.double(insets["top"]) ?? 0,
        safeRight: CompositionWire.double(insets["right"]) ?? 0,
        safeBottom: CompositionWire.double(insets["bottom"]) ?? 0,
        safeLeft: CompositionWire.double(insets["left"]) ?? 0
      ))
    case "color":
      let revision = CompositionWire.int(payload["revision"]) ?? 0
      let range = CompositionWire.string(payload["range"]) ?? "auto"
      let forceSdr = CompositionWire.bool(payload["forceSdr"]) ?? false
      let transfer = CompositionWire.string(payload["sourceTransfer"])
      let primaries = CompositionWire.string(payload["sourcePrimaries"])
      result(session.setColor(
        revision: Int(revision),
        range: range,
        forceSdr: forceSdr,
        sourceTransfer: transfer,
        sourcePrimaries: primaries
      ))
    case "clock":
      let positionUs = CompositionWire.int(payload["positionUs"]) ?? 0
      let rate = CompositionWire.double(payload["rate"]) ?? 1
      let playing = CompositionWire.bool(payload["playing"]) ?? false
      let buffering = CompositionWire.bool(payload["buffering"]) ?? false
      result(session.setClock(
        positionUs: positionUs,
        rate: rate,
        playing: playing,
        buffering: buffering,
        timelineGen: timelineGen
      ))
    case "subtitle":
      let trackId = Int(CompositionWire.int(payload["trackId"]) ?? 0)
      let revision = Int(CompositionWire.int(payload["revision"]) ?? 0)
      let owner = CompositionWire.string(payload["owner"]) ?? "nativeText"
      let lines = (payload["lines"] as? [Any])?.compactMap { $0 as? String } ?? []
      let style = CompositionWire.dictionary(payload["style"])
      let visible = CompositionWire.bool(payload["visible"]) ?? true
      result(session.setSubtitle(
        trackId: trackId,
        revision: revision,
        owner: owner,
        lines: lines,
        style: style,
        visible: visible
      ))
    case "danmaku":
      let batchId = CompositionWire.int(payload["batchId"]) ?? 0
      let fromUs = CompositionWire.int(payload["fromUs"]) ?? 0
      let toUs = CompositionWire.int(payload["toUs"]) ?? 0
      let rawItems = payload["items"] as? [Any] ?? []
      var items: [DanmakuItem] = []
      for raw in rawItems {
        let item = CompositionWire.dictionary(raw)
        let id = CompositionWire.int(item["id"]) ?? -1
        let startUs = CompositionWire.int(item["startUs"]) ?? -1
        let text = CompositionWire.string(item["text"]) ?? ""
        let argb = CompositionWire.int(item["argb"], min: 0, max: Int64(UInt32.max)) ?? 0xFFFFFFFF
        let kindRaw = CompositionWire.string(item["kind"]) ?? "scroll"
        let kind = DanmakuItem.DanmakuKind(rawValue: kindRaw) ?? .scroll
        if id < 0 || startUs < 0 || text.isEmpty { continue }
        items.append(DanmakuItem(
          id: Int(id),
          startUs: startUs,
          text: text,
          argb: UInt32(argb),
          kind: kind
        ))
      }
      result(session.appendDanmaku(batchId: batchId, fromUs: fromUs, toUs: toUs, items: items, timelineGen: timelineGen))
    case "options":
      let revision = Int(CompositionWire.int(payload["revision"]) ?? 0)
      let options = OverlayOptions(
        area: CompositionWire.double(payload["area"]) ?? 1.0,
        opacity: CompositionWire.double(payload["opacity"]) ?? 1.0,
        fontFamily: CompositionWire.string(payload["font"]) ?? "PingFang SC",
        fontSize: CompositionWire.double(payload["fontSize"]) ?? 20,
        durationUs: CompositionWire.int(payload["durationUs"]) ?? 10_000_000,
        staticDurationUs: CompositionWire.int(payload["staticDurationUs"]) ?? 5_000_000,
        visible: CompositionWire.bool(payload["visible"]) ?? true
      )
      result(session.setOverlayOptions(revision: revision, options: options))
    default:
      result(FlutterError(code: CompositionErrorCode.unsupportedVersion.rawValue, message: op, details: nil))
    }
  }
}
