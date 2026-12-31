/**
 * Render-side WebGL 1.0 surface for the iOS WKWebView host.
 *
 * Replays recorded WebGL command batches from JavaScriptCore onto the real
 * `<canvas>` WebGLRenderingContext inside the page WebView.
 */

type EncodedBinary = {
  __b64: string
  type?: string
}

export type WebGLCommand = {
  type?: string
  pageId?: string
  canvasId?: string
  kind?: 'webgl'
  ops?: unknown[]
  width?: number
  height?: number
  present?: boolean
}

export type WebGLSurface = {
  canvas: HTMLCanvasElement
  gl: WebGLRenderingContext
  sized: boolean
  shaders: Map<number, WebGLShader>
  programs: Map<number, WebGLProgram>
  buffers: Map<number, WebGLBuffer>
  textures: Map<number, WebGLTexture>
  framebuffers: Map<number, WebGLFramebuffer>
  renderbuffers: Map<number, WebGLRenderbuffer>
  uniforms: Map<number, WebGLUniformLocation>
}

function decodeBinary(raw: unknown): ArrayBufferView | null {
  if (!raw || typeof raw !== 'object' || !('__b64' in raw)) return null
  const { __b64: b64, type } = raw as EncodedBinary
  const bin = atob(String(b64))
  const bytes = new Uint8Array(bin.length)
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i)
  const buf = bytes.buffer
  switch (type) {
    case 'Float32Array': return new Float32Array(buf)
    case 'Int8Array': return new Int8Array(buf)
    case 'Uint8ClampedArray': return new Uint8ClampedArray(buf)
    case 'Int16Array': return new Int16Array(buf)
    case 'Uint16Array': return new Uint16Array(buf)
    case 'Int32Array': return new Int32Array(buf)
    case 'Uint32Array': return new Uint32Array(buf)
    default: return bytes
  }
}

export function createWebGLSurface(
  canvas: HTMLCanvasElement,
  attrs?: Record<string, unknown>,
): WebGLSurface | null {
  const options: WebGLContextAttributes = {
    alpha: attrs?.alpha !== false,
    antialias: attrs?.antialias !== false,
    depth: attrs?.depth !== false,
    stencil: Boolean(attrs?.stencil),
    premultipliedAlpha: attrs?.premultipliedAlpha !== false,
    preserveDrawingBuffer: attrs?.preserveDrawingBuffer !== false,
  }
  const gl = (
    canvas.getContext('webgl', options)
    ?? canvas.getContext('experimental-webgl', options)
  ) as WebGLRenderingContext | null
  if (!gl) return null
  return {
    canvas,
    gl,
    sized: false,
    shaders: new Map(),
    programs: new Map(),
    buffers: new Map(),
    textures: new Map(),
    framebuffers: new Map(),
    renderbuffers: new Map(),
    uniforms: new Map(),
  }
}

function ensureSized(surface: WebGLSurface, widthRaw?: number, heightRaw?: number): void {
  const width = Math.max(1, Math.round(Number(widthRaw) || surface.canvas.clientWidth || 300))
  const height = Math.max(1, Math.round(Number(heightRaw) || surface.canvas.clientHeight || 150))
  if (surface.sized && surface.canvas.width === width && surface.canvas.height === height) return
  surface.canvas.width = width
  surface.canvas.height = height
  surface.sized = true
}

export function applyWebGLCommand(
  surface: WebGLSurface,
  command: WebGLCommand,
  images: Map<string, HTMLImageElement>,
  reportError?: (canvasId: string, code: number) => void,
): void {
  const { gl } = surface
  ensureSized(surface, command.width, command.height)

  const ops = command.ops ?? []
  for (const raw of ops) {
    if (!Array.isArray(raw) || raw.length === 0) continue
    const [name, ...args] = raw as [string, ...any[]]
    try {
      switch (name) {
        case 'init':
          ensureSized(surface, args[0], args[1])
          break
        case 'resize': {
          const width = Math.max(1, Math.round(Number(args[0]) || 0))
          const height = Math.max(1, Math.round(Number(args[1]) || 0))
          surface.canvas.width = width
          surface.canvas.height = height
          surface.sized = true
          break
        }
        case 'createShader': {
          const shader = gl.createShader(Number(args[1]))
          if (shader) surface.shaders.set(Number(args[0]), shader)
          break
        }
        case 'shaderSource': {
          const shader = surface.shaders.get(Number(args[0]))
          if (shader) gl.shaderSource(shader, String(args[1] ?? ''))
          break
        }
        case 'compileShader': {
          const shader = surface.shaders.get(Number(args[0]))
          if (shader) gl.compileShader(shader)
          break
        }
        case 'deleteShader': {
          const id = Number(args[0])
          const shader = surface.shaders.get(id)
          if (shader) gl.deleteShader(shader)
          surface.shaders.delete(id)
          break
        }
        case 'createProgram': {
          const program = gl.createProgram()
          if (program) surface.programs.set(Number(args[0]), program)
          break
        }
        case 'attachShader': {
          const program = surface.programs.get(Number(args[0]))
          const shader = surface.shaders.get(Number(args[1]))
          if (program && shader) gl.attachShader(program, shader)
          break
        }
        case 'detachShader': {
          const program = surface.programs.get(Number(args[0]))
          const shader = surface.shaders.get(Number(args[1]))
          if (program && shader) gl.detachShader(program, shader)
          break
        }
        case 'bindAttribLocation': {
          const program = surface.programs.get(Number(args[0]))
          if (program) gl.bindAttribLocation(program, Number(args[1]), String(args[2] ?? ''))
          break
        }
        case 'linkProgram': {
          const program = surface.programs.get(Number(args[0]))
          if (!program) break
          const bindings = args[1]
          if (bindings && typeof bindings === 'object') {
            for (const [attrName, loc] of Object.entries(bindings as Record<string, unknown>)) {
              const index = Number(loc)
              if (Number.isInteger(index) && index >= 0) {
                gl.bindAttribLocation(program, index, attrName)
              }
            }
          }
          gl.linkProgram(program)
          break
        }
        case 'useProgram': {
          const id = Number(args[0])
          gl.useProgram(id ? (surface.programs.get(id) ?? null) : null)
          break
        }
        case 'validateProgram': {
          const program = surface.programs.get(Number(args[0]))
          if (program) gl.validateProgram(program)
          break
        }
        case 'deleteProgram': {
          const id = Number(args[0])
          const program = surface.programs.get(id)
          if (program) gl.deleteProgram(program)
          surface.programs.delete(id)
          break
        }
        case 'cacheUniform': {
          const uniformId = Number(args[0])
          const program = surface.programs.get(Number(args[1]))
          const uniformName = String(args[2] ?? '')
          if (program && uniformName) {
            const loc = gl.getUniformLocation(program, uniformName)
            if (loc) surface.uniforms.set(uniformId, loc)
          }
          break
        }
        case 'createBuffer': {
          const buffer = gl.createBuffer()
          if (buffer) surface.buffers.set(Number(args[0]), buffer)
          break
        }
        case 'bindBuffer': {
          const id = Number(args[1])
          gl.bindBuffer(Number(args[0]), id ? (surface.buffers.get(id) ?? null) : null)
          break
        }
        case 'bufferDataSize':
          gl.bufferData(Number(args[0]), Number(args[1]) || 0, Number(args[2]))
          break
        case 'bufferData': {
          const data = decodeBinary(args[1])
          gl.bufferData(Number(args[0]), data, Number(args[2]))
          break
        }
        case 'bufferSubData': {
          const data = decodeBinary(args[2])
          if (data) gl.bufferSubData(Number(args[0]), Number(args[1]) || 0, data)
          break
        }
        case 'deleteBuffer': {
          const id = Number(args[0])
          const buffer = surface.buffers.get(id)
          if (buffer) gl.deleteBuffer(buffer)
          surface.buffers.delete(id)
          break
        }
        case 'vertexAttribPointer':
          gl.vertexAttribPointer(
            Number(args[0]),
            Number(args[1]),
            Number(args[2]),
            Boolean(args[3]),
            Number(args[4]) || 0,
            Number(args[5]) || 0,
          )
          break
        case 'enableVertexAttribArray':
          gl.enableVertexAttribArray(Number(args[0]))
          break
        case 'disableVertexAttribArray':
          gl.disableVertexAttribArray(Number(args[0]))
          break
        case 'vertexAttrib1f': gl.vertexAttrib1f(Number(args[0]), Number(args[1])); break
        case 'vertexAttrib2f': gl.vertexAttrib2f(Number(args[0]), Number(args[1]), Number(args[2])); break
        case 'vertexAttrib3f': gl.vertexAttrib3f(Number(args[0]), Number(args[1]), Number(args[2]), Number(args[3])); break
        case 'vertexAttrib4f': gl.vertexAttrib4f(Number(args[0]), Number(args[1]), Number(args[2]), Number(args[3]), Number(args[4])); break
        case 'vertexAttrib1fv': gl.vertexAttrib1fv(Number(args[0]), args[1]); break
        case 'vertexAttrib2fv': gl.vertexAttrib2fv(Number(args[0]), args[1]); break
        case 'vertexAttrib3fv': gl.vertexAttrib3fv(Number(args[0]), args[1]); break
        case 'vertexAttrib4fv': gl.vertexAttrib4fv(Number(args[0]), args[1]); break
        case 'uniform1f': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform1f(loc, Number(args[1]))
          break
        }
        case 'uniform2f': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform2f(loc, Number(args[1]), Number(args[2]))
          break
        }
        case 'uniform3f': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform3f(loc, Number(args[1]), Number(args[2]), Number(args[3]))
          break
        }
        case 'uniform4f': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform4f(loc, Number(args[1]), Number(args[2]), Number(args[3]), Number(args[4]))
          break
        }
        case 'uniform1i': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform1i(loc, Number(args[1]) | 0)
          break
        }
        case 'uniform2i': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform2i(loc, Number(args[1]) | 0, Number(args[2]) | 0)
          break
        }
        case 'uniform3i': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform3i(loc, Number(args[1]) | 0, Number(args[2]) | 0, Number(args[3]) | 0)
          break
        }
        case 'uniform4i': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform4i(loc, Number(args[1]) | 0, Number(args[2]) | 0, Number(args[3]) | 0, Number(args[4]) | 0)
          break
        }
        case 'uniform1fv': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform1fv(loc, args[1])
          break
        }
        case 'uniform2fv': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform2fv(loc, args[1])
          break
        }
        case 'uniform3fv': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform3fv(loc, args[1])
          break
        }
        case 'uniform4fv': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform4fv(loc, args[1])
          break
        }
        case 'uniform1iv': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform1iv(loc, args[1])
          break
        }
        case 'uniform2iv': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform2iv(loc, args[1])
          break
        }
        case 'uniform3iv': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform3iv(loc, args[1])
          break
        }
        case 'uniform4iv': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniform4iv(loc, args[1])
          break
        }
        case 'uniformMatrix2fv': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniformMatrix2fv(loc, Boolean(args[1]), args[2])
          break
        }
        case 'uniformMatrix3fv': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniformMatrix3fv(loc, Boolean(args[1]), args[2])
          break
        }
        case 'uniformMatrix4fv': {
          const loc = surface.uniforms.get(Number(args[0]))
          if (loc) gl.uniformMatrix4fv(loc, Boolean(args[1]), args[2])
          break
        }
        case 'viewport':
          gl.viewport(Number(args[0]), Number(args[1]), Number(args[2]), Number(args[3]))
          break
        case 'scissor':
          gl.scissor(Number(args[0]), Number(args[1]), Number(args[2]), Number(args[3]))
          break
        case 'clearColor':
          gl.clearColor(Number(args[0]), Number(args[1]), Number(args[2]), Number(args[3]))
          break
        case 'clearDepth':
          gl.clearDepth(Number(args[0]))
          break
        case 'clearStencil':
          gl.clearStencil(Number(args[0]))
          break
        case 'clear':
          gl.clear(Number(args[0]))
          break
        case 'drawArrays':
          gl.drawArrays(Number(args[0]), Number(args[1]), Number(args[2]))
          break
        case 'drawElements':
          gl.drawElements(Number(args[0]), Number(args[1]), Number(args[2]), Number(args[3]))
          break
        case 'finish':
          gl.finish()
          break
        case 'enable': gl.enable(Number(args[0])); break
        case 'disable': gl.disable(Number(args[0])); break
        case 'depthFunc': gl.depthFunc(Number(args[0])); break
        case 'depthMask': gl.depthMask(Boolean(args[0])); break
        case 'depthRange': gl.depthRange(Number(args[0]), Number(args[1])); break
        case 'cullFace': gl.cullFace(Number(args[0])); break
        case 'frontFace': gl.frontFace(Number(args[0])); break
        case 'blendFunc': gl.blendFunc(Number(args[0]), Number(args[1])); break
        case 'blendFuncSeparate':
          gl.blendFuncSeparate(Number(args[0]), Number(args[1]), Number(args[2]), Number(args[3]))
          break
        case 'blendEquation': gl.blendEquation(Number(args[0])); break
        case 'blendEquationSeparate':
          gl.blendEquationSeparate(Number(args[0]), Number(args[1]))
          break
        case 'blendColor':
          gl.blendColor(Number(args[0]), Number(args[1]), Number(args[2]), Number(args[3]))
          break
        case 'colorMask':
          gl.colorMask(Boolean(args[0]), Boolean(args[1]), Boolean(args[2]), Boolean(args[3]))
          break
        case 'lineWidth': gl.lineWidth(Number(args[0])); break
        case 'polygonOffset': gl.polygonOffset(Number(args[0]), Number(args[1])); break
        case 'stencilFunc': gl.stencilFunc(Number(args[0]), Number(args[1]), Number(args[2])); break
        case 'stencilFuncSeparate':
          gl.stencilFuncSeparate(Number(args[0]), Number(args[1]), Number(args[2]), Number(args[3]))
          break
        case 'stencilOp': gl.stencilOp(Number(args[0]), Number(args[1]), Number(args[2])); break
        case 'stencilOpSeparate':
          gl.stencilOpSeparate(Number(args[0]), Number(args[1]), Number(args[2]), Number(args[3]))
          break
        case 'stencilMask': gl.stencilMask(Number(args[0])); break
        case 'stencilMaskSeparate': gl.stencilMaskSeparate(Number(args[0]), Number(args[1])); break
        case 'pixelStorei': gl.pixelStorei(Number(args[0]), Number(args[1])); break
        case 'hint': gl.hint(Number(args[0]), Number(args[1])); break
        case 'sampleCoverage': gl.sampleCoverage(Number(args[0]), Boolean(args[1])); break
        case 'createTexture': {
          const texture = gl.createTexture()
          if (texture) surface.textures.set(Number(args[0]), texture)
          break
        }
        case 'bindTexture': {
          const id = Number(args[1])
          gl.bindTexture(Number(args[0]), id ? (surface.textures.get(id) ?? null) : null)
          break
        }
        case 'activeTexture': gl.activeTexture(Number(args[0])); break
        case 'texParameteri': gl.texParameteri(Number(args[0]), Number(args[1]), Number(args[2])); break
        case 'texParameterf': gl.texParameterf(Number(args[0]), Number(args[1]), Number(args[2])); break
        case 'generateMipmap': gl.generateMipmap(Number(args[0])); break
        case 'deleteTexture': {
          const id = Number(args[0])
          const texture = surface.textures.get(id)
          if (texture) gl.deleteTexture(texture)
          surface.textures.delete(id)
          break
        }
        case 'texImage2D': {
          const pixels = decodeBinary(args[8])
          gl.texImage2D(
            Number(args[0]),
            Number(args[1]),
            Number(args[2]),
            Number(args[3]),
            Number(args[4]),
            Number(args[5]),
            Number(args[6]),
            Number(args[7]),
            pixels,
          )
          break
        }
        case 'texImage2DImage': {
          const image = images.get(String(args[5] ?? ''))
          if (image) {
            gl.texImage2D(
              Number(args[0]),
              Number(args[1]),
              Number(args[2]),
              Number(args[3]),
              Number(args[4]),
              image,
            )
          }
          break
        }
        case 'texSubImage2D': {
          const pixels = decodeBinary(args[8])
          if (pixels) {
            gl.texSubImage2D(
              Number(args[0]),
              Number(args[1]),
              Number(args[2]),
              Number(args[3]),
              Number(args[4]),
              Number(args[5]),
              Number(args[6]),
              Number(args[7]),
              pixels,
            )
          }
          break
        }
        case 'texSubImage2DImage': {
          const image = images.get(String(args[6] ?? ''))
          if (image) {
            gl.texSubImage2D(
              Number(args[0]),
              Number(args[1]),
              Number(args[2]),
              Number(args[3]),
              Number(args[4]),
              Number(args[5]),
              image,
            )
          }
          break
        }
        case 'copyTexImage2D':
          gl.copyTexImage2D(
            Number(args[0]), Number(args[1]), Number(args[2]),
            Number(args[3]), Number(args[4]), Number(args[5]),
            Number(args[6]), Number(args[7]),
          )
          break
        case 'copyTexSubImage2D':
          gl.copyTexSubImage2D(
            Number(args[0]), Number(args[1]), Number(args[2]),
            Number(args[3]), Number(args[4]), Number(args[5]),
            Number(args[6]), Number(args[7]),
          )
          break
        case 'createFramebuffer': {
          const fb = gl.createFramebuffer()
          if (fb) surface.framebuffers.set(Number(args[0]), fb)
          break
        }
        case 'bindFramebuffer': {
          const id = Number(args[1])
          gl.bindFramebuffer(Number(args[0]), id ? (surface.framebuffers.get(id) ?? null) : null)
          break
        }
        case 'framebufferTexture2D': {
          const texId = Number(args[3])
          gl.framebufferTexture2D(
            Number(args[0]),
            Number(args[1]),
            Number(args[2]),
            texId ? (surface.textures.get(texId) ?? null) : null,
            Number(args[4]),
          )
          break
        }
        case 'framebufferRenderbuffer': {
          const rbId = Number(args[3])
          gl.framebufferRenderbuffer(
            Number(args[0]),
            Number(args[1]),
            Number(args[2]),
            rbId ? (surface.renderbuffers.get(rbId) ?? null) : null,
          )
          break
        }
        case 'deleteFramebuffer': {
          const id = Number(args[0])
          const fb = surface.framebuffers.get(id)
          if (fb) gl.deleteFramebuffer(fb)
          surface.framebuffers.delete(id)
          break
        }
        case 'createRenderbuffer': {
          const rb = gl.createRenderbuffer()
          if (rb) surface.renderbuffers.set(Number(args[0]), rb)
          break
        }
        case 'bindRenderbuffer': {
          const id = Number(args[1])
          gl.bindRenderbuffer(Number(args[0]), id ? (surface.renderbuffers.get(id) ?? null) : null)
          break
        }
        case 'renderbufferStorage':
          gl.renderbufferStorage(Number(args[0]), Number(args[1]), Number(args[2]), Number(args[3]))
          break
        case 'deleteRenderbuffer': {
          const id = Number(args[0])
          const rb = surface.renderbuffers.get(id)
          if (rb) gl.deleteRenderbuffer(rb)
          surface.renderbuffers.delete(id)
          break
        }
        default:
          break
      }
    } catch (error) {
      console.warn(`[tiny ios webgl] op ${name} failed: ${String(error)}`)
    }
  }

  if (ops.length > 0 && reportError) {
    const code = gl.getError()
    if (code !== gl.NO_ERROR) {
      reportError(String(command.canvasId || 'canvas'), code)
    }
  }
}

export function disposeWebGLSurface(surface: WebGLSurface): void {
  const { gl } = surface
  for (const buf of surface.buffers.values()) gl.deleteBuffer(buf)
  for (const tex of surface.textures.values()) gl.deleteTexture(tex)
  for (const fb of surface.framebuffers.values()) gl.deleteFramebuffer(fb)
  for (const rb of surface.renderbuffers.values()) gl.deleteRenderbuffer(rb)
  for (const prog of surface.programs.values()) gl.deleteProgram(prog)
  for (const shader of surface.shaders.values()) gl.deleteShader(shader)
  surface.buffers.clear()
  surface.textures.clear()
  surface.framebuffers.clear()
  surface.renderbuffers.clear()
  surface.programs.clear()
  surface.shaders.clear()
  surface.uniforms.clear()
}
