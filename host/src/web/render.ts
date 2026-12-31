import { mountNativeWebViewPage } from '@tiny-devkit/host-native/webview'

type IOSRenderWindow = Window & {
  webkit?: {
    messageHandlers?: {
      tinyRender?: { postMessage(message: unknown): void }
    }
  }
}

const handler = (window as IOSRenderWindow).webkit?.messageHandlers?.tinyRender
if (!handler) throw new Error('tinyRender script message handler is missing')

mountNativeWebViewPage({
  platformLabel: 'ios',
  textInputHost: 'native',
  // The iOS render WebView uses the native input proxy rather than WKWebView's
  // DOM keyboard. Seed the capability before the tree mounts so components do
  // not race the asynchronous host-event channel during attachment.
  initialHostEvents: { keyboardMode: { native: true } },
  postNative: (payload) => handler.postMessage(payload),
})
