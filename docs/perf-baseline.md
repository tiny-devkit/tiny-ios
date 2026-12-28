# iOS 真机容器性能基线与 WebView / Skyline 实测对比

本文基于 **ADR-0037** 全链路容器层 Perfetto Trace（4 泳道：`host-core` / `service` / `render-webview` / `skyline-core`）在真机上录制的完整生命周期基线数据整理，用于：

1. 量化 **Tiny Explorer** 从 `T = 0 ms` 冷启动到首屏渲染、页面切换、交互更新、退后台（`appHide`）直至容器销毁（`close`）的真实耗时分布；
2. 对同一 61 页双渲染基准应用（`parity-demo`）内的 **WebView vs Skyline** 渲染路径提供可复现的真机对比；
3. 为后续容器侧性能优化（如 Service JSContext 预热池、WKWebView 页面模板预热、Skyline 复杂页布局优化）建立统一对照基线。

## 采样环境与原始 Trace

| 项目 | 值 |
| --- | --- |
| 设备 | iPhone 14 Pro Max（真机） |
| 宿主构建 | `TinyHost`（Tiny Explorer，`Debug` + `Release` Flutter XCFramework，`feat/perf-dx-pipeline`） |
| 基准小程序 | `parity-demo`（61 页双渲染对拍基准，首页 `pages/index/index` 为 WebView） |
| 录制模式 | 列表页开启「冷启录制」，完整覆盖 `冷启动 → 8 页浏览（4 WebView + 4 Skyline）→ 收起退后台 → 列表页关闭销毁` |
| 事件总数 | **2,827** 条（`droppedEvents = 0`，跨度 `0.0 ms ~ 37,146.1 ms`） |
| 原始 Trace 文件 | [`benchmarks/ios-14pm-parity-demo-lifecycle.perfetto.json`](benchmarks/ios-14pm-parity-demo-lifecycle.perfetto.json) |

> **如何查看火焰图**：将上述 `.perfetto.json` 直接拖入 [Perfetto UI](https://ui.perfetto.dev) 或 Chrome DevTools → **Performance** → **Load profile** 即可还原完整 4 泳道时间轴。

---

## 1. 四泳道覆盖概览

| 泳道（`tid`） | 事件数 | 时间跨度 | 关键容器埋点 |
| --- | ---: | --- | --- |
| `host-core` (`tid: 2`) | 1,278 | `0.0 ms ~ 37,146.1 ms` | `host.containerLaunch`、`host.loadMeta`、`host.bootServiceEngine`、`host.bootstrap`、`host.pageBoot:*`、`host.appHide`、`host.close`、`host.destroyPage` |
| `service` (`tid: 1`) | 770 | `53.9 ms ~ 31,370.9 ms` | `service.bootstrap`、`service.evalBundle`、`service.loadTemplates`、`service.mountPage`、`glass.mountPage`、`tsno.encode`、`skyline.applyOperationsBinary` |
| `render-webview` (`tid: 3`) | 99 | `253.9 ms ~ 30,332.9 ms` | `tsno.decode`、`dom.mountServicePage`、`dom.applyNodeOperations`、`render.flow`、`render.patch` |
| `skyline-core` (`tid: 4`) | 680 | `1,809.4 ms ~ 30,492.1 ms` | `skyline.apply_ops_binary`、`skyline.layout_pass`、`skyline.render_commit` |

---

## 2. 冷启动全链路瀑布（`T = 0 ms` → 首屏落屏 **~276 ms**）

```text
  0.0 ms ──▶  45.0 ms   host.containerLaunch (44.99 ms)
                           ├─ host.loadMeta           3.55 ms  (meta.json + templates.js 241 KB)
                           ├─ host.bootServiceEngine 39.47 ms  (JSCore JSContext + app-data + service-engine.js)
                           └─ host.createCore         1.58 ms  (Rust HostCore 初始化)
 46.9 ms ──▶ 100.9 ms   host.bootstrap (54.00 ms)
                           └─ service.bootstrap      36.00 ms
                                ├─ service.evalBundle    2.00 ms  (业务 service.js)
                                ├─ service.launchApp     < 1.0 ms (App.onLaunch)
                                ├─ service.showApp       1.00 ms  (App.onShow)
                                ├─ service.renderStart   9.00 ms  (loadTemplates 7ms + initLogicTree 2ms)
                                └─ service.pagesStart   24.00 ms  (含首页 service.mountPage 21ms)
100.9 ms ──▶ 247.9 ms   host.pageBoot:pages/index/index (147.00 ms, 首页 WKWebView 建页就绪)
255.9 ms ──▶ 275.9 ms   dom.mountServicePage (20.00 ms, 2,989 条 DOM op 首次落屏)
```

| 冷启动阶段 | 耗时 | 占比（按 276 ms 计） | 所属泳道 |
| --- | ---: | ---: | --- |
| 原生加载元数据与模板文件 (`host.loadMeta`) | 3.55 ms | 1.3% | `host-core` |
| 启动 JSCore 与执行 `service-engine.js` (`host.bootServiceEngine`) | 39.47 ms | 14.3% | `host-core` |
| 创建 Rust `HostCore` 与握手 (`host.createCore` + handshake) | 3.5 ms | 1.3% | `host-core` |
| Service 引导与首页逻辑树构建 (`host.bootstrap` / `service.bootstrap`) | 54.00 ms | 19.6% | `host-core` / `service` |
| 首页 `WKWebView` 建页与渲染壳就绪 (`host.pageBoot`) | 147.00 ms | 53.3% | `host-core` |
| 首页 DOM 首次挂载 (`dom.mountServicePage`, 2,989 ops) | 20.00 ms | 7.2% | `render-webview` |
| 其余桥接调度与线程切换间隙 | ~8.5 ms | 3.0% | 跨线程 |
| **冷启动到首屏落屏总计** | **~276 ms** | **100%** | — |

---

## 3. 真机同应用对比：WebView vs Skyline 二级页打开耗时

同一会话内依次打开 3 个 WebView 组件页与 4 个 Skyline 组件页的实测对照：

| 渲染引擎 | 测试页面 | `service.mountPage` | `host.pageBoot`（渲染容器就绪） | 首屏落屏 / 提交 | 页面打开总计（估） |
| --- | --- | ---: | ---: | ---: | ---: |
| **WebView** | `pages/webview/text/index` | 20.0 ms | **92.0 ms** | `dom.mountServicePage` 14.0 ms (398 ops) | **~126 ms** |
| **WebView** | `pages/webview/button/index` | 24.0 ms | **87.0 ms** | `dom.mountServicePage` 9.0 ms (503 ops) | **~120 ms** |
| **WebView** | `pages/webview/image/index` | 22.0 ms | **94.0 ms** | `dom.mountServicePage` 15.0 ms (486 ops) | **~131 ms** |
| **Skyline** | `pages/skyline/view/index`（首个 Skyline 页） | 25.0 ms | **26.0 ms** | `apply_ops_binary` + `layout` + `commit` ~8 ms | **~59 ms** |
| **Skyline** | `pages/skyline/scroll-view/index` | 28.0 ms | **17.0 ms** | 均 ~8 ms | **~53 ms** |
| **Skyline** | `pages/skyline/button/index` | 34.0 ms | **16.0 ms** | 均 ~7 ms | **~57 ms** |
| **Skyline** | `pages/skyline/image/index` | 24.0 ms | **16.0 ms** | 均 ~8 ms | **~48 ms** |

**核心结论**：
- **渲染容器就绪阶段（`host.pageBoot`）**：Skyline 在首个窗口预热后稳定在 **`16 ~ 17 ms`**，比 WebView（`87 ~ 94 ms`）快 **5 倍以上**。
- **端到端二级页打开**：Skyline（`48 ~ 59 ms`）比 WebView（`120 ~ 131 ms`）整体快 **2.2 ~ 2.6 倍**。

---

## 4. 核心管线细分指标（二进制 TSNO / DOM / Skyline 渲染）

| 泳道 | Span 名称 | 采样次数 | 均值 | P50 | P95 | 最大值 | 说明 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |
| `service` | `tsno.encode` | 72 | **0.36 ms** | < 1 ms | 2.00 ms | 5.00 ms | JS 侧 `NodeOperation[]` → TSNO 二进制编码 |
| `service` | `skyline.applyOperationsBinary` | 49 | **0.08 ms** | < 1 ms | 1.00 ms | 1.00 ms | JSCore → Swift → Rust FFI 直通写入 |
| `render-webview` | `tsno.decode` | 23 | **0.35 ms** | < 1 ms | 1.00 ms | 2.00 ms | WebView 侧 TSNO 二进制解码 |
| `render-webview` | `dom.applyNodeOperations` | 19 | **1.37 ms** | < 1 ms | 7.00 ms | 7.00 ms | WebView 增量 DOM patch |
| `skyline-core` | `skyline.apply_ops_binary` | 49 | **0.06 ms** | < 1 ms | 0.62 ms | 0.73 ms | Rust 侧 TSNO 解码与原生节点树变更（60 µs 均值） |
| `skyline-core` | `skyline.layout_pass` | 35 | **7.84 ms** | 6.08 ms | 18.24 ms | 35.78 ms | `float-pigment-forest` 布局计算 |
| `skyline-core` | `skyline.render_commit` | 596 | **0.72 ms** | 0.54 ms | 3.35 ms | 8.84 ms | 滚动与交互期间的增量 `RenderOp` 二进制提交 |

---

## 5. 从基线识别出的下一阶段容器优化空间

1. **WebView `host.pageBoot`（首屏 `147 ms`，二级页 `87 ~ 94 ms`）**：目前占冷启动总耗时 53%。将 `BlankWebViewPool` 从空白 `WKWebView` 升级为预加载 `render.html` + `render.js`（已建立待机渲染运行时），预计可将 WebView 建页耗时压低至 `15 ~ 25 ms`。
2. **JSCore `host.bootServiceEngine`（`39.47 ms`）**：同步执行 1.23 MB `service-engine.js` 占冷启动 14.3%。引入后台预热好的待机 `JSContext` 池（提前评估通用引擎壳，打开小程序时仅注入 `app-data.json`），预计可再节省 `~30 ms`。
3. **Skyline `skyline.layout_pass` 峰值（`35.78 ms`）**：常规页面 P50 为 `6.08 ms`，但复杂滚动/图片容器页仍有单次 35 ms 峰值，可结合 Perfetto `layout_pass` span 针对性排查脏节点传播与文本测量缓存命中率。
