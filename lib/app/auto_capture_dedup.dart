import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 自动记账短时去重。
///
/// iOS 快捷指令可能因通知重复、自动化重试而把同一段账单多次送进 App。
/// 以「收支方向 + 金额 + 币种 + 规范化原文」作指纹，在窗口期内只写入一次。
/// 记录只存在设备偏好中，不进账目备份，也不含明文金额或账单原文。
class AutoCaptureDedup {
  const AutoCaptureDedup({
    this.window = const Duration(minutes: 2),
    this.maxEntries = 16,
  });

  static const String storageKey = 'ios_auto_capture_recent_v1';

  final Duration window;
  final int maxEntries;

  String _encode(int millis, String signature) =>
      '$millis:${base64Url.encode(utf8.encode(signature))}';

  (int, String)? _decode(String raw) {
    final split = raw.indexOf(':');
    if (split <= 0 || split == raw.length - 1) {
      return null;
    }
    final millis = int.tryParse(raw.substring(0, split));
    if (millis == null) {
      return null;
    }
    try {
      final signature = utf8.decode(
        base64Url.decode(base64Url.normalize(raw.substring(split + 1))),
      );
      return (millis, signature);
    } on FormatException {
      return null;
    }
  }

  List<(int, String)> _activeEntries(List<String> raw, DateTime now) {
    final nowMillis = now.millisecondsSinceEpoch;
    final windowMillis = window.inMilliseconds;
    final result = <(int, String)>[];
    for (final item in raw) {
      final parsed = _decode(item);
      if (parsed == null) {
        continue;
      }
      final age = nowMillis - parsed.$1;
      // 容忍少量时钟回拨；明显来自未来的记录不参与去重。
      if (age >= -5000 && age <= windowMillis) {
        result.add(parsed);
      }
    }
    return result;
  }

  /// 记录一次自动入账尝试。窗口内已有同指纹返回 false。
  ///
  /// 偏好存储失败属于可接受的降级：宁可少一次去重，也不能漏记真实消费。
  Future<bool> rememberIfNew(String signature, {DateTime? now}) async {
    final current = now ?? DateTime.now();
    try {
      final prefs = await SharedPreferences.getInstance();
      final entries = _activeEntries(
        prefs.getStringList(storageKey) ?? const <String>[],
        current,
      );
      if (entries.any((entry) => entry.$2 == signature)) {
        return false;
      }
      final next = <String>[
        for (final entry in entries) _encode(entry.$1, entry.$2),
        _encode(current.millisecondsSinceEpoch, signature),
      ];
      final trimmed = next.length > maxEntries
          ? next.sublist(next.length - maxEntries)
          : next;
      await prefs.setStringList(storageKey, trimmed);
    } catch (_) {
      // 去重是尽力而为；SharedPreferences 不可用时放行本次入账。
    }
    return true;
  }

  /// 保存失败时撤销刚写入的指纹，允许下一次自动化重试。
  Future<void> forget(String signature, {DateTime? now}) async {
    final current = now ?? DateTime.now();
    try {
      final prefs = await SharedPreferences.getInstance();
      final entries = _activeEntries(
        prefs.getStringList(storageKey) ?? const <String>[],
        current,
      ).where((entry) => entry.$2 != signature).toList();
      await prefs.setStringList(storageKey, <String>[
        for (final entry in entries) _encode(entry.$1, entry.$2),
      ]);
    } catch (_) {
      // 同上：清理失败最多让窗口内少记一次，不影响已落库交易。
    }
  }
}
