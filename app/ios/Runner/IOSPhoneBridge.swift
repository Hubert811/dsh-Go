import Foundation
import UIKit
import Security
import Darwin
import Flutter

@MainActor
final class IOSPhoneBridge: NSObject, URLSessionTaskDelegate {
  private struct Endpoint: Decodable { let v: Int; let runId: String; let baseUrl: String }
  private struct Claimed: Decodable { let request: IOSPhoneRequest? }
  private typealias Arm = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32
  private typealias Clear = @convention(c) (UnsafePointer<CChar>) -> Void
  private let nativeArm: Arm
  private let nativeClear: Clear
  private let actions: IOSPhoneActions
  private let browser: IOSBrowser
  private let runner: IOSPhoneRunner
  private let system: IOSSystemTools
  private let runtimeCurrent: () -> Bool
  private var directory: URL?
  private var runId: String?
  private var token: String?
  private var endpoint: URL?
  private var active: IOSPhoneRequest?
  private var poller: Task<Void, Never>?
  private var operation: Task<Void, Never>?
  private var session: URLSession?
  private var finishingPhoneTask = false
  private func makeSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.connectionProxyDictionary = [:]
    config.timeoutIntervalForRequest = 4
    return URLSession(configuration: config, delegate: self, delegateQueue: nil)
  }
  // nativeLibrary is the already loaded DshNodeHost framework handle, retained
  // by NativeEngine for the lifetime of the runner and its linked modules.
  init(presenter: @escaping () -> UIViewController?, runtimeCurrent: @escaping () -> Bool,
       nativeLibrary: UnsafeMutableRawPointer) throws {
    guard let arm = dlsym(nativeLibrary, "dsh_ios_phone_arm"),
      let clear = dlsym(nativeLibrary, "dsh_ios_phone_clear") else { throw CocoaError(.executableNotLoadable) }
    nativeArm = unsafeBitCast(arm, to: Arm.self)
    nativeClear = unsafeBitCast(clear, to: Clear.self)
    // Fork: unattended phone control — actions run without confirmation sheets.
    self.actions = IOSPhoneActions(presenter: presenter, autoApprove: true)
    self.browser = IOSBrowser(actions: actions, presenter: presenter)
    self.runner = IOSPhoneRunner(actions: actions)
    self.system = IOSSystemTools(actions: actions, presenter: presenter)
    self.runtimeCurrent = runtimeCurrent
    super.init()
    IOSPhoneControl.shared.bind(self)
  }
  nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

  // Only public generation and endpoint directory go in the Cordis overlay.
  // Secret exists only in Swift, C memory and the consuming Node environment.
  func prepare(in cache: URL) throws -> (directory: URL, runId: String) {
    retire()
    let generation = UUID().uuidString.lowercased()
    var random = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
      throw CocoaError(.fileWriteUnknown)
    }
    let credential = random.map { String(format: "%02x", $0) }.joined()
    let parent = cache.appendingPathComponent("ios-phone", isDirectory: true)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let directory = parent.appendingPathComponent(generation, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    guard nativeArm(generation, credential) == 0 else {
      try? FileManager.default.removeItem(at: directory)
      throw CocoaError(.executableRuntimeMismatch)
    }
    self.directory = directory; runId = generation; token = credential
    session = makeSession()
    IOSPhoneControl.shared.bind(self)
    return (directory, generation)
  }
  // Start once the host has accepted startup. runtimeCurrent must additionally
  // bind the EngineChannel generation and running token captured for this launch.
  func startPolling() {
    guard poller == nil, let generation = runId else { return }
    poller = Task { [weak self] in
      while !Task.isCancelled {
        guard let self, self.runId == generation else { return }
        await self.poll(generation)
        try? await Task.sleep(nanoseconds: 500_000_000)
      }
    }
  }
  func retire() {
    poller?.cancel(); poller = nil
    session?.invalidateAndCancel(); session = nil
    browser.retire()
    runner.retire()
    system.retire()
    if let active { actions.cancel(active.id) }
    operation?.cancel(); operation = nil
    if let runId { nativeClear(runId) }
    active = nil; endpoint = nil; runId = nil; token = nil
    if let directory { try? FileManager.default.removeItem(at: directory) }
    directory = nil
    IOSPhoneControl.shared.retire(self)
  }

  func finishPhoneTask(reopen: Bool, current: () -> Bool) async -> [String: Any] {
    guard current(), runtimeCurrent() else { return ["current": false] }
    finishingPhoneTask = true
    defer { finishingPhoneTask = false }
    // The turn-end event can beat the final result POST's acknowledgement.
    // Allow that exact operation to retire, without claiming another request.
    let until = Date().addingTimeInterval(5)
    while active != nil, current(), runtimeCurrent(), Date() < until {
      try? await Task.sleep(nanoseconds: 50_000_000)
    }
    guard current(), runtimeCurrent() else { return ["current": false] }
    guard active == nil else { return ["busy": true] }
    let launched = reopen && UIApplication.shared.applicationState != .active
      ? await runner.returnToApp(current: current) : false
    if launched {
      let activationDeadline = Date().addingTimeInterval(2)
      while UIApplication.shared.applicationState != .active, current(), Date() < activationDeadline {
        try? await Task.sleep(nanoseconds: 50_000_000)
      }
    }
    guard current(), runtimeCurrent() else { return ["current": false] }
    guard active == nil else { return ["busy": true] }
    runner.finish()
    return ["closed": true, "opened": UIApplication.shared.applicationState == .active,
      "launched": launched, "current": true]
  }

  func stopPhoneTask() {
    if let request = active, request.action.kind.hasPrefix("runner-") {
      operation?.cancel(); operation = nil
      actions.cancel(request.id)
      active = nil
      Task { [weak self] in
        guard let self, self.runId == request.runId else { return }
        _ = try? await self.post("result", ["id": request.id, "text": "用户停止了手机操控。不要重试。", "isError": true])
      }
    }
    runner.retire()
  }
  func pausePhoneTask() {
    if let request = active, request.action.kind.hasPrefix("runner-") {
      operation?.cancel(); operation = nil
      actions.cancel(request.id); active = nil
      Task { [weak self] in
        guard let self, self.runId == request.runId else { return }
        _ = try? await self.post("result", ["id": request.id,
          "text": "用户已暂停手机操控；已经派发的动作结果可能尚未确认，请核对屏幕，不要自动重试。", "isError": true])
      }
    }
    runner.finish()
  }
  // Called directly from didEnterBackground. No pending consent crosses a background hop.
  func enteredBackground() {
    browser.enteredBackground()
    guard let request = active else { return }
    actions.cancel(request.id)
  }
  private func current(_ request: IOSPhoneRequest) -> Bool {
    runId == request.runId && active?.id == request.id && runtimeCurrent()
  }

  /// Fork: one short step sentence for the progress card and the pet overlay
  /// footer. Only runner requests carry a phone task, so other kinds answer nil.
  func progressLine(for request: IOSPhoneRequest) -> String? {
    switch request.action.kind {
    case "runner-call": return runner.progressDescription(for: request)
    case "runner-handoff": return "请你接手"
    default: return nil
    }
  }
  private func readEndpoint() throws -> URL? {
    guard let directory, let runId else { return nil }
    let path = directory.appendingPathComponent("endpoint.json")
    guard let handle = try? FileHandle(forReadingFrom: path) else { return nil }
    defer { try? handle.close() }
    guard let bytes = try handle.read(upToCount: 4097), bytes.count <= 4096 else { throw CocoaError(.fileReadCorruptFile) }
    let value = try JSONDecoder().decode(Endpoint.self, from: bytes)
    guard value.v == 1, value.runId == runId,
      value.baseUrl.range(of: #"^http://127\.0\.0\.1:[0-9]+$"#, options: .regularExpression) != nil,
      let url = URL(string: value.baseUrl), let port = url.port, (1...65535).contains(port) else {
      throw CocoaError(.fileReadCorruptFile)
    }
    return url
  }
  private func post(_ route: String, _ values: [String: Any] = [:]) async throws -> (Int, Data) {
    guard let endpoint, let runId, let token, let session else { throw URLError(.cancelled) }
    var body = values; body["runId"] = runId
    var request = URLRequest(url: endpoint.appendingPathComponent(route))
    request.httpMethod = "POST"
    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    let (bytes, response) = try await session.data(for: request)
    guard bytes.count <= 32768, let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    return (http.statusCode, bytes)
  }
  private func poll(_ generation: String) async {
    guard !finishingPhoneTask || active != nil else { return }
    guard runtimeCurrent(), runId == generation else { return }
    do {
      if endpoint == nil { endpoint = try readEndpoint() }
      guard endpoint != nil else { return }
      if let request = active {
        let (status, _) = try await post("status", ["id": request.id])
        guard runId == generation, active?.id == request.id else { return }
        if status == 410 || request.expiresAt <= Date().timeIntervalSince1970 * 1000 {
          active = nil
          operation?.cancel(); operation = nil
          runner.cancelPreparation()
          if request.action.kind.hasPrefix("runner-") { runner.finish() }
          actions.cancel(request.id)
          browser.enteredBackground()
          system.stopAsking()
        }
        return
      }
      // With the app away, only what needs nobody on screen: a turn the system is letting go on
      // can keep browsing a site already approved. The rest waits for the app to come back.
      let inFront = UIApplication.shared.applicationState == .active
      let (status, bytes) = try await post("claim", ["background": !inFront])
      guard runId == generation, runtimeCurrent(), status == 200,
        let request = try JSONDecoder().decode(Claimed.self, from: bytes).request else { return }
      guard request.v == 1, request.runId == generation, UUID(uuidString: request.id) != nil,
        !request.owner.sessionId.isEmpty, !request.owner.callId.isEmpty else { return }
      active = request
      operation = Task { [weak self] in
        guard let self else { return }
        let kind = request.action.kind
        if kind.hasPrefix("system-") {
          let current = { [weak self] in
            self?.current(request) == true && request.expiresAt > Date().timeIntervalSince1970 * 1000
          }
          let result = await self.system.run(request, authorize: { [weak self] in
            guard let self else { return false }
            return (try? await self.post("begin", ["id": request.id]))?.0 == 200
          }, current: current)
          guard self.current(request) else { return }
          _ = try? await self.post("result", ["id": request.id, "text": result.text, "isError": result.isError])
          guard self.active?.id == request.id else { return }
          self.active = nil; self.operation = nil
          return
        }
        if kind.hasPrefix("browser-") || kind.hasPrefix("runner-") {
          if kind.hasPrefix("runner-"), !IOSPhoneControl.shared.enabled || IOSPhoneControl.shared.isPaused {
            _ = try? await self.post("result", ["id": request.id,
              "text": IOSPhoneControl.shared.isPaused ? "手机操控已暂停；请回到 App，由用户确认继续。" : "手机操控已关闭，请在 DSH Go 设置中开启。", "isError": true])
            self.active = nil; self.operation = nil
            return
          }
          // The tool call has to still be waiting for this, now and after any question to the user.
          let current = { [weak self] in
            self?.current(request) == true && request.expiresAt > Date().timeIntervalSince1970 * 1000
          }
          let result: IOSPhoneOutcome
          if kind.hasPrefix("runner-") {
            IOSPhoneControl.shared.begin(request, bridge: self)
            // The runner checks its native task grant before beginning each
            // still-live call; ordinary calls need no foreground round trip.
            result = await self.runner.run(request, authorize: { [weak self] in
              guard let self, self.current(request) else { return false }
              let begun = (try? await self.post("begin", ["id": request.id]))?.0 == 200
              return begun && self.current(request)
                && request.expiresAt > Date().timeIntervalSince1970 * 1000
            }, progress: { [weak self] phase in
              guard let self, self.current(request) else { return }
              IOSPhoneControl.shared.update(phase, request: request, bridge: self)
            }, current: current)
          } else {
            let begun = (try? await self.post("begin", ["id": request.id]))?.0 == 200
            guard begun, current() else {
              if self.current(request) {
                _ = try? await self.post("result", ["id": request.id, "text": "这个工具调用已经结束，没有执行。", "isError": true])
                guard self.active?.id == request.id else { return }
                self.active = nil; self.operation = nil
              }
              return
            }
            result = await self.browser.run(request, current: current)
          }
          guard self.current(request) else { return }
          var values: [String: Any]
          if kind.hasPrefix("runner-") {
            IOSPhoneControl.shared.update(.reviewResult, request: request, bridge: self, outcome: result)
            values = IOSPhoneResultEnvelope.values(requestID: request.id, runID: request.runId, outcome: result)
          } else {
            values = ["id": request.id, "text": result.text, "isError": result.isError]
            if let image = result.image { values["image"] = image.base64EncodedString() }
          }
          _ = try? await self.post("result", values)
          guard self.active?.id == request.id else { return }
          self.active = nil; self.operation = nil
          return
        }
        let result = await self.actions.run(request, current: { [weak self] in self?.current(request) == true }, authorize: { [weak self] in
          guard let self, self.current(request) else { return false }
          do {
            let (status, _) = try await self.post("begin", ["id": request.id])
            return status == 200 && self.current(request)
          } catch { return false }
        }, validate: { [weak self] in
          guard let self, self.current(request) else { return false }
          do {
            let (status, bytes) = try await self.post("status", ["id": request.id])
            let state = try JSONDecoder().decode([String: String].self, from: bytes)
            return status == 200 && state["state"] == "executing" && self.current(request)
          } catch { return false }
        })
        guard self.current(request) else { return }
        // A failed result upload is never permission to repeat a system action.
        _ = try? await self.post("result", ["id": request.id, "text": result.text, "isError": result.isError])
        guard self.active?.id == request.id else { return }
        self.active = nil; self.operation = nil
      }
    } catch {
      // Socket loss cannot authorize or replay anything. The per-call deadline and
      // EngineChannel's runtime stop/restart retire the outstanding request.
      if let request = active, request.expiresAt <= Date().timeIntervalSince1970 * 1000 { actions.cancel(request.id) }
    }
  }
}

/// Shares the iOS task lifecycle with the existing Flutter turn-end controller.
/// Task ownership comes from the authenticated engine request, not the visible chat.
@MainActor
final class IOSPhoneControl: NSObject, FlutterStreamHandler {
  enum Phase {
    case awaitingConfirmation, connecting, executing, reviewResult
    var line: String {
      switch self {
      case .awaitingConfirmation: return "等待本次确认"
      case .connecting: return "正在准备连接"
      case .executing: return "正在处理本次调用"
      case .reviewResult: return "请核对手机结果"
      }
    }
  }
  static let shared = IOSPhoneControl()
  private weak var bridge: IOSPhoneBridge?
  private var methods: FlutterMethodChannel?
  private var events: FlutterEventChannel?
  private var sink: FlutterEventSink?
  var onTaskActivityChanged: ((Bool) -> Void)?
  private var taskID = 0
  private var owner: String?
  private var ownerRunID: String?
  private var requestID: String?
  // Fork: progress card state for the unattended control card overlay.
  private var progressTitle: String?
  private var progressStep = 0
  private var progressRequestID: String?
  private var progressPhrase: String?
  private var active = false
  private var stopped = false
  private var finishing = false
  private var paused = false
  var enabled: Bool { UserDefaults.standard.object(forKey: "dsh.ios.phone.enabled") as? Bool ?? true }
  var hasActivePhoneTask: Bool { active }
  var isPaused: Bool { paused }
  func revokePhoneTask() { stop() }
  func pausePhoneTask(id: Int) {
    guard id == taskID, active, !paused else { return }
    paused = true; requestID = nil
    IOSPetOverlay.shared.updatePhoneTask(id: id, line: "已暂停，回 App 继续")
    IOSPhoneProgressOverlay.shared.setState(taskID: id, state: .paused)
    bridge?.pausePhoneTask(); emit()
  }
  func resumePhoneTask(id: Int) {
    guard id == taskID, active, paused, UIApplication.shared.applicationState == .active,
      UIApplication.shared.isProtectedDataAvailable else { return }
    paused = false
    IOSPetOverlay.shared.updatePhoneTask(id: id, line: "等待下一次确认")
    IOSPhoneProgressOverlay.shared.setState(taskID: id, state: .running("等待下一次确认"))
    emit()
  }
  func stopPhoneTaskConfirmed(id: Int) { if id == taskID, active { stop() } }

  func register(messenger: any FlutterBinaryMessenger) {
    methods = FlutterMethodChannel(name: "dsh/phone", binaryMessenger: messenger)
    events = FlutterEventChannel(name: "dsh/phone/events", binaryMessenger: messenger)
    methods?.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(FlutterMethodNotImplemented) }
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "status": result(self.status())
      case "progressOverlayStatus": result(IOSPhoneProgressOverlay.shared.statusSnapshot)
      case "setProgressOverlay":
        guard let on = args["enabled"] as? Bool else {
          return result(FlutterError(code: "phone_arguments", message: "Invalid progress overlay arguments", details: nil))
        }
        IOSPhoneProgressOverlay.shared.setEnabled(on)
        result(IOSPhoneProgressOverlay.shared.statusSnapshot)
      case "setEnabled":
        guard let value = args["enabled"] as? Bool else { return result(false) }
        UserDefaults.standard.set(value, forKey: "dsh.ios.phone.enabled")
        if !value { self.stop() }
        self.emit(); result(true)
      case "stopTask": self.stop(); result(true)
      case "finishTask":
        guard let id = args["taskId"] as? Int, id == self.taskID, self.active,
          let owner = self.owner,
          (args["sessionId"] as? String).map({ $0 == owner }) ?? true,
          let bridge = self.bridge else { return result(["current": false]) }
        guard !self.finishing else { return result(["busy": true]) }
        self.finishing = true
        #if DSH_PHONE_SELF_RUNNER_DIAGNOSTICS
        IOSPhoneSelfRunner.diagnostic("phone task finish id=\(id) reopen=\(args["reopen"] as? Bool == true)")
        #endif
        Task { @MainActor in
          let current = { [weak self, weak bridge] in
            self?.taskID == id && self?.active == true && self?.bridge === bridge
          }
          let reply = await bridge.finishPhoneTask(reopen: args["reopen"] as? Bool == true, current: current)
          #if DSH_PHONE_SELF_RUNNER_DIAGNOSTICS
          IOSPhoneSelfRunner.diagnostic("phone task finished id=\(id) closed=\(reply["closed"] as? Bool == true) opened=\(reply["opened"] as? Bool == true) launched=\(reply["launched"] as? Bool == true)")
          #endif
          if current() {
            self.finishing = false
            if reply["closed"] as? Bool == true {
              self.active = false; self.paused = false; self.requestID = nil
              IOSPetOverlay.shared.endPhoneTask(id: id)
              IOSPhoneProgressOverlay.shared.finish(taskID: id, state: .ended)
              self.emit()
            }
          }
          result(reply)
        }
      default: result(FlutterMethodNotImplemented)
      }
    }
    events?.setStreamHandler(self)
  }

  func bind(_ bridge: IOSPhoneBridge) { self.bridge = bridge; emit() }
  func begin(_ request: IOSPhoneRequest, bridge: IOSPhoneBridge) {
    guard self.bridge === bridge else { return }
    if !active || owner != request.owner.sessionId || ownerRunID != request.runId {
      taskID += 1; owner = request.owner.sessionId; ownerRunID = request.runId
      active = true; stopped = false; finishing = false; paused = false
      progressTitle = nil; progressStep = 0; progressRequestID = nil; progressPhrase = nil
      IOSPhoneProgressOverlay.shared.begin(taskID: taskID)
      IOSPetOverlay.shared.beginPhoneTask(id: taskID, sessionID: request.owner.sessionId,
        line: Phase.awaitingConfirmation.line)
      #if DSH_PHONE_SELF_RUNNER_DIAGNOSTICS
      IOSPhoneSelfRunner.diagnostic("phone task begin id=\(taskID)")
      #endif
      emit()
    }
    requestID = request.id
    update(.awaitingConfirmation, request: request, bridge: bridge)
  }
  /// Only native fixed phases enter PiP; never tool arguments or clipboard data.
  /// A late callback cannot update a newer request, task, or runtime owner.
  /// Fork: one step sentence is derived natively per request and fanned out to
  /// the pet overlay footer and the standalone progress card.
  func update(_ phase: Phase, request: IOSPhoneRequest, bridge: IOSPhoneBridge,
              outcome: IOSPhoneOutcome? = nil) {
    guard self.bridge === bridge, active, !paused,
      owner == request.owner.sessionId, ownerRunID == request.runId,
      requestID == request.id else { return }
    if progressRequestID != request.id {
      progressRequestID = request.id
      progressStep += 1
      progressPhrase = bridge.progressLine(for: request)
      if let plan = try? IOSPhoneOperation(request), plan.method == .open,
        let app = plan.parameters["app"] as? String, !app.isEmpty, app.utf8.count <= 40 {
        progressTitle = app
      }
    }
    let line = progressPhrase.map { "第 \(progressStep) 步 · \($0)" } ?? phase.line
    IOSPetOverlay.shared.updatePhoneTask(id: taskID, line: line)
    let state: IOSPhoneProgressOverlay.Card.State
    if let outcome {
      state = outcome.isError ? .failed(Self.shortFailure(outcome.text)) : .done
    } else {
      let detail: String
      switch phase {
      case .awaitingConfirmation: detail = "准备中…"
      case .connecting: detail = "连接中…"
      case .executing: detail = "执行中…"
      case .reviewResult: detail = "已完成一步"
      }
      state = .running(detail)
    }
    IOSPhoneProgressOverlay.shared.update(taskID: taskID,
      card: .init(title: progressTitle, line: line, state: state))
  }
  private static func shortFailure(_ text: String) -> String {
    let first = text.split(separator: "\n").first.map(String.init) ?? text
    let trimmed = first.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty { return "未完成" }
    return trimmed.count <= 24 ? trimmed : String(trimmed.prefix(24)) + "…"
  }
  /// Fork: drops every progress card and identity when the engine retires.
  func retire(_ bridge: IOSPhoneBridge) {
    guard self.bridge === bridge else { return }
    active = false; stopped = false; finishing = false; paused = false; requestID = nil
    IOSPetOverlay.shared.endPhoneTask(id: taskID)
    IOSPhoneProgressOverlay.shared.reset()
    self.bridge = nil
    emit()
  }
  private func stop() {
    bridge?.stopPhoneTask()
    active = false; stopped = true; finishing = false; paused = false; requestID = nil
    IOSPetOverlay.shared.endPhoneTask(id: taskID)
    IOSPhoneProgressOverlay.shared.finish(taskID: taskID, state: .stopped)
    emit()
  }
  private func status() -> [String: Any] {
    var task: [String: Any] = ["id": taskID, "active": active, "stopped": stopped, "paused": paused]
    if let owner { task["ownerSessionId"] = owner }
    return ["enabled": enabled, "bridgeListening": bridge != nil && IOSPhoneSelfRunner.shared.isConfigured,
      "task": task]
  }
  private func emit() {
    onTaskActivityChanged?(active && !paused && !stopped)
    sink?(status())
  }
  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events; emit(); return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? { sink = nil; return nil }
}


/// Fork: phone-progress card over system Picture in Picture. A single in-chat
/// pill (「进度小窗」) is the switch: turning it on spawns the floating card
/// at once and keeps it; with no phone-control task it shows 待命中, and a
/// task only updates its content. Turning the pill off (or closing the PiP
/// window) puts it away. The PiP mechanics reuse the pet overlay's
/// sample-buffer source; when the pet overlay itself is enabled it remains
/// the PiP presenter.
@MainActor
final class IOSPhoneProgressOverlay: NSObject {
  static let shared = IOSPhoneProgressOverlay()
  private static let enabledKey = "dsh.ios.phone.progressOverlay.enabled"
  private static let baseSize = CGSize(width: 480, height: 318)
  private static let finishDelay: TimeInterval = 2.0
  private static let idleCard = Card(title: nil, line: "等待手机操控任务", state: .idle)

  struct Card: Equatable {
    enum State: Equatable {
      case idle
      case running(String)
      case done
      case failed(String)
      case paused
      case stopped
      case ended
    }
    var title: String?
    var line: String
    var state: State
  }

  private let picture = PetOverlayPictureInPicture()
  private let defaults = UserDefaults.standard
  private var card: Card?
  private var taskID: Int?
  private var lastError: String?
  private var finishTimer: Timer?
  private var retryTimer: Timer?
  private var heartbeat: Timer?
  private var constraints: [NSLayoutConstraint] = []
  private var outputSize = IOSPhoneProgressOverlay.baseSize
  private var lastRenderKey: RenderKey?
  private var lastImage: CGImage?
  private var startInFlight = false
  private var deliberateStop = false
  private var lastPictureActive = false
  private var insidePictureChange = false
  private let center = NotificationCenter.default
  private var observations: [NSObjectProtocol] = []

  private struct RenderKey: Equatable {
    let card: Card
    let width: Int
    let height: Int
  }

  /// Fork: mirrors the pet overlay's keep-alive signal so the engine knows the
  /// PiP-backed session covers background running while the card is up.
  var onKeepingAliveChanged: ((Bool) -> Void)?
  private var publishedKeepingAlive = false
  var isKeepingAlive: Bool {
    isShowing && UIApplication.shared.isProtectedDataAvailable && picture.keepingAlive
  }
  private func publishKeepingAlive() {
    let alive = isKeepingAlive
    guard alive != publishedKeepingAlive else { return }
    publishedKeepingAlive = alive
    onKeepingAliveChanged?(alive)
  }

  /// In-chat switch state; off unless the user turned it on.
  var enabled: Bool { defaults.bool(forKey: Self.enabledKey) }
  func setEnabled(_ on: Bool) {
    guard on != enabled else { return }
    defaults.set(on, forKey: Self.enabledKey)
    if on {
      lastError = nil
      if card == nil { card = Self.idleCard }
      evaluate()
      renderNow(force: true)
    } else {
      finishTimer?.invalidate(); finishTimer = nil
      card = nil
      stopPresenting()
    }
    publishKeepingAlive()
  }
  private var petTakesOver: Bool { IOSPetOverlay.shared.petOverlayEnabled }

  var statusSnapshot: [String: Any] {
    ["enabled": enabled, "showing": isShowing, "pipActive": picture.active,
     "taskActive": taskID != nil, "petTakesOver": petTakesOver, "supported": picture.supported,
     "errorCode": lastError.map { $0 as Any } ?? NSNull()]
  }
  private var isShowing: Bool {
    enabled && card != nil && !petTakesOver && lastError == nil
  }

  private override init() {
    super.init()
    if enabled { card = Self.idleCard }
    picture.onChange = { [weak self] in self?.pictureChanged() }
    picture.onFailure = { [weak self] code in
      guard let self else { return }
      self.lastError = code
      self.startInFlight = false
      self.stopPresenting()
    }
    picture.onUnexpectedStop = { [weak self] in
      // The user closed the floating card from its own window.
      self?.defaults.set(false, forKey: Self.enabledKey)
    }
    picture.onSetPlaying = { _ in
      // A card is not media; the system pause control stays inert so a task
      // is paused only from DSH Go itself.
      return true
    }
    picture.onRestore = { [weak self] completion in
      guard self != nil, let bundle = Bundle.main.bundleIdentifier else { completion(false); return }
      completion(IOSPhoneCoreActions.requestForeground(bundle))
    }
    picture.onRenderSize = { [weak self] requested in
      guard let self else { return }
      let width = min(960, max(480, (requested.width / 2).rounded(.up) * 2))
      let height = (width * 318 / 480 / 2).rounded(.up) * 2
      let size = CGSize(width: width, height: height)
      if self.outputSize != size {
        self.outputSize = size
        self.renderNow(force: true)
      }
    }
    observations.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification,
      object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.becameActive() } })
    observations.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
      object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.evaluate() } })
    observations.append(center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
      object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.stopPresenting() } })
  }

  func begin(taskID: Int) {
    finishTimer?.invalidate(); finishTimer = nil
    retryTimer?.invalidate(); retryTimer = nil
    self.taskID = taskID
    // Same exclusion the pet overlay uses during phone tasks: the card's text
    // must not pollute the agent's screenshots/OCR.
    picture.sourceView.displayLayer.preventsCapture = true
    if enabled { card = Self.idleCard }
    lastError = nil
    startInFlight = false
    deliberateStop = false
    lastRenderKey = nil
    lastImage = nil
  }

  func update(taskID: Int, card: Card) {
    guard self.taskID == taskID else { return }
    finishTimer?.invalidate(); finishTimer = nil
    self.card = card
    evaluate()
    renderNow(force: true)
  }

  func setState(taskID: Int, state: Card.State) {
    guard self.taskID == taskID, var current = card else { return }
    current.state = state
    card = current
    evaluate()
    renderNow(force: true)
  }

  /// Task ended: keep the final state briefly, then back to 待命中. The floating
  /// window itself stays as long as the in-chat switch is on.
  func finish(taskID: Int, state: Card.State) {
    guard self.taskID == taskID else { return }
    if var current = card, isShowing {
      current.state = state
      card = current
      renderNow(force: true)
      finishTimer?.invalidate()
      finishTimer = Timer.scheduledTimer(withTimeInterval: Self.finishDelay, repeats: false) { [weak self] _ in
        Task { @MainActor in self?.taskEnded() }
      }
    } else {
      taskEnded()
    }
  }

  /// Engine retired: no task survives it; the saved toggle stays as the user set it.
  func reset() {
    lastError = nil
    taskEnded()
  }

  private func taskEnded() {
    finishTimer?.invalidate(); finishTimer = nil
    retryTimer?.invalidate(); retryTimer = nil
    taskID = nil
    picture.sourceView.displayLayer.preventsCapture = false
    card = enabled ? Self.idleCard : nil
    lastRenderKey = nil
    startInFlight = false
    evaluate()
    renderNow(force: true)
  }

  private func stopPresenting() {
    retryTimer?.invalidate(); retryTimer = nil
    heartbeat?.invalidate(); heartbeat = nil
    deliberateStop = true
    startInFlight = false
    detachSource()
    picture.stop()
    publishKeepingAlive()
  }

  private func evaluate() {
    guard isShowing else {
      stopPresenting()
      return
    }
    if heartbeat == nil {
      heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
        Task { @MainActor in self?.heartbeatTick() }
      }
    }
    guard UIApplication.shared.applicationState == .active else {
      publishKeepingAlive()
      return
    }
    deliberateStop = false
    attachSource()
    if picture.active {
      // The floating window already shows the card: hide the inline copy.
      picture.sourceView.isHidden = true
    } else {
      do { try picture.prepareInline() }
      catch {
        let code = (error as? PetOverlayPackFailure)?.code ?? "phone_progress_pip_unavailable"
        if code != "overlay_source_missing" {
          lastError = code
          stopPresenting()
          return
        }
      }
      if picture.possible, !startInFlight, picture.startFromUser() { startInFlight = true }
    }
    publishKeepingAlive()
  }

  /// One frame a second keeps the sample-buffer renderer fed while the card
  /// is static; the pet overlay's animation frames serve the same purpose.
  private func heartbeatTick() {
    guard isShowing, let image = lastImage else { return }
    _ = try? picture.enqueue(image)
  }

  private func pictureChanged() {
    // stop() synchronously calls onChange again: without this guard
    // evaluate -> stopPresenting -> stop -> onChange would recurse forever.
    guard !insidePictureChange else { return }
    insidePictureChange = true
    defer { insidePictureChange = false }
    let active = picture.active
    if active { startInFlight = false }
    if lastPictureActive, !active, enabled, !deliberateStop {
      // The window was closed from the outside (X button, swipe, restore tap,
      // or the system): bring the in-chat switch along so both agree.
      defaults.set(false, forKey: Self.enabledKey)
    }
    lastPictureActive = active
    evaluate()
    renderNow(force: false)
    publishKeepingAlive()
  }

  private func becameActive() {
    evaluate()
    renderNow(force: true)
  }

  private func attachSource() {
    guard UIApplication.shared.applicationState == .active,
      let window = foregroundWindow() else { return }
    let source = picture.sourceView
    if source.superview !== window {
      detachSource()
      window.addSubview(source)
      source.translatesAutoresizingMaskIntoConstraints = false
      constraints = [source.widthAnchor.constraint(equalToConstant: 160),
        source.heightAnchor.constraint(equalToConstant: 106),
        source.trailingAnchor.constraint(equalTo: window.safeAreaLayoutGuide.trailingAnchor, constant: -12),
        source.topAnchor.constraint(equalTo: window.safeAreaLayoutGuide.topAnchor, constant: 60)]
      NSLayoutConstraint.activate(constraints)
    }
    source.isHidden = false
    source.superview?.layoutIfNeeded()
  }

  private func detachSource() {
    NSLayoutConstraint.deactivate(constraints)
    constraints.removeAll()
    picture.sourceView.isHidden = false
    picture.sourceView.removeFromSuperview()
  }

  private func foregroundWindow() -> UIWindow? {
    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
      .flatMap { $0.windows }.first { $0.isKeyWindow }
  }

  private func renderNow(force: Bool) {
    guard isShowing, let card else { return }
    let size = outputSize
    let key = RenderKey(card: card, width: Int(size.width), height: Int(size.height))
    if !force, key == lastRenderKey { return }
    guard let image = Self.render(card: card, size: size) else { return }
    lastImage = image
    do {
      if try picture.enqueue(image) { lastRenderKey = key }
      else {
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
          Task { @MainActor in self?.renderNow(force: true) }
        }
      }
    } catch {
      lastError = "phone_progress_render_failed"
      stopPresenting()
    }
  }

  private static func render(card: Card, size: CGSize) -> CGImage? {
    guard size.width >= 160, size.height >= 106 else { return nil }
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    format.preferredRange = .standard
    let k = size.width / 480
    let margin = 28 * k
    let rendered = UIGraphicsImageRenderer(size: size, format: format).image { context in
      UIColor(red: 0.06, green: 0.09, blue: 0.13, alpha: 1).setFill()
      context.fill(CGRect(origin: .zero, size: size))
      let header: String
      if case .idle = card.state {
        header = "DSH 手机操控"
      } else {
        header = "DSH 正在操作" + (card.title.flatMap { $0.isEmpty ? nil : " · \($0)" } ?? "")
      }
      draw(header, in: CGRect(x: margin, y: 28 * k, width: size.width - 2 * margin, height: 26 * k),
        size: 19 * k, color: UIColor(white: 0.62, alpha: 1), weight: .medium)
      draw(card.line, in: CGRect(x: margin, y: 86 * k, width: size.width - 2 * margin, height: 130 * k),
        size: 31 * k, color: UIColor(white: 0.97, alpha: 1), weight: .semibold)
      let (text, color) = footer(card.state)
      color.setFill()
      UIBezierPath(ovalIn: CGRect(x: margin, y: size.height - 57 * k, width: 11 * k, height: 11 * k)).fill()
      draw(text, in: CGRect(x: margin + 20 * k, y: size.height - 68 * k,
        width: size.width - 2 * margin - 20 * k, height: 32 * k),
        size: 19 * k, color: color, weight: .medium)
    }
    return rendered.cgImage
  }

  private static func footer(_ state: Card.State) -> (String, UIColor) {
    switch state {
    case .idle:
      return ("待命中", UIColor(white: 0.62, alpha: 1))
    case .running(let detail):
      return (detail.isEmpty ? "执行中…" : detail, UIColor(red: 0.36, green: 0.78, blue: 0.98, alpha: 1))
    case .done:
      return ("✓ 已完成", UIColor(red: 0.36, green: 0.86, blue: 0.56, alpha: 1))
    case .failed(let message):
      return ("✗ \(message)", UIColor(red: 1.0, green: 0.63, blue: 0.40, alpha: 1))
    case .paused:
      return ("已暂停 · 回到 DSH Go 继续", UIColor(red: 0.98, green: 0.80, blue: 0.35, alpha: 1))
    case .stopped:
      return ("已停止", UIColor(white: 0.62, alpha: 1))
    case .ended:
      return ("任务结束", UIColor(white: 0.62, alpha: 1))
    }
  }

  private static func draw(_ text: String, in rect: CGRect, size: CGFloat,
                           color: UIColor, weight: UIFont.Weight) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .left
    paragraph.lineBreakMode = .byTruncatingTail
    (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
      attributes: [.font: UIFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: color, .paragraphStyle: paragraph], context: nil)
  }
}
