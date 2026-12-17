part of 'platform_bridge.dart';

Future<void> Function()? _quickEntryHandler;
Future<void> Function()? _sharedCaptureHandler;

/// 快速记账磁贴与分享/外部采集（`ShareReceiverActivity` 转发）的消费入口。
class AppCaptureBridge {
  AppCaptureBridge._();

  static void setQuickEntryHandler(Future<void> Function() handler) {
    _quickEntryHandler = handler;
    _ensureInboundDispatcher();
  }

  static void clearQuickEntryHandler() {
    _quickEntryHandler = null;
    _ensureInboundDispatcher();
  }

  /// 注册分享/外部采集到达时的回调（应用已在运行、原生 onNewIntent 通知）。
  static void setSharedCaptureHandler(Future<void> Function() handler) {
    _sharedCaptureHandler = handler;
    _ensureInboundDispatcher();
  }

  static void clearSharedCaptureHandler() {
    _sharedCaptureHandler = null;
    _ensureInboundDispatcher();
  }

  /// 冷启动时取走「来自磁贴的快速记账」意图（无则 false）。取走即清。
  static Future<bool> consumeInitialQuickEntryIntent() async {
    try {
      return await _channel.invokeMethod<bool>('consumeQuickEntryIntent') ??
          false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 取走待识别的分享图片字节（无则 null）。取走即清，重复调用返回 null。
  static Future<Uint8List?> consumeCaptureImage() async {
    try {
      return await _channel.invokeMethod<Uint8List>('consumeCaptureImage');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// 取走待解析的外部采集文本（分享文本 / 自动化意图，无则 null）。取走即清。
  static Future<String?> consumeCaptureText() async {
    try {
      return await _channel.invokeMethod<String>('consumeCaptureText');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// iOS 快捷指令 / `verifin://capture` URL 送入的结构化采集内容。
  ///
  /// 返回 `{text, mode}`；`mode` 为 `auto`（默认）、`draft` 或 `ai`。没有待处理
  /// 内容、或宿主是尚未实现该方法的 Android 时返回 null，由调用方回退到上方
  /// 原有文本入口，保持 Android 行为不变。
  static Future<Map<String, String>?> consumeCapturePayload() async {
    try {
      final raw = await _channel.invokeMapMethod<String, Object?>(
        'consumeCapturePayload',
      );
      if (raw == null) {
        return null;
      }
      final text = raw['text'];
      if (text is! String || text.trim().isEmpty) {
        return null;
      }
      final rawMode = raw['mode'];
      return <String, String>{
        'text': text,
        'mode': rawMode is String && rawMode.isNotEmpty ? rawMode : 'auto',
      };
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
