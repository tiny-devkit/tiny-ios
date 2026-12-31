import Foundation
import JavaScriptCore
import tiny_host_core_ffiFFI

/// Installs Skyline Worklet & direct Skyline Composed-backend host bindings into
/// the mini-program `ServiceEngine` `JSContext`, keeping `ServiceEngine` free of
/// direct `tiny_host_core_ffiFFI` imports.
@MainActor
enum SkylineServiceBridge {
  static func install(in context: JSContext) {
    installWorkletGlobals(in: context)
    installSkylineBackendGlobals(in: context)
  }

  private static func installWorkletGlobals(in context: JSContext) {
    let createShared: @convention(block) (String) -> UInt32 = { initialJson in
      SkylineWorkletGateway.createShared(initialJson: initialJson)
    }
    let getShared: @convention(block) (UInt32) -> String = { sharedId in
      SkylineWorkletGateway.getSharedJson(sharedId: sharedId)
    }
    let setShared: @convention(block) (UInt32, String) -> Void = { sharedId, valueJson in
      SkylineWorkletGateway.setShared(sharedId: sharedId, valueJson: valueJson)
    }
    let startAnim: @convention(block) (UInt32, String) -> Void = { sharedId, specJson in
      SkylineWorkletGateway.startAnimation(sharedId: sharedId, specJson: specJson)
    }
    let cancelAnim: @convention(block) (UInt32) -> Void = { sharedId in
      SkylineWorkletGateway.cancelAnimation(sharedId: sharedId)
    }
    let resolveRoute: (String) -> (windowId: UInt32, numericPageId: UInt32)? = { pageId in
      if let route = SkylineEnginePool.shared.resolvePageRoute(pageId: pageId) {
        return (route.windowId, route.numericPageId)
      }
      if let numeric = UInt32(pageId), numeric > 0 {
        let winId = tiny_skyline_latest_window_id()
        if winId != 0 { return (winId, numeric) }
      }
      return nil
    }
    let registerMapper: @convention(block) (String, String, [NSNumber], NSNumber, String, String) -> UInt32 = {
      pageId, nodeStrId, depsNums, hashNum, asString, closureJson in
      guard let route = resolveRoute(pageId) else { return 0 }
      return SkylineWorkletGateway.registerMapper(
        windowId: route.windowId,
        numericPageId: route.numericPageId,
        nodeStrId: nodeStrId,
        deps: depsNums.map { $0.uint32Value },
        workletHash: hashNum.uint64Value,
        asString: asString,
        closureJson: closureJson
      )
    }
    let unregisterMapper: @convention(block) (UInt32) -> Void = { mapperId in
      SkylineWorkletGateway.unregisterMapper(mapperId: mapperId)
    }
    let registerEventBinding: @convention(block) (String, String, String, NSNumber, String, String) -> Void = {
      pageId, nodeStrId, eventName, hashNum, asString, closureJson in
      guard let route = resolveRoute(pageId) else { return }
      SkylineWorkletGateway.registerEventBinding(
        windowId: route.windowId,
        numericPageId: route.numericPageId,
        nodeStrId: nodeStrId,
        eventName: eventName,
        workletHash: hashNum.uint64Value,
        asString: asString,
        closureJson: closureJson
      )
    }
    let unregisterEventBinding: @convention(block) (String, String, String) -> Void = {
      pageId, nodeStrId, eventName in
      guard let route = resolveRoute(pageId) else { return }
      SkylineWorkletGateway.unregisterEventBinding(
        windowId: route.windowId,
        numericPageId: route.numericPageId,
        nodeStrId: nodeStrId,
        eventName: eventName
      )
    }

    context.setObject(createShared, forKeyedSubscript: "__tinyWorkletCreateShared" as NSString)
    context.setObject(getShared, forKeyedSubscript: "__tinyWorkletGetShared" as NSString)
    context.setObject(setShared, forKeyedSubscript: "__tinyWorkletSetShared" as NSString)
    context.setObject(startAnim, forKeyedSubscript: "__tinyWorkletStartAnim" as NSString)
    context.setObject(cancelAnim, forKeyedSubscript: "__tinyWorkletCancelAnim" as NSString)
    context.setObject(registerMapper, forKeyedSubscript: "__tinyWorkletRegisterMapper" as NSString)
    context.setObject(unregisterMapper, forKeyedSubscript: "__tinyWorkletUnregisterMapper" as NSString)
    context.setObject(registerEventBinding, forKeyedSubscript: "__tinyWorkletRegisterEventBinding" as NSString)
    context.setObject(unregisterEventBinding, forKeyedSubscript: "__tinyWorkletUnregisterEventBinding" as NSString)
  }

  private static func installSkylineBackendGlobals(in context: JSContext) {
    // Zero-JSON TypedArray pointer handoff via JavaScriptCore C API (ADR-0037 Phase 2B).
    let applyOpsBinary: @convention(block) (String, JSValue) -> Void = { pageId, jsBytes in
      guard let ctxRef = jsBytes.context?.jsGlobalContextRef,
            let valRef = jsBytes.jsValueRef
      else { return }
      var exc: JSValueRef?
      guard let objRef = JSValueToObject(ctxRef, valRef, &exc), exc == nil else { return }
      let byteLen = JSObjectGetTypedArrayByteLength(ctxRef, objRef, &exc)
      guard exc == nil, byteLen > 0 else { return }
      let byteOffset = JSObjectGetTypedArrayByteOffset(ctxRef, objRef, &exc)
      guard exc == nil, let basePtr = JSObjectGetTypedArrayBytesPtr(ctxRef, objRef, &exc), exc == nil else {
        return
      }
      let slicePtr = basePtr.advanced(by: byteOffset)
      if let route = SkylineEnginePool.shared.resolvePageRoute(pageId: pageId) {
        // Hot path: zero-copy direct pointer into Rust `tiny_skyline_page_apply_ops_binary`.
        _ = tiny_skyline_page_apply_ops_binary(
          route.windowId,
          route.numericPageId,
          slicePtr.assumingMemoryBound(to: UInt8.self),
          byteLen
        )
      } else {
        // Pre-mount queue: copy only when page surface has not attached yet.
        SkylineEnginePool.shared.applyOrQueueOpsBinary(
          pageId: pageId,
          tsnoData: Data(bytes: slicePtr, count: byteLen)
        )
      }
    }
    let clearStyles: @convention(block) (String) -> Void = { pageId in
      guard let route = SkylineEnginePool.shared.resolvePageRoute(pageId: pageId) else { return }
      _ = tiny_skyline_page_clear_style_sheets(route.windowId, route.numericPageId)
    }
    let appendStyle: @convention(block) (String, String, String, UInt32) -> Void = { pageId, stylePath, content, scopeId in
      guard let route = SkylineEnginePool.shared.resolvePageRoute(pageId: pageId) else { return }
      skylineWithUtf8Bytes(stylePath) { pPtr, pLen in
        skylineWithUtf8Bytes(content) { cPtr, cLen in
          _ = tiny_skyline_page_append_source_stylesheet(
            route.windowId, route.numericPageId, pPtr, pLen, cPtr, cLen, scopeId
          )
        }
      }
    }
    let flushPage: @convention(block) (String) -> Void = { _ in
      // `tiny_skyline_page_apply_ops_binary` already triggers the thread-safe
      // `NativeCallable.listener` `schedule_frame` callback.
    }

    context.setObject(applyOpsBinary, forKeyedSubscript: "__tinySkylineApplyOpsBinary" as NSString)
    context.setObject(clearStyles, forKeyedSubscript: "__tinySkylineClearStyles" as NSString)
    context.setObject(appendStyle, forKeyedSubscript: "__tinySkylineAppendStyle" as NSString)
    context.setObject(flushPage, forKeyedSubscript: "__tinySkylineFlush" as NSString)
  }
}
