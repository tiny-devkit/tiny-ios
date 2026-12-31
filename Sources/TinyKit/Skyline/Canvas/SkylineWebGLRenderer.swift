import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import OpenGLES
import UIKit

/// Native OpenGL ES 2.0/3.0 renderer for mini-program `<canvas type="webgl">` on iOS.
///
/// Serves two roles cleanly without duplicating GLSL/state logic:
/// 1. **Skyline rendering (`headless == false`)**: executes the full WebGL 1.0 command
///    stream into an offscreen FBO (RGBA8 color + Depth24/Stencil8 or Depth16) on a
///    dedicated serial `DispatchQueue`, and submits double-buffered `CVPixelBuffer`s
///    to `SkylineTextureHost`.
/// 2. **WebView sync validation (`headless == true`)**: compiles/links shaders & programs
///    and answers synchronous queries (`getShaderParameter`, `linkProgramInfo`,
///    `getAttribLocation`, `getUniformLocation`, `getParameter`, etc.) while `WKWebView`
///    executes the full GPU draw stream on its own `<canvas>` WebGL context.
final class SkylineWebGLRenderer: @unchecked Sendable {
  private final class ContextState {
    let context: EAGLContext
    var width: Int = 300
    var height: Int = 150
    var defaultFbo: GLuint = 0
    var colorRbo: GLuint = 0
    var depthStencilRbo: GLuint = 0
    var fboReady = false
    var dirtyDraw = false
    var unpackFlipY = false
    var unpackPremultiplyAlpha = false

    var shaders: [Int: GLuint] = [:]
    var programs: [Int: GLuint] = [:]
    var buffers: [Int: GLuint] = [:]
    var textures: [Int: GLuint] = [:]
    var framebuffers: [Int: GLuint] = [:]
    var renderbuffers: [Int: GLuint] = [:]
    var uniforms: [Int: GLint] = [:]

    var pixelBuffers: [CVPixelBuffer] = []
    var pixelBufferIndex = 0
    var readbackScratch: [UInt8] = []

    init(context: EAGLContext) {
      self.context = context
    }
  }

  private let headless: Bool
  private let onFrameReady: (@Sendable (String, CVPixelBuffer) -> Void)?
  private let imageLookup: (@Sendable (String) -> CGImage?)?
  private let glQueue = DispatchQueue(label: "tiny.skyline.webgl.\(UUID().uuidString)")
  private var contexts: [String: ContextState] = [:]
  private var disposed = false

  init(
    headless: Bool = false,
    imageLookup: (@Sendable (String) -> CGImage?)? = nil,
    onFrameReady: (@Sendable (String, CVPixelBuffer) -> Void)? = nil
  ) {
    self.headless = headless
    self.imageLookup = imageLookup
    self.onFrameReady = onFrameReady
  }

  func enqueueBatch(canvasId: String, payload: [String: Any]) {
    let ops = payload["ops"] as? [[Any]] ?? []
    let width = max(1, Int((payload["width"] as? NSNumber)?.doubleValue ?? 300))
    let height = max(1, Int((payload["height"] as? NSNumber)?.doubleValue ?? 150))
    let present = (payload["present"] as? Bool) ?? false

    glQueue.async { [weak self] in
      guard let self, !self.disposed else { return }
      guard let state = self.ensureContext(canvasId: canvasId, width: width, height: height) else {
        return
      }
      self.withCurrentContext(state) {
        for op in ops {
          self.executeOp(op, state: state)
        }
        if !self.headless && present && state.dirtyDraw {
          self.presentFrame(canvasId: canvasId, state: state)
          state.dirtyDraw = false
        }
      }
    }
  }

  func syncQuery(canvasId: String, payload: [String: Any]) -> [String: Any] {
    let ops = payload["ops"] as? [[Any]] ?? []
    let query = payload["query"] as? [Any] ?? []
    let width = max(1, Int((payload["width"] as? NSNumber)?.doubleValue ?? 300))
    let height = max(1, Int((payload["height"] as? NSNumber)?.doubleValue ?? 150))

    return glQueue.sync {
      guard !self.disposed else {
        return ["ok": false, "consumed": !self.headless, "value": NSNull()]
      }
      guard let state = self.ensureContext(canvasId: canvasId, width: width, height: height) else {
        return ["ok": false, "consumed": !self.headless, "value": NSNull()]
      }
      var resultValue: Any = NSNull()
      self.withCurrentContext(state) {
        for op in ops {
          self.executeOp(op, state: state)
        }
        resultValue = self.executeQuery(query, state: state)
      }
      return [
        "ok": true,
        "consumed": !self.headless,
        "value": resultValue,
      ]
    }
  }

  func releaseCanvas(canvasId: String) {
    glQueue.async { [weak self] in
      guard let self else { return }
      if let state = self.contexts.removeValue(forKey: canvasId) {
        self.destroyContext(state)
      }
    }
  }

  func dispose() {
    glQueue.sync {
      disposed = true
      for state in contexts.values {
        destroyContext(state)
      }
      contexts.removeAll()
    }
  }

  // MARK: - Context & Framebuffer Management

  private func ensureContext(canvasId: String, width: Int, height: Int) -> ContextState? {
    if let existing = contexts[canvasId] {
      if !headless && !existing.fboReady {
        withCurrentContext(existing) {
          ensureFramebuffer(existing, width: width, height: height)
        }
      }
      return existing
    }
    guard let eagl = EAGLContext(api: .openGLES3) ?? EAGLContext(api: .openGLES2) else {
      return nil
    }
    let state = ContextState(context: eagl)
    state.width = max(1, width)
    state.height = max(1, height)
    contexts[canvasId] = state
    if !headless {
      withCurrentContext(state) {
        ensureFramebuffer(state, width: state.width, height: state.height)
      }
    }
    return state
  }

  private func withCurrentContext(_ state: ContextState, body: () -> Void) {
    let previous = EAGLContext.current()
    if previous !== state.context {
      EAGLContext.setCurrent(state.context)
    }
    body()
    if previous !== state.context {
      EAGLContext.setCurrent(previous)
    }
  }

  private func ensureFramebuffer(_ state: ContextState, width: Int, height: Int) {
    guard !headless else { return }
    let w = max(1, width)
    let h = max(1, height)
    if state.fboReady && state.width == w && state.height == h {
      glBindFramebuffer(GLenum(GL_FRAMEBUFFER), state.defaultFbo)
      return
    }

    if state.defaultFbo == 0 {
      var fbo: GLuint = 0
      glGenFramebuffers(1, &fbo)
      state.defaultFbo = fbo
    }
    if state.colorRbo == 0 {
      var rbo: GLuint = 0
      glGenRenderbuffers(1, &rbo)
      state.colorRbo = rbo
    }
    if state.depthStencilRbo == 0 {
      var rbo: GLuint = 0
      glGenRenderbuffers(1, &rbo)
      state.depthStencilRbo = rbo
    }

    state.width = w
    state.height = h

    glBindFramebuffer(GLenum(GL_FRAMEBUFFER), state.defaultFbo)

    glBindRenderbuffer(GLenum(GL_RENDERBUFFER), state.colorRbo)
    glRenderbufferStorage(GLenum(GL_RENDERBUFFER), GLenum(0x8058), GLsizei(w), GLsizei(h)) // GL_RGBA8_OES
    glFramebufferRenderbuffer(
      GLenum(GL_FRAMEBUFFER),
      GLenum(GL_COLOR_ATTACHMENT0),
      GLenum(GL_RENDERBUFFER),
      state.colorRbo
    )

    glBindRenderbuffer(GLenum(GL_RENDERBUFFER), state.depthStencilRbo)
    glRenderbufferStorage(GLenum(GL_RENDERBUFFER), GLenum(0x88F0), GLsizei(w), GLsizei(h)) // GL_DEPTH24_STENCIL8_OES
    glFramebufferRenderbuffer(
      GLenum(GL_FRAMEBUFFER),
      GLenum(GL_DEPTH_ATTACHMENT),
      GLenum(GL_RENDERBUFFER),
      state.depthStencilRbo
    )
    glFramebufferRenderbuffer(
      GLenum(GL_FRAMEBUFFER),
      GLenum(GL_STENCIL_ATTACHMENT),
      GLenum(GL_RENDERBUFFER),
      state.depthStencilRbo
    )

    if glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER)) != GLenum(GL_FRAMEBUFFER_COMPLETE) {
      glFramebufferRenderbuffer(
        GLenum(GL_FRAMEBUFFER),
        GLenum(GL_STENCIL_ATTACHMENT),
        GLenum(GL_RENDERBUFFER),
        0
      )
      glBindRenderbuffer(GLenum(GL_RENDERBUFFER), state.depthStencilRbo)
      glRenderbufferStorage(GLenum(GL_RENDERBUFFER), GLenum(GL_DEPTH_COMPONENT16), GLsizei(w), GLsizei(h))
      glFramebufferRenderbuffer(
        GLenum(GL_FRAMEBUFFER),
        GLenum(GL_DEPTH_ATTACHMENT),
        GLenum(GL_RENDERBUFFER),
        state.depthStencilRbo
      )
    }

    glViewport(0, 0, GLsizei(w), GLsizei(h))
    glClearColor(0, 0, 0, 0)
    glClear(GLbitfield(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT))
    state.fboReady = true

    // Allocate a 2-buffer CVPixelBuffer ring so Flutter's raster thread never
    // reads a buffer while OpenGL is copying into it.
    state.pixelBuffers.removeAll()
    state.pixelBufferIndex = 0
    let attrs: [String: Any] = [
      kCVPixelBufferCGImageCompatibilityKey as String: true,
      kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
      kCVPixelBufferIOSurfacePropertiesKey as String: [:],
    ]
    for _ in 0..<2 {
      var pb: CVPixelBuffer?
      if CVPixelBufferCreate(
        kCFAllocatorDefault,
        w,
        h,
        kCVPixelFormatType_32BGRA,
        attrs as CFDictionary,
        &pb
      ) == kCVReturnSuccess, let created = pb {
        state.pixelBuffers.append(created)
      }
    }
    state.readbackScratch = [UInt8](repeating: 0, count: w * h * 4)
  }

  private func presentFrame(canvasId: String, state: ContextState) {
    guard !headless, state.fboReady, !state.pixelBuffers.isEmpty else { return }
    let w = state.width
    let h = state.height
    let rowBytes = w * 4
    let required = rowBytes * h
    if state.readbackScratch.count < required {
      state.readbackScratch = [UInt8](repeating: 0, count: required)
    }

    var savedFbo: GLint = 0
    glGetIntegerv(GLenum(GL_FRAMEBUFFER_BINDING), &savedFbo)
    if GLuint(savedFbo) != state.defaultFbo {
      glBindFramebuffer(GLenum(GL_FRAMEBUFFER), state.defaultFbo)
    }
    glPixelStorei(GLenum(GL_PACK_ALIGNMENT), 1)
    state.readbackScratch.withUnsafeMutableBytes { rawBuf in
      if let base = rawBuf.baseAddress {
        glReadPixels(0, 0, GLsizei(w), GLsizei(h), GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), base)
      }
    }
    if GLuint(savedFbo) != state.defaultFbo {
      glBindFramebuffer(GLenum(GL_FRAMEBUFFER), GLuint(savedFbo))
    }

    let pb = state.pixelBuffers[state.pixelBufferIndex]
    state.pixelBufferIndex = (state.pixelBufferIndex + 1) % state.pixelBuffers.count

    CVPixelBufferLockBaseAddress(pb, [])
    if let dstBase = CVPixelBufferGetBaseAddress(pb) {
      let dstStride = CVPixelBufferGetBytesPerRow(pb)
      state.readbackScratch.withUnsafeMutableBytes { srcRaw in
        guard let srcBase = srcRaw.baseAddress else { return }
        var src = vImage_Buffer(
          data: srcBase,
          height: vImagePixelCount(h),
          width: vImagePixelCount(w),
          rowBytes: rowBytes
        )
        var dst = vImage_Buffer(
          data: dstBase,
          height: vImagePixelCount(h),
          width: vImagePixelCount(w),
          rowBytes: dstStride
        )
        // OpenGL origin is bottom-left (RGBA); CVPixelBuffer origin is top-left (BGRA).
        vImageVerticalReflect_ARGB8888(&src, &dst, vImage_Flags(kvImageNoFlags))
        var permuteMap: [UInt8] = [2, 1, 0, 3]
        vImagePermuteChannels_ARGB8888(&dst, &dst, &permuteMap, vImage_Flags(kvImageNoFlags))
      }
    }
    CVPixelBufferUnlockBaseAddress(pb, [])
    onFrameReady?(canvasId, pb)
  }

  private func destroyContext(_ state: ContextState) {
    withCurrentContext(state) {
      for id in state.buffers.values { var v = id; glDeleteBuffers(1, &v) }
      for id in state.textures.values { var v = id; glDeleteTextures(1, &v) }
      for id in state.framebuffers.values { var v = id; glDeleteFramebuffers(1, &v) }
      for id in state.renderbuffers.values { var v = id; glDeleteRenderbuffers(1, &v) }
      for id in state.programs.values { glDeleteProgram(id) }
      for id in state.shaders.values { glDeleteShader(id) }
      if state.colorRbo != 0 { var v = state.colorRbo; glDeleteRenderbuffers(1, &v) }
      if state.depthStencilRbo != 0 { var v = state.depthStencilRbo; glDeleteRenderbuffers(1, &v) }
      if state.defaultFbo != 0 { var v = state.defaultFbo; glDeleteFramebuffers(1, &v) }
    }
    state.buffers.removeAll()
    state.textures.removeAll()
    state.framebuffers.removeAll()
    state.renderbuffers.removeAll()
    state.programs.removeAll()
    state.shaders.removeAll()
    state.uniforms.removeAll()
    state.pixelBuffers.removeAll()
    state.readbackScratch.removeAll()
  }

  // MARK: - Command Execution

  private func decodeBinary(_ raw: Any?) -> Data? {
    guard let dict = raw as? [String: Any], let b64 = dict["__b64"] as? String else { return nil }
    return Data(base64Encoded: b64)
  }

  private func floatArray(_ raw: Any?) -> [GLfloat] {
    guard let arr = raw as? [Any] else { return [] }
    return arr.map { GLfloat(($0 as? NSNumber)?.floatValue ?? 0) }
  }

  private func int32Array(_ raw: Any?) -> [GLint] {
    guard let arr = raw as? [Any] else { return [] }
    return arr.map { GLint(($0 as? NSNumber)?.int32Value ?? 0) }
  }

  private func executeOp(_ op: [Any], state: ContextState) {
    guard let name = op.first as? String else { return }

    let intArg = { (idx: Int) -> Int in
      idx < op.count ? (op[idx] as? NSNumber)?.intValue ?? 0 : 0
    }
    let enumArg = { (idx: Int) -> GLenum in
      idx < op.count ? GLenum((op[idx] as? NSNumber)?.uint32Value ?? 0) : 0
    }
    let floatArg = { (idx: Int) -> GLfloat in
      idx < op.count ? GLfloat((op[idx] as? NSNumber)?.floatValue ?? 0) : 0
    }
    let boolArg = { (idx: Int) -> Bool in
      idx < op.count ? (op[idx] as? Bool) ?? ((op[idx] as? NSNumber)?.boolValue ?? false) : false
    }

    if headless {
      switch name {
      case "createShader", "shaderSource", "compileShader", "deleteShader",
           "createProgram", "attachShader", "detachShader", "bindAttribLocation",
           "linkProgram", "validateProgram", "deleteProgram":
        break
      default:
        return
      }
    }

    switch name {
    case "init":
      ensureFramebuffer(state, width: intArg(1), height: intArg(2))
    case "resize":
      ensureFramebuffer(state, width: intArg(1), height: intArg(2))
      state.dirtyDraw = true

    // --- Shaders & Programs ---
    case "createShader":
      let id = intArg(1)
      let shader = glCreateShader(enumArg(2))
      if shader != 0 { state.shaders[id] = shader }
    case "shaderSource":
      guard let shader = state.shaders[intArg(1)], op.count >= 3, let src = op[2] as? String else {
        return
      }
      src.withCString { cstr in
        var ptr: UnsafePointer<GLchar>? = cstr
        var length = GLint(src.utf8.count)
        glShaderSource(shader, 1, &ptr, &length)
      }
    case "compileShader":
      if let shader = state.shaders[intArg(1)] {
        glCompileShader(shader)
      }
    case "deleteShader":
      let id = intArg(1)
      if let shader = state.shaders.removeValue(forKey: id) {
        glDeleteShader(shader)
      }
    case "createProgram":
      let id = intArg(1)
      let prog = glCreateProgram()
      if prog != 0 { state.programs[id] = prog }
    case "attachShader":
      if let prog = state.programs[intArg(1)], let shader = state.shaders[intArg(2)] {
        glAttachShader(prog, shader)
      }
    case "detachShader":
      if let prog = state.programs[intArg(1)], let shader = state.shaders[intArg(2)] {
        glDetachShader(prog, shader)
      }
    case "bindAttribLocation":
      guard let prog = state.programs[intArg(1)], op.count >= 4, let attr = op[3] as? String else {
        return
      }
      attr.withCString { glBindAttribLocation(prog, GLuint(max(0, intArg(2))), $0) }
    case "linkProgram":
      if let prog = state.programs[intArg(1)] {
        glLinkProgram(prog)
      }
    case "useProgram":
      let id = intArg(1)
      glUseProgram(id == 0 ? 0 : (state.programs[id] ?? 0))
    case "validateProgram":
      if let prog = state.programs[intArg(1)] {
        glValidateProgram(prog)
      }
    case "deleteProgram":
      let id = intArg(1)
      if let prog = state.programs.removeValue(forKey: id) {
        glDeleteProgram(prog)
      }

    // --- Buffers & Vertex Attributes ---
    case "createBuffer":
      let id = intArg(1)
      var buf: GLuint = 0
      glGenBuffers(1, &buf)
      if buf != 0 { state.buffers[id] = buf }
    case "bindBuffer":
      let id = intArg(2)
      glBindBuffer(enumArg(1), id == 0 ? 0 : (state.buffers[id] ?? 0))
    case "bufferDataSize":
      glBufferData(enumArg(1), GLsizeiptr(max(0, intArg(2))), nil, enumArg(3))
    case "bufferData":
      if let data = decodeBinary(op.count > 2 ? op[2] : nil) {
        data.withUnsafeBytes { raw in
          glBufferData(enumArg(1), GLsizeiptr(data.count), raw.baseAddress, enumArg(3))
        }
      }
    case "bufferSubData":
      if let data = decodeBinary(op.count > 3 ? op[3] : nil) {
        data.withUnsafeBytes { raw in
          glBufferSubData(enumArg(1), GLintptr(max(0, intArg(2))), GLsizeiptr(data.count), raw.baseAddress)
        }
      }
    case "deleteBuffer":
      let id = intArg(1)
      if var buf = state.buffers.removeValue(forKey: id) {
        glDeleteBuffers(1, &buf)
      }
    case "vertexAttribPointer":
      let idx = intArg(1)
      guard idx >= 0 else { return }
      let offset = max(0, intArg(6))
      glVertexAttribPointer(
        GLuint(idx),
        GLint(intArg(2)),
        enumArg(3),
        GLboolean(boolArg(4) ? GL_TRUE : GL_FALSE),
        GLsizei(max(0, intArg(5))),
        UnsafeRawPointer(bitPattern: offset)
      )
    case "enableVertexAttribArray":
      let idx = intArg(1)
      if idx >= 0 { glEnableVertexAttribArray(GLuint(idx)) }
    case "disableVertexAttribArray":
      let idx = intArg(1)
      if idx >= 0 { glDisableVertexAttribArray(GLuint(idx)) }
    case "vertexAttrib1f":
      let idx = intArg(1)
      if idx >= 0 { glVertexAttrib1f(GLuint(idx), floatArg(2)) }
    case "vertexAttrib2f":
      let idx = intArg(1)
      if idx >= 0 { glVertexAttrib2f(GLuint(idx), floatArg(2), floatArg(3)) }
    case "vertexAttrib3f":
      let idx = intArg(1)
      if idx >= 0 { glVertexAttrib3f(GLuint(idx), floatArg(2), floatArg(3), floatArg(4)) }
    case "vertexAttrib4f":
      let idx = intArg(1)
      if idx >= 0 { glVertexAttrib4f(GLuint(idx), floatArg(2), floatArg(3), floatArg(4), floatArg(5)) }
    case "vertexAttrib1fv":
      let idx = intArg(1)
      let v = floatArray(op.count > 2 ? op[2] : nil)
      if idx >= 0 && v.count >= 1 { glVertexAttrib1fv(GLuint(idx), v) }
    case "vertexAttrib2fv":
      let idx = intArg(1)
      let v = floatArray(op.count > 2 ? op[2] : nil)
      if idx >= 0 && v.count >= 2 { glVertexAttrib2fv(GLuint(idx), v) }
    case "vertexAttrib3fv":
      let idx = intArg(1)
      let v = floatArray(op.count > 2 ? op[2] : nil)
      if idx >= 0 && v.count >= 3 { glVertexAttrib3fv(GLuint(idx), v) }
    case "vertexAttrib4fv":
      let idx = intArg(1)
      let v = floatArray(op.count > 2 ? op[2] : nil)
      if idx >= 0 && v.count >= 4 { glVertexAttrib4fv(GLuint(idx), v) }

    // --- Uniforms ---
    case "uniform1f":
      if let loc = state.uniforms[intArg(1)] { glUniform1f(loc, floatArg(2)) }
    case "uniform2f":
      if let loc = state.uniforms[intArg(1)] { glUniform2f(loc, floatArg(2), floatArg(3)) }
    case "uniform3f":
      if let loc = state.uniforms[intArg(1)] { glUniform3f(loc, floatArg(2), floatArg(3), floatArg(4)) }
    case "uniform4f":
      if let loc = state.uniforms[intArg(1)] {
        glUniform4f(loc, floatArg(2), floatArg(3), floatArg(4), floatArg(5))
      }
    case "uniform1i":
      if let loc = state.uniforms[intArg(1)] { glUniform1i(loc, GLint(intArg(2))) }
    case "uniform2i":
      if let loc = state.uniforms[intArg(1)] { glUniform2i(loc, GLint(intArg(2)), GLint(intArg(3))) }
    case "uniform3i":
      if let loc = state.uniforms[intArg(1)] {
        glUniform3i(loc, GLint(intArg(2)), GLint(intArg(3)), GLint(intArg(4)))
      }
    case "uniform4i":
      if let loc = state.uniforms[intArg(1)] {
        glUniform4i(loc, GLint(intArg(2)), GLint(intArg(3)), GLint(intArg(4)), GLint(intArg(5)))
      }
    case "uniform1fv":
      if let loc = state.uniforms[intArg(1)] {
        let v = floatArray(op.count > 2 ? op[2] : nil)
        if !v.isEmpty { glUniform1fv(loc, GLsizei(v.count), v) }
      }
    case "uniform2fv":
      if let loc = state.uniforms[intArg(1)] {
        let v = floatArray(op.count > 2 ? op[2] : nil)
        if v.count >= 2 { glUniform2fv(loc, GLsizei(v.count / 2), v) }
      }
    case "uniform3fv":
      if let loc = state.uniforms[intArg(1)] {
        let v = floatArray(op.count > 2 ? op[2] : nil)
        if v.count >= 3 { glUniform3fv(loc, GLsizei(v.count / 3), v) }
      }
    case "uniform4fv":
      if let loc = state.uniforms[intArg(1)] {
        let v = floatArray(op.count > 2 ? op[2] : nil)
        if v.count >= 4 { glUniform4fv(loc, GLsizei(v.count / 4), v) }
      }
    case "uniform1iv":
      if let loc = state.uniforms[intArg(1)] {
        let v = int32Array(op.count > 2 ? op[2] : nil)
        if !v.isEmpty { glUniform1iv(loc, GLsizei(v.count), v) }
      }
    case "uniform2iv":
      if let loc = state.uniforms[intArg(1)] {
        let v = int32Array(op.count > 2 ? op[2] : nil)
        if v.count >= 2 { glUniform2iv(loc, GLsizei(v.count / 2), v) }
      }
    case "uniform3iv":
      if let loc = state.uniforms[intArg(1)] {
        let v = int32Array(op.count > 2 ? op[2] : nil)
        if v.count >= 3 { glUniform3iv(loc, GLsizei(v.count / 3), v) }
      }
    case "uniform4iv":
      if let loc = state.uniforms[intArg(1)] {
        let v = int32Array(op.count > 2 ? op[2] : nil)
        if v.count >= 4 { glUniform4iv(loc, GLsizei(v.count / 4), v) }
      }
    case "uniformMatrix2fv":
      if let loc = state.uniforms[intArg(1)] {
        let v = floatArray(op.count > 3 ? op[3] : nil)
        if v.count >= 4 {
          glUniformMatrix2fv(loc, GLsizei(v.count / 4), GLboolean(boolArg(2) ? GL_TRUE : GL_FALSE), v)
        }
      }
    case "uniformMatrix3fv":
      if let loc = state.uniforms[intArg(1)] {
        let v = floatArray(op.count > 3 ? op[3] : nil)
        if v.count >= 9 {
          glUniformMatrix3fv(loc, GLsizei(v.count / 9), GLboolean(boolArg(2) ? GL_TRUE : GL_FALSE), v)
        }
      }
    case "uniformMatrix4fv":
      if let loc = state.uniforms[intArg(1)] {
        let v = floatArray(op.count > 3 ? op[3] : nil)
        if v.count >= 16 {
          glUniformMatrix4fv(loc, GLsizei(v.count / 16), GLboolean(boolArg(2) ? GL_TRUE : GL_FALSE), v)
        }
      }

    // --- Drawing & Clear ---
    case "viewport":
      glViewport(GLint(intArg(1)), GLint(intArg(2)), GLsizei(max(0, intArg(3))), GLsizei(max(0, intArg(4))))
    case "scissor":
      glScissor(GLint(intArg(1)), GLint(intArg(2)), GLsizei(max(0, intArg(3))), GLsizei(max(0, intArg(4))))
    case "clearColor":
      glClearColor(floatArg(1), floatArg(2), floatArg(3), floatArg(4))
    case "clearDepth":
      glClearDepthf(floatArg(1))
    case "clearStencil":
      glClearStencil(GLint(intArg(1)))
    case "clear":
      glClear(GLbitfield(enumArg(1)))
      state.dirtyDraw = true
    case "drawArrays":
      glDrawArrays(enumArg(1), GLint(intArg(2)), GLsizei(max(0, intArg(3))))
      state.dirtyDraw = true
    case "drawElements":
      let offset = max(0, intArg(4))
      glDrawElements(
        enumArg(1),
        GLsizei(max(0, intArg(2))),
        enumArg(3),
        UnsafeRawPointer(bitPattern: offset)
      )
      state.dirtyDraw = true
    case "finish":
      glFinish()

    // --- State ---
    case "enable": glEnable(enumArg(1))
    case "disable": glDisable(enumArg(1))
    case "depthFunc": glDepthFunc(enumArg(1))
    case "depthMask": glDepthMask(GLboolean(boolArg(1) ? GL_TRUE : GL_FALSE))
    case "depthRange": glDepthRangef(floatArg(1), floatArg(2))
    case "cullFace": glCullFace(enumArg(1))
    case "frontFace": glFrontFace(enumArg(1))
    case "blendFunc": glBlendFunc(enumArg(1), enumArg(2))
    case "blendFuncSeparate": glBlendFuncSeparate(enumArg(1), enumArg(2), enumArg(3), enumArg(4))
    case "blendEquation": glBlendEquation(enumArg(1))
    case "blendEquationSeparate": glBlendEquationSeparate(enumArg(1), enumArg(2))
    case "blendColor": glBlendColor(floatArg(1), floatArg(2), floatArg(3), floatArg(4))
    case "colorMask":
      glColorMask(
        GLboolean(boolArg(1) ? GL_TRUE : GL_FALSE),
        GLboolean(boolArg(2) ? GL_TRUE : GL_FALSE),
        GLboolean(boolArg(3) ? GL_TRUE : GL_FALSE),
        GLboolean(boolArg(4) ? GL_TRUE : GL_FALSE)
      )
    case "lineWidth": glLineWidth(floatArg(1))
    case "polygonOffset": glPolygonOffset(floatArg(1), floatArg(2))
    case "stencilFunc": glStencilFunc(enumArg(1), GLint(intArg(2)), GLuint(enumArg(3)))
    case "stencilFuncSeparate":
      glStencilFuncSeparate(enumArg(1), enumArg(2), GLint(intArg(3)), GLuint(enumArg(4)))
    case "stencilOp": glStencilOp(enumArg(1), enumArg(2), enumArg(3))
    case "stencilOpSeparate": glStencilOpSeparate(enumArg(1), enumArg(2), enumArg(3), enumArg(4))
    case "stencilMask": glStencilMask(GLuint(enumArg(1)))
    case "stencilMaskSeparate": glStencilMaskSeparate(enumArg(1), GLuint(enumArg(2)))
    case "pixelStorei":
      let pname = enumArg(1)
      let param = intArg(2)
      if pname == 0x9240 { // UNPACK_FLIP_Y_WEBGL
        state.unpackFlipY = param != 0
      } else if pname == 0x9241 { // UNPACK_PREMULTIPLY_ALPHA_WEBGL
        state.unpackPremultiplyAlpha = param != 0
      } else if pname != 0x9243 { // ignore UNPACK_COLORSPACE_CONVERSION_WEBGL
        glPixelStorei(pname, GLint(param))
      }
    case "hint": glHint(enumArg(1), enumArg(2))
    case "sampleCoverage": glSampleCoverage(floatArg(1), GLboolean(boolArg(2) ? GL_TRUE : GL_FALSE))

    // --- Textures ---
    case "createTexture":
      let id = intArg(1)
      var tex: GLuint = 0
      glGenTextures(1, &tex)
      if tex != 0 { state.textures[id] = tex }
    case "bindTexture":
      let id = intArg(2)
      glBindTexture(enumArg(1), id == 0 ? 0 : (state.textures[id] ?? 0))
    case "activeTexture":
      glActiveTexture(enumArg(1))
    case "texParameteri":
      glTexParameteri(enumArg(1), enumArg(2), GLint(intArg(3)))
    case "texParameterf":
      glTexParameterf(enumArg(1), enumArg(2), floatArg(3))
    case "generateMipmap":
      glGenerateMipmap(enumArg(1))
    case "deleteTexture":
      let id = intArg(1)
      if var tex = state.textures.removeValue(forKey: id) {
        glDeleteTextures(1, &tex)
      }
    case "texImage2D":
      let data = decodeBinary(op.count > 9 ? op[9] : nil)
      if let data {
        data.withUnsafeBytes { raw in
          glTexImage2D(
            enumArg(1), GLint(intArg(2)), GLint(enumArg(3)),
            GLsizei(intArg(4)), GLsizei(intArg(5)), GLint(intArg(6)),
            enumArg(7), enumArg(8), raw.baseAddress
          )
        }
      } else {
        glTexImage2D(
          enumArg(1), GLint(intArg(2)), GLint(enumArg(3)),
          GLsizei(intArg(4)), GLsizei(intArg(5)), GLint(intArg(6)),
          enumArg(7), enumArg(8), nil
        )
      }
    case "texImage2DImage":
      if op.count >= 7, let imageId = op[6] as? String, let cgImage = imageLookup?(imageId),
         let rgba = decodeCGImageRGBA(cgImage, flipY: state.unpackFlipY, premultiply: state.unpackPremultiplyAlpha) {
        rgba.withUnsafeBytes { raw in
          glTexImage2D(
            enumArg(1), GLint(intArg(2)), GLint(enumArg(3)),
            GLsizei(cgImage.width), GLsizei(cgImage.height), 0,
            enumArg(4), enumArg(5), raw.baseAddress
          )
        }
      }
    case "texSubImage2D":
      if let data = decodeBinary(op.count > 9 ? op[9] : nil) {
        data.withUnsafeBytes { raw in
          glTexSubImage2D(
            enumArg(1), GLint(intArg(2)), GLint(intArg(3)), GLint(intArg(4)),
            GLsizei(intArg(5)), GLsizei(intArg(6)), enumArg(7), enumArg(8), raw.baseAddress
          )
        }
      }
    case "texSubImage2DImage":
      if op.count >= 8, let imageId = op[7] as? String, let cgImage = imageLookup?(imageId),
         let rgba = decodeCGImageRGBA(cgImage, flipY: state.unpackFlipY, premultiply: state.unpackPremultiplyAlpha) {
        rgba.withUnsafeBytes { raw in
          glTexSubImage2D(
            enumArg(1), GLint(intArg(2)), GLint(intArg(3)), GLint(intArg(4)),
            GLsizei(cgImage.width), GLsizei(cgImage.height), enumArg(5), enumArg(6), raw.baseAddress
          )
        }
      }
    case "copyTexImage2D":
      glCopyTexImage2D(
        enumArg(1), GLint(intArg(2)), enumArg(3),
        GLint(intArg(4)), GLint(intArg(5)), GLsizei(intArg(6)), GLsizei(intArg(7)), GLint(intArg(8))
      )
    case "copyTexSubImage2D":
      glCopyTexSubImage2D(
        enumArg(1), GLint(intArg(2)), GLint(intArg(3)), GLint(intArg(4)),
        GLint(intArg(5)), GLint(intArg(6)), GLsizei(intArg(7)), GLsizei(intArg(8))
      )

    // --- Framebuffers & Renderbuffers ---
    case "createFramebuffer":
      let id = intArg(1)
      var fb: GLuint = 0
      glGenFramebuffers(1, &fb)
      if fb != 0 { state.framebuffers[id] = fb }
    case "bindFramebuffer":
      let id = intArg(2)
      let targetFbo = id == 0 ? state.defaultFbo : (state.framebuffers[id] ?? state.defaultFbo)
      glBindFramebuffer(enumArg(1), targetFbo)
    case "framebufferTexture2D":
      let texId = intArg(4)
      glFramebufferTexture2D(
        enumArg(1), enumArg(2), enumArg(3),
        texId == 0 ? 0 : (state.textures[texId] ?? 0),
        GLint(intArg(5))
      )
    case "framebufferRenderbuffer":
      let rbId = intArg(4)
      glFramebufferRenderbuffer(
        enumArg(1), enumArg(2), enumArg(3),
        rbId == 0 ? 0 : (state.renderbuffers[rbId] ?? 0)
      )
    case "deleteFramebuffer":
      let id = intArg(1)
      if var fb = state.framebuffers.removeValue(forKey: id) {
        glDeleteFramebuffers(1, &fb)
      }
    case "createRenderbuffer":
      let id = intArg(1)
      var rb: GLuint = 0
      glGenRenderbuffers(1, &rb)
      if rb != 0 { state.renderbuffers[id] = rb }
    case "bindRenderbuffer":
      let id = intArg(2)
      glBindRenderbuffer(enumArg(1), id == 0 ? 0 : (state.renderbuffers[id] ?? 0))
    case "renderbufferStorage":
      glRenderbufferStorage(enumArg(1), enumArg(2), GLsizei(intArg(3)), GLsizei(intArg(4)))
    case "deleteRenderbuffer":
      let id = intArg(1)
      if var rb = state.renderbuffers.removeValue(forKey: id) {
        glDeleteRenderbuffers(1, &rb)
      }
    default:
      break
    }
  }

  private func decodeCGImageRGBA(_ image: CGImage, flipY: Bool, premultiply: Bool) -> [UInt8]? {
    let w = image.width
    let h = image.height
    guard w > 0, h > 0 else { return nil }
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    let alphaInfo: CGImageAlphaInfo = premultiply ? .premultipliedLast : .last
    guard let ctx = CGContext(
      data: &bytes,
      width: w,
      height: h,
      bitsPerComponent: 8,
      bytesPerRow: w * 4,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: alphaInfo.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    ) else { return nil }
    if flipY {
      ctx.translateBy(x: 0, y: CGFloat(h))
      ctx.scaleBy(x: 1, y: -1)
    }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return bytes
  }

  // MARK: - Synchronous Queries

  private func executeQuery(_ query: [Any], state: ContextState) -> Any {
    guard let name = query.first as? String else { return NSNull() }
    let intArg = { (idx: Int) -> Int in
      idx < query.count ? (query[idx] as? NSNumber)?.intValue ?? 0 : 0
    }
    let enumArg = { (idx: Int) -> GLenum in
      idx < query.count ? GLenum((query[idx] as? NSNumber)?.uint32Value ?? 0) : 0
    }

    switch name {
    case "getShaderParameter":
      guard let shader = state.shaders[intArg(1)] else { return NSNull() }
      let pname = enumArg(2)
      var val: GLint = 0
      glGetShaderiv(shader, pname, &val)
      if pname == GLenum(GL_COMPILE_STATUS) || pname == GLenum(GL_DELETE_STATUS) {
        return val != 0
      }
      return Int(val)

    case "getShaderInfoLog":
      guard let shader = state.shaders[intArg(1)] else { return "" }
      var len: GLint = 0
      glGetShaderiv(shader, GLenum(GL_INFO_LOG_LENGTH), &len)
      guard len > 0 else { return "" }
      var buf = [GLchar](repeating: 0, count: Int(len))
      var written: GLsizei = 0
      glGetShaderInfoLog(shader, GLsizei(len), &written, &buf)
      return String(cString: buf)

    case "linkProgramInfo":
      guard let prog = state.programs[intArg(1)] else {
        return ["linked": false, "attribs": [String: Int]()]
      }
      var linked: GLint = 0
      glGetProgramiv(prog, GLenum(GL_LINK_STATUS), &linked)
      var attribs: [String: Int] = [:]
      if linked != 0 {
        var count: GLint = 0
        var maxLen: GLint = 0
        glGetProgramiv(prog, GLenum(GL_ACTIVE_ATTRIBUTES), &count)
        glGetProgramiv(prog, GLenum(GL_ACTIVE_ATTRIBUTE_MAX_LENGTH), &maxLen)
        let bufSize = max(1, Int(maxLen))
        var nameBuf = [GLchar](repeating: 0, count: bufSize)
        for i in 0..<Int(count) {
          var length: GLsizei = 0
          var size: GLint = 0
          var type: GLenum = 0
          glGetActiveAttrib(prog, GLuint(i), GLsizei(bufSize), &length, &size, &type, &nameBuf)
          let attrName = String(cString: nameBuf)
          let loc = glGetAttribLocation(prog, nameBuf)
          if !attrName.isEmpty && loc >= 0 {
            attribs[attrName] = Int(loc)
          }
        }
      }
      return ["linked": linked != 0, "attribs": attribs]

    case "getProgramParameter":
      guard let prog = state.programs[intArg(1)] else { return NSNull() }
      let pname = enumArg(2)
      var val: GLint = 0
      glGetProgramiv(prog, pname, &val)
      if pname == GLenum(GL_LINK_STATUS) || pname == GLenum(GL_VALIDATE_STATUS) || pname == GLenum(GL_DELETE_STATUS) {
        return val != 0
      }
      return Int(val)

    case "getProgramInfoLog":
      guard let prog = state.programs[intArg(1)] else { return "" }
      var len: GLint = 0
      glGetProgramiv(prog, GLenum(GL_INFO_LOG_LENGTH), &len)
      guard len > 0 else { return "" }
      var buf = [GLchar](repeating: 0, count: Int(len))
      var written: GLsizei = 0
      glGetProgramInfoLog(prog, GLsizei(len), &written, &buf)
      return String(cString: buf)

    case "getAttribLocation":
      guard let prog = state.programs[intArg(1)], query.count >= 3, let attr = query[2] as? String else {
        return -1
      }
      return Int(attr.withCString { glGetAttribLocation(prog, $0) })

    case "getUniformLocation":
      guard let prog = state.programs[intArg(1)], query.count >= 4, let uName = query[2] as? String else {
        return false
      }
      let uniformId = intArg(3)
      let loc = uName.withCString { glGetUniformLocation(prog, $0) }
      if loc < 0 { return false }
      state.uniforms[uniformId] = loc
      return true

    case "getActiveAttrib":
      guard let prog = state.programs[intArg(1)] else { return NSNull() }
      var maxLen: GLint = 0
      glGetProgramiv(prog, GLenum(GL_ACTIVE_ATTRIBUTE_MAX_LENGTH), &maxLen)
      let bufSize = max(1, Int(maxLen))
      var nameBuf = [GLchar](repeating: 0, count: bufSize)
      var length: GLsizei = 0
      var size: GLint = 0
      var type: GLenum = 0
      glGetActiveAttrib(prog, GLuint(max(0, intArg(2))), GLsizei(bufSize), &length, &size, &type, &nameBuf)
      guard length > 0 else { return NSNull() }
      return ["name": String(cString: nameBuf), "size": Int(size), "type": Int(type)]

    case "getActiveUniform":
      guard let prog = state.programs[intArg(1)] else { return NSNull() }
      var maxLen: GLint = 0
      glGetProgramiv(prog, GLenum(GL_ACTIVE_UNIFORM_MAX_LENGTH), &maxLen)
      let bufSize = max(1, Int(maxLen))
      var nameBuf = [GLchar](repeating: 0, count: bufSize)
      var length: GLsizei = 0
      var size: GLint = 0
      var type: GLenum = 0
      glGetActiveUniform(prog, GLuint(max(0, intArg(2))), GLsizei(bufSize), &length, &size, &type, &nameBuf)
      guard length > 0 else { return NSNull() }
      return ["name": String(cString: nameBuf), "size": Int(size), "type": Int(type)]

    case "getError":
      return Int(glGetError())

    case "isEnabled":
      return glIsEnabled(enumArg(1)) != 0

    case "checkFramebufferStatus":
      return Int(glCheckFramebufferStatus(enumArg(1)))

    case "getShaderPrecisionFormat":
      var range = [GLint](repeating: 0, count: 2)
      var precision: GLint = 0
      glGetShaderPrecisionFormat(enumArg(1), enumArg(2), &range, &precision)
      return [
        "rangeMin": Int(range[0]),
        "rangeMax": Int(range[1]),
        "precision": Int(precision),
      ]

    case "getParameter":
      let pname = enumArg(1)
      switch pname {
      case GLenum(GL_VENDOR), GLenum(GL_RENDERER), GLenum(GL_VERSION), GLenum(GL_SHADING_LANGUAGE_VERSION):
        if let ptr = glGetString(pname) {
          return String(cString: ptr)
        }
        return ""
      case GLenum(GL_VIEWPORT), GLenum(GL_SCISSOR_BOX):
        var vals = [GLint](repeating: 0, count: 4)
        glGetIntegerv(pname, &vals)
        return vals.map { Int($0) }
      case GLenum(GL_MAX_VIEWPORT_DIMS):
        var vals = [GLint](repeating: 0, count: 2)
        glGetIntegerv(pname, &vals)
        return vals.map { Int($0) }
      case GLenum(GL_COLOR_CLEAR_VALUE), GLenum(GL_BLEND_COLOR):
        var vals = [GLfloat](repeating: 0, count: 4)
        glGetFloatv(pname, &vals)
        return vals.map { Double($0) }
      case GLenum(GL_DEPTH_RANGE), GLenum(GL_ALIASED_POINT_SIZE_RANGE), GLenum(GL_ALIASED_LINE_WIDTH_RANGE):
        var vals = [GLfloat](repeating: 0, count: 2)
        glGetFloatv(pname, &vals)
        return vals.map { Double($0) }
      case GLenum(GL_DEPTH_WRITEMASK):
        var val: GLboolean = 0
        glGetBooleanv(pname, &val)
        return val != 0
      default:
        var val: GLint = 0
        glGetIntegerv(pname, &val)
        return Int(val)
      }

    default:
      return NSNull()
    }
  }
}
