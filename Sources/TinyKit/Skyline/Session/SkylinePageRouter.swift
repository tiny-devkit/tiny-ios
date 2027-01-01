import Foundation
import tiny_host_core_ffiFFI

/// Thread-safe `pageId -> (windowId, numericPageId)` routing and pre-mount binary TSNO
/// queue shared between the JSCore service queue and the main UI actor.
final class SkylinePageRouter: @unchecked Sendable {
  private let lock = NSLock()
  private var pageLookup: [String: (windowId: UInt32, numericPageId: UInt32)] = [:]
  private var pendingOpsByPage: [String: [Data]] = [:]

  func register(pageId: String, windowId: UInt32, numericPageId: UInt32) {
    // Drain all pre-mount TSNO batches in strict FIFO order BEFORE publishing
    // `pageLookup[pageId]`. Because `ServiceEngine` runs on a background serial
    // queue, publishing the route before draining would let a concurrent patch
    // (such as `<nav-bar>` `attached()` `setData({ statusBarHeight })`) apply
    // before the queued `CreateElement` batch and get dropped or overwritten.
    lock.lock()
    while true {
      let queued = pendingOpsByPage.removeValue(forKey: pageId) ?? []
      if queued.isEmpty {
        pageLookup[pageId] = (windowId, numericPageId)
        lock.unlock()
        return
      }
      lock.unlock()
      for tsnoData in queued {
        applyOpsBinary(windowId: windowId, numericPageId: numericPageId, tsnoData: tsnoData)
      }
      lock.lock()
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

  func applyOrQueueOpsBinary(pageId: String, bytes: UnsafePointer<UInt8>, count: Int) {
    lock.lock()
    let route = pageLookup[pageId]
    if route == nil {
      pendingOpsByPage[pageId, default: []].append(Data(bytes: bytes, count: count))
    }
    lock.unlock()

    if let route {
      _ = tiny_skyline_page_apply_ops_binary(route.windowId, route.numericPageId, bytes, count)
    }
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
