import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:verifin/app/models.dart';
import 'package:verifin/pages/entry_detail_page.dart';

import 'support/test_harness.dart';

void main() {
  useTestDatabases();

  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('verifin/app');
  const codec = StandardMethodCodec();
  Map<String, Object?>? payload;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    payload = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'consumeCapturePayload') {
            return payload;
          }
          if (call.method == 'consumeQuickEntryIntent') {
            return false;
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Future<void> deliver(String method, [Object? arguments]) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          codec.encodeMethodCall(MethodCall(method, arguments)),
          null,
        );
  }

  Future<void> settleEntry(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 80));
    }
  }

  testWidgets('iOS auto 模式：冷启动拉取账单并直接写入支出，无需 AI', (tester) async {
    payload = <String, Object?>{
      'text': '微信支付凭证：已支付￥23.50，收款方：瑞幸咖啡',
      'mode': 'auto',
    };
    final controller = await pumpApp(tester);
    await settleEntry(tester);

    expect(controller.entries, hasLength(1));
    final entry = controller.entries.single;
    expect(entry.type, EntryType.expense);
    expect(entry.amount, 2350);
    expect(entry.currencyCode, 'CNY');
    expect(entry.note, '瑞幸咖啡');
    expect(entry.accountId, isEmpty, reason: '未设默认账户时按「无账户」记录');
    expect(controller.categoryPathLabel(entry.categoryId), '餐饮');
  });

  testWidgets('iOS auto 模式：同一账单的重复自动化事件不会重复入账', (tester) async {
    payload = <String, Object?>{'text': '支付宝成功付款10.00元，商户：便利店', 'mode': 'auto'};
    final controller = await pumpApp(tester);
    await settleEntry(tester);
    expect(controller.entries, hasLength(1));

    // 模拟 App 已运行期间再次收到快捷指令事件（原生 invoke openSharedCapture）。
    await deliver('openSharedCapture');
    await settleEntry(tester);
    expect(controller.entries, hasLength(1));
    expect(controller.entries.single.amount, 1000);
  });

  testWidgets('iOS draft 模式：解析后预填记账页，用户确认前不落库', (tester) async {
    payload = <String, Object?>{
      'text': '招商银行：您的账户于12月17日入账工资人民币8,500.00元',
      'mode': 'draft',
    };
    final controller = await pumpApp(tester);
    await settleEntry(tester);
    await tester.pumpAndSettle();

    expect(controller.entries, isEmpty);
    expect(find.byType(EntryDetailPage), findsOneWidget);
  });

  testWidgets('iOS auto 模式：外币账单不擅自折算，退回草稿确认', (tester) async {
    payload = <String, Object?>{
      'text': '您已支付USD 12.50 at Starbucks',
      'mode': 'auto',
    };
    final controller = await pumpApp(tester);
    await settleEntry(tester);
    await tester.pumpAndSettle();

    expect(controller.entries, isEmpty);
    expect(find.byType(EntryDetailPage), findsOneWidget);
  });
}
