import CryptoKit
import Foundation

/// Parsed `tiny://explorer?manifest=...&ws=...` deep link scanned from `tiny dev --lan`.
public struct ExplorerTarget: Equatable, Sendable {
  public let manifestURL: URL
  public let webSocketURL: URL?

  public init(manifestURL: URL, webSocketURL: URL?) {
    self.manifestURL = manifestURL
    self.webSocketURL = webSocketURL
  }

  public static func parse(_ raw: String) -> ExplorerTarget? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed) else { return nil }
    if url.scheme == "tiny", url.host == "e" {
      // Compact QR format: `tiny://e/192.168.1.5:5189` or `tiny://e/192.168.1.5:5189/local`
      let parts = url.path.split(separator: "/").map(String.init)
      guard let hostPort = parts.first, !hostPort.isEmpty else { return nil }
      let appId = parts.count > 1 && !parts[1].isEmpty ? parts[1] : "local"
      guard let manifestURL = URL(string: "http://\(hostPort)/runtime/apps/\(appId)/generated/manifest.json") else {
        return nil
      }
      let wsURL = URL(string: "ws://\(hostPort)/__tiny_dev/ws")
      return ExplorerTarget(manifestURL: manifestURL, webSocketURL: wsURL)
    }
    if url.scheme == "tiny", url.host == "explorer",
       let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
      let manifestStr = comps.queryItems?.first(where: { $0.name == "manifest" })?.value
      guard let manifestStr, let manifestURL = URL(string: manifestStr) else { return nil }
      let wsStr = comps.queryItems?.first(where: { $0.name == "ws" })?.value
      let wsURL = wsStr.flatMap(URL.init(string:))
      return ExplorerTarget(manifestURL: manifestURL, webSocketURL: wsURL)
    }
    if url.scheme == "http" || url.scheme == "https" {
      let manifestURL = url.lastPathComponent == "manifest.json"
        ? url
        : url.appendingPathComponent("runtime/apps/local/generated/manifest.json")
      var wsComps = URLComponents(url: manifestURL, resolvingAgainstBaseURL: false)
      wsComps?.scheme = url.scheme == "https" ? "wss" : "ws"
      wsComps?.path = "/__tiny_dev/ws"
      wsComps?.query = nil
      return ExplorerTarget(manifestURL: manifestURL, webSocketURL: wsComps?.url)
    }
    return nil
  }
}

public enum RemoteProgramLoaderError: LocalizedError {
  case invalidURL(String)
  case networkFailure(String)
  case invalidManifest

  public var errorDescription: String? {
    switch self {
    case .invalidURL(let raw):
      return "无效的 Tiny Explorer 链接：\(raw)"
    case .networkFailure(let detail):
      return "拉取远程产物失败：\(detail)"
    case .invalidManifest:
      return "远程 manifest.json 解析失败"
    }
  }
}

/// Downloads compiled artifacts from `tiny dev --lan` into `Caches/TinyExplorer/`
/// and synthesizes the `apps/<id>/app-data.json` layout expected by `TinyProgram`
/// (ADR-0037 Phase 4B).
@MainActor
public final class RemoteProgramLoader {
  public struct LoadedBundle {
    public let app: AppInfo
    public let appRoot: URL
    public let target: ExplorerTarget
  }

  private let session: URLSession
  private var wsTask: URLSessionWebSocketTask?
  public var onHmrUpdate: (([String: Any]) -> Void)?
  public var onReloadRequested: (() -> Void)?

  public init(session: URLSession = .shared) {
    self.session = session
  }

  public func load(rawURL: String) async throws -> LoadedBundle {
    guard let target = ExplorerTarget.parse(rawURL) else {
      throw RemoteProgramLoaderError.invalidURL(rawURL)
    }
    let manifestData = try await fetchBytes(target.manifestURL)
    guard let manifest = try? JSONSerialization.jsonObject(with: manifestData) as? [String: Any] else {
      throw RemoteProgramLoaderError.invalidManifest
    }

    let baseURL = target.manifestURL.deletingLastPathComponent()
    let hashHex = SHA256.hash(data: manifestData)
      .prefix(8)
      .map { String(format: "%02x", $0) }
      .joined()
    let appId = "explorer-\(hashHex)"

    let cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("TinyExplorer/\(appId)", isDirectory: true)
    let appDir = cacheRoot.appendingPathComponent("apps/\(appId)", isDirectory: true)
    try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)

    let entries = manifest["entries"] as? [String: Any] ?? [:]
    let servicePath = (entries["serviceBundle"] as? String)
      ?? (entries["service"] as? String)
      ?? "service.js"
    let templatesPath = entries["templates"] as? String ?? "templates.js"

    async let serviceBytes = fetchBytes(baseURL.appendingPathComponent(servicePath))
    async let templatesBytes = fetchBytes(baseURL.appendingPathComponent(templatesPath))
    let serviceData = try await serviceBytes
    let templatesData = try await templatesBytes
    let serviceSource = String(decoding: serviceData, as: UTF8.self)
    let templatesSource = String(decoding: templatesData, as: UTF8.self)

    // Render WebView evaluates component templates directly from `apps/<id>/assets/templates.js`.
    try writeCachedFile(templatesData, to: appDir.appendingPathComponent("assets/templates.js"))

    // Download stylesheets (and optional `.fpcssb` bincode) referenced by the manifest.
    var stylesMap: [String: String] = [:]
    let styleArtifacts = manifest["styles"] as? [[String: Any]] ?? []
    for style in styleArtifacts {
      for key in ["outputPath", "lowPriorityPath", "rawOutputPath"] {
        if let relPath = style[key] as? String, !relPath.isEmpty, stylesMap[relPath] == nil {
          if let bytes = try? await fetchBytes(baseURL.appendingPathComponent(relPath)) {
            stylesMap[relPath] = String(decoding: bytes, as: UTF8.self)
          }
        }
      }
      if let binPath = style["bincodeOutputPath"] as? String, !binPath.isEmpty {
        if let bytes = try? await fetchBytes(baseURL.appendingPathComponent(binPath)) {
          try? writeCachedFile(bytes, to: appDir.appendingPathComponent("assets/\(binPath)"))
        }
      }
    }

    // Download static assets so `tinyapp://app/apps/<id>/assets/...` resolves locally.
    let assets = manifest["assets"] as? [[String: Any]] ?? []
    for asset in assets {
      let relPath = (asset["path"] as? String) ?? (asset["outputPath"] as? String) ?? ""
      if !relPath.isEmpty {
        if let bytes = try? await fetchBytes(baseURL.appendingPathComponent(relPath)) {
          try? writeCachedFile(bytes, to: appDir.appendingPathComponent("assets/\(relPath)"))
        }
      }
    }

    let pages = manifest["pages"] as? [[String: Any]] ?? []
    let firstPage = (pages.first { ($0["bodyType"] as? String) != "component" }?["path"] as? String)
      ?? (pages.first?["path"] as? String)
      ?? ""
    let appConfig = ((manifest["app"] as? [String: Any])?["configuration"] as? [String: Any])?["effective"] as? [String: Any]
    let title = ((appConfig?["window"] as? [String: Any])?["navigationBarTitleText"] as? String) ?? "Tiny Explorer"

    let appData: [String: Any] = [
      "appId": appId,
      "label": title,
      "manifest": manifest,
      "templatesSource": templatesSource,
      "serviceSource": serviceSource,
      "subPackageSources": [String: String](),
      "styles": stylesMap,
      "assetsBase": "tinyapp://app/apps/\(appId)/assets/",
    ]
    let appDataBytes = try JSONSerialization.data(withJSONObject: appData)
    try writeCachedFile(appDataBytes, to: appDir.appendingPathComponent("app-data.json"))

    let meta: [String: Any] = [
      "id": appId,
      "label": title,
      "title": title,
      "pages": pages.count,
      "firstPage": firstPage,
      "manifest": manifest,
    ]
    let metaBytes = try JSONSerialization.data(withJSONObject: meta)
    try writeCachedFile(metaBytes, to: appDir.appendingPathComponent("meta.json"))

    let appInfo = AppInfo(
      id: appId,
      label: title,
      title: title,
      pages: pages.count,
      firstPage: firstPage
    )
    if let wsURL = target.webSocketURL {
      connectWebSocket(wsURL)
    }
    return LoadedBundle(app: appInfo, appRoot: cacheRoot, target: target)
  }

  public func sendTraceExport(_ trace: Any) {
    guard let wsTask,
          JSONSerialization.isValidJSONObject(trace),
          let data = try? JSONSerialization.data(withJSONObject: ["type": "traceExport", "trace": trace]),
          let text = String(data: data, encoding: .utf8)
    else { return }
    wsTask.send(.string(text)) { _ in }
  }

  public func disconnect() {
    wsTask?.cancel(with: .normalClosure, reason: nil)
    wsTask = nil
  }

  private func connectWebSocket(_ url: URL) {
    disconnect()
    let task = session.webSocketTask(with: url)
    wsTask = task
    task.resume()
    task.send(.string("{\"type\":\"hello\",\"client\":\"tiny-explorer-ios\"}")) { _ in }
    receiveNext(on: task)
  }

  private func receiveNext(on task: URLSessionWebSocketTask) {
    task.receive { [weak self] result in
      guard case .success(let message) = result else { return }
      if case .string(let text) = message,
         let data = text.data(using: .utf8),
         let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
         let type = json["type"] as? String {
        Task { @MainActor [weak self] in
          guard let self else { return }
          if type == "hmr", let update = json["update"] as? [String: Any] {
            self.onHmrUpdate?(update)
          } else if type == "reload" {
            self.onReloadRequested?()
          }
          self.receiveNext(on: task)
        }
      } else {
        Task { @MainActor [weak self] in
          self?.receiveNext(on: task)
        }
      }
    }
  }

  private func fetchBytes(_ url: URL) async throws -> Data {
    var req = URLRequest(url: url)
    req.cachePolicy = .reloadIgnoringLocalCacheData
    do {
      let (data, response) = try await session.data(for: req)
      if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
        throw RemoteProgramLoaderError.networkFailure("HTTP \(http.statusCode) (\(url.lastPathComponent))")
      }
      return data
    } catch let err as RemoteProgramLoaderError {
      throw err
    } catch {
      throw RemoteProgramLoaderError.networkFailure(error.localizedDescription)
    }
  }

  private func writeCachedFile(_ data: Data, to fileURL: URL) throws {
    try FileManager.default.createDirectory(
      at: fileURL.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try data.write(to: fileURL, options: .atomic)
  }
}
