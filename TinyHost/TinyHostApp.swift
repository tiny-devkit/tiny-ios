import SwiftUI
import TinyKit
import UIKit

final class TinyHostAppDelegate: NSObject, UIApplicationDelegate {
  func application(
    _ application: UIApplication,
    supportedInterfaceOrientationsFor window: UIWindow?
  ) -> UIInterfaceOrientationMask {
    TinyOrientationManager.allowedOrientations
  }
}

@main
struct TinyHostApp: App {
  @UIApplicationDelegateAdaptor(TinyHostAppDelegate.self) private var appDelegate

  init() {
    let smoke = TinyKitDiagnostics.hostCoreSmoke()
    HostDebug.log("hostcore smoke \(smoke)")
    HostDebug.writeResult(smoke, name: "host-core-smoke.json")
  }

  var body: some Scene {
    WindowGroup {
      LauncherView()
        .preferredColorScheme(.light)
    }
  }
}
