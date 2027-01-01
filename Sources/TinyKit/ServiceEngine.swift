import Foundation
import JavaScriptCore
import UIKit
import CoreText

/// One JavaScriptCore context running the mini-program service thread on a
/// dedicated background serial queue, keeping JS execution (`setData`, event
/// handlers, glass-easel diffs, TSNO encoding, timers) completely off the iOS
/// Main / Flutter UI thread (matching Android's dedicated `V8ServiceEngine` thread).
///
/// The native host only provides the environment: bridge send/receive, timers,
/// logging, system information and an error sink. `service-engine.js` from the
/// TinyKit runtime root is the generic runtime; per-app artifacts are injected through
/// `globalThis.__TINY_IOS_APP__` before the engine is evaluated.
final class ServiceEngine: @unchecked Sendable {
  private let queue = DispatchQueue(label: "com.tinydevkit.ios.service-js", qos: .userInitiated)
  private let stateLock = NSLock()
  private var generation: UInt64 = 0

  // Exclusively owned and accessed on `queue`.
  private var context: JSContext?
  private var receiveFunction: JSValue?
  private var fireTimerFunction: JSValue?
  private var timers: [Int: DispatchSourceTimer] = [:]

  private var _onFrame: (@Sendable (String) -> Void)?
  private var _onLog: (@Sendable (String, String) -> Void)?
  private var _onError: (@Sendable (String) -> Void)?
  private var _onCanvas: (@Sendable (String) -> Void)?

  var onFrame: (@Sendable (String) -> Void)? {
    get { stateLock.withLock { _onFrame } }
    set { stateLock.withLock { _onFrame = newValue } }
  }
  var onLog: (@Sendable (String, String) -> Void)? {
    get { stateLock.withLock { _onLog } }
    set { stateLock.withLock { _onLog = newValue } }
  }
  var onError: (@Sendable (String) -> Void)? {
    get { stateLock.withLock { _onError } }
    set { stateLock.withLock { _onError = newValue } }
  }
  var onCanvas: (@Sendable (String) -> Void)? {
    get { stateLock.withLock { _onCanvas } }
    set { stateLock.withLock { _onCanvas = newValue } }
  }

  /// True when called on the dedicated service JS queue (for tests/diagnostics).
  var isOnServiceQueue: Bool {
    DispatchQueue.getSpecific(key: Self.queueKey) == queueTag
  }

  private static let queueKey = DispatchSpecificKey<UInt64>()
  private let queueTag: UInt64 = UInt64.random(in: 1...UInt64.max)

  init() {
    queue.setSpecific(key: Self.queueKey, value: queueTag)
  }

  private func currentGeneration() -> UInt64 {
    stateLock.withLock { generation }
  }

  private func isActive(generation expected: UInt64) -> Bool {
    stateLock.withLock { generation == expected }
  }

  func start(
    appId: String,
    runtimeRoot: URL,
    appRoot: URL,
    hostInfo: [String: Any],
    syncHostCall: (@Sendable (String, String) -> String)? = nil
  ) throws {
    let engineURL = runtimeRoot.appendingPathComponent("service-engine.js")
    guard let engineSource = try? String(contentsOf: engineURL, encoding: .utf8) else {
      throw ServiceEngineError.missingEngine
    }
    let appDataURL = appRoot
      .appendingPathComponent("apps/\(appId)/app-data.json")
    guard let appDataData = try? Data(contentsOf: appDataURL),
          (try? JSONSerialization.jsonObject(with: appDataData) as? [String: Any]) != nil
    else {
      throw ServiceEngineError.missingAppData(appId)
    }
    let hostInfoJson: String? = (try? JSONSerialization.data(withJSONObject: hostInfo, options: [.sortedKeys]))
      .flatMap { String(data: $0, encoding: .utf8) }

    let nextGen: UInt64 = stateLock.withLock {
      generation &+= 1
      return generation
    }

    HostDebug.log("service start \(appId) (bg queue)")
    queue.async { [weak self] in
      guard let self, self.isActive(generation: nextGen) else { return }
      self.teardownOnQueue()

      guard let appData = (try? JSONSerialization.jsonObject(with: appDataData)) as? [String: Any] else {
        self.emitError(ServiceEngineError.missingAppData(appId).localizedDescription, generation: nextGen)
        return
      }
      guard let context = JSContext() else {
        self.emitError(ServiceEngineError.contextUnavailable.localizedDescription, generation: nextGen)
        return
      }
      self.context = context

      context.exceptionHandler = { [weak self] _, exception in
        let message = exception?.toString() ?? "unknown JavaScript exception"
        self?.emitError("JavaScript exception: \(message)", generation: nextGen)
      }

      self.installBridge(in: context, generation: nextGen, syncHostCall: syncHostCall)
      if let hostInfoJson {
        context.evaluateScript("globalThis.__TINY_IOS__ = \(hostInfoJson)")
      }
      context.setObject(appData, forKeyedSubscript: "__TINY_IOS_APP__" as NSString)

      context.evaluateScript(engineSource, withSourceURL: engineURL)
      if let exception = context.exception {
        context.exception = nil
        self.emitError(
          ServiceEngineError.evaluationFailed(exception.toString() ?? "unknown exception").localizedDescription,
          generation: nextGen
        )
        return
      }

      let receive = context.objectForKeyedSubscript("__tinyReceiveFrame")
      guard let receive, !receive.isUndefined else {
        self.emitError(ServiceEngineError.receiverMissing.localizedDescription, generation: nextGen)
        return
      }
      self.receiveFunction = receive
      let fire = context.objectForKeyedSubscript("__tinyFireTimer")
      self.fireTimerFunction = (fire != nil && fire?.isUndefined == false) ? fire : nil
      HostDebug.log("service engine ready \(appId) (bg queue)")
    }
  }

  func receive(_ frame: String) {
    let gen = currentGeneration()
    queue.async { [weak self] in
      guard let self, self.isActive(generation: gen) else { return }
      self.receiveFunction?.call(withArguments: [frame])
    }
  }

  func stop() {
    let prevGen: UInt64 = stateLock.withLock {
      generation &+= 1
      _onFrame = nil
      _onError = nil
      _onCanvas = nil
      return generation
    }
    queue.async { [weak self] in
      guard let self else { return }
      // Only tear down if no newer `start()` has superseded this stop.
      if self.currentGeneration() == prevGen {
        self.teardownOnQueue()
      }
    }
  }

  private func teardownOnQueue() {
    if context != nil { HostDebug.log("service stop") }
    for timer in timers.values {
      timer.cancel()
    }
    timers.removeAll()
    fireTimerFunction = nil
    receiveFunction = nil
    context = nil
  }

  private func emitError(_ message: String, generation expected: UInt64) {
    let handler = stateLock.withLock { generation == expected ? _onError : nil }
    guard let handler else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isActive(generation: expected) else { return }
      handler(message)
    }
  }

  private func installBridge(
    in context: JSContext,
    generation expected: UInt64,
    syncHostCall: (@Sendable (String, String) -> String)?
  ) {
    let send: @convention(block) (String) -> Void = { [weak self] frame in
      guard let self else { return }
      let handler = self.stateLock.withLock { self.generation == expected ? self._onFrame : nil }
      guard let handler else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.isActive(generation: expected) else { return }
        handler(frame)
      }
    }
    context.setObject(send, forKeyedSubscript: "__tinySend" as NSString)

    let log: @convention(block) (String, String) -> Void = { [weak self] level, message in
      guard let self else { return }
      let handler = self.stateLock.withLock { self._onLog }
      handler?(level, message)
    }
    context.setObject(log, forKeyedSubscript: "__tinyLog" as NSString)

    let error: @convention(block) (String) -> Void = { [weak self] message in
      self?.emitError(message, generation: expected)
    }
    context.setObject(error, forKeyedSubscript: "__tinyError" as NSString)

    let started: @convention(block) (String) -> Void = { _ in }
    context.setObject(started, forKeyedSubscript: "__tinyServiceStarted" as NSString)

    let schedule: @convention(block) (Int, Double, Bool) -> Void = { [weak self] id, delay, repeats in
      self?.scheduleTimerOnQueue(id: id, delay: delay, repeats: repeats, generation: expected)
    }
    context.setObject(schedule, forKeyedSubscript: "__tinySchedule" as NSString)

    let cancel: @convention(block) (Int) -> Void = { [weak self] id in
      self?.cancelTimerOnQueue(id: id)
    }
    context.setObject(cancel, forKeyedSubscript: "__tinyCancelTimer" as NSString)

    let canvasSend: @convention(block) (String) -> Void = { [weak self] payload in
      guard let self else { return }
      let handler = self.stateLock.withLock { self.generation == expected ? self._onCanvas : nil }
      guard let handler else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.isActive(generation: expected) else { return }
        handler(payload)
      }
    }
    context.setObject(canvasSend, forKeyedSubscript: "__tinyCanvasSend" as NSString)

    let canvasMeasure: @convention(block) (String, String) -> String = { font, text in
      CanvasTextMetrics.json(font: font, text: text)
    }
    context.setObject(canvasMeasure, forKeyedSubscript: "__tinyCanvasMeasureText" as NSString)

    // WeChat's `*Sync` APIs need a real synchronous host call. Because the main
    // thread never synchronously blocks on `service.queue`, calling into the main
    // actor for host state snapshots cannot deadlock.
    if let syncHostCall {
      let sync: @convention(block) (String, String) -> String = { [weak self] method, payload in
        guard let self, self.isActive(generation: expected) else { return "null" }
        return syncHostCall(method, payload)
      }
      context.setObject(sync, forKeyedSubscript: "__tinySyncHostCall" as NSString)
    }

    SkylineServiceBridge.install(in: context)
  }

  private func scheduleTimerOnQueue(id: Int, delay: Double, repeats: Bool, generation expected: UInt64) {
    timers.removeValue(forKey: id)?.cancel()
    let milliseconds = delay.isFinite ? max(0, delay) : 0
    let intervalNs = max(1_000_000, Int(milliseconds * 1_000_000.0))
    let timer = DispatchSource.makeTimerSource(queue: queue)
    if repeats {
      timer.schedule(
        deadline: .now() + .nanoseconds(intervalNs),
        repeating: .nanoseconds(intervalNs),
        leeway: .milliseconds(1)
      )
    } else {
      timer.schedule(
        deadline: .now() + .nanoseconds(intervalNs),
        repeating: .never,
        leeway: .milliseconds(1)
      )
    }
    timer.setEventHandler { [weak self] in
      guard let self, self.isActive(generation: expected) else { return }
      if !repeats {
        self.timers.removeValue(forKey: id)?.cancel()
      }
      self.fireTimerOnQueue(id: id)
    }
    timers[id] = timer
    timer.resume()
  }

  private func cancelTimerOnQueue(id: Int) {
    timers.removeValue(forKey: id)?.cancel()
  }

  private func fireTimerOnQueue(id: Int) {
    if let fire = fireTimerFunction {
      fire.call(withArguments: [id])
      return
    }
    guard
      let context,
      let fire = context.objectForKeyedSubscript("__tinyFireTimer"),
      !fire.isUndefined
    else {
      return
    }
    fireTimerFunction = fire
    fire.call(withArguments: [id])
  }
}

private enum CanvasTextMetrics {
  static func json(font: String, text: String) -> String {
    let resolved = resolveFont(font)
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var width: CGFloat = 0
    var ascent: CGFloat = 0
    var descent: CGFloat = 0
    var leading: CGFloat = 0
    var actualAscent: CGFloat = 0
    var actualDescent: CGFloat = 0

    for line in lines.isEmpty ? [""] : lines {
      let attributed = NSAttributedString(string: line, attributes: [.font: resolved])
      let lineRef = CTLineCreateWithAttributedString(attributed)
      var lineAscent: CGFloat = 0
      var lineDescent: CGFloat = 0
      var lineLeading: CGFloat = 0
      let lineWidth = CGFloat(CTLineGetTypographicBounds(
        lineRef,
        &lineAscent,
        &lineDescent,
        &lineLeading
      ))
      width = max(width, lineWidth)
      ascent = max(ascent, lineAscent)
      descent = max(descent, lineDescent)
      leading = max(leading, lineLeading)
      let bounds = CTLineGetBoundsWithOptions(lineRef, .useGlyphPathBounds)
      actualAscent = max(actualAscent, -bounds.minY)
      actualDescent = max(actualDescent, bounds.maxY)
    }

    let payload: [String: Any] = [
      "width": Double(width),
      "actualBoundingBoxLeft": 0,
      "actualBoundingBoxRight": Double(width),
      "actualBoundingBoxAscent": Double(actualAscent),
      "actualBoundingBoxDescent": Double(actualDescent),
      "fontBoundingBoxAscent": Double(ascent),
      "fontBoundingBoxDescent": Double(descent),
      "emHeightAscent": Double(ascent),
      "emHeightDescent": Double(descent),
      "lineHeight": Double(ascent + descent + leading),
    ]
    guard
      let data = try? JSONSerialization.data(withJSONObject: payload),
      let result = String(data: data, encoding: .utf8)
    else {
      return "{\"width\":0}"
    }
    return result
  }

  private static func resolveFont(_ spec: String) -> UIFont {
    let matched = spec.range(of: #"(\d+(?:\.\d+)?)px"#, options: .regularExpression)
    let size = matched
      .flatMap { Double(spec[$0].replacingOccurrences(of: "px", with: "")) }
      .map { CGFloat(max(1, $0)) } ?? 10
    let lower = spec.lowercased()
    let weight: UIFont.Weight = lower.contains("bold") ? .bold : .regular
    var font = UIFont.systemFont(ofSize: size, weight: weight)

    if let pxRange = matched {
      let tail = String(spec[pxRange.upperBound...])
      let family = tail
        .split(separator: ",")
        .first?
        .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        .lowercased() ?? ""
      if !family.isEmpty {
        let mapped: String?
        switch family {
        case "sans-serif", "system-ui", "-apple-system": mapped = nil
        case "serif": mapped = "Times New Roman"
        case "monospace": mapped = "Menlo"
        default: mapped = family
        }
        if let mapped, let custom = UIFont(name: mapped, size: size) {
          font = custom
        }
      }
    }

    if lower.contains("italic") || lower.contains("oblique") {
      let descriptor = font.fontDescriptor.withSymbolicTraits(.traitItalic)
      font = descriptor.map { UIFont(descriptor: $0, size: size) } ?? font
    }
    return font
  }
}

enum ServiceEngineError: LocalizedError {
  case missingEngine
  case missingAppData(String)
  case contextUnavailable
  case evaluationFailed(String)
  case receiverMissing

  var errorDescription: String? {
    switch self {
    case .missingEngine:
      return "缺少 service-engine.js，请先运行 pnpm ios:assets"
    case .missingAppData(let appId):
      return "缺少 \(appId) 的 app-data.json，请先运行 pnpm ios:assets"
    case .contextUnavailable:
      return "无法创建 JavaScriptCore 上下文"
    case .evaluationFailed(let message):
      return "service engine 执行失败：\(message)"
    case .receiverMissing:
      return "service engine 没有安装 __tinyReceiveFrame"
    }
  }
}
