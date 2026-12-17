import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// iOS 备份目录的稳定标识。
///
/// 备份设置会持久化目录 URI。iOS 应用沙盒的绝对路径在重装或迁移后可能变化，
/// 所以这里保存一个与容器路径无关的标识，真正读写时再解析到 Documents 下。
const String iosBackupDirectoryUri = 'ios-documents://backups';

/// iOS 端对用户可见的文件存储。
///
/// Info.plist 开启文件共享后，应用 Documents 目录会出现在系统「文件」App 的
/// 「我的 iPhone → Veri Fin」下。账本备份写入 `Backups`，CSV / 图片 / 整包导出
/// 写入 `Downloads`。目录保持在应用自有沙盒内，不申请访问其它 App 的容器。
class IosDocumentStorage {
  IosDocumentStorage._();

  static const String backupDirectoryName = 'Backups';
  static const String exportDirectoryName = 'Downloads';

  static Future<Directory> _ensureDirectory(String name) async {
    final documents = await getApplicationDocumentsDirectory();
    final directory = Directory(p.join(documents.path, name));
    if (!await directory.exists()) {
      await directory.create(recursive: true);
    }
    return directory;
  }

  /// 本地自动备份目录，位于「文件 → 我的 iPhone → Veri Fin → Backups」。
  static Future<Directory> backupDirectory() =>
      _ensureDirectory(backupDirectoryName);

  /// 导出目录，位于「文件 → 我的 iPhone → Veri Fin → Downloads」。
  static Future<Directory> exportDirectory() =>
      _ensureDirectory(exportDirectoryName);

  /// 把持久化的备份目录标识解析成当前沙盒中的实际路径。
  ///
  /// 非 iOS 标识原样返回，便于调用方统一处理。
  static Future<String> resolveBackupDirectoryUri(String directoryUri) async {
    if (directoryUri != iosBackupDirectoryUri) {
      return directoryUri;
    }
    return (await backupDirectory()).path;
  }

  /// 把文本导出到应用 Downloads 目录，同名覆盖。
  static Future<File> writeExportText({
    required String filename,
    required String content,
  }) async {
    final directory = await exportDirectory();
    final file = File(p.join(directory.path, p.basename(filename)));
    await file.writeAsString(content, flush: true);
    return file;
  }

  /// 把字节导出到应用 Downloads 目录，同名覆盖。
  static Future<File> writeExportBytes({
    required String filename,
    required List<int> bytes,
  }) async {
    final directory = await exportDirectory();
    final file = File(p.join(directory.path, p.basename(filename)));
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  /// 把已准备好的缓存文件复制到应用 Downloads 目录，同名覆盖。
  static Future<File> copyCacheToExport({
    required String filename,
    required String cachePath,
  }) async {
    final directory = await exportDirectory();
    final target = File(p.join(directory.path, p.basename(filename)));
    await File(cachePath).copy(target.path);
    return target;
  }
}
