/// 長押しの SOS を送ったあとの画面（docs/04 §4.7a）。
///
/// 届いたかどうか、居場所を知らせる「音を 鳴らす」、あとから足せる「いまの ようす」、
/// 「まちがい（取り消す）」だけを大きく置く。文字の入力はさせない。
library;

import 'package:flutter/material.dart';
import 'package:kairanban/app/app_controller.dart';
import 'package:kairanban/core/epoch.dart';
import 'package:kairanban/core/report.dart';

import '../../app/theme.dart';
import '../format.dart';
import '../widgets/big_button.dart';
import '../widgets/dialogs.dart';
import '../widgets/kairan_app_bar.dart';
import '../widgets/section.dart';
import 'report_screen.dart' show kEmergencyCallCaution;

class SosScreen extends StatefulWidget {
  const SosScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<SosScreen> createState() => _SosScreenState();
}

class _SosScreenState extends State<SosScreen> {
  AppController get _c => widget.controller;

  bool _injured = false;
  Set<SosCondition> _conditions = <SosCondition>{};
  bool _dirty = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final latest = _c.activeSos();
    if (latest.isNotEmpty) {
      _injured = latest.first.info.injured;
      _conditions = SosCondition.parse(latest.first.body.text);
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) {
      return;
    }
    setState(() => _busy = true);
    try {
      await action();
    } on Object catch (e) {
      if (mounted) {
        await showMessageDialog(context, title: 'できませんでした', message: '$e');
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _sendDetails() => _run(() async {
    await _c.updateSos(injured: _injured, conditions: _conditions);
    if (mounted) {
      setState(() => _dirty = false);
    }
  });

  Future<void> _cancel() async {
    final ok = await showConfirmDialog(
      context,
      title: 'SOS を 取り消しますか？',
      message: 'まちがえて 送ったときや、もう 大丈夫な ときに 取り消します。'
          '本部の 一覧からも 消えます。',
      confirmLabel: '取り消す',
      danger: true,
    );
    if (!ok || !mounted) {
      return;
    }
    await _run(_c.cancelSos);
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    // 画面を離れても音は止めない（探しに来た人に届くまで鳴らし続ける）。
    return Scaffold(
      appBar: const KairanAppBar(title: '助けを 求めて います', showBack: true),
      body: ListenableBuilder(
        listenable: Listenable.merge([_c, _c.store]),
        builder: (context, _) => _buildBody(context),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final sos = _c.activeSos();
    final now = dateTimeFromEpoch(_c.now);
    if (sos.isEmpty) {
      return PageBody(
        children: [
          const InfoBox('出して いる SOS は ありません。'),
          const SizedBox(height: 16),
          if (_c.sosAlarmOn)
            SecondaryButton(
              label: '音を 止める',
              onPressed: () => _c.setSosAlarm(false),
            ),
        ],
      );
    }
    final sentAt = dateTimeFromEpoch(sos.first.message.envelope.createdAt);
    final acked = sos.where((e) => e.acked).toList();
    final alarm = _c.sosAlarmOn;
    return PageBody(
      children: [
        Text(
          '助けを 求める 知らせを 送りました（${formatTimeJa(sentAt)}）',
          style: KairanTextStyles.screenTitle.copyWith(color: KairanColors.dangerText),
        ),
        const SizedBox(height: 8),
        if (acked.isEmpty)
          const InfoBox(
            '近くの スマホを 通って 本部に 届きます。届くまで 時間が かかります。'
            'このまま 待って ください。',
          )
        else
          for (final e in acked)
            InfoBox(
              '${_c.ackSenderLabel(e.ack!)}が 受け取りました'
              '（${formatDayTimeJa(dateTimeFromEpoch(e.ack!.envelope.createdAt), now: now)}）。',
              kind: InfoKind.success,
            ),
        const SizedBox(height: 16),

        // ---- 音 ----
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 72),
          child: ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: alarm ? KairanColors.text : KairanColors.dangerText,
              foregroundColor: KairanColors.card,
            ),
            onPressed: () => _c.setSosAlarm(!alarm),
            child: Text(
              alarm ? '音を 止める' : '音を 鳴らす（居場所を 知らせる）',
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
            ),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          alarm
              ? '鳴らして います。音量ボタンで 大きく してください。画面は 消えません。'
              : '近くに 人の 気配が したら 鳴らして ください。ピピピ ピー ピー ピー ピピピ と 鳴ります。',
          style: KairanTextStyles.meta,
        ),

        // ---- いまの ようす ----
        const SectionTitle('いまの ようす（あれば 押す）'),
        ChoiceButton(
          label: 'けがを している',
          selected: _injured,
          onPressed: _busy
              ? null
              : () => setState(() {
                    _injured = !_injured;
                    _dirty = true;
                  }),
        ),
        const SizedBox(height: KairanSizes.gap),
        for (final c in SosCondition.values) ...[
          ChoiceButton(
            label: c.label,
            selected: _conditions.contains(c),
            onPressed: _busy
                ? null
                : () => setState(() {
                      _conditions = {..._conditions};
                      if (!_conditions.remove(c)) {
                        _conditions.add(c);
                      }
                      _dirty = true;
                    }),
          ),
          const SizedBox(height: KairanSizes.gap),
        ],
        if (_dirty)
          PrimaryButton(
            label: _busy ? '送って います…' : 'これも 知らせる',
            onPressed: _busy ? null : _sendDetails,
          ),
        const SizedBox(height: 16),
        const InfoBox(kEmergencyCallCaution, kind: InfoKind.danger),
        const SizedBox(height: 16),
        SecondaryButton(
          label: 'まちがい・もう 大丈夫（取り消す）',
          danger: true,
          onPressed: _busy ? null : _cancel,
        ),
      ],
    );
  }
}
