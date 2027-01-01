import Flutter
import Foundation
import UIKit
import tiny_host_core_ffiFFI

/// Shared `FlutterEngineGroup` pool for TinyKit Skyline pages (ADR-0036 Phase 2).
///
/// - Consecutive Skyline pages share ONE `SkylineWindowSession` (one `FlutterEngine`
///   with an internal Dart `SkylinePageStack` Navigator).
/// - Mixed `Skyline -> WebView -> Skyline` stacks spawn lightweight child engines
///   from the shared `FlutterEngineGroup`.
@MainActor
final class SkylineEnginePool {
  static let shared = SkylineEnginePool()
  nonisolated static let sharedRouter = SkylinePageRouter()

  private var engineGroup = FlutterEngineGroup(name: "tiny.skyline.group", project: nil)
  private var engineGroupNeedsReset = false
  private var tracingEnabled = false
  private var drainedSpansBuffer: [[String: Any]] = []
  var router: SkylinePageRouter { Self.sharedRouter }

  private init() {
    _ = tiny_skyline_ffi_ensure_linked()
    _ = SkylineWeuiFont.registerIfNeeded()
  }

  func createWindowSession(
    bounds: CGRect,
    scale: Float,
    appRoot: URL,
    appId: String
  ) throws -> SkylineWindowSession {
    let winId = tiny_skyline_window_create(Float(bounds.width), Float(bounds.height), scale)
    guard winId != 0 else {
      throw NSError(
        domain: "TinyKit.Skyline",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "tiny_skyline_window_create failed"]
      )
    }
    if engineGroupNeedsReset {
      // Replace the FlutterEngineGroup after any engine's destroyContext() so
      // makeEngine(with:) can never spawn from a zombie engine whose shell was
      // already torn down ("Spawning from an engine without a shell").
      engineGroup = FlutterEngineGroup(name: "tiny.skyline.group", project: nil)
      engineGroupNeedsReset = false
    }
    if tracingEnabled {
      _ = tiny_skyline_trace_set_enabled(winId, 1)
    }
    let options = FlutterEngineGroupOptions()
    options.entrypoint = "skylineLiveMain"
    var comps = URLComponents()
    comps.path = "/window/\(winId)"
    comps.queryItems = [
      URLQueryItem(name: "appRoot", value: appRoot.path),
      URLQueryItem(name: "appId", value: appId),
    ]
    options.initialRoute = comps.string ?? "/window/\(winId)"
    let engine = engineGroup.makeEngine(with: options)
    return SkylineWindowSession(
      windowId: winId,
      engine: engine,
      bounds: bounds,
      onWillDestroy: { [weak self] in
        guard let self, self.tracingEnabled else { return }
        self.drainedSpansBuffer.append(contentsOf: self.drainWindowSpans(winId))
      },
      onDestroy: { [weak self] in
        self?.markEngineGroupNeedsReset()
      }
    )
  }

  func markEngineGroupNeedsReset() {
    engineGroupNeedsReset = true
  }

  func registerPageRoute(pageId: String, windowId: UInt32, numericPageId: UInt32) {
    router.register(pageId: pageId, windowId: windowId, numericPageId: numericPageId)
  }

  func unregisterPageRoute(pageId: String) {
    router.unregister(pageId: pageId)
  }

  func resolvePageRoute(pageId: String) -> (windowId: UInt32, numericPageId: UInt32)? {
    router.resolve(pageId: pageId)
  }

  func applyOrQueueOpsBinary(pageId: String, tsnoData: Data) {
    router.applyOrQueueOpsBinary(pageId: pageId, tsnoData: tsnoData)
  }

  func setTracingEnabled(_ enabled: Bool) {
    tracingEnabled = enabled
    if enabled {
      drainedSpansBuffer.removeAll()
    }
    let flag: UInt8 = enabled ? 1 : 0
    for winId in router.activeWindowIds() {
      _ = tiny_skyline_trace_set_enabled(winId, flag)
    }
  }

  func drainTraceSpans() -> [[String: Any]] {
    var all = drainedSpansBuffer
    drainedSpansBuffer.removeAll()
    for winId in router.activeWindowIds() {
      all.append(contentsOf: drainWindowSpans(winId))
    }
    return all
  }

  private func drainWindowSpans(_ winId: UInt32) -> [[String: Any]] {
    guard let raw = skylineReadOwnedRustString({ outPtr, outLen in
      tiny_skyline_trace_drain_json(winId, outPtr, outLen)
    }),
    let data = raw.data(using: .utf8),
    let spans = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    else { return [] }
    return spans
  }
}
