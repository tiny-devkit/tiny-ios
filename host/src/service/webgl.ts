/**
 * Remote WebGL 1.0 rendering context for the iOS service thread (JavaScriptCore).
 *
 * Commands are batched and sent to the active render surface (WKWebView WebGL
 * or native Skyline OpenGL ES). Synchronous queries (`getShaderParameter`,
 * `getProgramParameter`, `getAttribLocation`, `getUniformLocation`,
 * `getParameter`, `getError`, etc.) go through `__tinySyncHostCall('canvas.webglSync')`.
 */

type HostGlobal = Record<string, any>
type WebGLOp = unknown[]
type WebGLSend = (payload: Record<string, unknown>) => void

type EncodedBinary = {
  __b64: string
  type: string
}

type SyncResponse = {
  ok?: boolean
  consumed?: boolean
  value?: unknown
  error?: string
}

const host = globalThis as unknown as HostGlobal

const DRAW_OPS = new Set([
  'clear',
  'drawArrays',
  'drawElements',
  'resize',
])

const HEADLESS_SYNC_OPS = new Set([
  'createShader',
  'shaderSource',
  'compileShader',
  'deleteShader',
  'createProgram',
  'attachShader',
  'detachShader',
  'bindAttribLocation',
  'linkProgram',
  'validateProgram',
  'deleteProgram',
])

const WEBGL_CONSTANTS: Record<string, number> = {
  // ClearBufferMask
  DEPTH_BUFFER_BIT: 0x00000100,
  STENCIL_BUFFER_BIT: 0x00000400,
  COLOR_BUFFER_BIT: 0x00004000,

  // Boolean
  FALSE: 0,
  TRUE: 1,

  // BeginMode
  POINTS: 0x0000,
  LINES: 0x0001,
  LINE_LOOP: 0x0002,
  LINE_STRIP: 0x0003,
  TRIANGLES: 0x0004,
  TRIANGLE_STRIP: 0x0005,
  TRIANGLE_FAN: 0x0006,

  // BlendingFactorDest / Src
  ZERO: 0,
  ONE: 1,
  SRC_COLOR: 0x0300,
  ONE_MINUS_SRC_COLOR: 0x0301,
  SRC_ALPHA: 0x0302,
  ONE_MINUS_SRC_ALPHA: 0x0303,
  DST_ALPHA: 0x0304,
  ONE_MINUS_DST_ALPHA: 0x0305,
  DST_COLOR: 0x0306,
  ONE_MINUS_DST_COLOR: 0x0307,
  SRC_ALPHA_SATURATE: 0x0308,

  // BlendEquationSeparate
  FUNC_ADD: 0x8006,
  BLEND_EQUATION: 0x8009,
  BLEND_EQUATION_RGB: 0x8009,
  BLEND_EQUATION_ALPHA: 0x883D,
  FUNC_SUBTRACT: 0x800A,
  FUNC_REVERSE_SUBTRACT: 0x800B,

  // Separate Blend Functions
  BLEND_DST_RGB: 0x80C8,
  BLEND_SRC_RGB: 0x80C9,
  BLEND_DST_ALPHA: 0x80CA,
  BLEND_SRC_ALPHA: 0x80CB,
  CONSTANT_COLOR: 0x8001,
  ONE_MINUS_CONSTANT_COLOR: 0x8002,
  CONSTANT_ALPHA: 0x8003,
  ONE_MINUS_CONSTANT_ALPHA: 0x8004,
  BLEND_COLOR: 0x8005,

  // Buffer Objects
  ARRAY_BUFFER: 0x8892,
  ELEMENT_ARRAY_BUFFER: 0x8893,
  ARRAY_BUFFER_BINDING: 0x8894,
  ELEMENT_ARRAY_BUFFER_BINDING: 0x8895,
  STREAM_DRAW: 0x88E0,
  STATIC_DRAW: 0x88E4,
  DYNAMIC_DRAW: 0x88E8,
  BUFFER_SIZE: 0x8764,
  BUFFER_USAGE: 0x8765,
  CURRENT_VERTEX_ATTRIB: 0x8626,

  // CullFaceMode
  FRONT: 0x0404,
  BACK: 0x0405,
  FRONT_AND_BACK: 0x0408,

  // EnableCap
  CULL_FACE: 0x0B44,
  BLEND: 0x0BE2,
  DITHER: 0x0BD0,
  STENCIL_TEST: 0x0B90,
  DEPTH_TEST: 0x0B71,
  SCISSOR_TEST: 0x0C11,
  POLYGON_OFFSET_FILL: 0x8037,
  SAMPLE_ALPHA_TO_COVERAGE: 0x809E,
  SAMPLE_COVERAGE: 0x80A0,

  // ErrorCode
  NO_ERROR: 0,
  INVALID_ENUM: 0x0500,
  INVALID_VALUE: 0x0501,
  INVALID_OPERATION: 0x0502,
  OUT_OF_MEMORY: 0x0505,
  INVALID_FRAMEBUFFER_OPERATION: 0x0506,
  CONTEXT_LOST_WEBGL: 0x9242,

  // FrontFaceDirection
  CW: 0x0900,
  CCW: 0x0901,

  // GetPName
  LINE_WIDTH: 0x0B21,
  ALIASED_POINT_SIZE_RANGE: 0x846D,
  ALIASED_LINE_WIDTH_RANGE: 0x846E,
  CULL_FACE_MODE: 0x0B45,
  FRONT_FACE: 0x0B46,
  DEPTH_RANGE: 0x0B70,
  DEPTH_WRITEMASK: 0x0B72,
  DEPTH_CLEAR_VALUE: 0x0B73,
  DEPTH_FUNC: 0x0B74,
  STENCIL_CLEAR_VALUE: 0x0B91,
  STENCIL_FUNC: 0x0B92,
  STENCIL_FAIL: 0x0B94,
  STENCIL_PASS_DEPTH_FAIL: 0x0B95,
  STENCIL_PASS_DEPTH_PASS: 0x0B96,
  STENCIL_REF: 0x0B97,
  STENCIL_VALUE_MASK: 0x0B93,
  STENCIL_WRITEMASK: 0x0B98,
  STENCIL_BACK_FUNC: 0x8800,
  STENCIL_BACK_FAIL: 0x8801,
  STENCIL_BACK_PASS_DEPTH_FAIL: 0x8802,
  STENCIL_BACK_PASS_DEPTH_PASS: 0x8803,
  STENCIL_BACK_REF: 0x8CA3,
  STENCIL_BACK_VALUE_MASK: 0x8CA4,
  STENCIL_BACK_WRITEMASK: 0x8CA5,
  VIEWPORT: 0x0BA2,
  SCISSOR_BOX: 0x0C10,
  COLOR_CLEAR_VALUE: 0x0C22,
  COLOR_WRITEMASK: 0x0C23,
  UNPACK_ALIGNMENT: 0x0CF5,
  PACK_ALIGNMENT: 0x0D05,
  MAX_TEXTURE_SIZE: 0x0D33,
  MAX_VIEWPORT_DIMS: 0x0D3A,
  SUBPIXEL_BITS: 0x0D50,
  RED_BITS: 0x0D52,
  GREEN_BITS: 0x0D53,
  BLUE_BITS: 0x0D54,
  ALPHA_BITS: 0x0D55,
  DEPTH_BITS: 0x0D56,
  STENCIL_BITS: 0x0D57,
  POLYGON_OFFSET_UNITS: 0x2A00,
  POLYGON_OFFSET_FACTOR: 0x8038,
  TEXTURE_BINDING_2D: 0x8069,
  SAMPLE_BUFFERS: 0x80A8,
  SAMPLES: 0x80A9,
  SAMPLE_COVERAGE_VALUE: 0x80AA,
  SAMPLE_COVERAGE_INVERT: 0x80AB,
  COMPRESSED_TEXTURE_FORMATS: 0x86A3,

  // HintMode / Target
  DONT_CARE: 0x1100,
  FASTEST: 0x1101,
  NICEST: 0x1102,
  GENERATE_MIPMAP_HINT: 0x8192,

  // DataType
  BYTE: 0x1400,
  UNSIGNED_BYTE: 0x1401,
  SHORT: 0x1402,
  UNSIGNED_SHORT: 0x1403,
  INT: 0x1404,
  UNSIGNED_INT: 0x1405,
  FLOAT: 0x1406,

  // PixelFormat
  DEPTH_COMPONENT: 0x1902,
  ALPHA: 0x1906,
  RGB: 0x1907,
  RGBA: 0x1908,
  LUMINANCE: 0x1909,
  LUMINANCE_ALPHA: 0x190A,

  // PixelType
  UNSIGNED_SHORT_4_4_4_4: 0x8033,
  UNSIGNED_SHORT_5_5_5_1: 0x8034,
  UNSIGNED_SHORT_5_6_5: 0x8363,

  // Shaders
  FRAGMENT_SHADER: 0x8B30,
  VERTEX_SHADER: 0x8B31,
  MAX_VERTEX_ATTRIBS: 0x8869,
  MAX_VERTEX_UNIFORM_VECTORS: 0x8DFB,
  MAX_VARYING_VECTORS: 0x8DFC,
  MAX_COMBINED_TEXTURE_IMAGE_UNITS: 0x8B4D,
  MAX_VERTEX_TEXTURE_IMAGE_UNITS: 0x8B4C,
  MAX_TEXTURE_IMAGE_UNITS: 0x8872,
  MAX_FRAGMENT_UNIFORM_VECTORS: 0x8DFD,
  SHADER_TYPE: 0x8B4F,
  DELETE_STATUS: 0x8B80,
  LINK_STATUS: 0x8B82,
  VALIDATE_STATUS: 0x8B83,
  ATTACHED_SHADERS: 0x8B85,
  ACTIVE_UNIFORMS: 0x8B86,
  ACTIVE_ATTRIBUTES: 0x8B89,
  SHADING_LANGUAGE_VERSION: 0x8B8C,
  CURRENT_PROGRAM: 0x8B8D,

  // StencilFunction / DepthFunction
  NEVER: 0x0200,
  LESS: 0x0201,
  EQUAL: 0x0202,
  LEQUAL: 0x0203,
  GREATER: 0x0204,
  NOTEQUAL: 0x0205,
  GEQUAL: 0x0206,
  ALWAYS: 0x0207,

  // StencilOp
  KEEP: 0x1E00,
  REPLACE: 0x1E01,
  INCR: 0x1E02,
  DECR: 0x1E03,
  INVERT: 0x150A,
  INCR_WRAP: 0x8507,
  DECR_WRAP: 0x8508,

  // StringName
  VENDOR: 0x1F00,
  RENDERER: 0x1F01,
  VERSION: 0x1F02,

  // TextureMagFilter / MinFilter
  NEAREST: 0x2600,
  LINEAR: 0x2601,
  NEAREST_MIPMAP_NEAREST: 0x2700,
  LINEAR_MIPMAP_NEAREST: 0x2701,
  NEAREST_MIPMAP_LINEAR: 0x2702,
  LINEAR_MIPMAP_LINEAR: 0x2703,

  // TextureParameterName
  TEXTURE_MAG_FILTER: 0x2800,
  TEXTURE_MIN_FILTER: 0x2801,
  TEXTURE_WRAP_S: 0x2802,
  TEXTURE_WRAP_T: 0x2803,

  // TextureTarget
  TEXTURE_2D: 0x0DE1,
  TEXTURE: 0x1702,
  TEXTURE_CUBE_MAP: 0x8513,
  TEXTURE_BINDING_CUBE_MAP: 0x8514,
  TEXTURE_CUBE_MAP_POSITIVE_X: 0x8515,
  TEXTURE_CUBE_MAP_NEGATIVE_X: 0x8516,
  TEXTURE_CUBE_MAP_POSITIVE_Y: 0x8517,
  TEXTURE_CUBE_MAP_NEGATIVE_Y: 0x8518,
  TEXTURE_CUBE_MAP_POSITIVE_Z: 0x8519,
  TEXTURE_CUBE_MAP_NEGATIVE_Z: 0x851A,
  MAX_CUBE_MAP_TEXTURE_SIZE: 0x851C,

  // TextureUnit
  TEXTURE0: 0x84C0,
  TEXTURE1: 0x84C1,
  TEXTURE2: 0x84C2,
  TEXTURE3: 0x84C3,
  TEXTURE4: 0x84C4,
  TEXTURE5: 0x84C5,
  TEXTURE6: 0x84C6,
  TEXTURE7: 0x84C7,
  TEXTURE8: 0x84C8,
  TEXTURE9: 0x84C9,
  TEXTURE10: 0x84CA,
  TEXTURE11: 0x84CB,
  TEXTURE12: 0x84CC,
  TEXTURE13: 0x84CD,
  TEXTURE14: 0x84CE,
  TEXTURE15: 0x84CF,
  ACTIVE_TEXTURE: 0x84E0,

  // TextureWrapMode
  REPEAT: 0x2901,
  CLAMP_TO_EDGE: 0x812F,
  MIRRORED_REPEAT: 0x8370,

  // Uniform Types
  FLOAT_VEC2: 0x8B50,
  FLOAT_VEC3: 0x8B51,
  FLOAT_VEC4: 0x8B52,
  INT_VEC2: 0x8B53,
  INT_VEC3: 0x8B54,
  INT_VEC4: 0x8B55,
  BOOL: 0x8B56,
  BOOL_VEC2: 0x8B57,
  BOOL_VEC3: 0x8B58,
  BOOL_VEC4: 0x8B59,
  FLOAT_MAT2: 0x8B5A,
  FLOAT_MAT3: 0x8B5B,
  FLOAT_MAT4: 0x8B5C,
  SAMPLER_2D: 0x8B5E,
  SAMPLER_CUBE: 0x8B60,

  // Vertex Arrays
  VERTEX_ATTRIB_ARRAY_ENABLED: 0x8622,
  VERTEX_ATTRIB_ARRAY_SIZE: 0x8623,
  VERTEX_ATTRIB_ARRAY_STRIDE: 0x8624,
  VERTEX_ATTRIB_ARRAY_TYPE: 0x8625,
  VERTEX_ATTRIB_ARRAY_NORMALIZED: 0x886A,
  VERTEX_ATTRIB_ARRAY_POINTER: 0x8645,
  VERTEX_ATTRIB_ARRAY_BUFFER_BINDING: 0x889F,

  // Shader Source
  COMPILE_STATUS: 0x8B81,

  // Shader Precision-Specified Types
  LOW_FLOAT: 0x8DF0,
  MEDIUM_FLOAT: 0x8DF1,
  HIGH_FLOAT: 0x8DF2,
  LOW_INT: 0x8DF3,
  MEDIUM_INT: 0x8DF4,
  HIGH_INT: 0x8DF5,

  // Framebuffer Object
  FRAMEBUFFER: 0x8D40,
  RENDERBUFFER: 0x8D41,
  RGBA4: 0x8056,
  RGB5_A1: 0x8057,
  RGB565: 0x8D62,
  DEPTH_COMPONENT16: 0x81A5,
  STENCIL_INDEX8: 0x8D48,
  DEPTH_STENCIL: 0x84F9,
  RENDERBUFFER_WIDTH: 0x8D42,
  RENDERBUFFER_HEIGHT: 0x8D43,
  RENDERBUFFER_INTERNAL_FORMAT: 0x8D44,
  RENDERBUFFER_RED_SIZE: 0x8D50,
  RENDERBUFFER_GREEN_SIZE: 0x8D51,
  RENDERBUFFER_BLUE_SIZE: 0x8D52,
  RENDERBUFFER_ALPHA_SIZE: 0x8D53,
  RENDERBUFFER_DEPTH_SIZE: 0x8D54,
  RENDERBUFFER_STENCIL_SIZE: 0x8D55,
  FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE: 0x8CD0,
  FRAMEBUFFER_ATTACHMENT_OBJECT_NAME: 0x8CD1,
  FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL: 0x8CD2,
  FRAMEBUFFER_ATTACHMENT_TEXTURE_CUBE_MAP_FACE: 0x8CD3,
  COLOR_ATTACHMENT0: 0x8CE0,
  DEPTH_ATTACHMENT: 0x8D00,
  STENCIL_ATTACHMENT: 0x8D20,
  DEPTH_STENCIL_ATTACHMENT: 0x821A,
  NONE: 0,
  FRAMEBUFFER_COMPLETE: 0x8CD5,
  FRAMEBUFFER_INCOMPLETE_ATTACHMENT: 0x8CD6,
  FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT: 0x8CD7,
  FRAMEBUFFER_INCOMPLETE_DIMENSIONS: 0x8CD9,
  FRAMEBUFFER_UNSUPPORTED: 0x8CDD,
  FRAMEBUFFER_BINDING: 0x8CA6,
  RENDERBUFFER_BINDING: 0x8CA7,
  MAX_RENDERBUFFER_SIZE: 0x84E8,

  // WebGL-specific enums
  UNPACK_FLIP_Y_WEBGL: 0x9240,
  UNPACK_PREMULTIPLY_ALPHA_WEBGL: 0x9241,
  UNPACK_COLORSPACE_CONVERSION_WEBGL: 0x9243,
  BROWSER_DEFAULT_WEBGL: 0x9244,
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

function encodeBinary(data: ArrayBuffer | ArrayBufferView): EncodedBinary {
  if (data instanceof ArrayBuffer) {
    return { __b64: bytesToBase64(new Uint8Array(data)), type: 'ArrayBuffer' }
  }
  const view = new Uint8Array(data.buffer, data.byteOffset, data.byteLength)
  return {
    __b64: bytesToBase64(view),
    type: data.constructor?.name || 'Uint8Array',
  }
}

function toNumberArray(value: ArrayLike<number> | Iterable<number>): number[] {
  return Array.isArray(value) ? value.map(Number) : Array.from(value, Number)
}

export class RemoteWebGLShader {
  deleted = false
  source = ''
  constructor(readonly id: number, readonly type: number) {}
}

export class RemoteWebGLProgram {
  deleted = false
  attribLocations: Record<string, number> | null = null
  constructor(readonly id: number) {}
}

export class RemoteWebGLBuffer {
  deleted = false
  constructor(readonly id: number) {}
}

export class RemoteWebGLTexture {
  deleted = false
  constructor(readonly id: number) {}
}

export class RemoteWebGLFramebuffer {
  deleted = false
  constructor(readonly id: number) {}
}

export class RemoteWebGLRenderbuffer {
  deleted = false
  constructor(readonly id: number) {}
}

export class RemoteWebGLUniformLocation {
  constructor(
    readonly id: number,
    readonly programId: number,
    readonly name: string,
  ) {}
}

function handleId(handle: { id?: number } | null | undefined): number {
  return handle && typeof handle.id === 'number' ? handle.id : 0
}

export class RemoteWebGLRenderingContext {
  [key: string]: unknown

  readonly canvas: unknown
  private nextId = 1
  private ops: WebGLOp[] = []
  private syncCursor = 0
  private timer: ReturnType<typeof setTimeout> | undefined
  private needsPresent = false
  private usesWebView = false
  private pendingWebViewError = 0
  private contextAttributes: Record<string, unknown>
  private width: number
  private height: number

  constructor(
    private readonly send: WebGLSend,
    private readonly pageId: string,
    private readonly canvasId: string,
    canvasNode: unknown,
    width: number,
    height: number,
    options?: unknown,
  ) {
    this.canvas = canvasNode
    this.width = Math.max(1, Math.round(width) || 300)
    this.height = Math.max(1, Math.round(height) || 150)
    const opts = options && typeof options === 'object'
      ? (options as Record<string, unknown>)
      : {}
    this.contextAttributes = {
      alpha: opts.alpha !== false,
      antialias: opts.antialias !== false,
      depth: opts.depth !== false,
      stencil: Boolean(opts.stencil),
      premultipliedAlpha: opts.premultipliedAlpha !== false,
      preserveDrawingBuffer: opts.preserveDrawingBuffer !== false,
      failIfMajorPerformanceCaveat: Boolean(opts.failIfMajorPerformanceCaveat),
      powerPreference: typeof opts.powerPreference === 'string' ? opts.powerPreference : 'default',
    }
    this.push('init', this.width, this.height, this.contextAttributes)
  }

  get drawingBufferWidth(): number {
    return this.width
  }

  get drawingBufferHeight(): number {
    return this.height
  }

  resize(width: number, height: number, force = false): void {
    const nextWidth = Math.max(1, Math.round(Number(width) || 0))
    const nextHeight = Math.max(1, Math.round(Number(height) || 0))
    if (!force && nextWidth === this.width && nextHeight === this.height) return
    this.width = nextWidth
    this.height = nextHeight
    const last = this.ops.length > this.syncCursor ? this.ops[this.ops.length - 1] : undefined
    if (last && (last[0] === 'resize' || last[0] === 'init')) {
      last[1] = nextWidth
      last[2] = nextHeight
      this.needsPresent = true
      this.scheduleFlush()
      return
    }
    this.push('resize', nextWidth, nextHeight)
  }

  recordWebViewError(code: number): void {
    if (code !== 0 && this.pendingWebViewError === 0) {
      this.pendingWebViewError = code
    }
  }

  // --- Shaders & Programs ---

  createShader(type: number): RemoteWebGLShader {
    const shader = new RemoteWebGLShader(this.allocId(), Number(type))
    this.push('createShader', shader.id, shader.type)
    return shader
  }

  shaderSource(shader: RemoteWebGLShader | null, source: string): void {
    if (!shader) return
    shader.source = String(source ?? '')
    this.push('shaderSource', shader.id, shader.source)
  }

  compileShader(shader: RemoteWebGLShader | null): void {
    if (!shader) return
    this.push('compileShader', shader.id)
  }

  deleteShader(shader: RemoteWebGLShader | null): void {
    if (!shader || shader.deleted) return
    shader.deleted = true
    this.push('deleteShader', shader.id)
  }

  getShaderSource(shader: RemoteWebGLShader | null): string | null {
    return shader ? shader.source : null
  }

  getShaderParameter(shader: RemoteWebGLShader | null, pname: number): unknown {
    if (!shader) return null
    if (pname === WEBGL_CONSTANTS.SHADER_TYPE) return shader.type
    if (pname === WEBGL_CONSTANTS.DELETE_STATUS) return shader.deleted
    return this.syncQuery(['getShaderParameter', shader.id, Number(pname)])
  }

  getShaderInfoLog(shader: RemoteWebGLShader | null): string {
    if (!shader) return ''
    const result = this.syncQuery(['getShaderInfoLog', shader.id])
    return typeof result === 'string' ? result : ''
  }

  isShader(value: unknown): boolean {
    return value instanceof RemoteWebGLShader && !value.deleted
  }

  createProgram(): RemoteWebGLProgram {
    const program = new RemoteWebGLProgram(this.allocId())
    this.push('createProgram', program.id)
    return program
  }

  attachShader(program: RemoteWebGLProgram | null, shader: RemoteWebGLShader | null): void {
    if (!program || !shader) return
    this.push('attachShader', program.id, shader.id)
  }

  detachShader(program: RemoteWebGLProgram | null, shader: RemoteWebGLShader | null): void {
    if (!program || !shader) return
    this.push('detachShader', program.id, shader.id)
  }

  bindAttribLocation(program: RemoteWebGLProgram | null, index: number, name: string): void {
    if (!program) return
    this.push('bindAttribLocation', program.id, Number(index), String(name))
  }

  linkProgram(program: RemoteWebGLProgram | null): void {
    if (!program) return
    const linkOp: WebGLOp = ['linkProgram', program.id]
    this.ops.push(linkOp)
    const info = this.syncQuery(['linkProgramInfo', program.id]) as
      | { linked?: boolean; attribs?: Record<string, number> }
      | null
    if (info && typeof info === 'object' && info.attribs && typeof info.attribs === 'object') {
      program.attribLocations = info.attribs
      if (this.usesWebView) {
        linkOp.push(info.attribs)
      }
    } else {
      program.attribLocations = null
    }
    this.scheduleFlush()
  }

  useProgram(program: RemoteWebGLProgram | null): void {
    this.push('useProgram', handleId(program))
  }

  validateProgram(program: RemoteWebGLProgram | null): void {
    if (!program) return
    this.push('validateProgram', program.id)
  }

  deleteProgram(program: RemoteWebGLProgram | null): void {
    if (!program || program.deleted) return
    program.deleted = true
    this.push('deleteProgram', program.id)
  }

  getProgramParameter(program: RemoteWebGLProgram | null, pname: number): unknown {
    if (!program) return null
    if (pname === WEBGL_CONSTANTS.DELETE_STATUS) return program.deleted
    return this.syncQuery(['getProgramParameter', program.id, Number(pname)])
  }

  getProgramInfoLog(program: RemoteWebGLProgram | null): string {
    if (!program) return ''
    const result = this.syncQuery(['getProgramInfoLog', program.id])
    return typeof result === 'string' ? result : ''
  }

  isProgram(value: unknown): boolean {
    return value instanceof RemoteWebGLProgram && !value.deleted
  }

  getAttribLocation(program: RemoteWebGLProgram | null, name: string): number {
    if (!program) return -1
    const key = String(name)
    if (program.attribLocations && key in program.attribLocations) {
      return program.attribLocations[key]!
    }
    const result = this.syncQuery(['getAttribLocation', program.id, key])
    const loc = typeof result === 'number' ? result : -1
    if (program.attribLocations) program.attribLocations[key] = loc
    return loc
  }

  getUniformLocation(
    program: RemoteWebGLProgram | null,
    name: string,
  ): RemoteWebGLUniformLocation | null {
    if (!program) return null
    const key = String(name)
    const id = this.allocId()
    const found = this.syncQuery(['getUniformLocation', program.id, key, id])
    if (!found) return null
    if (this.usesWebView) {
      this.push('cacheUniform', id, program.id, key)
    }
    return new RemoteWebGLUniformLocation(id, program.id, key)
  }

  getActiveAttrib(program: RemoteWebGLProgram | null, index: number): Record<string, unknown> | null {
    if (!program) return null
    const result = this.syncQuery(['getActiveAttrib', program.id, Number(index)])
    return result && typeof result === 'object' ? (result as Record<string, unknown>) : null
  }

  getActiveUniform(program: RemoteWebGLProgram | null, index: number): Record<string, unknown> | null {
    if (!program) return null
    const result = this.syncQuery(['getActiveUniform', program.id, Number(index)])
    return result && typeof result === 'object' ? (result as Record<string, unknown>) : null
  }

  // --- Buffers & Vertex Attributes ---

  createBuffer(): RemoteWebGLBuffer {
    const buffer = new RemoteWebGLBuffer(this.allocId())
    this.push('createBuffer', buffer.id)
    return buffer
  }

  bindBuffer(target: number, buffer: RemoteWebGLBuffer | null): void {
    this.push('bindBuffer', Number(target), handleId(buffer))
  }

  bufferData(
    target: number,
    dataOrSize: number | ArrayBuffer | ArrayBufferView | null,
    usage: number,
  ): void {
    if (typeof dataOrSize === 'number' || dataOrSize == null) {
      this.push('bufferDataSize', Number(target), Number(dataOrSize) || 0, Number(usage))
      return
    }
    this.push('bufferData', Number(target), encodeBinary(dataOrSize), Number(usage))
  }

  bufferSubData(target: number, offset: number, data: ArrayBuffer | ArrayBufferView): void {
    this.push('bufferSubData', Number(target), Number(offset) || 0, encodeBinary(data))
  }

  deleteBuffer(buffer: RemoteWebGLBuffer | null): void {
    if (!buffer || buffer.deleted) return
    buffer.deleted = true
    this.push('deleteBuffer', buffer.id)
  }

  isBuffer(value: unknown): boolean {
    return value instanceof RemoteWebGLBuffer && !value.deleted
  }

  vertexAttribPointer(
    index: number,
    size: number,
    type: number,
    normalized: boolean,
    stride: number,
    offset: number,
  ): void {
    this.push(
      'vertexAttribPointer',
      Number(index),
      Number(size),
      Number(type),
      Boolean(normalized),
      Number(stride) || 0,
      Number(offset) || 0,
    )
  }

  enableVertexAttribArray(index: number): void {
    this.push('enableVertexAttribArray', Number(index))
  }

  disableVertexAttribArray(index: number): void {
    this.push('disableVertexAttribArray', Number(index))
  }

  vertexAttrib1f(index: number, x: number): void { this.push('vertexAttrib1f', Number(index), Number(x)) }
  vertexAttrib2f(index: number, x: number, y: number): void {
    this.push('vertexAttrib2f', Number(index), Number(x), Number(y))
  }
  vertexAttrib3f(index: number, x: number, y: number, z: number): void {
    this.push('vertexAttrib3f', Number(index), Number(x), Number(y), Number(z))
  }
  vertexAttrib4f(index: number, x: number, y: number, z: number, w: number): void {
    this.push('vertexAttrib4f', Number(index), Number(x), Number(y), Number(z), Number(w))
  }
  vertexAttrib1fv(index: number, v: ArrayLike<number>): void {
    this.push('vertexAttrib1fv', Number(index), toNumberArray(v))
  }
  vertexAttrib2fv(index: number, v: ArrayLike<number>): void {
    this.push('vertexAttrib2fv', Number(index), toNumberArray(v))
  }
  vertexAttrib3fv(index: number, v: ArrayLike<number>): void {
    this.push('vertexAttrib3fv', Number(index), toNumberArray(v))
  }
  vertexAttrib4fv(index: number, v: ArrayLike<number>): void {
    this.push('vertexAttrib4fv', Number(index), toNumberArray(v))
  }

  // --- Uniforms ---

  uniform1f(location: RemoteWebGLUniformLocation | null, x: number): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform1f', location.id, Number(x))
  }
  uniform2f(location: RemoteWebGLUniformLocation | null, x: number, y: number): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform2f', location.id, Number(x), Number(y))
  }
  uniform3f(location: RemoteWebGLUniformLocation | null, x: number, y: number, z: number): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform3f', location.id, Number(x), Number(y), Number(z))
  }
  uniform4f(
    location: RemoteWebGLUniformLocation | null,
    x: number,
    y: number,
    z: number,
    w: number,
  ): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform4f', location.id, Number(x), Number(y), Number(z), Number(w))
  }
  uniform1i(location: RemoteWebGLUniformLocation | null, x: number): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform1i', location.id, Number(x) | 0)
  }
  uniform2i(location: RemoteWebGLUniformLocation | null, x: number, y: number): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform2i', location.id, Number(x) | 0, Number(y) | 0)
  }
  uniform3i(location: RemoteWebGLUniformLocation | null, x: number, y: number, z: number): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform3i', location.id, Number(x) | 0, Number(y) | 0, Number(z) | 0)
  }
  uniform4i(
    location: RemoteWebGLUniformLocation | null,
    x: number,
    y: number,
    z: number,
    w: number,
  ): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform4i', location.id, Number(x) | 0, Number(y) | 0, Number(z) | 0, Number(w) | 0)
  }
  uniform1fv(location: RemoteWebGLUniformLocation | null, v: ArrayLike<number>): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform1fv', location.id, toNumberArray(v))
  }
  uniform2fv(location: RemoteWebGLUniformLocation | null, v: ArrayLike<number>): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform2fv', location.id, toNumberArray(v))
  }
  uniform3fv(location: RemoteWebGLUniformLocation | null, v: ArrayLike<number>): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform3fv', location.id, toNumberArray(v))
  }
  uniform4fv(location: RemoteWebGLUniformLocation | null, v: ArrayLike<number>): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform4fv', location.id, toNumberArray(v))
  }
  uniform1iv(location: RemoteWebGLUniformLocation | null, v: ArrayLike<number>): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform1iv', location.id, toNumberArray(v))
  }
  uniform2iv(location: RemoteWebGLUniformLocation | null, v: ArrayLike<number>): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform2iv', location.id, toNumberArray(v))
  }
  uniform3iv(location: RemoteWebGLUniformLocation | null, v: ArrayLike<number>): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform3iv', location.id, toNumberArray(v))
  }
  uniform4iv(location: RemoteWebGLUniformLocation | null, v: ArrayLike<number>): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniform4iv', location.id, toNumberArray(v))
  }
  uniformMatrix2fv(
    location: RemoteWebGLUniformLocation | null,
    transpose: boolean,
    value: ArrayLike<number>,
  ): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniformMatrix2fv', location.id, Boolean(transpose), toNumberArray(value))
  }
  uniformMatrix3fv(
    location: RemoteWebGLUniformLocation | null,
    transpose: boolean,
    value: ArrayLike<number>,
  ): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniformMatrix3fv', location.id, Boolean(transpose), toNumberArray(value))
  }
  uniformMatrix4fv(
    location: RemoteWebGLUniformLocation | null,
    transpose: boolean,
    value: ArrayLike<number>,
  ): void {
    if (!(location instanceof RemoteWebGLUniformLocation)) return
    this.push('uniformMatrix4fv', location.id, Boolean(transpose), toNumberArray(value))
  }

  // --- Drawing & Clear ---

  viewport(x: number, y: number, width: number, height: number): void {
    this.push('viewport', Number(x) | 0, Number(y) | 0, Number(width) | 0, Number(height) | 0)
  }

  scissor(x: number, y: number, width: number, height: number): void {
    this.push('scissor', Number(x) | 0, Number(y) | 0, Number(width) | 0, Number(height) | 0)
  }

  clearColor(r: number, g: number, b: number, a: number): void {
    this.push('clearColor', Number(r), Number(g), Number(b), Number(a))
  }

  clearDepth(depth: number): void {
    this.push('clearDepth', Number(depth))
  }

  clearStencil(s: number): void {
    this.push('clearStencil', Number(s) | 0)
  }

  clear(mask: number): void {
    this.push('clear', Number(mask) | 0)
  }

  drawArrays(mode: number, first: number, count: number): void {
    this.push('drawArrays', Number(mode), Number(first) | 0, Number(count) | 0)
  }

  drawElements(mode: number, count: number, type: number, offset: number): void {
    this.push('drawElements', Number(mode), Number(count) | 0, Number(type), Number(offset) || 0)
  }

  flush(): void {
    this.flushCommands()
  }

  finish(): void {
    this.push('finish')
    this.flushCommands()
  }

  // --- State ---

  enable(cap: number): void { this.push('enable', Number(cap)) }
  disable(cap: number): void { this.push('disable', Number(cap)) }
  isEnabled(cap: number): boolean {
    return Boolean(this.syncQuery(['isEnabled', Number(cap)]))
  }
  depthFunc(func: number): void { this.push('depthFunc', Number(func)) }
  depthMask(flag: boolean): void { this.push('depthMask', Boolean(flag)) }
  depthRange(zNear: number, zFar: number): void { this.push('depthRange', Number(zNear), Number(zFar)) }
  cullFace(mode: number): void { this.push('cullFace', Number(mode)) }
  frontFace(mode: number): void { this.push('frontFace', Number(mode)) }
  blendFunc(sfactor: number, dfactor: number): void { this.push('blendFunc', Number(sfactor), Number(dfactor)) }
  blendFuncSeparate(srcRGB: number, dstRGB: number, srcAlpha: number, dstAlpha: number): void {
    this.push('blendFuncSeparate', Number(srcRGB), Number(dstRGB), Number(srcAlpha), Number(dstAlpha))
  }
  blendEquation(mode: number): void { this.push('blendEquation', Number(mode)) }
  blendEquationSeparate(modeRGB: number, modeAlpha: number): void {
    this.push('blendEquationSeparate', Number(modeRGB), Number(modeAlpha))
  }
  blendColor(r: number, g: number, b: number, a: number): void {
    this.push('blendColor', Number(r), Number(g), Number(b), Number(a))
  }
  colorMask(r: boolean, g: boolean, b: boolean, a: boolean): void {
    this.push('colorMask', Boolean(r), Boolean(g), Boolean(b), Boolean(a))
  }
  lineWidth(width: number): void { this.push('lineWidth', Number(width)) }
  polygonOffset(factor: number, units: number): void { this.push('polygonOffset', Number(factor), Number(units)) }
  stencilFunc(func: number, ref: number, mask: number): void {
    this.push('stencilFunc', Number(func), Number(ref) | 0, Number(mask) >>> 0)
  }
  stencilFuncSeparate(face: number, func: number, ref: number, mask: number): void {
    this.push('stencilFuncSeparate', Number(face), Number(func), Number(ref) | 0, Number(mask) >>> 0)
  }
  stencilOp(fail: number, zfail: number, zpass: number): void {
    this.push('stencilOp', Number(fail), Number(zfail), Number(zpass))
  }
  stencilOpSeparate(face: number, fail: number, zfail: number, zpass: number): void {
    this.push('stencilOpSeparate', Number(face), Number(fail), Number(zfail), Number(zpass))
  }
  stencilMask(mask: number): void { this.push('stencilMask', Number(mask) >>> 0) }
  stencilMaskSeparate(face: number, mask: number): void {
    this.push('stencilMaskSeparate', Number(face), Number(mask) >>> 0)
  }
  pixelStorei(pname: number, param: number | boolean): void {
    this.push('pixelStorei', Number(pname), typeof param === 'boolean' ? (param ? 1 : 0) : Number(param) | 0)
  }
  hint(target: number, mode: number): void { this.push('hint', Number(target), Number(mode)) }
  sampleCoverage(value: number, invert: boolean): void {
    this.push('sampleCoverage', Number(value), Boolean(invert))
  }

  // --- Textures ---

  createTexture(): RemoteWebGLTexture {
    const texture = new RemoteWebGLTexture(this.allocId())
    this.push('createTexture', texture.id)
    return texture
  }

  bindTexture(target: number, texture: RemoteWebGLTexture | null): void {
    this.push('bindTexture', Number(target), handleId(texture))
  }

  activeTexture(texture: number): void {
    this.push('activeTexture', Number(texture))
  }

  texParameteri(target: number, pname: number, param: number): void {
    this.push('texParameteri', Number(target), Number(pname), Number(param) | 0)
  }

  texParameterf(target: number, pname: number, param: number): void {
    this.push('texParameterf', Number(target), Number(pname), Number(param))
  }

  generateMipmap(target: number): void {
    this.push('generateMipmap', Number(target))
  }

  deleteTexture(texture: RemoteWebGLTexture | null): void {
    if (!texture || texture.deleted) return
    texture.deleted = true
    this.push('deleteTexture', texture.id)
  }

  isTexture(value: unknown): boolean {
    return value instanceof RemoteWebGLTexture && !value.deleted
  }

  texImage2D(...args: unknown[]): void {
    if (args.length === 6) {
      const [target, level, internalformat, format, type, source] = args
      const imageId = source && typeof source === 'object' && 'id' in source
        ? String((source as { id?: unknown }).id ?? '')
        : ''
      if (imageId) {
        this.push(
          'texImage2DImage',
          Number(target),
          Number(level) | 0,
          Number(internalformat),
          Number(format),
          Number(type),
          imageId,
        )
      }
      return
    }
    if (args.length >= 9) {
      const [target, level, internalformat, width, height, border, format, type, pixels] = args
      const encoded = pixels && (pixels instanceof ArrayBuffer || ArrayBuffer.isView(pixels))
        ? encodeBinary(pixels)
        : null
      this.push(
        'texImage2D',
        Number(target),
        Number(level) | 0,
        Number(internalformat),
        Number(width) | 0,
        Number(height) | 0,
        Number(border) | 0,
        Number(format),
        Number(type),
        encoded,
      )
    }
  }

  texSubImage2D(...args: unknown[]): void {
    if (args.length === 7) {
      const [target, level, xoffset, yoffset, format, type, source] = args
      const imageId = source && typeof source === 'object' && 'id' in source
        ? String((source as { id?: unknown }).id ?? '')
        : ''
      if (imageId) {
        this.push(
          'texSubImage2DImage',
          Number(target),
          Number(level) | 0,
          Number(xoffset) | 0,
          Number(yoffset) | 0,
          Number(format),
          Number(type),
          imageId,
        )
      }
      return
    }
    if (args.length >= 9) {
      const [target, level, xoffset, yoffset, width, height, format, type, pixels] = args
      const encoded = pixels && (pixels instanceof ArrayBuffer || ArrayBuffer.isView(pixels))
        ? encodeBinary(pixels)
        : null
      this.push(
        'texSubImage2D',
        Number(target),
        Number(level) | 0,
        Number(xoffset) | 0,
        Number(yoffset) | 0,
        Number(width) | 0,
        Number(height) | 0,
        Number(format),
        Number(type),
        encoded,
      )
    }
  }

  copyTexImage2D(
    target: number,
    level: number,
    internalformat: number,
    x: number,
    y: number,
    width: number,
    height: number,
    border: number,
  ): void {
    this.push(
      'copyTexImage2D',
      Number(target),
      Number(level) | 0,
      Number(internalformat),
      Number(x) | 0,
      Number(y) | 0,
      Number(width) | 0,
      Number(height) | 0,
      Number(border) | 0,
    )
  }

  copyTexSubImage2D(
    target: number,
    level: number,
    xoffset: number,
    yoffset: number,
    x: number,
    y: number,
    width: number,
    height: number,
  ): void {
    this.push(
      'copyTexSubImage2D',
      Number(target),
      Number(level) | 0,
      Number(xoffset) | 0,
      Number(yoffset) | 0,
      Number(x) | 0,
      Number(y) | 0,
      Number(width) | 0,
      Number(height) | 0,
    )
  }

  // --- Framebuffers & Renderbuffers ---

  createFramebuffer(): RemoteWebGLFramebuffer {
    const fb = new RemoteWebGLFramebuffer(this.allocId())
    this.push('createFramebuffer', fb.id)
    return fb
  }

  bindFramebuffer(target: number, fb: RemoteWebGLFramebuffer | null): void {
    this.push('bindFramebuffer', Number(target), handleId(fb))
  }

  framebufferTexture2D(
    target: number,
    attachment: number,
    textarget: number,
    texture: RemoteWebGLTexture | null,
    level: number,
  ): void {
    this.push(
      'framebufferTexture2D',
      Number(target),
      Number(attachment),
      Number(textarget),
      handleId(texture),
      Number(level) | 0,
    )
  }

  framebufferRenderbuffer(
    target: number,
    attachment: number,
    renderbuffertarget: number,
    renderbuffer: RemoteWebGLRenderbuffer | null,
  ): void {
    this.push(
      'framebufferRenderbuffer',
      Number(target),
      Number(attachment),
      Number(renderbuffertarget),
      handleId(renderbuffer),
    )
  }

  checkFramebufferStatus(target: number): number {
    const result = this.syncQuery(['checkFramebufferStatus', Number(target)])
    return typeof result === 'number' ? result : WEBGL_CONSTANTS.FRAMEBUFFER_COMPLETE
  }

  deleteFramebuffer(fb: RemoteWebGLFramebuffer | null): void {
    if (!fb || fb.deleted) return
    fb.deleted = true
    this.push('deleteFramebuffer', fb.id)
  }

  isFramebuffer(value: unknown): boolean {
    return value instanceof RemoteWebGLFramebuffer && !value.deleted
  }

  createRenderbuffer(): RemoteWebGLRenderbuffer {
    const rb = new RemoteWebGLRenderbuffer(this.allocId())
    this.push('createRenderbuffer', rb.id)
    return rb
  }

  bindRenderbuffer(target: number, rb: RemoteWebGLRenderbuffer | null): void {
    this.push('bindRenderbuffer', Number(target), handleId(rb))
  }

  renderbufferStorage(target: number, internalformat: number, width: number, height: number): void {
    this.push(
      'renderbufferStorage',
      Number(target),
      Number(internalformat),
      Number(width) | 0,
      Number(height) | 0,
    )
  }

  deleteRenderbuffer(rb: RemoteWebGLRenderbuffer | null): void {
    if (!rb || rb.deleted) return
    rb.deleted = true
    this.push('deleteRenderbuffer', rb.id)
  }

  isRenderbuffer(value: unknown): boolean {
    return value instanceof RemoteWebGLRenderbuffer && !value.deleted
  }

  // --- Queries & Context ---

  getError(): number {
    if (this.usesWebView) {
      const error = this.pendingWebViewError
      this.pendingWebViewError = 0
      return error
    }
    const result = this.syncQuery(['getError'])
    return typeof result === 'number' ? result : WEBGL_CONSTANTS.NO_ERROR
  }

  getParameter(pname: number): unknown {
    return this.syncQuery(['getParameter', Number(pname)])
  }

  getContextAttributes(): Record<string, unknown> {
    return { ...this.contextAttributes }
  }

  getExtension(_name: string): null {
    return null
  }

  getSupportedExtensions(): string[] {
    return []
  }

  getShaderPrecisionFormat(shaderType: number, precisionType: number): Record<string, number> {
    const result = this.syncQuery(['getShaderPrecisionFormat', Number(shaderType), Number(precisionType)])
    if (result && typeof result === 'object') return result as Record<string, number>
    return { rangeMin: 127, rangeMax: 127, precision: 23 }
  }

  isContextLost(): boolean {
    return false
  }

  // --- Batching & Sync ---

  flushCommands(): void {
    if (this.timer !== undefined) {
      clearTimeout(this.timer)
      this.timer = undefined
    }
    const present = this.needsPresent
    if (this.ops.length === 0 && !present) return
    const ops = this.ops.splice(0)
    this.syncCursor = 0
    this.needsPresent = false
    this.send({
      type: 'canvas',
      pageId: this.pageId,
      canvasId: this.canvasId,
      kind: 'webgl',
      ops,
      width: this.width,
      height: this.height,
      present,
    })
  }

  dispose(): void {
    if (this.timer !== undefined) clearTimeout(this.timer)
    this.timer = undefined
    this.ops.length = 0
    this.syncCursor = 0
    this.needsPresent = false
  }

  private allocId(): number {
    const id = this.nextId
    this.nextId += 1
    return id
  }

  private push(name: string, ...args: unknown[]): void {
    this.pushOp([name, ...args])
  }

  private pushOp(op: WebGLOp): void {
    const name = String(op[0] ?? '')
    if (DRAW_OPS.has(name)) this.needsPresent = true
    this.ops.push(op)
    if (this.ops.length >= 256) {
      this.flushCommands()
      return
    }
    this.scheduleFlush()
  }

  private scheduleFlush(): void {
    if (this.timer !== undefined) return
    this.timer = setTimeout(() => {
      this.timer = undefined
      this.flushCommands()
    }, 0)
  }

  private syncQuery(query: WebGLOp): unknown {
    const syncCall = host.__tinySyncHostCall as ((method: string, payload: string) => string) | undefined
    if (typeof syncCall !== 'function') return null

    const slice = this.ops.slice(this.syncCursor)
    const opsToSend = this.usesWebView
      ? slice.filter((op) => HEADLESS_SYNC_OPS.has(String(op[0] ?? '')))
      : slice

    const raw = syncCall('canvas.webglSync', JSON.stringify({
      pageId: this.pageId,
      canvasId: this.canvasId,
      width: this.width,
      height: this.height,
      ops: opsToSend,
      query,
    }))
    if (!raw || raw === 'null') return null
    let parsed: SyncResponse
    try {
      parsed = JSON.parse(raw) as SyncResponse
    } catch {
      return null
    }
    if (parsed.consumed) {
      this.ops.length = 0
      this.syncCursor = 0
      if (this.needsPresent) this.scheduleFlush()
    } else {
      this.usesWebView = true
      this.syncCursor = this.ops.length
    }
    return parsed.value ?? null
  }
}

Object.assign(RemoteWebGLRenderingContext.prototype, WEBGL_CONSTANTS)
