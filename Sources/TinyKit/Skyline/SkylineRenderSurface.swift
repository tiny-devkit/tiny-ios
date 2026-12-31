import CoreGraphics
import Foundation
import UIKit

/// Thin coordinator facade for one native Skyline page surface (Persistent Flutter
/// `RenderObject` tree driven directly by `native/skyline-ffi` via `dart:ffi`).
///
/// Delegates command/query FFI to `RustSkylinePageGateway`, Bridge v1 protocol to
/// `SkylineBridgeCodec` + `SkylineTreeCommandHandler`, native event translation to
/// `SkylineNativeEventTranslator`, touch/hover gestures to `SkylineTouchGestureController`,
/// and `<canvas>` 2D rendering to `SkylineCanvasRenderer`.
@MainActor
final class SkylineRenderSurface: NSObject, TinyRenderSurface, SkylineNativeEventSink {
  let pageId: String
  let rendererKind = "skyline"
  let view: UIView
  var onReady: (() -> Void)?
  var onFrame: ((String) -> Void)? {
    didSet { codec.onFrame = onFrame }
  }
  var onError: ((String) -> Void)?
  var onRequestNavigateBack: (() -> Void)? {
    didSet { eventTranslator.onRequestNavigateBack = onRequestNavigateBack }
  }

  /// Shared Flutter window session (multiple consecutive Skyline pages share one engine).
  let session: SkylineWindowSession
  let ownsSessionView: Bool

  private let windowId: UInt32
  private var numericPageId: UInt32 = 0
  private var destroyed = false
  private var pageConfig = PageShellConfig()
  private var currentPageScrollTop: Double = 0
  private var pullDownRefreshing = false
  private var scrollToSeq: UInt32 = 0
  private var refreshSeq: UInt32 = 0
  private var lastScrollToTop: Float = 0
  private var lastScrollToDurationMs: UInt32 = 0

  private let codec: SkylineBridgeCodec
  private var gateway: RustSkylinePageGateway!
  private var commandHandler: SkylineTreeCommandHandler!
  private var touchController: SkylineTouchGestureController!
  private var eventTranslator: SkylineNativeEventTranslator!
  private var canvasRenderer: SkylineCanvasRenderer!

  init(
    pageId: String,
    appId: String,
    appRoot: URL,
    sharedSession: SkylineWindowSession? = nil
  ) throws {
    self.pageId = pageId
    self.codec = SkylineBridgeCodec(pageId: pageId)

    let scale = Float(UIScreen.main.scale)
    let initBounds = UIScreen.main.bounds
    if let existing = sharedSession {
      self.session = existing
      self.ownsSessionView = false
      self.view = UIView(frame: initBounds)
      self.view.isUserInteractionEnabled = false
      self.view.backgroundColor = .clear
    } else {
      let created = try SkylineEnginePool.shared.createWindowSession(
        bounds: initBounds,
        scale: scale,
        appRoot: appRoot,
        appId: appId
      )
      self.session = created
      self.ownsSessionView = true
      self.view = created.hostView
    }
    self.windowId = self.session.windowId

    super.init()

    self.numericPageId = try self.session.attachPage(
      self,
      width: Float(initBounds.width),
      height: Float(initBounds.height),
      scale: scale
    )

    let gw = RustSkylinePageGateway(windowId: windowId, numericPageId: numericPageId)
    self.gateway = gw
    self.commandHandler = SkylineTreeCommandHandler(
      pageId: pageId,
      appId: appId,
      appRoot: appRoot,
      gateway: gw,
      codec: codec,
      hostBoundsProvider: { [weak session] in session?.hostView.bounds ?? .zero }
    )
    self.touchController = SkylineTouchGestureController(
      gateway: gw,
      emitPointer: { [weak codec] name, hit, point, touchId in
        codec?.emitPointerEvent(name: name, hit: hit, point: point, touchId: touchId)
      },
      emitGesture: { [weak codec] nodeId, state, point, start, delta, velocity, tag, scale, pointers in
        codec?.emitGestureEvent(
          nodeId: nodeId,
          state: state,
          point: point,
          start: start,
          delta: delta,
          velocity: velocity,
          tag: tag,
          scale: scale,
          pointers: pointers
        )
      }
    )
    self.eventTranslator = SkylineNativeEventTranslator(
      pageId: pageId,
      gateway: gw,
      codec: codec,
      touchController: touchController
    )
    self.eventTranslator.onPageScroll = { [weak self] top in
      self?.currentPageScrollTop = top
    }
    self.canvasRenderer = SkylineCanvasRenderer(
      textureHost: session.textureHost,
      gateway: gw, appRoot: appRoot, appId: appId, codec: codec
    )

    SkylineEnginePool.shared.registerPageRoute(
      pageId: pageId,
      windowId: windowId,
      numericPageId: numericPageId
    )
    HostDebug.log("skyline page=\(pageId) attached to shared session window=\(windowId) pageNum=\(numericPageId) shared=\(!ownsSessionView)")

    DispatchQueue.main.async { [weak self] in
      guard let self, !self.destroyed else { return }
      self.onReady?()
    }
  }

  func receive(frame: String) {
    guard !destroyed else { return }
    commandHandler.receive(frame: frame)
  }

  func sendHostEvent(name: String, payload: [String: Any] = [:]) {
    _ = (name, payload)
  }

  func receiveCanvas(payload: String) {
    guard !destroyed else { return }
    canvasRenderer.receiveCanvas(payload: payload)
  }

  func webglSync(payload: [String: Any]) -> [String: Any] {
    guard !destroyed else {
      return ["ok": false, "consumed": true, "value": NSNull()]
    }
    return canvasRenderer.webglSync(payload: payload)
  }

  func dismissKeyboard() {
    guard !destroyed else { return }
    gateway.setInputFocused(numericNodeId: 0)
    session.hostView.endEditing(true)
  }

  func applyPageConfig(_ config: PageShellConfig) {
    guard !destroyed else { return }
    pageConfig = config
    let bgColor = TinyColorParser.uiColor(fromHex: config.backgroundColor, fallback: .white)
    if ownsSessionView {
      session.hostView.backgroundColor = bgColor
    }
    pushPagePropsToFlutter()
  }

  func setPullDownRefreshing(_ active: Bool) {
    guard !destroyed else { return }
    pullDownRefreshing = active
    refreshSeq &+= 1
    if refreshSeq == 0 { refreshSeq = 1 }
    pushPagePropsToFlutter()
  }

  func scrollTo(scrollTop: Double?, durationMs: Int, selector: String?, offsetTop: Double) {
    guard !destroyed else { return }
    var targetTop = scrollTop ?? 0
    if let selector, !selector.isEmpty,
       let targetNodeId = findNodeId(matchingSelector: selector) {
      let measured = gateway.measure(ids: [targetNodeId])
      if let rect = measured[targetNodeId] as? [String: Any],
         let top = (rect["top"] as? NSNumber)?.doubleValue {
        targetTop = max(0, currentPageScrollTop + top + offsetTop)
      }
    }
    lastScrollToTop = Float(max(0, targetTop))
    lastScrollToDurationMs = UInt32(max(0, durationMs))
    scrollToSeq &+= 1
    if scrollToSeq == 0 { scrollToSeq = 1 }
    pushPagePropsToFlutter()
  }

  private func pushPagePropsToFlutter() {
    let bg = TinyColorParser.rgbaBytes(fromHex: pageConfig.backgroundColor)
    let bgTop = TinyColorParser.rgbaBytes(fromHex: pageConfig.backgroundColorTop, fallback: bg)
    let bgBottom = TinyColorParser.rgbaBytes(fromHex: pageConfig.backgroundColorBottom, fallback: bg)
    let textStyleByte: UInt8 = pageConfig.backgroundTextStyle == "light" ? 1 : 0
    var flags: UInt8 = 0
    if pageConfig.disableScroll { flags |= 1 }
    if pageConfig.enablePullDownRefresh { flags |= 2 }
    if pullDownRefreshing { flags |= 4 }

    var data = Data(capacity: 47)
    // Header: TSRO, version=1 (u16 LE), reserved=0 (u16 LE), op_count=1 (u32 LE)
    data.append(contentsOf: [0x54, 0x53, 0x52, 0x4F])
    appendLE(&data, UInt16(1))
    appendLE(&data, UInt16(0))
    appendLE(&data, UInt32(1))
    // OpCode: SetPageProps = 0x53
    data.append(0x53)
    data.append(contentsOf: [bg.0, bg.1, bg.2, bg.3])
    data.append(contentsOf: [bgTop.0, bgTop.1, bgTop.2, bgTop.3])
    data.append(contentsOf: [bgBottom.0, bgBottom.1, bgBottom.2, bgBottom.3])
    data.append(textStyleByte)
    data.append(flags)
    appendLE(&data, Float(pageConfig.onReachBottomDistance).bitPattern)
    appendLE(&data, lastScrollToTop.bitPattern)
    appendLE(&data, lastScrollToDurationMs)
    appendLE(&data, scrollToSeq)
    appendLE(&data, refreshSeq)
    gateway.enqueueRenderOps(data: data)
  }

  private func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
    var le = value.littleEndian
    withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
  }

  private func findNodeId(matchingSelector raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, let root = gateway.inspectTree() else { return nil }
    let targetDomId: String? = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : nil
    let targetClass: String? = trimmed.hasPrefix(".") ? String(trimmed.dropFirst()) : nil
    return searchTree(root, domId: targetDomId, className: targetClass)
  }

  private func searchTree(_ node: Any, domId: String?, className: String?) -> String? {
    guard let dict = node as? [String: Any] else { return nil }
    if let nodeId = dict["id"] as? String {
      if let domId, (dict["domId"] as? String) == domId {
        return nodeId
      }
      if let className, let classes = dict["classes"] as? [String], classes.contains(className) {
        return nodeId
      }
    }
    if let children = dict["children"] as? [Any] {
      for child in children {
        if let found = searchTree(child, domId: domId, className: className) {
          return found
        }
      }
    }
    return nil
  }

  func sharesRenderHost(with other: any TinyRenderSurface) -> Bool {
    guard let otherSkyline = other as? SkylineRenderSurface else { return false }
    return session === otherSkyline.session
  }

  func presentSharedHost(in container: UIView) {
    let hostRoot = session.hostView.superview ?? session.hostView
    hostRoot.frame = container.bounds
    hostRoot.transform = .identity
    hostRoot.alpha = 1
    hostRoot.isHidden = false
    container.bringSubviewToFront(hostRoot)
  }

  func setVisible(_ visible: Bool) {
    session.setPageVisible(numericPageId, visible: visible)
  }

  func destroy() {
    guard !destroyed else { return }
    destroyed = true
    touchController.dispose()
    canvasRenderer.dispose()
    session.detachPage(numericPageId: numericPageId, animated: true)
    SkylineEnginePool.shared.unregisterPageRoute(pageId: pageId)
    if !ownsSessionView {
      view.removeFromSuperview()
    }
    onReady = nil
    onFrame = nil
    onError = nil
    onRequestNavigateBack = nil
  }

  /// Programmatic hit-test exposed internally for SwiftPM XCTest verification.
  func hitTestPoint(_ point: CGPoint) -> [String: Any]? {
    gateway.hitTest(point: point)
  }

  func handleNativeEvent(
    windowId: UInt32,
    numericPageId: UInt32,
    numericNodeId: UInt32,
    eventKind: UInt32,
    payloadData: Data
  ) {
    guard !destroyed, windowId == self.windowId, numericPageId == self.numericPageId else { return }
    eventTranslator.translate(
      windowId: windowId,
      numericNodeId: numericNodeId,
      eventKind: eventKind,
      payloadData: payloadData
    )
  }
}
