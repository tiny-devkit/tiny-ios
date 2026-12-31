# Tiny iOS 宿主 (`tiny-ios`)

一个可运行的 iOS 小程序宿主：**SwiftUI 原生壳 + WKWebView / Flutter Skyline 渲染层 + JavaScriptCore 逻辑层 + Rust HostCore (UniFFI)**。

> **本地开发**：`@tiny-devkit/*` 核心包暂未发布公网 npm，请通过 [`tiny-devkit/workspace`](https://github.com/tiny-devkit/workspace)（`pnpm bootstrap`）以 meta-workspace 方式拉取并链接 `tiny`、`tiny-host`、`tiny-ios`、`tiny-tests` 后再执行构建命令。

仓库根目录本身即为可复用的 `TinyKit` Swift Package（`Package.swift`），`TinyHost/` 与 `TinyHost.xcodeproj/` 是消费它的示例 App，`host/` 为极薄的 `@tiny-devkit/host-ios` 前端运行时包。
`@tiny-devkit/host-ios` 仅依赖 [`@tiny-devkit/host-native`](https://github.com/tiny-devkit/tiny-host)（由 `tiny-host` 统一组合 `@tiny-devkit/host-kit`、`@tiny-devkit/renderer-webview`、`@tiny-devkit/components-web` 与 `@tiny-devkit/components-skyline`），不再依赖 `@tiny-devkit/host-web`。

当前验证环境：Xcode 27 / iOS 27 Simulator（iPhone 18 Pro）。最低部署版本 iOS 16。

## Skyline 渲染（跨端 Flutter 层 + iOS 宿主）

Dart/Flutter 渲染层位于 [`tiny-devkit/tiny`](https://github.com/tiny-devkit/tiny) 仓库的 [`renderers/skyline-flutter`](https://github.com/tiny-devkit/tiny/tree/main/renderers/skyline-flutter)（[ADR-0036](https://github.com/tiny-devkit/tiny/blob/main/docs/adr/0036-skyline-render-object-and-ffi.md)），iOS（`Sources/TinyKit/Skyline/`）、Android 与桌面端 Electron Headless Flutter Embedder 复用同一份 Dart 模块与同一套纯 C ABI（`native/skyline-ffi`）。

iOS Skyline 页面（如 `parity-demo` 中声明 `renderer: "skyline"` 的页面）在 `SkylineRenderSurface` 内嵌 `FlutterEngine` + `FlutterViewController`（entrypoint `skylineLiveMain`），彻底取代早期的 DisplayList JSON + `MethodChannel` 路径：

- **纯 C ABI + `dart:ffi`**：Rust `native/skyline-core` + `native/skyline-ffi` 负责 CSS 解析（`.fpcssb` bincode 或源码）、`float-pigment-forest` 布局、动画、Worklet、命中测试与紧凑二进制 `RenderOp` v1（`"TSRO"`）增量指令；
- **持久化 `RenderObject` 树**：Dart 侧 `renderers/skyline-flutter` 通过 `DynamicLibrary.process()` 向 Rust 注册 `SkylineDartFfiTable`，在 `BeginFrame` 增量消费二进制 `RenderOp` 驱动 `RenderSkylineBox` / `RenderSkylineRootBox`，在 `performLayout()` 中通过 `ui.ParagraphBuilder` 同步回调测字，消除文本折行漂移；
- **构建依赖**：需要 Flutter SDK 3.50.x（`flutter` 在 `PATH` 或设置 `FLUTTER_BIN`）以及 `TINY_CORE_DIR=../tiny`。`TINY_CORE_DIR=../tiny pnpm ios:flutter`（或随 `pnpm ios:assets` 触发）通过 `scripts/build-flutter-framework.mjs` 同时构建 Debug 与 Release 两套 xcframework 到 gitignored 的 `Vendor/Flutter/{Debug,Release}`：模拟器用 Debug（JIT，含 `kernel_blob.bin`），真机用 Release AOT（debug FlutterEngine 在真机上从主屏/devicectl 启动会直接 signal 6）。`scripts/sim.mjs` / `scripts/device.mjs` 在 `xcodebuild` 前把 `Vendor/Flutter/Active` 符号链接切到对应 variant，Xcode 工程链接 `Vendor/Flutter/Active/{Flutter,App}.xcframework`。

## 目录

```text
tiny-ios/
  Package.swift                    TinyKit Swift Package 定义
  VERSION                          TinyKit 打包版本号
  Sources/
    TinyKit/                       TinyProgram、HostCoreRuntime、ServiceEngine、NativeRenderSurface、Skyline、chrome
      Resources/Runtime/           由 scripts/build.mjs 写入的 service/render 运行时产物（gitignored）
      HostCoreGenerated/           由 scripts/build-host-core-ffi.mjs 生成的 UniFFI Swift 绑定（gitignored）
    tiny_host_core_ffiFFI/         生成的 C 头 + C module target
  Tests/TinyKitTests/              TinyKit SwiftPM 单元测试
  TinyHost.xcodeproj/              Xcode 工程（iOS + Mac Catalyst 共用一个 target）
  TinyHost/                        示例 Launcher、应用注册表和 smoke 接线
  host/                            @tiny-devkit/host-ios 前端包（pnpm workspace，详见 host/README.md）
    src/service/                   JSCore engine、shims、transport、Canvas 录制
    src/web/                       每页 WKWebView render entry（render.html / render.ts / canvas.ts）
    dist/                          service/service-engine.js 与 web/{render.html,assets}
  scripts/
    build.mjs                      构建 @tiny-devkit/host-ios + 编译 fixture + 生成 TinyKit 资源与 Generated/
    build-host-core-ffi.mjs        从 TINY_CORE_DIR 构建 Rust UniFFI XCFramework 与 Swift 绑定
    build-flutter-framework.mjs    从 TINY_CORE_DIR 构建 Flutter Debug/Release xcframework
    sim.mjs / device.mjs           构建、安装并在模拟器/真机运行 smoke 与截图
    test-tinykit.mjs               在 iOS Simulator 运行 TinyKit SwiftPM 测试
    smoke-service.mjs              在 macOS jsc 里验证 JSCore service engine
    package-tinykit.mjs            打包自包含的 TinyKit Swift Package 归档
  Generated/                       fixture app 数据（gitignored；通用运行时资源位于 Sources/TinyKit/Resources/Runtime）
  Vendor/                          Rust & Flutter xcframework（gitignored）
  .artifacts/                      模拟器/真机验收截图（gitignored）
```

`host/` 是一个标准前端包：`pnpm build:host`（或从 `workspace` 根目录运行 `pnpm build:ios`）会依次构建 service 和 web 两个产物。`scripts/build.mjs` 不再自己 bundle JS；它负责编译 `TINY_TESTS_DIR` 下的 fixture、写出 `Generated/` app 数据，并把 `host/dist/service` 和 `host/dist/web` 复制到 `Sources/TinyKit/Resources/Runtime/`。

## 能力

- API 画廊：`tiny-tests/e2e/api-probe` 提供 14 个页面、200+ 个可点击用例，覆盖当前支持的 `wx.*` 面；`TINY_TESTS_DIR=../tiny-tests pnpm ios:assets` 后在原生 Launcher 打开它即可逐项体验。
- 原生 Launcher：自动列出 `TINY_TESTS_DIR`（`apps/`、`e2e/`、`parity-demo/`）下的全部 fixture，点击进入；最多保活最近 3 个小程序会话。
- 原生导航栏、固定胶囊和 tabBar：标题、返回、返回列表胶囊、tab 图标/选中态/badge/redDot，颜色来自页面和 `RUNTIME_STATE`；胶囊 geometry 与 `getMenuButtonBoundingClientRect()` 同源。
- 逻辑层真正跑在 `JSContext`：App/Page/Component、权威 glass-easel 树（ADR-0035）、用户页面/组件 WXML 求值、WXS 表达式、observer/relations/页面栈与 `NodeOperationLedger` 全部在 JSCore。
- 渲染层跑在 WKWebView（WebView 页）或 Flutter Skyline（Skyline 页）：WebView 页每页一个独立 `NativeRenderSurface`，复用 `createGlassRenderEntry` / `createGlassRenderTree`，作为无用户模板的节点镜像消费 JSCore service 发来的 `nodeOps` 与 `wxsModules`（不再加载 `templates.js`）。隐藏页保留 DOM、滚动位置、定时器和页级 WXSS。
- 每页有独立的 `NativeSameLayerHost`：input/textarea 聚焦时通过 `nativeView.*` 上报 content frame/style，宿主按 marker 和 frame 找到 WebKit 为 `overflow: scroll` 占位层生成的 `WKCompositingView` 内的 `WKChildScrollView`，把原生输入控件（`UITextField`/`UITextView`）直接挂进该滚动子树。页面级 overlay 回退已移除；找不到内部视图时重试若干帧，仍失败则让 `showKeyboard` 明确失败。该路径依赖 WebKit 内部类，需按 iOS 版本回归。
- 内置 input/textarea 的 DOM 与 iOS 实现分开：共享组件只保留小程序属性、表单和事件语义，`dom-host.ts`/`native-host.ts` 各自负责焦点、选区和键盘；iOS 原生模板按微信同层结构组织，textarea 的 `native-textarea` 仅用于自动高度测量和原生控件接管前的透明内容层。
- 页面间只走现有 Bridge 协议；service 帧和 render 帧由 Swift `HostCoreSession` 通过原生消息处理器转发。
- 原生存储：启动时把该 app 的 UserDefaults 快照交给 runtime，运行期 `wx.setStorage*` 经宿主 API 落盘。
- 原生系统信息/安全区/菜单按钮几何注入；`getSystemInfoSync`、`getWindowInfo`、`getDeviceInfo`、`getAppBaseInfo` 读取同一份实时宿主事实，容器尺寸变化会触发 runtime `resize`。
- 无调试面板；需要时可在 Web host 层接入 vConsole。

## 架构

```text
┌──────────────────────────── TinyHost.app ─────────────────────────────┐
│ SwiftUI Launcher / 3-session LRU / Native chrome (nav, tabBar)        │
│                                                                       │
│  TinyProgram (up to 3, one JSContext each)                            │
│    HostCoreRuntime                                                    │
│      RustHostCore (UniFFI)  ← host orchestration / page stack         │
│      ├─ page WKWebView #1  render.html (WebView renderer)             │
│      ├─ page SkylineRenderSurface (Flutter + skyline-ffi C ABI)       │
│      └─ native Host API handlers (storage, ...)                       │
│                  ↕ JSON Bridge frames                                 │
│  JSContext (service thread)                                           │
│    TinyRuntimeAssets.runtimeRoot/service-engine.js  (generic engine)  │
│    + __TINY_IOS_APP__: manifest/templates/service/styles              │
│    → @tiny-devkit/runtime bootServiceThread → glass-easel logic tree  │
└───────────────────────────────────────────────────────────────────────┘
```

WebView 页面每页使用一个独立 WKWebView，由 `NativeRenderSurface` 持有。页面 WXSS、滚动容器、`onPageScroll` / `onReachBottom` / 下拉手势和隐藏页状态都在该 WebView 内；页面间不共享 DOM。Bridge 帧通过 `WKScriptMessageHandler` 和 `WKWebView.callAsyncJavaScript` 在两个隔离进程间转发。

service engine 只构建一次通用运行时；原生在求值前注入 `apps/<id>/app-data.json` 的 `globalThis.__TINY_IOS_APP__`，engine 再启动对应 app。`templates.js` 的 ESM 入口在运行时转成工厂函数求值，不依赖模块加载器。

## 构建与常用命令

在 `tiny-ios` 仓库根目录执行（跨仓脚本通过环境变量显式指定 `tiny` 与 `tiny-tests` 路径）：

```bash
# 1. 构建 @tiny-devkit/host-ios 前端运行时包（service + web）
pnpm build:host
# 或分别构建：
pnpm --filter @tiny-devkit/host-ios build:service  # -> host/dist/service/service-engine.js
pnpm --filter @tiny-devkit/host-ios build:web      # -> host/dist/web/{render.html,assets}

# 2. 构建 Rust HostCore UniFFI XCFramework + Swift 绑定（需要 TINY_CORE_DIR）
TINY_CORE_DIR=../tiny pnpm ios:host-core

# 3. 构建 Skyline Flutter Debug/Release xcframework（需要 TINY_CORE_DIR + Flutter SDK）
TINY_CORE_DIR=../tiny pnpm ios:flutter

# 4. 组装 TinyKit 运行时资源与示例 fixture 数据（需要 TINY_TESTS_DIR）
TINY_TESTS_DIR=../tiny-tests pnpm ios:assets
# 只组装单个 fixture：
TINY_TESTS_DIR=../tiny-tests node scripts/build.mjs demo
```

组装后的产物布局：

```text
Sources/TinyKit/Resources/Runtime/
  service-engine.js
  www/
    render.html
    assets/*.js,*.css
Generated/
  apps/
    demo/app-data.json, meta.json, assets/
    taro3-todo/...
    wechat-demo/...
  apps.json
```

用 Xcode 打开 `TinyHost.xcodeproj`，选择 iPhone 模拟器或真机运行。同一个 target 也可以构建 Mac Catalyst 版本，用于在没有模拟器时验证 WKWebView/JSCore 链路。

## Rust HostCore (UniFFI) 与验收命令

```bash
TINY_CORE_DIR=../tiny pnpm ios:host-core        # 构建 simulator/device XCFramework + 生成 TinyKit FFI 绑定
TINY_CORE_DIR=../tiny pnpm ios:flutter          # 构建 Skyline Flutter Debug/Release xcframework
pnpm ios:tinykit:test                           # 在 iOS Simulator 运行 TinyKit SwiftPM 测试
TINY_TESTS_DIR=../tiny-tests pnpm ios:sim       # 组装资源 + xcodebuild + 模拟器全量 HostCore/fixture smoke
TINY_CORE_DIR=../tiny TINY_TESTS_DIR=../tiny-tests pnpm ios:device  # 真机签名、安装与启动
TINY_CORE_DIR=../tiny pnpm release:tinykit      # 打包自包含的 TinyKit Swift Package 归档到 .cache/release-packages
```

`TinyKitDiagnostics.hostCoreSmoke()` 通过生成的 Swift 绑定创建 `RustHostCore`，启动 host handshake 并返回 smoke 结果；示例 app 将结果写入 `host-core-smoke.json`，模拟器验收脚本会校验 `ok: true`。

`HostCoreRuntime`（位于 `TinyKit`）负责串联 UniFFI HostCore、JSCore service 与每页 `NativeRenderSurface` / `SkylineRenderSurface`，不存在 JS-host fallback。FFI 绑定和 C 头生成到 `Sources/TinyKit/HostCoreGenerated/` 与 `Sources/tiny_host_core_ffiFFI/include/`；模拟器和真机 Rust 静态库打包为 `Vendor/TinyHostCoreFFI.xcframework`，由 `Package.swift` 的 binary target 链接。`Generated/` 是示例 app 数据的 folder reference，构建前必须存在。

一条命令跑模拟器验收：

```bash
TINY_TESTS_DIR=../tiny-tests pnpm ios:sim
```

它会：

1. 重新构建 `@tiny-devkit/host-ios` 和 iOS 资源；
2. 用 `xcodebuild` 构建 `TinyHost.app`；
3. 启动可用的 iPhone 模拟器；
4. 安装并依次以 smoke 模式启动 `Generated/apps.json` 里的全部 fixture；
5. 读取 app Documents 里的 `smoke-result.json` 和 `ui-state.json`，失败即退出；
6. 把截图写到 `.artifacts/ios-*.png`，最后回到 Launcher 截一张图。

常用参数：

```bash
TINY_TESTS_DIR=../tiny-tests node scripts/sim.mjs demo  # 只跑一个 fixture
node scripts/sim.mjs --skip-assets                      # 复用已生成的 Generated
node scripts/sim.mjs --skip-build                       # 复用已构建的 app
TINY_IOS_DEVICE="iPhone 17" TINY_TESTS_DIR=../tiny-tests pnpm ios:sim
TINY_IOS_DEVICE="iPhone 14 Pro Max" TINY_CORE_DIR=../tiny TINY_TESTS_DIR=../tiny-tests pnpm ios:device
```

也可以不依赖模拟器做 JS 层验证：

```bash
pnpm ios:smoke:jsc    # 在 macOS jsc 里启动 demo 的真实 service engine + app-data
```

调试启动参数（只影响 debug 流程，不改变 UI）：

```text
-TINY_AUTOLAUNCH <appId>  直接打开某个小程序
-TINY_SMOKE               启动后自动 bootstrap、导航到第二页/切 tab、再返回
-TINY_RUN_ID <id>         写入 smoke-result.json / ui-state.json，供脚本识别本次运行
-TINY_RESULT_DIR <path>   把日志和结果写到指定目录（默认 Documents）
```

## 启动时序

1. `LauncherView` 读取 `Generated/apps.json`，点击某个 app 后全屏打开 `TinyProgramView`。
2. `TinyProgram.makeNativeView()` 创建容器并启动 `HostCoreRuntime`；`TinyProgramView` 只负责宿主 chrome。
3. `HostCoreRuntime` 启动 `ServiceEngine`（JavaScriptCore），从 TinyKit 的运行时资源读取 `service-engine.js`，从 `apps/<id>/app-data.json` 读取 app 数据；App/Page/Component 注册在 service bundle 内完成。
4. UniFFI `RustHostCore` 启动 host handshake，向 JSCore 发送 `runtime.hello`；service 回复 ready。
5. HostCore bootstrap 创建首屏页面；`createPage` action 创建 `NativeRenderSurface`（或 Skyline 页的 `SkylineRenderSurface`）。
6. render WKWebView 加载 `render.html`，通过 `tinyRender` handler 报告 ready；HostCore 发送 render bootstrap 和 `tree.flow`，页面挂载 `GlassRenderTree`。
7. HostCore 发送 `page.ready`、`tree.ready`，service 触发 `onReady`，宿主激活 page surface。
8. `RUNTIME_STATE` 被 HostCore 投影为 `HostUIState`；SwiftUI chrome 更新标题、返回、tabBar。

## 子包与组装脚本

### `host/src/service`（`--mode service`）

- Vite lib 模式（配置由 `@tiny-devkit/host-native/vite` 的 `createNativeHostViteConfig` 提供），单个 IIFE 入口 `host/src/service/entry.ts`，输出 `host/dist/service/service-engine.js`。
- 通过 `startNativeService`（`@tiny-devkit/host-native/service`）提供 JSCore 缺失的 shims、Bridge transport、Remote Canvas 2D / WebGL 1.0 录制器与 Skyline 桥接；`host/src/service/capabilities.ts` 声明 iOS 宿主 API 能力集。
- 不提供 `document` / `window` / `fetch`；网络和文件走 `wx.*` 宿主 API。

### `host/src/web`（`--mode web`）

- Vite MPA，唯一 HTML entry：`render.html`，输出 `host/dist/web/`。
- `render.ts` 调用 `mountNativeWebViewPage`（`@tiny-devkit/host-native/webview`），封装 native Bridge、WebView 渲染树、Remote Canvas 2D / WebGL 1.0 回放与预热池，每页一个独立 WKWebView。
- 通过 `window.webkit.messageHandlers.tinyRender` 发送 Bridge frames，通过 `window.__tinyRenderReceive` 接收 HostCore frames。
- render page 不依赖 iframe、MessagePort 或 `host.html`。

### `scripts/build.mjs`

1. 调 `pnpm --filter @tiny-devkit/host-ios build`（内部先 service 后 web）；
2. 用 `@tiny-devkit/compiler` 的 `compileMiniProgram` 编译 `TINY_TESTS_DIR` 下的 fixture 到 `.build/<id>/compiled`；
3. 写 `Generated/apps/<id>/app-data.json`（manifest、templates 源码、service 源码、全部 WXSS）；
4. 复制 `host/dist/web` 和 `host/dist/service/service-engine.js` → `Sources/TinyKit/Resources/Runtime/`；
5. 复制图片/字体资源，写 `meta.json` 和 `Generated/apps.json`。

fixture 由 `scripts/build.mjs` 自动扫描 `TINY_TESTS_DIR` 下的 `apps/`、`e2e/` 和 `parity-demo/` 发现；在 `tiny-tests` 新增带 `app.json` 的目录后直接重新运行 `TINY_TESTS_DIR=../tiny-tests pnpm ios:assets` 即可，展示名可在 `scripts/build.mjs` 的 `APP_LABELS` 里补。

## Bridge 与存储

- `Transport` 两端：
  - service 端在 JSCore：`send(frame) → __tinySend(JSON.stringify(frame))`；Swift `ServiceEngine` 接收。
  - render 端在每页 WKWebView：`send(frame) → tinyRender.postMessage({type:'frame'})`；`NativeRenderSurface` 用 `callAsyncJavaScript("window.__tinyRenderReceive(frame)")` 投递。
- 页面 surface 不再使用 iframe 或 MessagePort；HostCore 直接向对应 page 的 WKWebView 转发帧。
- 存储：HostCore `platformCall` 的 `storage.*` 由 `HostCoreRuntime` 处理，值通过 JSON 写入 `UserDefaults`（前缀 `tiny.storage.<appId>.`），启动时恢复快照。

## 原生 chrome

- 普通页面：原生 nav bar（44pt + 安全区）+ WKWebView/Skyline + 可选原生 tabBar（50pt + 底部安全区）。右上角胶囊固定在 `getMenuButtonBoundingClientRect()` 的 `87 × 32` 区域。
- 宿主 tabBar 只在 `tabBar.visible == true` 且 `custom == false` 的 tab 页渲染；自定义 tabBar 完全由页面组件绘制，二级页面不保留宿主 tabBar。
- `navigationStyle: "custom"`：隐藏默认 nav bar，内容延伸到状态栏下方；系统状态栏仍保留，原生胶囊继续覆盖在右上角。胶囊右侧圆环返回 Launcher 并保留会话，左侧菜单提供页面返回和显式关闭。
- 无 tabBar 时页面内容延伸到屏幕底部，页面背景覆盖 home indicator；有 tabBar 时 tabBar 背景延伸到底部安全区。
- 返回列表：胶囊右侧圆环只 dismiss Launcher，会话继续保活；胶囊菜单里的“关闭当前小程序”才调用 `TinyProgram.close()`，停止 JSContext、关闭 HostCore 会话并移除所有 native render surface。

## 多应用会话保活

Launcher 持有一个最多 3 个 `TinyProgram` 的 LRU 池（含当前前台会话）：

- 点击应用时复用已有 session；没有则创建。每个 session 独占一个 `JSContext`、HostCore 会话和该小程序的页面 surface。
- 圆环返回 Launcher 时只调用 `setVisible(false)`，保留容器、JSContext、页面栈和渲染 surface；再次点击直接恢复现场并发送 `appShow`。
- 打开第 4 个应用时淘汰最久未使用的后台 session；`UIApplication.didReceiveMemoryWarningNotification` 会关闭除当前前台外的全部 session。
- Launcher 卡片显示“保活中”，头部显示当前 `N/3` 保活数量；胶囊菜单可显式关闭当前小程序。
- 真机或模拟器以 `-TINY_LRU_SMOKE` 启动会运行不启动 runtime 的 LRU 池断言，并写入 `Documents/session-lru-smoke.json`（复用、淘汰和 live 集合）。

这不是 iOS 进程级后台保活。退到后台后系统仍会挂起进程；通用小程序宿主不应申请长期后台执行权限，进程被系统终止后仍需依靠 storage/快照恢复。

## 已支持 / 未支持

已支持：

- `tiny-tests` 下 `apps/`、`e2e/`（11 个 WebView fixture）与 `parity-demo/` 的启动、首屏、页面导航、tab 切换、返回、原生导航栏/tabBar；
- 每页 native WKWebView 的隐藏/恢复、滚动容器、页面 WXSS 隔离；
- Skyline 页面经 `native/skyline-ffi` + `renderers/skyline-flutter` 渲染；
- `navigateTo` 的 native push 动画、返回的 pop 动画，以及左边缘右滑交互式返回；
- 5 个路由 API、`RUNTIME_STATE` 投影、UserDefaults storage、系统信息和 SwiftUI 原生导航/tabBar；
- **Canvas 2D & WebGL 1.0**：legacy `createCanvasContext` 与 selector-query `canvas` 2D / WebGL 1.0 均通过 `@tiny-devkit/host-native` 的 service 命令录制 + WKWebView/Skyline 原生回放实现（Skyline WebGL 走 Accelerate vImage 零拷贝帧提交，Canvas 2D `measureText` 走 JSCore → CoreText 同步桥）；ECharts 与双渲染器 WebGL 1.0 用例均已跑通；
- 无 DOM 的 service 线程（`tiny` 仓库的 `pnpm check:runtime-purity` 持续守卫）；
- WKWebView host event bridge：render 侧 `pageVisibility`、原生键盘高度 `keyboardheightchange` / `wx.onKeyboardHeightChange`，以及 input/textarea 的 active-page AutoFocus；
- `input` / `textarea` 使用原生 `UITextField` / `UITextView` 持有 first responder，支持 `type`、`confirm-type`、`confirm-hold`、`type="idcard"` 自定义键盘、`show-confirm-bar`、`hold-keyboard` 与同类型输入代理复用。

明确不支持（第一版）：

- **Canvas 同步读回**：`getImageData` / `isPointInPath` / `toDataURL` / `canvasToTempFilePath` 暂不支持。
- **vConsole / 调试面板**：不做内置调试面板；需要时可在 native render surface 自行注入 vConsole。
- **子包按需加载 / 热更新 / 远程下载**：当前全部产物构建时打进 app bundle。
- **原生网络/登录/媒体 API**：HostCore `platformCall` 目前只完整实现 storage；toast/network/媒体等仍返回占位结果，需继续补原生 handler。
- **状态栏点击 host event**：真实 iOS 的状态栏点击是系统级 scroll-to-top，不伪造 `statusBarTap`。
- **真机签名**：`CODE_SIGNING_ALLOWED=NO` 只用于模拟器；`pnpm ios:device` 使用 Xcode 自动签名，Team 可用 `TINY_IOS_DEVELOPMENT_TEAM` 覆盖。

## 验证记录

在 iPhone 18 Pro / iOS 27 模拟器上：

```text
✅ demo: P0 demo (pages/todos/todos) navigated=true
✅ mini: 自测小程序 (pages/bar/index) navigated=true (legacy canvas + ECharts)
✅ todo: TODO List (pages/index/index) navigated=false (单页)
✅ wechat-demo: 小程序官方组件展示 (page/component/index) navigated=true
✅ echarts: ECharts 图表示例 (pages/index/index) navigated=true
✅ vant: Vant 组件库 (pages/dashboard/index) navigated=true
✅ weui: WeUI for 小程序 (example/index) navigated=true
```

iPhone 14 Pro Max 真机 LRU smoke：

```text
session LRU smoke ok=true reused=true evicted=true live=demo,todo,wechat-demo
```

Canvas smoke 额外采样真实 canvas 像素：

```text
✅ mini pages/todos/todos  canvas=11250 px
✅ mini pages/bar/index    canvas=576548 px（ECharts 柱状图）
```

截图保存在 `.artifacts/`（不提交）。`pnpm ios:smoke:jsc` 在 macOS 的 `jsc` 里启动真实 `service-engine.js` + app-data，验证 JSCore 侧的 `runtime.bootstrap`。

## 真机性能基线（ADR-0037）

iPhone 14 Pro Max 上通过 Tiny Explorer「冷启录制」采集的 `parity-demo`（61 页双渲染基准）完整生命周期 Perfetto Trace 与 **WebView vs Skyline** 实测对比见 [docs/perf-baseline.md](docs/perf-baseline.md)（原始 4 泳道 trace 位于 [docs/benchmarks/ios-14pm-parity-demo-lifecycle.perfetto.json](docs/benchmarks/ios-14pm-parity-demo-lifecycle.perfetto.json)）：

- 冷启动到首页落屏：**~276 ms**（`host.containerLaunch` 45 ms + `host.bootstrap` 54 ms + `host.pageBoot` 147 ms + `dom.mountServicePage` 20 ms）；
- 二级页打开对比：WebView `host.pageBoot` **87~94 ms**（总计 ~120~131 ms） vs Skyline `host.pageBoot` **16~26 ms**（总计 ~48~59 ms）；
- 二进制管线：`tsno.encode` 均 0.36 ms、`tsno.decode` 均 0.35 ms、Rust `skyline.apply_ops_binary` 均 0.06 ms、`skyline.render_commit`（596 次）均 0.72 ms。
