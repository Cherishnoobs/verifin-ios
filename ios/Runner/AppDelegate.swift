import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "VerifinCapturePlugin") {
      VerifinCapturePlugin.register(with: registrar)
    }
  }
}

/// 一条由 `verifin://capture?text=…&mode=…` 送入的账单。
struct VerifinPendingCapture {
  let text: String
  let mode: String
}

/// 原生采集收件箱：只保留最新一条待处理账单，由 Dart 侧主动拉取（取走即清）。
///
/// URL 承载的账单只存在内存，不写偏好、不落日志；App 在锁屏期间收到时，Flutter
/// Shell 会先等解锁再消费。`mode` 由 Dart 解析：auto（默认）、draft、ai。
final class VerifinCaptureInbox {
  static let shared = VerifinCaptureInbox()

  private var pending: VerifinPendingCapture?
  private var channel: FlutterMethodChannel?
  private var lastURL: String?
  private var lastURLAt: Date?
  private var readTestEnvironment = false

  private init() {}

  func attach(_ channel: FlutterMethodChannel) {
    self.channel = channel
  }

  func receive(url: URL) {
    guard url.scheme?.lowercased() == "verifin" else { return }
    let host = url.host?.lowercased() ?? ""
    let path = url.path.lowercased()
    guard host == "capture" || path == "/capture" || path == "capture" else { return }
    // 同一 URL 可能由系统短时间重复投递；仅抑制 1 秒内的完全相同事件。
    let absolute = url.absoluteString
    let now = Date()
    if lastURL == absolute, let lastAt = lastURLAt, now.timeIntervalSince(lastAt) < 1.0 {
      return
    }
    lastURL = absolute
    lastURLAt = now
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let text = items.first(where: { $0.name.lowercased() == "text" })?.value ?? ""
    let rawMode = items.first(where: { $0.name.lowercased() == "mode" })?.value ?? "auto"
    receive(text: text, mode: rawMode)
  }

  func receive(text: String, mode: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    let clipped = String(trimmed.prefix(8000))
    let normalizedMode: String
    switch mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "draft", "confirm":
      normalizedMode = "draft"
    case "ai", "llm":
      normalizedMode = "ai"
    default:
      normalizedMode = "auto"
    }
    pending = VerifinPendingCapture(text: clipped, mode: normalizedMode)
    // App 已运行：通知 Flutter Shell 主动来拉取；冷启动时 Dart 会自行消费。
    channel?.invokeMethod("openSharedCapture", arguments: nil)
  }

  /// 仅供自动化冒烟：`simctl launch` 无法在保持进程存活的同时注入 Scene URL，
  /// 冷启动测试可用 `SIMCTL_CHILD_VERIFIN_CAPTURE_TEXT` 环境变量把原文放入同一
  /// 收件箱。生产快捷指令仍走 `SceneDelegate` 的真实 `verifin://capture` URL。
  func receiveFromTestEnvironmentIfNeeded() {
    guard !readTestEnvironment else { return }
    readTestEnvironment = true
    let env = ProcessInfo.processInfo.environment
    guard let text = env["VERIFIN_CAPTURE_TEXT"], !text.isEmpty else { return }
    receive(text: text, mode: env["VERIFIN_CAPTURE_MODE"] ?? "auto")
  }

  func consumePayload() -> [String: String]? {
    guard let item = pending else { return nil }
    pending = nil
    return ["text": item.text, "mode": item.mode]
  }
}

/// 注册 `verifin/app` 通道的 iOS 端。只处理采集内容；其余 Android 专属方法返回
/// notImplemented，由 Dart 的 MissingPluginException 降级分支处理。
final class VerifinCapturePlugin: NSObject, FlutterPlugin {
  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "verifin/app",
      binaryMessenger: registrar.messenger()
    )
    VerifinCaptureInbox.shared.attach(channel)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "consumeCapturePayload":
        result(VerifinCaptureInbox.shared.consumePayload())
      case "consumeCaptureText":
        result(VerifinCaptureInbox.shared.consumePayload()?["text"])
      case "consumeCaptureImage", "consumeQuickEntryIntent":
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
