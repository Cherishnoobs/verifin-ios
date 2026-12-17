/// iOS 快捷指令 / 分享入口送入的账单文本的本地解析器。
///
/// 只做确定性规则，不联网、不依赖 AI Key：常见微信/支付宝/银行通知里的
/// 「消费」「付款」「到账」等关键词定位交易金额与收支方向，再提取商户并推断
/// 默认分类。规则拿不准时宁可返回 null 交给用户复核，也不猜测入账。
library;

import 'models.dart';
import 'money.dart';

/// 快捷指令 URL 的 `mode` 参数。
enum LocalCaptureMode {
  /// 默认：本地解析成功后立即写入账本。
  auto,

  /// 本地解析后预填记账页，由用户确认。
  draft,

  /// 兼容上游：使用已配置的 AI 解析后预填记账页。
  ai;

  static LocalCaptureMode fromQuery(String? raw) {
    return switch (raw?.trim().toLowerCase()) {
      'draft' || 'confirm' => LocalCaptureMode.draft,
      'ai' || 'llm' => LocalCaptureMode.ai,
      _ => LocalCaptureMode.auto,
    };
  }
}

/// 本地解析出的一笔待入账交易。
class ParsedCaptureEntry {
  const ParsedCaptureEntry({
    required this.type,
    required this.amountMinor,
    required this.currencyCode,
    required this.note,
    required this.occurredAt,
    required this.categoryKey,
    required this.sourceText,
  });

  final EntryType type;
  final int amountMinor;
  final String currencyCode;

  /// 商户名；无法提取时退回渠道名或账单摘要，作为可编辑备注。
  final String note;
  final DateTime occurredAt;

  /// 关键词推断的默认分类语义键；无法判断时为 null（入账时落到「未分类」）。
  final String? categoryKey;

  /// 规范化后的原文，用于去重指纹，不写入日志。
  final String sourceText;
}

const int _maxCaptureLength = 4000;
const int _maxNoteLength = 80;

/// 全角数字/标点归一 + 空白压缩。保留中文与正常大小写以便匹配商户。
String normalizeCaptureText(String input) {
  final mapped = input.replaceAllMapped(
    RegExp('[\uFF10-\uFF19]'),
    (match) => String.fromCharCode(match.group(0)!.codeUnitAt(0) - 0xFEE0),
  );
  return mapped
      .replaceAll('\uFF0C', ',')
      .replaceAll('\uFF0E', '.')
      .replaceAll('\uFF1A', ':')
      .replaceAll('\uFF1B', ';')
      .replaceAll('\uFF01', '!')
      .replaceAll('\uFF05', '%')
      .replaceAll('\uFFE5', '¥')
      .replaceAll('\u00A0', ' ')
      .replaceAll(RegExp('[\u200B-\u200D\uFEFF]'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

final RegExp _incomeCue = RegExp(
  r'到账|入账|收款(?!方|商户|账户)|已收款|收入|工资|薪资|薪酬|奖金|年终奖|报销|退款|退回|利息|结息|分红|收益|兼职|稿费|生活费|红包|收到.{0,8}(?:元|到账)',
);

final RegExp _expenseCue = RegExp(
  r'消费|支付|付款|扣款|扣费|支出|已付|实付|刷卡|转出|还款|花呗|白条|交易(?:金额|成功)',
);

const Map<String, List<String>> _currencyMarkers = <String, List<String>>{
  'USD': <String>['USD', 'US\$', '美元'],
  'HKD': <String>['HKD', '港币', '港元'],
  'EUR': <String>['EUR', '欧元', '€'],
  'GBP': <String>['GBP', '英镑', '£'],
  'JPY': <String>['JPY', '日元', '円'],
  'CNY': <String>['CNY', 'RMB', '人民币'],
};

/// 识别文本中的货币。没有明确标记时沿用账本本位币（`$`、`¥` 留给本位币判断）。
String detectCaptureCurrency(String text, String fallbackCurrencyCode) {
  final upper = text.toUpperCase();
  for (final entry in _currencyMarkers.entries) {
    for (final marker in entry.value) {
      if (upper.contains(marker)) {
        return entry.key;
      }
    }
  }
  return fallbackCurrencyCode.toUpperCase();
}

final List<RegExp> _amountPatterns = <RegExp>[
  // 1) 明确的金额字段优先级最高，避免把余额/额度当交易额。
  RegExp(
    r'(?:交易金额|付款金额|支付金额|消费金额|扣款金额|实付金额|收款金额|退款金额|到账金额|入账金额|收入金额|支出金额|订单金额|金额|实付|合计|总计)\s*:?\s*[^0-9]{0,6}?([0-9][0-9,]*(?:\.[0-9]{1,2})?)',
    caseSensitive: false,
  ),
  // 2) 交易动作词后紧跟的金额。允许「支付: 您已支付¥23.50」这类短噪声；
  //    不跨过其它数字，因此不会越过尾号、日期去抓后面的余额。
  RegExp(
    r'(?:消费|实付|支付|付款|扣款|扣费|支出|已付|收款|到账|入账|收入|退款|退回|工资|薪资|奖金|报销|利息|结息|分红|收益|转出|还款)\s*[^0-9]{0,14}?([0-9][0-9,]*(?:\.[0-9]{1,2})?)',
    caseSensitive: false,
  ),
  // 3) 货币符号后金额。
  RegExp(r'[¥￥$€£]\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)'),
  // 4) 带「元/块」的金额。
  RegExp(
    r'([0-9][0-9,]*(?:\.[0-9]{1,2})?)\s*(?:元|块|人民币|RMB|CNY)',
    caseSensitive: false,
  ),
];

int? _extractAmountMinor(String text, String currencyCode) {
  final seen = <String>{};
  for (final pattern in _amountPatterns) {
    for (final match in pattern.allMatches(text)) {
      final raw = match.group(1);
      if (raw == null || !seen.add(raw)) {
        continue;
      }
      // 单个数字紧贴「折/积分/号/日/月/年/%」等通常是折扣、时间或号码，
      // 但只对泛化的兜底规则保守有限；前两组交易/金额字段仍照常接受。
      final start = match.start;
      final prefix = text.substring(start > 4 ? start - 4 : 0, start);
      if (pattern == _amountPatterns[2] || pattern == _amountPatterns[3]) {
        if (RegExp(r'[满减最多返送]\s*$').hasMatch(prefix)) {
          continue;
        }
      }
      final value = tryParseMinorUnits(raw.replaceAll(',', ''), currencyCode);
      if (value != null && value > 0) {
        return value;
      }
    }
  }
  return null;
}

String _cleanMerchant(String raw) {
  var value = raw.trim();
  value = value.split(RegExp(r'[|｜]')).first.trim();
  value = value
      .replaceFirst(
        RegExp(r'\s+(?:订单|交易|支付|金额|时间|余额|优惠|原价|立减|实付|付款|收款|商品|地址|电话).*$'),
        '',
      )
      .trim();
  value = value.replaceFirst(RegExp(r'^[的在于向\s]+'), '');
  value = value.replaceFirst(RegExp(r'[的了\s]+$'), '');
  if (value.runes.length > 32) {
    value = String.fromCharCodes(value.runes.take(32));
  }
  return value;
}

final RegExp _merchantField = RegExp(
  r'(?:商户名称|商户全称|商户|收款方|收款商户|交易对方|对方户名|对方名称|商家名称|商家|商品名称|商品说明|商品|交易说明|摘要|用途|备注)\s*:?\s*([^,，;；。\n]+)',
);

final List<RegExp> _inlineMerchantPatterns = <RegExp>[
  RegExp(r'向\s*([^,，。;；\s]{2,24}?)\s*(?:付款|支付|转账)'),
  RegExp(r'在\s*([^,，。;；\s]{2,24}?)\s*(?:消费|付款|支付)'),
  RegExp(r'(?:付款给|转账给)\s*([^,，。;；\s]{2,24})'),
];

String? _extractMerchant(String text) {
  for (final match in _merchantField.allMatches(text)) {
    final candidate = _cleanMerchant(match.group(1) ?? '');
    if (candidate.isNotEmpty) {
      return candidate;
    }
  }
  for (final pattern in _inlineMerchantPatterns) {
    final match = pattern.firstMatch(text);
    if (match == null) {
      continue;
    }
    final candidate = _cleanMerchant(match.group(1) ?? '');
    if (candidate.isNotEmpty &&
        candidate.runes.length >= 2 &&
        !RegExp(r'[0-9]').hasMatch(candidate)) {
      return candidate;
    }
  }
  return null;
}

const List<String> _channelNames = <String>[
  '微信支付',
  '支付宝',
  '云闪付',
  '财付通',
  '京东支付',
  '美团支付',
  '抖音支付',
  'Apple Pay',
  '花呗',
  '京东白条',
];

String _fallbackNote(String text) {
  for (final channel in _channelNames) {
    if (text.toLowerCase().contains(channel.toLowerCase())) {
      return channel;
    }
  }
  final bank = RegExp(r'([\u4e00-\u9fa5]{2,10}银行)').firstMatch(text);
  if (bank != null) {
    return bank.group(1)!;
  }
  if (text.runes.length <= _maxNoteLength) {
    return text;
  }
  return '${String.fromCharCodes(text.runes.take(_maxNoteLength))}…';
}

String? inferCaptureCategoryKey(String text, EntryType type) {
  final lower = text.toLowerCase();
  bool hasAny(List<String> words) => words.any(lower.contains);

  if (type == EntryType.income) {
    if (hasAny(<String>['工资', '薪资', '薪酬', '代发'])) {
      return 'salary';
    }
    if (hasAny(<String>['利息', '结息'])) {
      return 'interest';
    }
    if (hasAny(<String>['奖金', '年终奖', '绩效'])) {
      return 'bonus';
    }
    if (hasAny(<String>['兼职', '稿费', '外快', '佣金'])) {
      return 'part_time';
    }
    if (hasAny(<String>['理财', '基金', '股票', '分红', '收益'])) {
      return 'investment';
    }
    if (hasAny(<String>[
      '收款',
      '到账',
      '入账',
      '收入',
      '红包',
      '转账',
      '生活费',
      '报销',
      '退款',
      '退回',
    ])) {
      return 'living';
    }
    return null;
  }
  if (type != EntryType.expense) {
    return null;
  }

  // 居住/医疗/娱乐的专有词优先于泛化购物词（例如「京东健康」「美团酒店」）。
  if (hasAny(<String>[
    '房租',
    '租金',
    '物业',
    '水费',
    '电费',
    '燃气',
    '天然气',
    '宽带',
    '家居',
    '装修',
    '房贷',
  ])) {
    return 'housing';
  }
  if (hasAny(<String>[
    '医院',
    '药房',
    '药店',
    '医疗',
    '诊所',
    '挂号',
    '体检',
    '牙科',
    '口腔',
    '眼科',
    '医保',
    '健康',
  ])) {
    return 'medical';
  }
  if (hasAny(<String>[
    '电影',
    '影城',
    '影院',
    'ktv',
    '游戏',
    'steam',
    '音乐',
    '会员',
    '视频',
    '演出',
    '门票',
    '旅游',
    '酒店',
    '民宿',
    '爱奇艺',
    '腾讯视频',
    '优酷',
    '芒果',
    '哔哩哔哩',
    'b站',
    '网易云',
    '健身',
    '乐园',
    '迪士尼',
  ])) {
    return 'entertainment';
  }
  if (hasAny(<String>[
    '地铁',
    '公交',
    '打车',
    '滴滴',
    '出租车',
    '网约车',
    '出行',
    '加油',
    '中石化',
    '中石油',
    '停车',
    '高速',
    'etc',
    '铁路',
    '12306',
    '火车',
    '高铁',
    '机票',
    '航空',
    '机场',
    '单车',
    '哈啰',
    '青桔',
  ])) {
    return 'transport';
  }
  if (hasAny(<String>[
    '餐',
    '饭',
    '面',
    '粉',
    '咖啡',
    '奶茶',
    '茶饮',
    '饮品',
    '火锅',
    '烧烤',
    '小吃',
    '早餐',
    '午餐',
    '晚餐',
    '夜宵',
    '外卖',
    '美团',
    '饿了么',
    '肯德基',
    'kfc',
    '麦当劳',
    '星巴克',
    'starbucks',
    '瑞幸',
    '喜茶',
    '蜜雪',
    '霸王茶姬',
    '奈雪',
    '食堂',
    '烘焙',
    '面包',
    '蛋糕',
    '零食',
    '水果',
  ])) {
    return 'dining';
  }
  if (hasAny(<String>[
    '淘宝',
    '天猫',
    '京东',
    '拼多多',
    '唯品会',
    '抖音商城',
    '商场',
    '百货',
    '购物',
    '超市',
    '便利店',
    '盒马',
    '永辉',
    '沃尔玛',
    '家乐福',
    '山姆',
    '屈臣氏',
    '名创优品',
    '服饰',
    '优衣库',
    'zara',
    '耐克',
    'nike',
    '阿迪',
    '苹果',
    'apple',
    '数码',
    '家电',
    '苏宁',
    '国美',
  ])) {
    return 'shopping';
  }
  return null;
}

/// 解析账单原文。无法确认存在明确交易动作或有效正金额时返回 null。
ParsedCaptureEntry? parseLocalCapturedText(
  String raw, {
  required String fallbackCurrencyCode,
  DateTime? now,
}) {
  final normalized = normalizeCaptureText(raw);
  if (normalized.isEmpty) {
    return null;
  }
  final text = normalized.length > _maxCaptureLength
      ? normalized.substring(0, _maxCaptureLength)
      : normalized;
  final income = _incomeCue.hasMatch(text);
  final expense = _expenseCue.hasMatch(text);
  if (!income && !expense) {
    return null;
  }
  final type = income ? EntryType.income : EntryType.expense;
  final currency = detectCaptureCurrency(text, fallbackCurrencyCode);
  final amount = _extractAmountMinor(text, currency);
  if (amount == null || amount <= 0) {
    return null;
  }
  final merchant = _extractMerchant(text);
  final note = merchant ?? _fallbackNote(text);
  return ParsedCaptureEntry(
    type: type,
    amountMinor: amount,
    currencyCode: currency,
    note: note,
    occurredAt: now ?? DateTime.now(),
    categoryKey: inferCaptureCategoryKey('${merchant ?? ''} $text', type),
    sourceText: text,
  );
}
