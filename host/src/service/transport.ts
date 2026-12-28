import type { Transport, TransportFrame } from '@tiny-devkit/bridge'
import { answerSyncFrame } from './sync-frame'

export type HostGlobal = Record<string, any>

export type InjectedSyncHost = {
  call(domain: string, method: string, payload: Record<string, unknown>): unknown
}

const globalEval: (source: string) => unknown = eval

export function errorText(error: unknown): string {
  if (error instanceof Error) return error.stack || error.message
  return String(error)
}

export function reportError(message: string): void {
  const host = globalThis as unknown as HostGlobal
  try {
    host.__tinyError?.(message)
  } catch {
    // Host reporting is best effort.
  }
}

export function evaluateSource(source: string, name: string): void {
  try {
    globalEval(source)
  } catch (error) {
    const message = `${name}: ${errorText(error)}`
    reportError(message)
    throw error
  }
}

function bytesToBase64(bytes: Uint8Array): string {
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
  let out = ''
  for (let i = 0; i < bytes.length; i += 3) {
    const a = bytes[i]!
    const b = i + 1 < bytes.length ? bytes[i + 1]! : 0
    const c = i + 2 < bytes.length ? bytes[i + 2]! : 0
    const n = (a << 16) | (b << 8) | c
    out += alphabet[(n >> 18) & 63]!
    out += alphabet[(n >> 12) & 63]!
    out += i + 1 < bytes.length ? alphabet[(n >> 6) & 63]! : '='
    out += i + 2 < bytes.length ? alphabet[n & 63]! : '='
  }
  return out
}

function serializeNativeFrame(frame: TransportFrame): string {
  if (!frame.attachments || frame.attachments.length === 0) {
    return JSON.stringify(frame)
  }
  const encoded = frame.attachments.map(bytesToBase64)
  const messages = frame.messages.map((message) => {
    if (
      message.payload
      && typeof message.payload === 'object'
      && !Array.isArray(message.payload)
      && 'nodeOpsAttachment' in (message.payload as Record<string, unknown>)
    ) {
      return {
        ...message,
        payload: {
          ...(message.payload as Record<string, unknown>),
          _tsnoB64: encoded,
        },
      }
    }
    return message
  })
  return JSON.stringify({ protocolVersion: frame.protocolVersion, messages })
}

export function createNativeTransport(host: HostGlobal): Transport {
  let listener: ((frame: TransportFrame) => void) | undefined
  const pending: string[] = []

  host.__tinyReceiveFrame = (raw: string) => {
    if (!listener) {
      pending.push(raw)
      return
    }
    try {
      listener(JSON.parse(raw) as TransportFrame)
    } catch (error) {
      reportError(`service frame: ${errorText(error)}`)
    }
  }

  return {
    send(frame) {
      if (typeof host.__tinySend !== 'function') {
        throw new Error('The native service bridge is not installed')
      }
      host.__tinySend(serializeNativeFrame(frame))
    },
    close() {
      listener = undefined
    },
    onFrame(next) {
      listener = next
      while (pending.length > 0) {
        const raw = pending.shift()!
        try {
          next(JSON.parse(raw) as TransportFrame)
        } catch (error) {
          reportError(`service frame: ${errorText(error)}`)
        }
      }
      return () => {
        if (listener === next) listener = undefined
      }
    },
    sendSync() {
      throw new Error('The native service transport has no synchronous path')
    },
  }
}

export function installNativeSyncHost(
  host: HostGlobal,
  transport: Transport,
  iosHost: HostGlobal,
): { readSystemInfo: () => HostGlobal } {
  const nativeSyncCall = host.__tinySyncHostCall as
    | ((method: string, payload: string) => string)
    | undefined
  const syncHost: InjectedSyncHost | undefined = typeof nativeSyncCall === 'function'
    ? {
        call: (domain, method, payload) => {
          if (domain !== 'api') throw new Error(`unsupported sync host domain: ${domain}`)
          const result = nativeSyncCall(method, JSON.stringify(payload ?? {}))
          if (result === undefined || result === null || result === 'null') return undefined
          const parsed = JSON.parse(result) as Record<string, unknown>
          if (parsed && typeof parsed === 'object' && 'error' in parsed) {
            throw new Error(String(parsed.error))
          }
          return parsed
        },
      }
    : undefined

  if (syncHost) {
    transport.sendSync = (frame) => answerSyncFrame(frame, (message) => {
      if (message.domain !== 'api') throw new Error(`unsupported sync domain: ${message.domain}`)
      return syncHost.call(
        message.domain,
        message.method,
        (message.payload ?? {}) as Record<string, unknown>,
      )
    })
  }

  const readSystemInfo = (): HostGlobal => {
    if (typeof nativeSyncCall === 'function') {
      try {
        const raw = nativeSyncCall('system.info', '{}')
        const parsed = raw ? JSON.parse(raw) : null
        if (parsed && typeof parsed === 'object') return parsed as HostGlobal
      } catch (error) {
        reportError(`system.info: ${errorText(error)}`)
      }
    }
    return (iosHost.system ?? {}) as HostGlobal
  }

  return { readSystemInfo }
}
