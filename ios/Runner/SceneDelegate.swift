import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    #if DEBUG
    VerifinCaptureInbox.shared.receiveFromTestEnvironmentIfNeeded()
    #endif
    // 冷启动由 `verifin://capture` 拉起时，URL 在这里到达。
    for context in connectionOptions.urlContexts {
      VerifinCaptureInbox.shared.receive(url: context.url)
    }
    super.scene(scene, willConnectTo: session, options: connectionOptions)
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    // App 已在前台/后台运行：快捷指令再次打开 URL 时走这里。
    for context in URLContexts {
      VerifinCaptureInbox.shared.receive(url: context.url)
    }
    super.scene(scene, openURLContexts: URLContexts)
  }
}
