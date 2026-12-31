# @tiny-devkit/host-ios

iOS 宿主的极薄前端运行时入口，**唯一运行时依赖为 [`@tiny-devkit/host-native`](https://github.com/tiny-devkit/tiny-host)**（ADR-0038）。

所有跨端共享的原生服务层 shims、bridge transport、Remote Canvas 2D / WebGL 1.0 录制与回放、Skyline 桥接、`mountNativeWebViewPage` 挂载逻辑以及双模式 Vite preset 均已收口至 `tiny-devkit/tiny-host`。本包仅保留 iOS 平台特有配置：

- `src/service/entry.ts`：调用 `startNativeService(...)`（配置 `platform: 'iOS'`、`hostGlobalKey: '__TINY_IOS__'`、iOS `IOS_HOST_API_KEYS` 与默认胶囊几何）
- `src/service/capabilities.ts`：声明 iOS 宿主已实现的 `IOS_HOST_API_KEYS`
- `src/web/render.ts`：调用 `mountNativeWebViewPage(...)`（配置 `textInputHost: 'native'`、`initialHostEvents: { keyboardMode: { native: true } }`、`supportPrewarm: true` 与 `window.webkit.messageHandlers.tiny.postMessage`）
- `vite.config.ts`：调用 `createNativeHostViteConfig(...)`（`serviceLibName: 'TinyIOSService'`、`webTarget: 'safari16'`）

## 原生同层输入与 WebView 宿主事件

- WKWebView render 入口在挂载前通过 `initialHostEvents` 声明 `keyboardMode: { native: true }`，内置 `input`/`textarea` 据此进入原生同层输入模式；`NativeSameLayerHost` 通过 `WKChildScrollView` 挂载原生输入控件。
- `NativeRenderSurface` 在 WebView ready 前缓存 `window.__tinyRenderHostEvent` 事件，ready 后按顺序投递。
- 支持空白 WebView 预热池（`?prewarm=1` + `window.__tinyRenderBindPage(appId, pageId)`）。

## 构建产物

| 命令 | 入口 | 产物 |
| --- | --- | --- |
| `vite build --mode service` | `src/service/entry.ts` | `dist/service/service-engine.js`：通用 JavaScriptCore service engine |
| `vite build --mode web` | `src/web/render.html` | `dist/web/render.html`、`dist/web/assets/*`：每页 WKWebView render entry |

```bash
pnpm --filter @tiny-devkit/host-ios build          # 两份都构建
pnpm --filter @tiny-devkit/host-ios build:service
pnpm --filter @tiny-devkit/host-ios build:web
pnpm --filter @tiny-devkit/host-ios typecheck
```

`scripts/build.mjs` 会把 `host/dist/service` 与 `host/dist/web` 复制到
`Sources/TinyKit/Resources/Runtime/`，并从 `TINY_TESTS_DIR`（`tiny-devkit/tiny-tests`）编译
fixture 写入 `Generated/apps/<id>/app-data.json`。原生 Swift Package 与示例工程见 [`../README.md`](../README.md)。
