import Foundation
import WebKit

/// 1-slot prewarmed blank `WKWebView` pool for WebView pages (ADR-0037 Phase 3).
///
/// Only never-used blank render documents are pooled; destroyed pages are never
/// recycled back into the pool to guarantee zero listener/DOM/timer leakage.
@MainActor
final class BlankWebViewPool {
  struct WarmSlot {
    let webView: WKWebView
    let configuration: WKWebViewConfiguration
  }

  private var warmSlot: WarmSlot?
  private let factory: () -> WarmSlot

  init(factory: @escaping () -> WarmSlot) {
    self.factory = factory
  }

  /// Prewarm a single blank `WKWebView` slot if empty.
  func prewarm(renderURL: URL) {
    guard warmSlot == nil else { return }
    let slot = factory()
    slot.webView.load(URLRequest(url: renderURL))
    warmSlot = slot
  }

  /// Claim the prewarmed slot in O(1) and immediately schedule replenishment.
  func claim(replenishURL: URL?) -> WarmSlot? {
    guard let slot = warmSlot else { return nil }
    warmSlot = nil
    if let replenishURL {
      DispatchQueue.main.async { [weak self] in
        self?.prewarm(renderURL: replenishURL)
      }
    }
    return slot
  }

  func clear() {
    warmSlot?.webView.stopLoading()
    warmSlot = nil
  }
}
