import Foundation
import UIKit
import WebKit

/// One native render surface: a standalone WKWebView for a single page.
///
/// The Rust HostCore owns the render Bridge; this class only transfers frames
/// between the HostCore and `render.html`.
@MainActor
final class NativeRenderSurface: NSObject, TinyRenderSurface, WKScriptMessageHandler, WKNavigationDelegate {
  let pageId: String
  let appId: String
  let runtimeRoot: URL
  let appRoot: URL
  let templatesSource: String?
  let view = UIView()
  let rendererKind = "webview"
  let sameLayerHost = NativeSameLayerHost()
  private(set) var webView: WKWebView!

  var onReady: (() -> Void)?
  var onFrame: ((String) -> Void)?
  var onError: ((String) -> Void)?
  var onRequestNavigateBack: (() -> Void)?
  private var ready = false
  private var pendingFrames: [String] = []
  private var pendingHostEvents: [[String: Any]] = []
  private var pageConfig = PageShellConfig()
  private let refreshHeaderView = TinyPullDownRefreshHeaderView()
  private var topOverscrollBackdrop: UIView?
  private var scrollOffsetObservation: NSKeyValueObservation?
  private var isPullDownRefreshing = false
  private var isGesturePullDownRefreshing = false
  private var isProgrammaticPullDownRefreshing = false
  private var pullDownEventSeq = 0

  init(
    pageId: String,
    appId: String,
    runtimeRoot: URL,
    appRoot: URL,
    templatesSource: String? = nil
  ) {
    self.pageId = pageId
    self.appId = appId
    self.runtimeRoot = runtimeRoot
    self.appRoot = appRoot
    self.templatesSource = templatesSource
    super.init()
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.defaultWebpagePreferences.allowsContentJavaScript = true
    configuration.setURLSchemeHandler(
      TinySchemeHandler(runtimeRoot: runtimeRoot, appRoot: appRoot),
      forURLScheme: "tinyapp"
    )
    configuration.userContentController.add(self, name: "tinyRender")
    configuration.userContentController.addUserScript(WKUserScript(
      source: """
      (() => {
        const report = (message) => {
          try {
            window.webkit?.messageHandlers?.tinyRender?.postMessage({ type: 'error', message: String(message) })
          } catch (_) {}
        }
        window.addEventListener('error', (event) => report(event.message))
        window.addEventListener('unhandledrejection', (event) => report(event.reason))
      })()
      """,
      injectionTime: .atDocumentStart,
      forMainFrameOnly: true
    ))
    if let templatesSource,
       let literal = Self.javascriptStringLiteral(templatesSource) {
      configuration.userContentController.addUserScript(WKUserScript(
        source: """
        (() => {
          Object.defineProperty(window, '__TINY_NATIVE_TEMPLATES_SOURCE__', {
            value: \(literal),
            configurable: true,
          })
        })()
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: true
      ))
    }
    let webView = NativeSameLayerWebView(frame: .zero, configuration: configuration)
    // Host chrome may follow a dark navigation style, but the mini-program
    // WebView itself is currently a light-theme page.
    webView.overrideUserInterfaceStyle = .light
    webView.backgroundColor = .white
    webView.isOpaque = false
    webView.scrollView.backgroundColor = .white
    webView.scrollView.alwaysBounceHorizontal = false
    webView.scrollView.contentInsetAdjustmentBehavior = .never
    webView.navigationDelegate = self
    self.webView = webView
    view.backgroundColor = .clear
    view.clipsToBounds = true
    webView.frame = view.bounds
    webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(webView)
    refreshHeaderView.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 0)
    refreshHeaderView.autoresizingMask = [.flexibleWidth]
    view.addSubview(refreshHeaderView)

    webView.scrollView.panGestureRecognizer.addTarget(
      self,
      action: #selector(handleScrollViewPan(_:))
    )
    scrollOffsetObservation = webView.scrollView.observe(
      \.contentOffset,
      options: [.new]
    ) { [weak self] _, _ in
      MainActor.assumeIsolated {
        self?.updatePullDownHeaderForScrollOffset()
      }
    }

    var components = URLComponents()
    components.scheme = "tinyapp"
    components.host = "app"
    components.path = "/www/render.html"
    components.queryItems = [
      URLQueryItem(name: "app", value: appId),
      URLQueryItem(name: "pageId", value: pageId),
    ]
    if let url = components.url {
      HostDebug.log("native render load \(url.absoluteString)")
      webView.load(URLRequest(url: url))
    }
  }

  func receive(frame: String) {
    guard ready else {
      pendingFrames.append(frame)
      return
    }
    // Call the Objective-C selector directly instead of the Swift overlay: on
    // Xcode 16.4 with iOS < 18.4 deployment targets, the overlay strongly links
    // `/usr/lib/swift/libswiftWebKit.dylib` via `$ld$previous$`, which fails to
    // dlopen on the iOS 18.5 simulator runtime where that dylib was removed.
    webView.__callAsyncJavaScript(
      "window.__tinyRenderReceive(frame)",
      arguments: ["frame": frame],
      inFrame: nil,
      in: .page
    ) { _, error in
      if let error {
        print("[tiny native render] frame delivery failed: \(error.localizedDescription)")
      }
    }
  }

  func receiveCanvas(payload: String) {
    webView.__callAsyncJavaScript(
      "window.__tinyNativeCanvasCommand(payload)",
      arguments: ["payload": payload],
      inFrame: nil,
      in: .page
    ) { _, error in
      if let error {
        print("[tiny native canvas] command delivery failed: \(error.localizedDescription)")
      }
    }
  }

  /// Deliver a host-owned event into the page render WebView.
  func sendHostEvent(name: String, payload: [String: Any] = [:]) {
    let event: [String: Any] = ["name": name, "payload": payload]
    guard ready else {
      pendingHostEvents.append(event)
      return
    }
    deliverHostEvent(event)
  }

  func setVisible(_ visible: Bool) {
    view.isHidden = !visible
    view.alpha = visible ? 1 : 0
    if !visible {
      sameLayerHost.detachAll()
    }
  }

  func dismissKeyboard() {
    webView.endEditing(true)
  }

  func applyPageConfig(_ config: PageShellConfig) {
    pageConfig = config
    webView.scrollView.isScrollEnabled = !config.disableScroll
    webView.scrollView.bounces = !config.disableScroll
    webView.scrollView.alwaysBounceVertical = config.enablePullDownRefresh && !config.disableScroll

    let bgColor = TinyColorParser.uiColor(fromHex: config.backgroundColor, fallback: .white)
    let topColor = TinyColorParser.uiColor(fromHex: config.backgroundColorTop, fallback: bgColor)
    let bottomColor = TinyColorParser.uiColor(fromHex: config.backgroundColorBottom, fallback: bgColor)
    view.backgroundColor = bgColor
    webView.backgroundColor = .white
    webView.scrollView.backgroundColor = bottomColor

    if config.backgroundColorTop.lowercased() != config.backgroundColorBottom.lowercased() {
      let backdrop = topOverscrollBackdrop ?? {
        let v = UIView(frame: CGRect(x: 0, y: -1200, width: max(webView.bounds.width, 1024), height: 1200))
        v.autoresizingMask = [.flexibleWidth]
        v.isUserInteractionEnabled = false
        webView.scrollView.insertSubview(v, at: 0)
        topOverscrollBackdrop = v
        return v
      }()
      backdrop.backgroundColor = topColor
      backdrop.isHidden = false
    } else {
      topOverscrollBackdrop?.isHidden = true
    }

    let lightDots = config.backgroundTextStyle.lowercased() == "light"
    refreshHeaderView.configure(backdropColor: topColor, lightDots: lightDots)
    if !config.enablePullDownRefresh || config.disableScroll {
      setPullDownRefreshing(false)
    }

    sendHostEvent(name: "pageBehavior", payload: [
      "enablePullDownRefresh": config.enablePullDownRefresh,
      "onReachBottomDistance": Double(config.onReachBottomDistance),
      "disableScroll": config.disableScroll,
      "backgroundColor": config.backgroundColor,
      "nativePullDownRefresh": true,
    ])
    sendHostEvent(name: "pageBackground", payload: [
      "backgroundColor": config.backgroundColor,
      "backgroundColorTop": config.backgroundColorTop,
      "backgroundColorBottom": config.backgroundColorBottom,
      "backgroundTextStyle": config.backgroundTextStyle,
    ])
  }

  func setPullDownRefreshing(_ active: Bool) {
    if active {
      guard pageConfig.enablePullDownRefresh && !pageConfig.disableScroll else { return }
      if isPullDownRefreshing { return }
      isPullDownRefreshing = true
      isProgrammaticPullDownRefreshing = true
      isGesturePullDownRefreshing = false
      let threshold = TinyPullDownRefreshHeaderView.threshold
      refreshHeaderView.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: threshold)
      refreshHeaderView.update(pullHeight: threshold, refreshing: true)
      view.bringSubviewToFront(refreshHeaderView)
      // Match WeChat iOS: slide the WebView down in place to reveal the 3-dot
      // refresh header without scrolling the document back to top.
      UIView.animate(
        withDuration: 0.25,
        delay: 0,
        options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
      ) {
        self.webView.transform = CGAffineTransform(translationX: 0, y: threshold)
      }
      return
    }

    guard isPullDownRefreshing || isGesturePullDownRefreshing || isProgrammaticPullDownRefreshing else {
      return
    }
    let wasProgrammatic = isProgrammaticPullDownRefreshing
    let wasGesture = isGesturePullDownRefreshing
    isPullDownRefreshing = false
    isProgrammaticPullDownRefreshing = false
    isGesturePullDownRefreshing = false

    if wasProgrammatic {
      UIView.animate(
        withDuration: 0.25,
        delay: 0,
        options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction],
        animations: {
          self.webView.transform = .identity
          self.refreshHeaderView.frame = CGRect(x: 0, y: 0, width: self.view.bounds.width, height: 0)
        },
        completion: { _ in
          if !self.isPullDownRefreshing {
            self.refreshHeaderView.update(pullHeight: 0, refreshing: false)
          }
        }
      )
    } else if wasGesture {
      UIView.animate(
        withDuration: 0.25,
        delay: 0,
        options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction],
        animations: {
          var inset = self.webView.scrollView.contentInset
          inset.top = 0
          self.webView.scrollView.contentInset = inset
          if self.webView.scrollView.contentOffset.y < 0 {
            self.webView.scrollView.contentOffset.y = 0
          }
        },
        completion: { _ in
          if !self.isPullDownRefreshing {
            self.updatePullDownHeaderForScrollOffset()
          }
        }
      )
    } else {
      refreshHeaderView.update(pullHeight: 0, refreshing: false)
    }
  }

  private func updatePullDownHeaderForScrollOffset() {
    guard !isProgrammaticPullDownRefreshing else { return }
    guard pageConfig.enablePullDownRefresh && !pageConfig.disableScroll else {
      refreshHeaderView.update(pullHeight: 0, refreshing: false)
      return
    }
    let pull = max(0, -webView.scrollView.contentOffset.y)
    refreshHeaderView.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: pull)
    refreshHeaderView.update(pullHeight: pull, refreshing: isGesturePullDownRefreshing)
    if pull > 0.5 {
      view.bringSubviewToFront(refreshHeaderView)
    }
  }

  @objc private func handleScrollViewPan(_ gesture: UIPanGestureRecognizer) {
    guard pageConfig.enablePullDownRefresh && !pageConfig.disableScroll else { return }
    guard !isPullDownRefreshing else { return }
    guard gesture.state == .ended || gesture.state == .cancelled else { return }
    let pull = -webView.scrollView.contentOffset.y
    guard pull >= TinyPullDownRefreshHeaderView.threshold else { return }

    isPullDownRefreshing = true
    isGesturePullDownRefreshing = true
    isProgrammaticPullDownRefreshing = false
    let threshold = TinyPullDownRefreshHeaderView.threshold
    var inset = webView.scrollView.contentInset
    inset.top = threshold
    webView.scrollView.contentInset = inset
    refreshHeaderView.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: max(pull, threshold))
    refreshHeaderView.update(pullHeight: max(pull, threshold), refreshing: true)
    view.bringSubviewToFront(refreshHeaderView)
    emitPullDownRefreshEvent()
  }

  func scrollTo(scrollTop: Double?, durationMs: Int, selector: String?, offsetTop: Double) {
    var payload: [String: Any] = [
      "duration": max(0, durationMs),
      "offsetTop": offsetTop,
    ]
    if let scrollTop { payload["scrollTop"] = scrollTop }
    if let selector, !selector.isEmpty { payload["selector"] = selector }
    sendHostEvent(name: "pageScrollTo", payload: payload)
  }

  private func emitPullDownRefreshEvent() {
    pullDownEventSeq += 1
    let frame: [String: Any] = [
      "protocolVersion": 1,
      "messages": [[
        "protocolVersion": 1,
        "messageId": "ios-pdr-\(pageId)-\(pullDownEventSeq)",
        "kind": "event",
        "domain": "page",
        "method": "pullDownRefresh",
        "source": "render",
        "target": "host",
        "pageId": pageId,
        "payload": [:],
        "timestamp": UInt64(Date().timeIntervalSince1970 * 1000),
      ]],
    ]
    if let data = try? JSONSerialization.data(withJSONObject: frame),
       let json = String(data: data, encoding: .utf8) {
      onFrame?(json)
    }
  }

  func destroy() {
    scrollOffsetObservation?.invalidate()
    scrollOffsetObservation = nil
    webView.scrollView.panGestureRecognizer.removeTarget(
      self,
      action: #selector(handleScrollViewPan(_:))
    )
    refreshHeaderView.releaseResources()
    refreshHeaderView.removeFromSuperview()
    topOverscrollBackdrop?.removeFromSuperview()
    topOverscrollBackdrop = nil
    sameLayerHost.detachAll()
    webView.configuration.userContentController.removeScriptMessageHandler(forName: "tinyRender")
    webView.stopLoading()
    webView.removeFromSuperview()
    view.removeFromSuperview()
    onReady = nil
    onFrame = nil
    ready = false
    pendingFrames.removeAll()
    pendingHostEvents.removeAll()
  }

  func userContentController(
    _ userContentController: WKUserContentController,
    didReceive message: WKScriptMessage
  ) {
    guard message.name == "tinyRender", let body = message.body as? [String: Any] else { return }
    switch body["type"] as? String {
    case "ready":
      ready = true
      flushPendingFrames()
      flushPendingHostEvents()
      onReady?()
    case "frame":
      if let frame = body["frame"] as? String {
        onFrame?(frame)
      }
    case "error":
      onError?(body["message"] as? String ?? "native render error")
    default:
      break
    }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    HostDebug.log("native render didFinish \(webView.url?.absoluteString ?? "?")")
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    HostDebug.log("native render provisional failure \(error.localizedDescription)")
    onError?("render navigation failed: \(error.localizedDescription)")
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    HostDebug.log("native render failure \(error.localizedDescription)")
    onError?("render navigation failed: \(error.localizedDescription)")
  }

  private func flushPendingFrames() {
    let frames = pendingFrames
    pendingFrames.removeAll()
    for frame in frames {
      receive(frame: frame)
    }
  }

  private func flushPendingHostEvents() {
    let events = pendingHostEvents
    pendingHostEvents.removeAll()
    for event in events {
      deliverHostEvent(event)
    }
  }

  private func deliverHostEvent(_ event: [String: Any]) {
    webView.__callAsyncJavaScript(
      "window.__tinyRenderHostEvent?.(event)",
      arguments: ["event": event],
      inFrame: nil,
      in: .page
    ) { _, error in
      if let error {
        print("[tiny native render] host event delivery failed: \(error.localizedDescription)")
      }
    }
  }

  private static func javascriptStringLiteral(_ value: String) -> String? {
    guard
      let data = try? JSONSerialization.data(
        withJSONObject: value,
        options: [.fragmentsAllowed]
      )
    else {
      return nil
    }
    return String(data: data, encoding: .utf8)
  }
}
