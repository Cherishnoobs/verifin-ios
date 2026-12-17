import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../app/ai/ai_capabilities.dart';
import '../app/ai/ai_client.dart';
import '../app/ai/ai_entry_parser.dart';
import '../app/ai/ai_vision_entry.dart';
import '../app/ai/ai_vision_image.dart';
import '../app/auto_capture_dedup.dart';
import '../app/capture_text_parser.dart';
import '../app/category_suggest.dart';
import '../app/common_widgets.dart';
import '../app/currency_math.dart';
import '../app/feedback.dart';
import '../app/id_generator.dart';
import '../app/models.dart';
import '../app/platform_bridge.dart';
import '../app/veri_fin_controller.dart';
import '../app/veri_fin_scope.dart';
import '../l10n/app_localizations.dart';
import 'ai_settings_page.dart';
import 'entry_detail_page.dart';

/// 截图识账 / 外部采集记账：把「用户主动送进来的内容」（分享的截图、分享的账单
/// 文本、自动化工具经意图接口送入的文本）交给用户自配的 AI 生成交易草稿，
/// 交记账页确认后落账。应用本体不监听任何通知或屏幕。
///
/// 图片路径是一次视觉请求：选图 → 压缩 → `image_url` → 解析 JSON → 记账页，
/// 没有 OCR、没有第二次解析、没有独立页面。

/// AI 未配置时弹引导（去 AI 设置页），返回是否已配置可继续。
Future<bool> ensureAiConfigured(BuildContext context) async {
  final controller = VeriFinScope.of(context);
  if (controller.aiSettings.isConfigured) {
    return true;
  }
  final l10n = AppLocalizations.of(context);
  final goToSettings = await showVeriConfirmDialog(
    context,
    title: l10n.aiEntryNotConfiguredTitle,
    message: l10n.aiEntryNotConfiguredBody,
    confirmLabel: l10n.aiEntryGoToSettings,
  );
  if (goToSettings && context.mounted) {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const AiSettingsPage()),
    );
  }
  return false;
}

/// 从 controller 组装喂给 AI 的账本上下文（分类/账户清单、当前时刻、账本）。
AiEntryContext buildAiEntryContext(VeriFinController controller) {
  List<AiOption> optionsFor(EntryType type) {
    return controller
        .categoriesForType(type)
        .map(
          (category) => AiOption(
            id: category.id,
            label: controller.categoryPathLabel(category.id),
            // 未分类兜底：AI 认不出分类时落到它，而不是列表第一个分类。
            isUncategorized: category.isUncategorized,
          ),
        )
        .toList();
  }

  final accounts = controller.accounts
      .where((account) => !account.hidden)
      .map(
        (account) => AiOption(
          id: account.id,
          label: account.name,
          currencyCode: account.currencyCode,
        ),
      )
      .toList();
  return AiEntryContext(
    expenseCategories: optionsFor(EntryType.expense),
    incomeCategories: optionsFor(EntryType.income),
    accounts: accounts,
    today: DateTime.now(),
    bookId: controller.activeBook.id,
    baseCurrencyCode: controller.activeBook.baseCurrencyCode,
  );
}

/// 原生侧有待处理的分享/采集内容时调用（开屏冷启动主动拉取、运行中被通知）。
/// 图片优先于文本；取走即清，无内容则静默返回。
Future<void> startSharedCaptureEntry(BuildContext context) async {
  // iOS 快捷指令走结构化 payload（原文 + 模式）；Android 未实现该方法时返回
  // null，继续走下面原有的图片/文本桥，不改变既有分享行为。
  final payload = await AppCaptureBridge.consumeCapturePayload();
  if (payload != null) {
    if (!context.mounted) {
      return;
    }
    final text = payload['text'] ?? '';
    if (text.trim().isEmpty) {
      return;
    }
    final mode = LocalCaptureMode.fromQuery(payload['mode']);
    if (mode == LocalCaptureMode.ai) {
      await startCapturedTextEntry(context, text);
    } else {
      await _startLocalCapturedEntry(context, text, mode);
    }
    return;
  }
  final imageBytes = await AppCaptureBridge.consumeCaptureImage();
  if (!context.mounted) {
    return;
  }
  if (imageBytes != null && imageBytes.isNotEmpty) {
    // 图片优先时把同一批分享残留的文本消费掉，避免下一次分享误读旧文本。
    await AppCaptureBridge.consumeCaptureText();
    if (!context.mounted) {
      return;
    }
    await startImageEntry(context, sharedImageBytes: imageBytes);
    return;
  }
  final text = await AppCaptureBridge.consumeCaptureText();
  if (!context.mounted || text == null || text.trim().isEmpty) {
    return;
  }
  await startCapturedTextEntry(context, text);
}

const AutoCaptureDedup _autoCaptureDedup = AutoCaptureDedup();

String _autoCaptureSignature(ParsedCaptureEntry parsed) {
  final identity =
      '${parsed.type.storageValue}|${parsed.amountMinor}|${parsed.currencyCode}|${parsed.sourceText}';
  return base64Url.encode(utf8.encode(identity));
}

/// 本地规则解析 + 自动入账 / 预填草稿。
///
/// `auto` 不调用 AI：解析成功且默认账户币种一致时直接写账本；遇到外币或默认
/// 账户币种不一致就退回预填草稿，避免擅自按 1:1 折算。识别不到明确收支时只提示、
/// 不落库。
Future<void> _startLocalCapturedEntry(
  BuildContext context,
  String text,
  LocalCaptureMode mode,
) async {
  final controller = VeriFinScope.of(context);
  final l10n = AppLocalizations.of(context);
  final parsed = parseLocalCapturedText(
    text,
    fallbackCurrencyCode: controller.activeBook.baseCurrencyCode,
  );
  if (parsed == null) {
    unawaited(
      VeriFeedbackHost.of(context).showMessage(
        message: l10n.localCaptureUnrecognized,
        tone: VeriFeedbackTone.warning,
      ),
    );
    return;
  }
  final prepared = _localCaptureDraft(parsed, controller);
  final draft = prepared.draft;
  if (mode == LocalCaptureMode.draft) {
    await _confirmDraft(context, controller, draft);
    return;
  }
  if (!_canAutoPostLocally(parsed, controller)) {
    unawaited(
      VeriFeedbackHost.of(context).showMessage(
        message: l10n.localCaptureNeedsReview,
        tone: VeriFeedbackTone.info,
      ),
    );
    if (context.mounted) {
      await _confirmDraft(context, controller, draft);
    }
    return;
  }

  final signature = _autoCaptureSignature(parsed);
  final fresh = await _autoCaptureDedup.rememberIfNew(
    signature,
    now: parsed.occurredAt,
  );
  if (!fresh) {
    if (context.mounted) {
      unawaited(
        VeriFeedbackHost.of(context).showMessage(
          message: l10n.localCaptureDuplicate,
          tone: VeriFeedbackTone.info,
        ),
      );
    }
    return;
  }

  final accountId = controller.defaultAccountId ?? '';
  final entry = LedgerEntry(
    id: newEntityId('entry'),
    bookId: controller.activeBook.id,
    type: parsed.type,
    amount: parsed.amountMinor,
    currencyCode: parsed.currencyCode,
    categoryId: draft.categoryId,
    accountId: accountId,
    note: parsed.note,
    occurredAt: parsed.occurredAt,
    tagIds: prepared.tagIds,
  );
  EntrySaveResult result;
  try {
    result = await controller.saveEntryAggregateDraftResult(
      entry: entry,
      isNew: true,
    );
  } catch (error, stackTrace) {
    await _autoCaptureDedup.forget(signature, now: parsed.occurredAt);
    controller.logger?.error(
      '本地自动记账保存异常',
      source: 'auto_capture',
      error: error,
      stackTrace: stackTrace,
    );
    if (context.mounted) {
      unawaited(
        VeriFeedbackHost.of(context).showMessage(
          message: l10n.localCaptureFailed,
          tone: VeriFeedbackTone.error,
        ),
      );
    }
    return;
  }
  if (result is! EntrySaveSuccess) {
    await _autoCaptureDedup.forget(signature, now: parsed.occurredAt);
    final code = result is EntrySaveValidationFailure
        ? result.code.name
        : 'persistence';
    controller.logger?.warning('本地自动记账未落库：$code', source: 'auto_capture');
    if (context.mounted) {
      unawaited(
        VeriFeedbackHost.of(context).showMessage(
          message: l10n.localCaptureFailed,
          tone: VeriFeedbackTone.error,
        ),
      );
    }
    return;
  }
  if (!context.mounted) {
    return;
  }
  final categoryLabel = controller.categoryPathLabel(entry.categoryId);
  final signedAmount = formatSignedUserMoney(
    entry.type == EntryType.income ? entry.amount : -entry.amount,
    entry.currencyCode,
  );
  unawaited(
    VeriFeedbackHost.of(context).showMessage(
      message: l10n.localCaptureSaved(categoryLabel, signedAmount),
      tone: VeriFeedbackTone.success,
      duration: VeriFeedbackDuration.long,
    ),
  );
}

/// 自动入账只在账本本位币、账户币种与账单币种一致时进行；无默认账户按账本
/// 支持的「无账户」收支记录。任何需要汇率换算的情况都退回草稿让用户确认。
bool _canAutoPostLocally(
  ParsedCaptureEntry parsed,
  VeriFinController controller,
) {
  if (parsed.currencyCode !=
      controller.activeBook.baseCurrencyCode.toUpperCase()) {
    return false;
  }
  final accountId = controller.defaultAccountId;
  if (accountId == null) {
    return true;
  }
  for (final account in controller.accounts) {
    if (account.id == accountId) {
      return account.currencyCode.toUpperCase() == parsed.currencyCode;
    }
  }
  return true;
}

({String categoryId, List<String> tagIds}) _localCaptureCategoryAndTags(
  ParsedCaptureEntry parsed,
  VeriFinController controller,
) {
  final bookId = controller.activeBook.id;
  final expenseIds = controller
      .categoriesForType(EntryType.expense)
      .map((category) => category.id)
      .toSet();
  final incomeIds = controller
      .categoriesForType(EntryType.income)
      .map((category) => category.id)
      .toSet();
  final history = controller.entries
      .where((entry) => entry.bookId == bookId)
      .toList(growable: false);
  final suggestion = suggestEntry(
    history: history,
    expenseCategoryIds: expenseIds,
    incomeCategoryIds: incomeIds,
    note: parsed.note,
    amount: parsed.amountMinor,
    currencyCode: parsed.currencyCode,
    hour: parsed.occurredAt.hour,
    forcedType: parsed.type,
  );
  final suggestedId = suggestion.categoryId;
  if (suggestedId != null && suggestedId.isNotEmpty) {
    final valid = (parsed.type == EntryType.income ? incomeIds : expenseIds)
        .contains(suggestedId);
    if (valid) {
      return (
        categoryId: suggestedId,
        tagIds: List<String>.of(suggestion.tagIds ?? const <String>[]),
      );
    }
  }
  final key = parsed.categoryKey;
  if (key != null) {
    final category = controller.categoryByKey(bookId, key);
    if (category != null && category.type == parsed.type) {
      return (categoryId: category.id, tagIds: const <String>[]);
    }
  }
  final fallback = controller.ensureUncategorizedCategoryForActiveBook(
    parsed.type,
  );
  return (categoryId: fallback.id, tagIds: const <String>[]);
}

({AiEntryDraft draft, List<String> tagIds}) _localCaptureDraft(
  ParsedCaptureEntry parsed,
  VeriFinController controller,
) {
  final resolved = _localCaptureCategoryAndTags(parsed, controller);
  return (
    draft: AiEntryDraft(
      type: parsed.type,
      amount: parsed.amountMinor,
      currencyCode: parsed.currencyCode,
      categoryId: resolved.categoryId,
      accountId: controller.defaultAccountId ?? '',
      toAccountId: null,
      note: parsed.note,
      occurredAt: parsed.occurredAt,
    ),
    tagIds: resolved.tagIds,
  );
}

/// 图片识账：分享进来的图片字节（[sharedImageBytes]）或 App 内相册选图。
/// 选图后直接发一次视觉请求；成功进记账页，失败走现有错误提示。
Future<void> startImageEntry(
  BuildContext context, {
  Uint8List? sharedImageBytes,
}) async {
  final l10n = AppLocalizations.of(context);
  if (!await ensureAiConfigured(context) || !context.mounted) {
    return;
  }
  final controller = VeriFinScope.of(context);
  final settings = controller.aiSettings;
  final profile = controller.aiCapabilityProfile;
  if (profile != null &&
      profile.matches(settings) &&
      profile.vision == AiVisionCapability.unsupported) {
    await _showVisionUnsupported(context);
    return;
  }

  Uint8List? imageBytes = sharedImageBytes;
  if (imageBytes == null || imageBytes.isEmpty) {
    imageBytes = await pickVisionImage();
    if (imageBytes == null || imageBytes.isEmpty || !context.mounted) {
      return;
    }
  }
  final bytes = imageBytes;

  final draft = await _runCaptureParse(
    context,
    noResultText: l10n.visionEntryNoResult,
    task: () async {
      try {
        return await requestVisionEntryDraft(
          settings: controller.aiSettings,
          imageBytes: bytes,
          context: buildAiEntryContext(controller),
        );
      } on AiException catch (error) {
        if (error.code == AiErrorCode.visionUnsupported) {
          _markVisionUnsupported(controller);
        }
        rethrow;
      }
    },
  );
  if (draft == null || !context.mounted) {
    return;
  }
  await _confirmDraft(context, controller, draft);
}

/// 外部采集文本记账：分享的账单文本或自动化意图送入的原文，AI 解析成草稿确认。
Future<void> startCapturedTextEntry(BuildContext context, String text) async {
  if (!await ensureAiConfigured(context) || !context.mounted) {
    return;
  }
  final controller = VeriFinScope.of(context);
  final draft = await _runCaptureParse(
    context,
    task: () {
      return requestCapturedEntryDraft(
        settings: controller.aiSettings,
        capturedText: text,
        context: buildAiEntryContext(controller),
      );
    },
  );
  if (draft == null || !context.mounted) {
    return;
  }
  await _confirmDraft(context, controller, draft);
}

Future<void> _showVisionUnsupported(BuildContext context) async {
  final l10n = AppLocalizations.of(context);
  final goToSettings = await showVeriConfirmDialog(
    context,
    title: l10n.captureEntryFailedTitle,
    message: l10n.visionEntryUnsupported,
    confirmLabel: l10n.aiEntryGoToSettings,
  );
  if (goToSettings && context.mounted) {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const AiSettingsPage()),
    );
  }
}

void _markVisionUnsupported(VeriFinController controller) {
  final settings = controller.aiSettings;
  final current = controller.aiCapabilityProfile;
  controller.setAiCapabilityProfile(
    AiCapabilityProfile.forSettings(
      settings: settings,
      nativeToolCalls: current?.matches(settings) == true
          ? current!.nativeToolCalls
          : AiNativeToolCapability.unknown,
      vision: AiVisionCapability.unsupported,
    ),
  );
}

Future<void> _confirmDraft(
  BuildContext context,
  VeriFinController controller,
  AiEntryDraft draft,
) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => EntryDetailPage.fromDefaultAccount(
        initialAmount: draft.amount,
        defaultAccountId: controller.defaultAccountId,
        initialDraft: draft,
      ),
    ),
  );
}

/// 带模态加载态执行「识别 + 解析」，失败弹本地化错误提示，成功返回草稿。
Future<AiEntryDraft?> _runCaptureParse(
  BuildContext context, {
  String? noResultText,
  required Future<AiEntryDraft> Function() task,
}) async {
  final l10n = AppLocalizations.of(context);
  final logger = VeriFinScope.of(context).logger;
  AiEntryDraft? draft;
  String? errorText;
  try {
    draft = await runWithVeriLoadingDialog<AiEntryDraft>(
      context: context,
      message: l10n.captureEntryRecognizing,
      task: task,
    );
  } on AiEntryException catch (error) {
    errorText = switch (error.error) {
      AiEntryError.emptyResult => noResultText ?? l10n.aiEntryNoResult,
      AiEntryError.noAmount => l10n.captureEntryNoTransaction,
    };
  } on VisionImageException catch (error) {
    errorText = switch (error.error) {
      VisionImageError.invalid => l10n.visionEntryImageInvalid,
      VisionImageError.tooLarge => l10n.visionEntryImageTooLarge,
    };
  } on AiException catch (error) {
    errorText = aiErrorMessage(l10n, error);
  } catch (error, stackTrace) {
    // 未知异常不能把原始英文/平台错误直接弹给用户；原文只进本地日志。
    logger?.error('分享识账失败', source: 'ai', error: error, stackTrace: stackTrace);
    errorText = l10n.captureEntryFailedMessage;
  }

  if (errorText != null && context.mounted) {
    await showVeriInfoDialog(
      context: context,
      title: l10n.captureEntryFailedTitle,
      message: errorText,
    );
  }
  return draft;
}
