# iOS Host Package Context (`@tiny-devkit/host-ios`)

Thin Vite bundle package whose sole runtime dependency is `@tiny-devkit/host-native` (from `tiny-devkit/tiny-host`), producing the two JS assets embedded into `TinyKit`:

- `src/service/entry.ts`: wires `startNativeService` (`@tiny-devkit/host-native/service`) with iOS platform label, `__TINY_IOS__` global key, and `IOS_HOST_API_KEYS`.
- `src/service/capabilities.ts`: declared iOS host API capabilities (`IOS_HOST_API_KEYS`), checked by `@tiny-devkit/api` capability parity tests.
- `src/web/render.ts`: wires `mountNativeWebViewPage` (`@tiny-devkit/host-native/webview`) with `webkit.messageHandlers.tiny.postMessage`, native text input mode, and prewarm support.
- `vite.config.ts`: uses `createNativeHostViteConfig` (`@tiny-devkit/host-native/vite`).
