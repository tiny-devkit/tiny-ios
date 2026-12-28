import SwiftUI
import UIKit
import TinyKit

struct MiniProgramPresentation: Identifiable {
  let id = UUID()
  let app: AppInfo
  let program: TinyProgram
}

/// A remote mini-program opened via QR code / LAN URL so it stays visible and
/// re-openable (and closable) in the main launcher list alongside bundled apps.
struct RemoteAppEntry: Identifiable, Equatable {
  var id: String { rawURL }
  let rawURL: String
  let hostDisplay: String
  var app: AppInfo
  var appRoot: URL
}

@MainActor
final class LauncherModel: ObservableObject {
  static let maxLiveSessions = 3
  static let appRoot = (
    Bundle.main.resourceURL ?? URL(fileURLWithPath: "/")
  ).appendingPathComponent("Generated", isDirectory: true)

  @Published var apps: [AppInfo] = []
  @Published var remoteApps: [RemoteAppEntry] = []
  @Published var loadError: String?
  @Published var activePresentation: MiniProgramPresentation?
  @Published private(set) var liveAppIds: [String] = []
  @Published var smoke: Bool
  @Published var showExplorerScanner = false
  @Published var traceOnLaunch = false
  @Published var pendingTraceShare: ShareTraceFile?
  @Published private(set) var recentExplorerURLs: [String] = UserDefaults.standard.stringArray(forKey: "tiny.explorer.recent") ?? []

  private let remoteLoader = RemoteProgramLoader()

  private let launchAppId: String?
  private let launchPage: String?
  private let runSessionSmoke: Bool
  private var sessions: [String: TinyProgram] = [:]
  private var recency: [String] = []

  init() {
    let arguments = ProcessInfo.processInfo.arguments
    if let index = arguments.firstIndex(of: "-TINY_AUTOLAUNCH"), index + 1 < arguments.count {
      launchAppId = arguments[index + 1]
    } else {
      launchAppId = nil
    }
    if let index = arguments.firstIndex(of: "-TINY_PAGE"), index + 1 < arguments.count {
      launchPage = arguments[index + 1]
    } else {
      launchPage = nil
    }
    smoke = arguments.contains("-TINY_SMOKE")
    runSessionSmoke = arguments.contains("-TINY_LRU_SMOKE")
  }

  func load() {
    do {
      apps = try AppRegistry.load()
      HostDebug.log("apps loaded: \(apps.map { $0.id }.joined(separator: ","))")
      loadError = nil
      if runSessionSmoke {
        runSessionPoolSmoke()
      } else if let launchAppId, let app = apps.first(where: { $0.id == launchAppId }) {
        let target = launchPage.map {
          AppInfo(id: app.id, label: app.label, title: app.title, pages: app.pages, firstPage: $0)
        } ?? app
        open(target)
      }
    } catch {
      loadError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      HostDebug.log("app registry failed: \(loadError ?? "")")
    }
  }

  func runRenderSurfaceSmoke() {
    TinyKitDiagnostics.runRenderSurfaceSmoke(
      runtimeRoot: TinyRuntimeAssets.runtimeRoot,
      appRoot: Self.appRoot
    )
  }

  func runNativeHostCoreSmoke() {
    guard let defaultApp = apps.first(where: { $0.id == "parity-demo" }) ?? apps.first else { return }
    TinyKitDiagnostics.runNativeHostCoreSmoke(
      app: defaultApp,
      runtimeRoot: TinyRuntimeAssets.runtimeRoot,
      appRoot: Self.appRoot
    )
  }

  func open(_ app: AppInfo) {
    let session = acquireSession(for: app, appRoot: Self.appRoot)
    activePresentation = MiniProgramPresentation(app: app, program: session)
    session.setVisible(true)
    HostDebug.log("launcher open \(app.id); live=\(liveAppIds.joined(separator: ","))")
  }

  /// Re-open an existing kept-alive remote entry immediately without re-downloading,
  /// or fetch fresh artifacts if its session was closed.
  func openRemoteEntry(_ entry: RemoteAppEntry) {
    if let existing = sessions[entry.app.id], !existing.isClosed {
      touch(entry.app.id)
      publishLiveApps()
      activePresentation = MiniProgramPresentation(app: entry.app, program: existing)
      existing.setVisible(true)
      HostDebug.log("launcher resume remote \(entry.app.id); live=\(liveAppIds.joined(separator: ","))")
      return
    }
    openRemote(rawURL: entry.rawURL)
  }

  /// Open a remote mini-program from a `tiny dev --lan` QR code or URL (ADR-0037 Phase 4B).
  func openRemote(rawURL: String) {
    showExplorerScanner = false
    Task {
      do {
        let loaded = try await remoteLoader.load(rawURL: rawURL)
        rememberExplorerURL(rawURL)
        remoteLoader.onReloadRequested = { [weak self] in
          self?.openRemote(rawURL: rawURL)
        }

        // If this URL already had a previous manifest hash session, cleanly replace it.
        if let existingIdx = remoteApps.firstIndex(where: { $0.rawURL == rawURL }) {
          let prevAppId = remoteApps[existingIdx].app.id
          if prevAppId != loaded.app.id {
            removeSession(appId: prevAppId)
          }
          remoteApps.remove(at: existingIdx)
        }

        let hostDisplay = Self.formatRemoteHost(loaded.target.manifestURL, fallback: rawURL)
        let entry = RemoteAppEntry(
          rawURL: rawURL,
          hostDisplay: hostDisplay,
          app: loaded.app,
          appRoot: loaded.appRoot
        )
        remoteApps.insert(entry, at: 0)

        // Replace any previous session for the same appId so fresh artifacts take effect.
        removeSession(appId: loaded.app.id)
        let program = acquireSession(for: loaded.app, appRoot: loaded.appRoot)
        activePresentation = MiniProgramPresentation(app: loaded.app, program: program)
        program.setVisible(true)
        loadError = nil
        HostDebug.log("launcher open remote \(loaded.app.id) from \(hostDisplay); live=\(liveAppIds.joined(separator: ","))")
      } catch {
        loadError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      }
    }
  }

  /// Re-enter a running mini-program (re-fetches remote bundles in-place, restarts bundled apps).
  func reenter(_ program: TinyProgram) {
    if let idx = remoteApps.firstIndex(where: { $0.app.id == program.app.id }) {
      let rawURL = remoteApps[idx].rawURL
      let oldAppId = program.app.id
      Task {
        do {
          let loaded = try await remoteLoader.load(rawURL: rawURL)
          let hostDisplay = Self.formatRemoteHost(loaded.target.manifestURL, fallback: rawURL)
          if let curIdx = remoteApps.firstIndex(where: { $0.rawURL == rawURL }) {
            remoteApps[curIdx] = RemoteAppEntry(
              rawURL: rawURL,
              hostDisplay: hostDisplay,
              app: loaded.app,
              appRoot: loaded.appRoot
            )
          }
          if oldAppId != loaded.app.id {
            sessions.removeValue(forKey: oldAppId)
            sessions[loaded.app.id] = program
            recency.removeAll { $0 == oldAppId }
            touch(loaded.app.id)
            publishLiveApps()
          }
          program.reload(
            app: loaded.app,
            appRoot: loaded.appRoot,
            traceOnLaunch: traceOnLaunch || program.isTracing
          )
        } catch {
          program.reload(traceOnLaunch: traceOnLaunch || program.isTracing)
        }
      }
      return
    }
    program.reload(traceOnLaunch: traceOnLaunch || program.isTracing)
  }

  func sendTraceToDevServer(_ trace: Any) {
    remoteLoader.sendTraceExport(trace)
  }

  func isRemoteApp(_ appId: String) -> Bool {
    remoteApps.contains { $0.app.id == appId }
  }

  /// Kill a kept-alive session from the launcher list without removing the app entry.
  /// If the session was recording a full-lifecycle trace, stop and export it before teardown.
  func killSession(appId: String) {
    if activePresentation?.app.id == appId {
      activePresentation = nil
    }
    removeSession(appId: appId, exportIfTracing: true)
    HostDebug.log("launcher killed \(appId); live=\(liveAppIds.joined(separator: ","))")
  }

  /// Kill all kept-alive background sessions from the launcher header.
  func killAllSessions() {
    let activeId = activePresentation?.app.id
    for appId in Array(sessions.keys) where appId != activeId {
      removeSession(appId: appId, exportIfTracing: true)
    }
    HostDebug.log("launcher killed all background sessions")
  }

  /// Remove a remote entry from the launcher list (killing its session if alive).
  func removeRemoteEntry(_ entry: RemoteAppEntry) {
    killSession(appId: entry.app.id)
    remoteApps.removeAll { $0.rawURL == entry.rawURL }
  }

  private static func formatRemoteHost(_ url: URL, fallback: String) -> String {
    guard let host = url.host else { return fallback }
    if let port = url.port {
      return "\(host):\(port)"
    }
    return host
  }

  private func rememberExplorerURL(_ url: String) {
    var next = recentExplorerURLs.filter { $0 != url }
    next.insert(url, at: 0)
    if next.count > 8 { next = Array(next.prefix(8)) }
    recentExplorerURLs = next
    UserDefaults.standard.set(next, forKey: "tiny.explorer.recent")
  }

  func close(_ session: TinyProgram) {
    if activePresentation?.program === session {
      activePresentation = nil
    }
    removeSession(appId: session.app.id)
  }

  func evictInactiveSessions() {
    let activeId = activePresentation?.app.id
    let victims = recency.filter { $0 != activeId }
    guard !victims.isEmpty else { return }
    HostDebug.log("launcher memory warning; evicting \(victims.joined(separator: ","))")
    for appId in victims {
      removeSession(appId: appId)
    }
  }

  func isLive(_ app: AppInfo) -> Bool {
    if let session = sessions[app.id], !session.isClosed {
      return true
    }
    return false
  }

  func isTracing(_ app: AppInfo) -> Bool {
    if let session = sessions[app.id], !session.isClosed {
      return session.isTracing
    }
    return false
  }

  private func acquireSession(for app: AppInfo, appRoot: URL) -> TinyProgram {
    let session = reusableSession(for: app, appRoot: appRoot)
    touch(app.id)
    var protectedIds: Set<String> = [app.id]
    if let activeId = activePresentation?.app.id {
      protectedIds.insert(activeId)
    }
    evictIfNeeded(protecting: protectedIds)
    publishLiveApps()
    return session
  }

  private func reusableSession(for app: AppInfo, appRoot: URL) -> TinyProgram {
    if let session = sessions[app.id], !session.isClosed {
      return session
    }
    if let stale = sessions.removeValue(forKey: app.id) {
      stale.close()
    }
    let session = TinyProgram(
      app: app,
      appRoot: appRoot,
      smoke: smoke,
      traceOnLaunch: traceOnLaunch
    )
    sessions[app.id] = session
    return session
  }

  private func touch(_ appId: String) {
    recency.removeAll { $0 == appId }
    recency.append(appId)
  }

  private func evictIfNeeded(protecting protectedIds: Set<String>) {
    while sessions.count > Self.maxLiveSessions {
      guard let victim = recency.first(where: { !protectedIds.contains($0) }) else {
        break
      }
      HostDebug.log("evicting LRU mini-program \(victim) (limit=\(Self.maxLiveSessions))")
      removeSession(appId: victim)
    }
  }

  private func removeSession(appId: String, exportIfTracing: Bool = false) {
    recency.removeAll { $0 == appId }
    if let session = sessions.removeValue(forKey: appId) {
      if exportIfTracing, session.isTracing {
        if let trace = session.closeAndExportTrace() {
          if isRemoteApp(appId) {
            sendTraceToDevServer(trace)
          } else if let file = ShareTraceFile.write(appId: appId, trace: trace) {
            pendingTraceShare = file
          }
        }
      } else {
        session.close()
      }
    }
    publishLiveApps()
  }

  private func publishLiveApps() {
    liveAppIds = Array(recency.reversed())
  }

  private func runSessionPoolSmoke() {
    guard apps.count >= 4 else {
      HostDebug.writeResult([
        "ok": false,
        "error": "need at least four apps for the LRU smoke",
        "apps": apps.map(\.id),
      ], name: "session-lru-smoke.json")
      return
    }
    let firstApp = apps[0]
    let evictedApp = apps[1]
    let thirdApp = apps[2]
    let fourthApp = apps[3]
    let first = acquireSession(for: firstApp, appRoot: Self.appRoot)
    _ = acquireSession(for: evictedApp, appRoot: Self.appRoot)
    _ = acquireSession(for: thirdApp, appRoot: Self.appRoot)
    let reopened = acquireSession(for: firstApp, appRoot: Self.appRoot)
    let reused = first === reopened
    _ = acquireSession(for: fourthApp, appRoot: Self.appRoot)
    let live = Set(sessions.keys)
    let expected = Set([firstApp.id, thirdApp.id, fourthApp.id])
    let evicted = !live.contains(evictedApp.id)
    let ok = reused && evicted && live == expected && sessions.count == LauncherModel.maxLiveSessions
    let result: [String: Any] = [
      "ok": ok,
      "runId": HostDebug.runId,
      "reused": reused,
      "evicted": evicted,
      "evictedApp": evictedApp.id,
      "maxLiveSessions": LauncherModel.maxLiveSessions,
      "expected": Array(expected),
      "live": Array(live),
    ]
    HostDebug.writeResult(result, name: "session-lru-smoke.json")
    HostDebug.log(
      "session LRU smoke ok=\(ok) reused=\(reused) evicted=\(evicted) " +
      "live=\(live.sorted().joined(separator: ","))"
    )
    for appId in recency {
      removeSession(appId: appId)
    }
  }
}

struct LauncherView: View {
  @StateObject private var model = LauncherModel()
  @State private var scanButtonInteractive = true

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          header

          if let loadError = model.loadError {
            errorCard(loadError)
          }

          if !model.remoteApps.isEmpty {
            sectionHeader("扫码开发 · 局域网预览")
            ForEach(Array(model.remoteApps.enumerated()), id: \.element.id) { index, entry in
              remoteAppCard(entry, index: index)
            }
          }

          sectionHeader("内置示例")
          if model.apps.isEmpty && model.loadError == nil {
            emptyCard
          } else {
            ForEach(Array(model.apps.enumerated()), id: \.element.id) { index, app in
              bundledAppCard(app, index: index)
            }
          }

          footer
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 28)
      }
      .background(Color(uiColor: .systemGroupedBackground))
      .navigationTitle("Tiny Explorer")
      .navigationBarTitleDisplayMode(.large)
      .toolbar {
        ToolbarItemGroup(placement: .topBarTrailing) {
          Button {
            model.traceOnLaunch.toggle()
          } label: {
            HStack(spacing: 4) {
              Image(systemName: model.traceOnLaunch ? "record.circle.fill" : "record.circle")
                .font(.system(size: 13, weight: .semibold))
              Text(model.traceOnLaunch ? "冷启录制开" : "冷启录制")
                .font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(model.traceOnLaunch ? .red : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
              Capsule().fill(model.traceOnLaunch ? Color.red.opacity(0.14) : Color.secondary.opacity(0.10))
            )
          }
          .buttonStyle(.plain)
          .allowsHitTesting(scanButtonInteractive)

          Button {
            model.showExplorerScanner = true
          } label: {
            Label("扫码调试", systemImage: "qrcode.viewfinder")
          }
          .allowsHitTesting(scanButtonInteractive)
        }
      }
    }
    .onChange(of: model.activePresentation?.id) { newId in
      if newId != nil {
        scanButtonInteractive = false
      } else {
        // Prevent touch-up bleed-through onto the top-right toolbar button
        // located directly beneath the mini-program capsule dismiss ring.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
          if model.activePresentation == nil {
            scanButtonInteractive = true
          }
        }
      }
    }
    .sheet(isPresented: $model.showExplorerScanner) {
      ExplorerScannerView(
        recentURLs: model.recentExplorerURLs,
        onSelectURL: { url in model.openRemote(rawURL: url) },
        onCancel: { model.showExplorerScanner = false }
      )
    }
    .sheet(item: $model.pendingTraceShare) { item in
      ActivityShareSheet(items: [item.url])
        .ignoresSafeArea()
    }
    .fullScreenCover(item: $model.activePresentation) { presentation in
      TinyProgramView(
        program: presentation.program,
        onClose: {
          model.close(presentation.program)
        },
        onReenter: {
          model.reenter(presentation.program)
        },
        onTraceExport: model.isRemoteApp(presentation.app.id)
          ? { trace in model.sendTraceToDevServer(trace) }
          : nil
      )
    }
    .task {
      model.load()
      if model.smoke {
        model.runRenderSurfaceSmoke()
        if ProcessInfo.processInfo.arguments.contains("-TINY_HOSTCORE_SMOKE") {
          model.runNativeHostCoreSmoke()
        }
      }
    }
    .onReceive(NotificationCenter.default.publisher(
      for: UIApplication.didReceiveMemoryWarningNotification
    )) { _ in
      model.evictInactiveSessions()
    }
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("支持扫码连接 `tiny dev --lan` 实时预览，也支持运行内置双渲染基准应用。")
        .font(.system(size: 14))
        .foregroundColor(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      // Always reserve a fixed-height status row so opening the first mini-program
      // never shifts the card list during the fullScreenCover presentation transition.
      HStack {
        Label(
          "\(model.liveAppIds.count)/\(LauncherModel.maxLiveSessions) 个小程序保活中",
          systemImage: "memorychip"
        )
        .font(.system(size: 12, weight: .medium))
        .foregroundColor(model.liveAppIds.isEmpty ? .secondary : Color.accentColor)

        Spacer()

        if !model.liveAppIds.isEmpty {
          Button {
            model.killAllSessions()
          } label: {
            Text("全部关闭")
              .font(.system(size: 12, weight: .semibold))
              .foregroundColor(.red)
              .padding(.horizontal, 10)
              .padding(.vertical, 4)
              .background(Capsule().fill(Color.red.opacity(0.10)))
          }
          .buttonStyle(.plain)
        }
      }
      .frame(height: 28)
    }
    .padding(.vertical, 4)
  }

  private func sectionHeader(_ title: String) -> some View {
    Text(title)
      .font(.system(size: 13, weight: .semibold))
      .foregroundColor(.secondary)
      .padding(.top, 4)
  }

  private func remoteAppCard(_ entry: RemoteAppEntry, index: Int) -> some View {
    let live = model.isLive(entry.app)
    return HStack(spacing: 14) {
      Button {
        model.openRemoteEntry(entry)
      } label: {
        HStack(spacing: 14) {
          ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
              .fill(
                LinearGradient(
                  colors: [
                    Color(red: 0.16, green: 0.56, blue: 0.98),
                    Color(red: 0.44, green: 0.34, blue: 0.95),
                  ],
                  startPoint: .topLeading,
                  endPoint: .bottomTrailing
                )
              )
            Image(systemName: "qrcode")
              .font(.system(size: 20, weight: .semibold))
              .foregroundColor(.white)
          }
          .frame(width: 52, height: 52)

          VStack(alignment: .leading, spacing: 3) {
            Text(entry.app.label)
              .font(.system(size: 16, weight: .semibold))
              .foregroundColor(.primary)
              .lineLimit(1)
            Text(entry.hostDisplay)
              .font(.system(size: 12, design: .monospaced))
              .foregroundColor(.secondary)
              .lineLimit(1)
            HStack(spacing: 6) {
              Text("\(entry.app.pages) 个页面")
                .foregroundColor(Color.secondary.opacity(0.85))
              if live {
                Text("保活中")
                  .foregroundColor(.green)
                  .padding(.horizontal, 6)
                  .padding(.vertical, 2)
                  .background(Capsule().fill(Color.green.opacity(0.12)))
                if model.isTracing(entry.app) {
                  Text("录制中")
                    .foregroundColor(.red)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.red.opacity(0.12)))
                }
              } else {
                Text("已关闭")
                  .foregroundColor(.secondary)
                  .padding(.horizontal, 6)
                  .padding(.vertical, 2)
                  .background(Capsule().fill(Color.secondary.opacity(0.12)))
              }
            }
            .font(.system(size: 11, weight: .medium))
            .frame(height: 18)
          }

          Spacer(minLength: 4)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if live {
        Button {
          model.killSession(appId: entry.app.id)
        } label: {
          Label("关闭", systemImage: "xmark")
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(.red)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.red.opacity(0.12)))
        }
        .buttonStyle(.plain)
      } else {
        Button {
          model.removeRemoteEntry(entry)
        } label: {
          Image(systemName: "trash")
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(.secondary)
            .padding(8)
            .background(Circle().fill(Color.secondary.opacity(0.10)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("移除记录")
      }
    }
    .padding(16)
    .background(
      RoundedRectangle(cornerRadius: 18, style: .continuous)
        .fill(Color(uiColor: .secondarySystemGroupedBackground))
        .shadow(color: .black.opacity(0.04), radius: 10, y: 4)
    )
  }

  private func bundledAppCard(_ app: AppInfo, index: Int) -> some View {
    let live = model.isLive(app)
    return HStack(spacing: 14) {
      Button {
        model.open(app)
      } label: {
        HStack(spacing: 14) {
          ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
              .fill(iconGradient(index: index))
            Image(systemName: iconName(index: index))
              .font(.system(size: 20, weight: .semibold))
              .foregroundColor(.white)
          }
          .frame(width: 52, height: 52)

          VStack(alignment: .leading, spacing: 3) {
            Text(app.label)
              .font(.system(size: 16, weight: .semibold))
              .foregroundColor(.primary)
              .lineLimit(1)
            Text(app.title == app.label ? app.firstPage : app.title)
              .font(.system(size: 13))
              .foregroundColor(.secondary)
              .lineLimit(1)
            HStack(spacing: 6) {
              Text("\(app.pages) 个页面")
                .foregroundColor(Color.secondary.opacity(0.8))
              if live {
                Text("保活中")
                  .foregroundColor(.green)
                  .padding(.horizontal, 6)
                  .padding(.vertical, 2)
                  .background(Capsule().fill(Color.green.opacity(0.12)))
                if model.isTracing(app) {
                  Text("录制中")
                    .foregroundColor(.red)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.red.opacity(0.12)))
                }
              }
            }
            .font(.system(size: 11, weight: .medium))
            .frame(height: 18)
          }

          Spacer(minLength: 4)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if live {
        Button {
          model.killSession(appId: app.id)
        } label: {
          Label("关闭", systemImage: "xmark")
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(.red)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.red.opacity(0.12)))
        }
        .buttonStyle(.plain)
      } else {
        Image(systemName: "chevron.right")
          .font(.system(size: 13, weight: .semibold))
          .foregroundColor(Color.secondary.opacity(0.5))
      }
    }
    .padding(16)
    .background(
      RoundedRectangle(cornerRadius: 18, style: .continuous)
        .fill(Color(uiColor: .secondarySystemGroupedBackground))
        .shadow(color: .black.opacity(0.04), radius: 10, y: 4)
    )
  }

  private var emptyCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("没有找到小程序")
        .font(.system(size: 15, weight: .semibold))
      Text("请先运行 `pnpm ios:assets` 生成产物，或点击右上角扫码连接本地开发服务。")
        .font(.system(size: 13))
        .foregroundColor(.secondary)
    }
    .padding(18)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .fill(Color(uiColor: .secondarySystemGroupedBackground))
    )
  }

  private func errorCard(_ message: String) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Label("加载失败", systemImage: "exclamationmark.triangle.fill")
        .font(.system(size: 14, weight: .semibold))
        .foregroundColor(.orange)
      Text(message)
        .font(.system(size: 12))
        .foregroundColor(.secondary)
        .textSelection(.enabled)
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .fill(Color.orange.opacity(0.08))
    )
  }

  private var footer: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("Tiny Explorer")
        .font(.system(size: 12, weight: .semibold))
        .foregroundColor(.secondary)
      Text("渲染层 WKWebView / Skyline · 逻辑层 JavaScriptCore · 最近 3 个会话保活")
        .font(.system(size: 11))
        .foregroundColor(Color.secondary.opacity(0.75))
    }
    .padding(.top, 10)
  }

  private func iconGradient(index: Int) -> LinearGradient {
    let palettes: [(Color, Color)] = [
      (Color(red: 0.12, green: 0.72, blue: 0.42), Color(red: 0.04, green: 0.55, blue: 0.78)),
      (Color(red: 0.98, green: 0.55, blue: 0.22), Color(red: 0.91, green: 0.27, blue: 0.33)),
      (Color(red: 0.44, green: 0.38, blue: 0.95), Color(red: 0.20, green: 0.64, blue: 0.94)),
    ]
    let palette = palettes[index % palettes.count]
    return LinearGradient(
      colors: [palette.0, palette.1],
      startPoint: .topLeading,
      endPoint: .bottomTrailing
    )
  }

  private func iconName(index: Int) -> String {
    let names = ["square.stack.3d.up.fill", "checklist", "shippingbox.fill"]
    return names[index % names.count]
  }
}
