import Foundation
import tiny_host_core_ffiFFI

/// Thread-safe `pageId -> (windowId, numericPageId)` routing and pre-mount binary TSNO
/// queue shared between the JSCore service queue and the main UI actor.
final class SkylinePageRouter: @unchecked Sendable {
  private let lock = NSLock()
  private var pageLookup: [String: (windowId: UInt32, numericPageId: UInt32)] = [:]
  private var pendingOpsByPage: [String: [Data]] = [:]

  func register(pageId: String, windowId: UInt32, numericPageId: UInt32) {
    let queued: [Data]
    lock.lock()
    pageLookup[pageId] = (windowId, numericPageId)
    queued = pendingOpsByPage.removeValue(forKey: pageId) ?? []
    lock.unlock()

    for tsnoData in queued {
      applyOpsBinary(windowId: windowId, numericPageId: numericPageId, tsnoData: tsnoData)
    }
  }

  func unregister(pageId: String) {
    lock.lock()
    pageLookup.removeValue(forKey: pageId)
    pendingOpsByPage.removeValue(forKey: pageId)
    lock.unlock()
  }

  func resolve(pageId: String) -> (windowId: UInt32, numericPageId: UInt32)? {
    lock.lock()
    let route = pageLookup[pageId]
    lock.unlock()
    return route
  }

  func activeWindowIds() -> [UInt32] {
    lock.lock()
    let ids = Array(Set(pageLookup.values.map(\.windowId)))
    lock.unlock()
    return ids
  }

  func applyOrQueueOpsBinary(pageId: String, tsnoData: Data) {
    lock.lock()
    let route = pageLookup[pageId]
    if route == nil {
      pendingOpsByPage[pageId, default: []].append(tsnoData)
    }
    lock.unlock()

    if let route {
      applyOpsBinary(windowId: route.windowId, numericPageId: route.numericPageId, tsnoData: tsnoData)
    }
  }

  private func applyOpsBinary(windowId: UInt32, numericPageId: UInt32, tsnoData: Data) {
    tsnoData.withUnsafeBytes { raw in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
      _ = tiny_skyline_page_apply_ops_binary(windowId, numericPageId, base, tsnoData.count)
    }
  }
}
