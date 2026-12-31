import type { NativeWorkletHost } from '@tiny-devkit/manifest'
import type { SkylineNativeBackend } from '@tiny-devkit/runtime'
import type { HostGlobal } from './transport'

export function createIosNativeWorkletHost(host: HostGlobal): NativeWorkletHost | undefined {
  if (typeof host.__tinyWorkletCreateShared !== 'function') return undefined
  return {
    createShared(initialValue) {
      return Number(host.__tinyWorkletCreateShared?.(JSON.stringify(initialValue ?? 0)) ?? 0)
    },
    getShared(sharedId) {
      const raw = host.__tinyWorkletGetShared?.(sharedId)
      if (!raw) return 0
      try {
        return JSON.parse(raw)
      } catch {
        return 0
      }
    },
    setShared(sharedId, value) {
      host.__tinyWorkletSetShared?.(sharedId, JSON.stringify(value ?? null))
    },
    startAnimation(sharedId, spec) {
      host.__tinyWorkletStartAnim?.(sharedId, JSON.stringify(spec))
    },
    cancelAnimation(sharedId) {
      host.__tinyWorkletCancelAnim?.(sharedId)
    },
    registerStyleMapper(params) {
      return Number(host.__tinyWorkletRegisterMapper?.(
        params.pageId,
        params.nodeId,
        params.deps,
        params.workletHash,
        params.asString,
        params.closureJson,
      ) ?? 0)
    },
    unregisterStyleMapper(mapperId) {
      host.__tinyWorkletUnregisterMapper?.(mapperId)
    },
    registerEventBinding(params) {
      host.__tinyWorkletRegisterEventBinding?.(
        params.pageId,
        params.nodeId,
        params.eventName,
        params.workletHash,
        params.asString,
        params.closureJson,
      )
    },
    unregisterEventBinding(params) {
      host.__tinyWorkletUnregisterEventBinding?.(
        params.pageId,
        params.nodeId,
        params.eventName,
      )
    },
  }
}

export function createIosSkylineNativeBackend(host: HostGlobal): SkylineNativeBackend | undefined {
  if (typeof host.__tinySkylineApplyOpsBinary !== 'function') return undefined
  return {
    ensurePage() {},
    destroyPage() {},
    clearStyleSheets(pageId) {
      host.__tinySkylineClearStyles?.(pageId)
    },
    appendSourceStylesheet(pageId, stylePath, content, scopeId = 0) {
      host.__tinySkylineAppendStyle?.(pageId, stylePath, content, scopeId)
    },
    applyOperationsBinary(pageId, tsnoBytes) {
      host.__tinySkylineApplyOpsBinary?.(pageId, tsnoBytes)
    },
    flush(pageId) {
      host.__tinySkylineFlush?.(pageId)
    },
  }
}
