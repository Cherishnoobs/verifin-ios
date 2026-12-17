import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:verifin/app/auto_capture_dedup.dart';
import 'package:verifin/app/capture_text_parser.dart';
import 'package:verifin/app/models.dart';

void main() {
  group('本地账单文本解析', () {
    final now = DateTime(2026, 12, 17, 19, 30);

    ParsedCaptureEntry parse(String text, {String currency = 'CNY'}) {
      final result = parseLocalCapturedText(
        text,
        fallbackCurrencyCode: currency,
        now: now,
      );
      expect(result, isNotNull, reason: '应识别为交易：$text');
      return result!;
    }

    test('微信支付消费：金额、商户、餐饮分类与支出方向', () {
      final entry = parse('微信支付凭证：已支付￥23.50，收款方：瑞幸咖啡');
      expect(entry.type, EntryType.expense);
      expect(entry.amountMinor, 2350);
      expect(entry.currencyCode, 'CNY');
      expect(entry.note, '瑞幸咖啡');
      expect(entry.categoryKey, 'dining');
      expect(entry.occurredAt, now);
    });

    test('支付宝付款：半角/全角金额归一并映射购物分类', () {
      final entry = parse('支付宝成功付款１０．００元，商户：便利店');
      expect(entry.type, EntryType.expense);
      expect(entry.amountMinor, 1000);
      expect(entry.note, '便利店');
      expect(entry.categoryKey, 'shopping');
    });

    test('银行短信：取消费金额而非余额或尾号，保留中文千分位', () {
      final entry = parse(
        '【招商银行】您尾号1234的储蓄卡7月17日14:32消费人民币56.80元，余额1,234.56元，商户：盒马鲜生',
      );
      expect(entry.type, EntryType.expense);
      expect(entry.amountMinor, 5680);
      expect(entry.note, '盒马鲜生');
      expect(entry.categoryKey, 'shopping');
    });

    test('工资入账：识别为收入并优先匹配工资分类', () {
      final entry = parse('招商银行：您的账户于12月17日入账工资人民币8,500.00元');
      expect(entry.type, EntryType.income);
      expect(entry.amountMinor, 850000);
      expect(entry.categoryKey, 'salary');
      expect(entry.note, '招商银行');
    });

    test('收款到账：小额收入不丢精度', () {
      final entry = parse('支付宝收款到账0.01元');
      expect(entry.type, EntryType.income);
      expect(entry.amountMinor, 1);
      expect(entry.note, '支付宝');
      expect(entry.categoryKey, 'living');
    });

    test('退款到账：按收入处理并忽略渠道名中的支付动作词', () {
      final entry = parse('微信支付：退款到账¥18.80');
      expect(entry.type, EntryType.income);
      expect(entry.amountMinor, 1880);
      expect(entry.note, '微信支付');
      expect(entry.categoryKey, 'living');
    });

    test('满减营销文案：优先实付金额而不是门槛或优惠', () {
      final entry = parse('消费满100元减20元，实付80元，商户：便利店');
      expect(entry.type, EntryType.expense);
      expect(entry.amountMinor, 8000);
      expect(entry.note, '便利店');
    });

    test('显式交易金额字段优先于优惠金额', () {
      final entry = parse('交易金额：¥1,299.00，商品：机械键盘，优惠：¥100.00');
      expect(entry.type, EntryType.expense);
      expect(entry.amountMinor, 129900);
      expect(entry.note, '机械键盘');
      expect(entry.categoryKey, isNull);
    });

    test('外币账单保留原币种与 minor unit，不做 1:1 换算', () {
      final entry = parse('您已支付USD 12.50 at Starbucks', currency: 'CNY');
      expect(entry.type, EntryType.expense);
      expect(entry.currencyCode, 'USD');
      expect(entry.amountMinor, 1250);
      expect(entry.categoryKey, 'dining');
    });

    test('无明确收支动作或金额的文本不误判为交易', () {
      expect(
        parseLocalCapturedText('全场满100元减20元，欢迎光临', fallbackCurrencyCode: 'CNY'),
        isNull,
      );
      expect(
        parseLocalCapturedText('您的账户余额为100.00元', fallbackCurrencyCode: 'CNY'),
        isNull,
      );
      expect(
        parseLocalCapturedText('今天天气不错', fallbackCurrencyCode: 'CNY'),
        isNull,
      );
      expect(
        parseLocalCapturedText('微信支付成功，感谢使用', fallbackCurrencyCode: 'CNY'),
        isNull,
      );
    });
  });

  test('快捷指令 mode 参数：默认 auto，兼容 draft/confirm 与 ai', () {
    expect(LocalCaptureMode.fromQuery(null), LocalCaptureMode.auto);
    expect(LocalCaptureMode.fromQuery(''), LocalCaptureMode.auto);
    expect(LocalCaptureMode.fromQuery('auto'), LocalCaptureMode.auto);
    expect(LocalCaptureMode.fromQuery('draft'), LocalCaptureMode.draft);
    expect(LocalCaptureMode.fromQuery('confirm'), LocalCaptureMode.draft);
    expect(LocalCaptureMode.fromQuery('AI'), LocalCaptureMode.ai);
    expect(LocalCaptureMode.fromQuery('unknown'), LocalCaptureMode.auto);
  });

  group('自动记账短时去重', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
    });

    test('窗口内相同指纹只记一次，过期后可再次入账', () async {
      const dedup = AutoCaptureDedup(window: Duration(minutes: 2));
      final start = DateTime(2026, 12, 17, 19, 0);
      expect(await dedup.rememberIfNew('same-fingerprint', now: start), isTrue);
      expect(
        await dedup.rememberIfNew(
          'same-fingerprint',
          now: start.add(const Duration(seconds: 30)),
        ),
        isFalse,
      );
      expect(
        await dedup.rememberIfNew(
          'other-fingerprint',
          now: start.add(const Duration(seconds: 40)),
        ),
        isTrue,
      );
      expect(
        await dedup.rememberIfNew(
          'same-fingerprint',
          now: start.add(const Duration(minutes: 3)),
        ),
        isTrue,
      );
    });

    test('保存失败时 forget 撤销指纹，允许重试', () async {
      const dedup = AutoCaptureDedup();
      final now = DateTime(2026, 12, 17, 19, 0);
      expect(await dedup.rememberIfNew('retry-me', now: now), isTrue);
      expect(await dedup.rememberIfNew('retry-me', now: now), isFalse);
      await dedup.forget('retry-me', now: now);
      expect(await dedup.rememberIfNew('retry-me', now: now), isTrue);
    });

    test('损坏的历史记录被忽略，不影响本次入账', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        AutoCaptureDedup.storageKey: <String>[
          'bad-entry',
          'not-a-time:AAAA',
          '123:%%%',
        ],
      });
      const dedup = AutoCaptureDedup();
      expect(
        await dedup.rememberIfNew('ok', now: DateTime(2026, 12, 17, 19)),
        isTrue,
      );
    });
  });
}
