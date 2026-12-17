import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:verifin/app/id_generator.dart';
import 'package:verifin/app/models.dart';
import 'package:verifin/app/veri_fin_controller.dart';
import 'package:verifin/app/veri_fin_scope.dart';
import 'package:verifin/main.dart' as app;
import 'package:verifin/pages/home_page.dart';

/// 真机/模拟器上的 iOS 冒烟与演示素材生成。
///
/// 在 GitHub Actions 的 iPhone 模拟器里运行真实 App（真实 SQLite / 偏好 / 原生
/// URL 桥），完成：同意 → 跳过引导 → 写入合成演示账目 → 截图浅/深色主要页面 →
/// 写就绪标记；由宿主机脚本调用 `simctl openurl verifin://capture?...` 注入一笔
/// 消费，再断言本机规则自动记入默认账户并截图。
///
/// 该文件位于 integration_test/，不会被 `flutter test` 的单元/Widget 套件执行。
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('iOS 模拟器：真实启动、演示账本、快捷指令自动入账', (tester) async {
    await app.main();
    await _waitFor(
      tester,
      find.byKey(const ValueKey('privacy_gate')),
      timeout: const Duration(seconds: 90),
      label: 'privacy gate',
    );
    final controller = VeriFinScope.of(
      tester.element(find.byKey(const ValueKey('privacy_gate'))),
    );
    // 模拟器系统语言通常是英文；演示固定为简体中文。
    controller.setLocalePreference(LocalePreference.zh);
    await _localizeSeededCategories(controller);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('privacy_consent_accept')));
    await _waitFor(
      tester,
      find.byKey(const Key('onboarding_skip')),
      timeout: const Duration(seconds: 40),
      label: 'onboarding skip',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('onboarding_skip')));
    await _waitFor(
      tester,
      find.byType(HomePage),
      timeout: const Duration(seconds: 40),
      label: 'home page',
    );
    await tester.pumpAndSettle();

    await _seedDemoLedger(controller);
    controller.setThemePreference(ThemePreference.light);
    await _settle(tester);
    await _openTab(tester, 0);
    await _capture(binding, '01-home-light');
    await _openTab(tester, 1);
    await _capture(binding, '02-assets-light');
    await _openTab(tester, 2);
    final monthly = find.text('月统计');
    if (monthly.evaluate().isNotEmpty) {
      await tester.tap(monthly.first);
      await _settle(tester);
    }
    await _capture(binding, '03-reports-light');

    controller.setThemePreference(ThemePreference.dark);
    await _settle(tester);
    await _capture(binding, '04-reports-dark');
    await _openTab(tester, 0);
    await _capture(binding, '05-home-dark');
    await _openTab(tester, 1);
    await _capture(binding, '06-assets-dark');
    await _openTab(tester, 0);

    // 通知宿主机把已写好的截图复制出沙盒（集成测试结束时系统可能清理容器）。
    final outDir = await _screenshotsDirectory();
    const warmBill = '微信支付凭证：已支付￥23.50，收款方：瑞幸咖啡';
    await File(
      p.join(outDir.path, 'ready_for_url.marker'),
    ).writeAsString('ready', flush: true);
    // 给宿主机留出复制初始截图的时间，再由 App 自己通过系统打开自定义 URL。
    await Future<void>.delayed(const Duration(seconds: 2));

    final warmUri = Uri(
      scheme: 'verifin',
      host: 'capture',
      queryParameters: <String, String>{'text': warmBill, 'mode': 'auto'},
    );
    final launched = await launchUrl(
      warmUri,
      mode: LaunchMode.externalApplication,
    );
    expect(launched, isTrue, reason: '系统未能打开 $warmUri');

    // 热启动：App 仍在前台，原生收件箱收到 URL 后应通知 Shell 消费并直接入账。
    final deadline = DateTime.now().add(const Duration(seconds: 75));
    LedgerEntry? captured;
    while (DateTime.now().isBefore(deadline)) {
      await tester.pump(const Duration(milliseconds: 250));
      for (final entry in controller.entries) {
        if (entry.note == '瑞幸咖啡' && entry.amount == 2350) {
          captured = entry;
          break;
        }
      }
      if (captured != null) {
        break;
      }
    }
    expect(captured, isNotNull, reason: 'verifin://capture 未能触发热启动自动入账');
    expect(captured!.type, EntryType.expense);
    expect(captured.accountId, 'demo_wechat');
    expect(controller.categoryPathLabel(captured.categoryId), '餐饮');
    await tester.pump(const Duration(milliseconds: 350));
    await _capture(binding, '07-shortcuts-auto-warm');
  });
}

Future<void> _waitFor(
  WidgetTester tester,
  Finder finder, {
  required Duration timeout,
  required String label,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 250));
    if (finder.evaluate().isNotEmpty) {
      return;
    }
  }
  fail('Timed out waiting for $label');
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// 首次启动时模拟器系统为英文，种子分类名已按英文落库（属用户数据，不会随语言
/// 切换自动改名）。演示前按语义键把内置分类改成对应的中文名，模拟中文首启账本。
Future<void> _localizeSeededCategories(VeriFinController controller) async {
  const labels = <String, String>{
    'dining': '餐饮',
    'transport': '交通',
    'shopping': '购物',
    'housing': '居住',
    'entertainment': '娱乐',
    'medical': '医疗',
    'balance_adjust_expense': '余额调整',
    'salary': '工资',
    'living': '生活费',
    'interest': '利息',
    'investment': '投资',
    'bonus': '奖金',
    'part_time': '兼职',
    'balance_adjust_income': '余额调整',
    'transfer_out': '转出',
    'transfer_in': '转入',
    'repayment': '还款',
  };
  final bookId = controller.activeBook.id;
  for (final entry in labels.entries) {
    final category = controller.categoryByKey(bookId, entry.key);
    if (category == null || category.label == entry.value) {
      continue;
    }
    final result = await controller.renameCategory(category.id, entry.value);
    expect(result, RenameResult.success, reason: '本地化演示分类失败：${entry.key}');
  }
}

Future<void> _openTab(WidgetTester tester, int index) async {
  final tab = find.byKey(ValueKey<String>('main_nav_item_$index'));
  expect(tab, findsOneWidget);
  await tester.tap(tab);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 450));
  await tester.pump(const Duration(milliseconds: 450));
  await tester.pumpAndSettle();
}

Future<Directory> _screenshotsDirectory() async {
  final docs = await getApplicationDocumentsDirectory();
  final dir = Directory(p.join(docs.path, 'screenshots'));
  if (!dir.existsSync()) {
    dir.createSync(recursive: true);
  }
  return dir;
}

Future<void> _capture(
  IntegrationTestWidgetsFlutterBinding binding,
  String name,
) async {
  final bytes = await binding.takeScreenshot(name);
  final dir = await _screenshotsDirectory();
  await File(p.join(dir.path, '$name.png')).writeAsBytes(bytes, flush: true);
}

Future<void> _seedDemoLedger(VeriFinController controller) async {
  final bookId = controller.activeBook.id;
  expect(controller.activeBook.baseCurrencyCode, 'CNY');
  final now = DateTime.now();
  final cash = controller.accounts.first;
  await controller.saveAccountDraft(
    cash.copyWith(name: '现金', initialBalance: 88000, includeInAssets: true),
  );
  Future<void> addAccount(Account account) async {
    expect(await controller.addAccountDraft(account), isTrue);
  }

  Account account({
    required String id,
    required String name,
    required AccountType type,
    required int initialBalance,
    required String iconCode,
    int? creditLimit,
  }) {
    return Account(
      id: id,
      bookId: bookId,
      name: name,
      type: type,
      groupId: null,
      initialBalance: initialBalance,
      iconCode: iconCode,
      note: '',
      includeInAssets: true,
      hidden: false,
      currencyCode: 'CNY',
      creditLimit: creditLimit,
    );
  }

  await addAccount(
    account(
      id: 'demo_bank',
      name: '招商银行储蓄卡',
      type: AccountType.debitCard,
      initialBalance: 3200000,
      iconCode: 'bank',
    ),
  );
  await addAccount(
    account(
      id: 'demo_alipay',
      name: '支付宝',
      type: AccountType.onlinePayment,
      initialBalance: 320050,
      iconCode: 'wallet',
    ),
  );
  await addAccount(
    account(
      id: 'demo_wechat',
      name: '微信支付',
      type: AccountType.onlinePayment,
      initialBalance: 180000,
      iconCode: 'wallet',
    ),
  );
  await addAccount(
    account(
      id: 'demo_credit',
      name: '招商银行信用卡',
      type: AccountType.creditCard,
      initialBalance: 0,
      iconCode: 'credit',
      creditLimit: 5000000,
    ),
  );
  controller.setDefaultAccountId('demo_wechat');
  controller.setDefaultMonthlyBudget(600000);

  String category(String key) {
    final found = controller.categoryByKey(bookId, key);
    expect(found, isNotNull, reason: '缺少默认分类 $key');
    return found!.id;
  }

  DateTime at(int daysAgo, int hour, [int minute = 0]) {
    final rawDay = now.day - daysAgo;
    return DateTime(now.year, now.month, rawDay < 1 ? 1 : rawDay, hour, minute);
  }

  Future<void> addEntry({
    required EntryType type,
    required int amount,
    required String categoryKey,
    required String accountId,
    required String note,
    required DateTime occurredAt,
  }) async {
    final result = await controller.saveEntryAggregateDraftResult(
      entry: LedgerEntry(
        id: newEntityId('entry'),
        bookId: bookId,
        type: type,
        amount: amount,
        currencyCode: 'CNY',
        categoryId: category(categoryKey),
        accountId: accountId,
        note: note,
        occurredAt: occurredAt,
      ),
      isNew: true,
    );
    expect(result, isA<EntrySaveSuccess>(), reason: '演示账目保存失败：$note');
  }

  final month = now.month;
  await addEntry(
    type: EntryType.income,
    amount: 1850000,
    categoryKey: 'salary',
    accountId: 'demo_bank',
    note: '$month月工资',
    occurredAt: at(0, 9, 5),
  );
  await addEntry(
    type: EntryType.expense,
    amount: 280000,
    categoryKey: 'housing',
    accountId: 'demo_bank',
    note: '房租',
    occurredAt: at(0, 8, 30),
  );
  await addEntry(
    type: EntryType.expense,
    amount: 3650,
    categoryKey: 'dining',
    accountId: 'demo_wechat',
    note: '星巴克咖啡',
    occurredAt: at(1, 10, 20),
  );
  await addEntry(
    type: EntryType.expense,
    amount: 4800,
    categoryKey: 'dining',
    accountId: 'demo_wechat',
    note: '午餐 · 轻食',
    occurredAt: at(1, 12, 15),
  );
  await addEntry(
    type: EntryType.expense,
    amount: 3680,
    categoryKey: 'transport',
    accountId: 'demo_alipay',
    note: '滴滴出行',
    occurredAt: at(2, 18, 40),
  );
  await addEntry(
    type: EntryType.expense,
    amount: 29900,
    categoryKey: 'shopping',
    accountId: 'demo_credit',
    note: '京东商城',
    occurredAt: at(3, 21, 10),
  );
  await addEntry(
    type: EntryType.expense,
    amount: 5800,
    categoryKey: 'entertainment',
    accountId: 'demo_alipay',
    note: '电影票',
    occurredAt: at(4, 19, 30),
  );
  await addEntry(
    type: EntryType.expense,
    amount: 8650,
    categoryKey: 'medical',
    accountId: 'demo_wechat',
    note: '药店',
    occurredAt: at(5, 11, 0),
  );
  await addEntry(
    type: EntryType.expense,
    amount: 16830,
    categoryKey: 'shopping',
    accountId: 'demo_alipay',
    note: '盒马鲜生',
    occurredAt: at(6, 17, 45),
  );
  await addEntry(
    type: EntryType.expense,
    amount: 12680,
    categoryKey: 'housing',
    accountId: 'demo_bank',
    note: '电费',
    occurredAt: at(7, 9, 0),
  );
  await addEntry(
    type: EntryType.expense,
    amount: 19800,
    categoryKey: 'shopping',
    accountId: 'demo_alipay',
    note: '优衣库',
    occurredAt: at(8, 16, 25),
  );
}
