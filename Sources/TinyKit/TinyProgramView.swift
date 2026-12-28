import SwiftUI
import UIKit

public struct TinyProgramView: View {
  @ObservedObject var program: TinyProgram
  let onClose: () -> Void
  let onReenter: (() -> Void)?
  let onTraceExport: ((Any) -> Void)?
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase

  @State private var showActionSheet = false
  @State private var showAboutSheet = false
  @State private var pendingAboutSheet = false
  @State private var pendingTraceShare = false
  @State private var shareTraceFile: ShareTraceFile?
  @State private var toastMessage: String?

  public init(
    program: TinyProgram,
    onClose: @escaping () -> Void,
    onReenter: (() -> Void)? = nil,
    onTraceExport: ((Any) -> Void)? = nil
  ) {
    _program = ObservedObject(wrappedValue: program)
    self.onClose = onClose
    self.onReenter = onReenter
    self.onTraceExport = onTraceExport
  }

  private var app: AppInfo {
    program.app
  }

  private var prefersDarkChrome: Bool {
    program.uiState?.nav.textStyle == "white"
  }

  /// Keep the top edge permanently full-bleed so per-page `TinyPageContainerView`
  /// instances own their own navigation bar without shifting the shared viewport
  /// during `default <-> custom` page transitions.
  private var ignoredEdges: Edge.Set {
    var edges: Edge.Set = [.top]
    if program.uiState?.tabBar == nil || program.uiState?.tabBar?.position == "top" {
      edges.insert(.bottom)
    }
    return edges
  }

  public var body: some View {
    ZStack {
      VStack(spacing: 0) {
        if let tabBar = program.uiState?.tabBar, tabBar.position == "top" {
          tabBarView(tabBar)
            .padding(.top, program.systemInfo.safeAreaTop + ((program.uiState?.nav.custom ?? false) ? 0 : 44))
        }
        NativeHostView(program: program)
        if let tabBar = program.uiState?.tabBar, tabBar.position != "top" {
          tabBarView(tabBar)
        }
      }
      .ignoresSafeArea(edges: ignoredEdges)

      floatingNavigationCapsule
      if let toastMessage {
        toastBanner(toastMessage)
          .transition(.opacity.combined(with: .scale(scale: 0.94)))
      }
      if program.loading {
        loadingOverlay
      }
      if let message = program.errorMessage {
        errorOverlay(message)
      }
    }
    .background(Color.white)
    .preferredColorScheme(prefersDarkChrome ? .dark : .light)
    .sheet(isPresented: $showActionSheet, onDismiss: handleActionSheetDismiss) {
      tinyActionSheet
        .presentationDetents([.height(256)])
        .presentationDragIndicator(.visible)
    }
    .sheet(isPresented: $showAboutSheet) {
      aboutProgramSheet
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
    .sheet(item: $shareTraceFile) { item in
      ActivityShareSheet(items: [item.url])
        .ignoresSafeArea()
    }
    .onAppear {
      program.startIfNeeded()
    }
    .onChange(of: program.exitRequested) { requested in
      if requested {
        onClose()
        dismiss()
      }
    }
    .onChange(of: scenePhase) { phase in
      program.setVisible(phase == .active)
    }
    .onDisappear {
      program.setVisible(false)
    }
    .interactiveDismissDisabled()
  }

  private var floatingNavigationCapsule: some View {
    VStack {
      HStack {
        Spacer(minLength: 0)
        capsuleMenu(dark: program.uiState?.nav.textStyle == "white")
      }
      .padding(.top, program.systemInfo.menuButtonTopInset)
      .padding(.trailing, program.systemInfo.menuButtonTrailingInset)
      Spacer(minLength: 0)
    }
  }

  private func capsuleMenu(dark: Bool) -> some View {
    let foreground: Color = dark ? .white : .black
    let fill = dark ? Color.white.opacity(0.14) : Color.black.opacity(0.045)
    let stroke = dark ? Color.white.opacity(0.18) : Color.black.opacity(0.08)

    return HStack(spacing: 0) {
      Button {
        showActionSheet = true
      } label: {
        CapsuleDots(color: foreground, recording: program.isTracing)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("更多")

      Rectangle()
        .fill(foreground.opacity(0.16))
        .frame(width: 1, height: 14)

      Button {
        dismiss()
      } label: {
        CapsuleRing(color: foreground)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("退回后台")
    }
    .frame(
      width: program.systemInfo.menuButtonWidth,
      height: program.systemInfo.menuButtonHeight
    )
    .background(Capsule().fill(fill))
    .overlay(Capsule().stroke(stroke, lineWidth: 0.5))
  }

  private var currentPagePath: String {
    let path = program.uiState?.path ?? ""
    return path.isEmpty ? app.firstPage : path
  }

  /// Compact Tiny Explorer bottom action sheet opened by tapping the capsule `...` button.
  /// Closing/killing a mini-program session lives in the main launcher list, not here.
  private var tinyActionSheet: some View {
    VStack(spacing: 0) {
      // Header bar: app badge + name + about chevron
      Button {
        pendingAboutSheet = true
        showActionSheet = false
      } label: {
        HStack(spacing: 10) {
          ZStack {
            Circle()
              .fill(Color(red: 0.03, green: 0.76, blue: 0.38))
              .frame(width: 26, height: 26)
            Image(systemName: "sparkles")
              .font(.system(size: 12, weight: .bold))
              .foregroundColor(.white)
          }
          VStack(alignment: .leading, spacing: 1) {
            Text(app.label)
              .font(.system(size: 15, weight: .semibold))
              .foregroundColor(.primary)
              .lineLimit(1)
            Text(currentPagePath)
              .font(.system(size: 11, design: .monospaced))
              .foregroundColor(.secondary)
              .lineLimit(1)
          }
          Spacer()
          Text("关于")
            .font(.system(size: 12))
            .foregroundColor(.secondary)
          Image(systemName: "chevron.right")
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(Color.secondary.opacity(0.6))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
      }
      .buttonStyle(.plain)

      Divider().opacity(0.6)

      // Single compact row: Tiny-native controls & developer diagnostics
      HStack(spacing: 0) {
        weChatActionTile(
          title: "重新进入",
          systemImage: "arrow.clockwise",
          tint: Color(uiColor: .label)
        ) {
          showActionSheet = false
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            if let onReenter {
              onReenter()
            } else {
              program.restart()
            }
          }
        }
        .frame(maxWidth: .infinity)

        weChatActionTile(
          title: "回到首页",
          systemImage: "house",
          tint: Color(uiColor: .label)
        ) {
          showActionSheet = false
          program.reLaunchHome()
        }
        .frame(maxWidth: .infinity)

        weChatActionTile(
          title: "复制路径",
          systemImage: "link",
          tint: Color(uiColor: .label)
        ) {
          UIPasteboard.general.string = currentPagePath
          showActionSheet = false
          showToast("已复制：\(currentPagePath)")
        }
        .frame(maxWidth: .infinity)

        weChatActionTile(
          title: program.isTracing ? "停止录制" : "性能录制",
          systemImage: program.isTracing ? "stop.circle.fill" : "waveform.path.ecg",
          tint: program.isTracing ? .red : Color(red: 0.45, green: 0.35, blue: 0.92)
        ) {
          showActionSheet = false
          togglePerfettoTrace()
        }
        .frame(maxWidth: .infinity)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 18)

      Spacer(minLength: 4)

      // Bottom Cancel button
      Button {
        showActionSheet = false
      } label: {
        Text("取消")
          .font(.system(size: 16, weight: .medium))
          .foregroundColor(.primary)
          .frame(maxWidth: .infinity)
          .frame(height: 50)
          .background(Color(uiColor: .secondarySystemGroupedBackground))
      }
      .buttonStyle(.plain)
    }
    .background(Color(uiColor: .systemGroupedBackground))
    .preferredColorScheme(.light)
  }

  private func weChatActionTile(
    title: String,
    systemImage: String,
    tint: Color,
    disabled: Bool = false,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      VStack(spacing: 7) {
        ZStack {
          RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(uiColor: .secondarySystemGroupedBackground))
            .frame(width: 54, height: 54)
          Image(systemName: systemImage)
            .font(.system(size: 22, weight: .medium))
            .foregroundColor(disabled ? Color.secondary.opacity(0.4) : tint)
        }
        Text(title)
          .font(.system(size: 11))
          .foregroundColor(disabled ? Color.secondary.opacity(0.45) : .secondary)
          .lineLimit(1)
      }
      .frame(width: 66)
    }
    .buttonStyle(.plain)
    .disabled(disabled)
  }

  private var aboutProgramSheet: some View {
    NavigationStack {
      List {
        Section("小程序信息") {
          LabeledContent("名称", value: app.label)
          LabeledContent("AppID", value: app.id)
          LabeledContent("页面总数", value: "\(app.pages)")
          LabeledContent("当前页面", value: currentPagePath)
          LabeledContent("默认首页", value: app.firstPage)
        }
        Section("运行环境") {
          LabeledContent("引擎", value: "Tiny 3.17.5 (glass-easel)")
          LabeledContent("逻辑层", value: "JavaScriptCore")
          LabeledContent("渲染层", value: "WKWebView / Skyline (TSNO v1)")
        }
      }
      .navigationTitle("关于小程序")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("完成") { showAboutSheet = false }
        }
      }
    }
  }

  private func handleActionSheetDismiss() {
    if pendingAboutSheet {
      pendingAboutSheet = false
      showAboutSheet = true
      return
    }
    if pendingTraceShare {
      pendingTraceShare = false
      finishAndExportTrace()
    }
  }

  private func togglePerfettoTrace() {
    if !program.isTracing {
      program.startTrace()
      showToast("已开始 Perfetto 性能录制")
      return
    }
    program.stopTrace()
    if onTraceExport != nil {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
        finishAndExportTrace()
      }
    } else {
      // Wait for the action sheet dismissal animation to finish before presenting
      // the system share sheet so UIKit never drops the presentation.
      pendingTraceShare = true
    }
  }

  private func finishAndExportTrace() {
    guard let trace = program.exportTrace() else {
      showToast("录制已停止（无事件）")
      return
    }
    if let onTraceExport {
      onTraceExport(trace)
      showToast("Trace 已回传至电脑端 (.tiny-traces)")
      return
    }
    guard let file = ShareTraceFile.write(appId: app.id, trace: trace) else {
      showToast("Trace 序列化或写入失败")
      return
    }
    shareTraceFile = file
  }

  private func showToast(_ message: String) {
    withAnimation(.easeOut(duration: 0.18)) {
      toastMessage = message
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
      withAnimation(.easeIn(duration: 0.2)) {
        if toastMessage == message {
          toastMessage = nil
        }
      }
    }
  }

  private func toastBanner(_ message: String) -> some View {
    VStack {
      Spacer()
      Text(message)
        .font(.system(size: 13, weight: .medium))
        .foregroundColor(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Capsule().fill(Color.black.opacity(0.78)))
        .padding(.bottom, 84)
    }
    .allowsHitTesting(false)
  }

  private func tabBarView(_ state: TabBarState) -> some View {
    HStack(spacing: 0) {
      ForEach(state.items) { item in
        Button {
          program.switchTab(item.index)
        } label: {
          VStack(spacing: 2) {
            tabIcon(item, state: state)
              .overlay(alignment: .topTrailing) {
                tabBadge(item)
              }
            Text(item.text)
              .font(.system(size: 10, weight: .medium))
              .foregroundColor(tabColor(item, state: state))
              .lineLimit(1)
          }
          .frame(maxWidth: .infinity)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
    }
    .padding(.top, 6)
    .padding(.bottom, 4)
    .frame(height: 50)
    .background(
      Color(hex: state.backgroundColor)
        .ignoresSafeArea(edges: state.position == "bottom" ? .bottom : [])
    )
    .overlay(alignment: state.position == "bottom" ? .top : .bottom) {
      Rectangle()
        .fill(Color.black.opacity(state.borderStyle == "white" ? 0.08 : 0.16))
        .frame(height: 0.5)
    }
  }

  private func tabColor(_ item: TabBarItemState, state: TabBarState) -> Color {
    item.index == state.selectedIndex
      ? Color(hex: state.selectedColor)
      : Color(hex: state.color)
  }

  @ViewBuilder
  private func tabIcon(_ item: TabBarItemState, state: TabBarState) -> some View {
    let selected = item.index == state.selectedIndex
    if let path = selected ? (item.selectedIconPath ?? item.iconPath) : item.iconPath,
       let image = program.loadAssetImage(path) {
      Image(uiImage: image)
        .resizable()
        .scaledToFit()
        .frame(width: 24, height: 24)
    } else {
      Circle()
        .fill(tabColor(item, state: state))
        .frame(width: 7, height: 7)
        .frame(width: 24, height: 24)
    }
  }

  @ViewBuilder
  private func tabBadge(_ item: TabBarItemState) -> some View {
    if let badge = item.badge, !badge.isEmpty {
      Text(badge)
        .font(.system(size: 9, weight: .bold))
        .foregroundColor(.white)
        .padding(.horizontal, 4)
        .frame(minWidth: 14, minHeight: 14)
        .background(Capsule().fill(Color.red))
        .offset(x: 5, y: -3)
    } else if item.redDot {
      Circle()
        .fill(Color.red)
        .frame(width: 7, height: 7)
        .offset(x: 5, y: -1)
    }
  }

  private var loadingOverlay: some View {
    VStack(spacing: 12) {
      ProgressView()
      Text("正在打开 \(app.label)…")
        .font(.system(size: 13))
        .foregroundColor(.secondary)
    }
    .padding(.horizontal, 24)
    .padding(.vertical, 20)
    .background(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .fill(Color.white)
        .shadow(color: .black.opacity(0.12), radius: 20, y: 6)
    )
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color.black.opacity(0.04))
  }

  private func errorOverlay(_ message: String) -> some View {
    ZStack {
      Color.black.opacity(0.35)
        .ignoresSafeArea()
      VStack(spacing: 14) {
        Image(systemName: "exclamationmark.triangle.fill")
          .font(.system(size: 30))
          .foregroundColor(.orange)
        Text("小程序加载失败")
          .font(.system(size: 17, weight: .semibold))
        ScrollView {
          Text(message)
            .font(.system(size: 12))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
        .frame(maxHeight: 180)
        Button {
          onClose()
        } label: {
          Text("关闭")
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.black))
        }
        .buttonStyle(.plain)
      }
      .padding(22)
      .frame(maxWidth: 320)
      .background(
        RoundedRectangle(cornerRadius: 18, style: .continuous)
          .fill(Color.white)
      )
    }
  }
}

private struct CapsuleDots: View {
  let color: Color
  var recording: Bool = false

  var body: some View {
    HStack(spacing: 2.5) {
      Circle()
        .fill(recording ? Color.red : color.opacity(0.85))
        .frame(width: 3.5, height: 3.5)
      Circle()
        .fill(color.opacity(0.85))
        .frame(width: 5, height: 5)
      Circle()
        .fill(color.opacity(0.85))
        .frame(width: 3.5, height: 3.5)
    }
  }
}

public struct ShareTraceFile: Identifiable {
  public let id = UUID()
  public let url: URL

  public init(url: URL) {
    self.url = url
  }

  public static func write(appId: String, trace: Any) -> ShareTraceFile? {
    guard JSONSerialization.isValidJSONObject(trace),
          let data = try? JSONSerialization.data(withJSONObject: trace, options: [.prettyPrinted])
    else { return nil }
    let stamp = Int(Date().timeIntervalSince1970)
    let fileName = "tiny-trace-\(appId)-\(stamp).perfetto.json"
    let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
    do {
      try data.write(to: fileURL, options: .atomic)
      return ShareTraceFile(url: fileURL)
    } catch {
      return nil
    }
  }
}

public struct ActivityShareSheet: UIViewControllerRepresentable {
  public let items: [Any]

  public init(items: [Any]) {
    self.items = items
  }

  public func makeUIViewController(context: Context) -> UIActivityViewController {
    UIActivityViewController(activityItems: items, applicationActivities: nil)
  }

  public func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct CapsuleRing: View {
  let color: Color

  var body: some View {
    ZStack {
      Circle()
        .strokeBorder(color.opacity(0.8), lineWidth: 1.5)
        .frame(width: 14, height: 14)
      Circle()
        .fill(color.opacity(0.8))
        .frame(width: 4.5, height: 4.5)
    }
  }
}
