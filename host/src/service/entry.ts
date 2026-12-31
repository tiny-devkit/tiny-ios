import { startNativeService, type TinyNativeApp } from '@tiny-devkit/host-native/service'
import { IOS_HOST_API_KEYS } from './capabilities'

type IOSHostGlobal = {
  __TINY_IOS_APP__?: TinyNativeApp
  __tinyError?: (message: string) => void
}

const host = globalThis as unknown as IOSHostGlobal

if (!host.__TINY_IOS_APP__) {
  host.__tinyError?.('iOS service engine started without __TINY_IOS_APP__')
} else {
  startNativeService(host.__TINY_IOS_APP__, {
    platform: 'iOS',
    hostGlobalKey: '__TINY_IOS__',
    hostApiKeys: IOS_HOST_API_KEYS,
    menuButtonDefaults: { screenWidth: 375, statusBarHeight: 20, topOffset: 4 },
  })
}
