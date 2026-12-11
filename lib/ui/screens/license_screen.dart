/// ライセンス（本部用）。ライセンスコードを入れる・期限と番号を見る（docs/15_license.md）。
///
/// 価格や購入の案内は出さない（ストアの規約、docs/15 §6）。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kairanban/app/app_controller.dart';
import 'package:kairanban/core/license.dart';
import 'package:kairanban/mesh/licenses.dart';

import '../../app/theme.dart';
import '../format.dart';
import '../widgets/big_button.dart';
import '../widgets/dialogs.dart';
import '../widgets/kairan_app_bar.dart';
import '../widgets/license_status.dart';
import '../widgets/section.dart';
import '../widgets/tags.dart';

class LicenseScreen extends StatefulWidget {
  const LicenseScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<LicenseScreen> createState() => _LicenseScreenState();
}

class _LicenseScreenState extends State<LicenseScreen> {
  final _codeCtl = TextEditingController();
  bool _busy = false;

  AppController get _c => widget.controller;

  @override
  void dispose() {
    _codeCtl.dispose();
    super.dispose();
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.trim().isEmpty) {
      if (mounted) {
        showSnack(context, '貼り付ける 文字が ありません。');
      }
      return;
    }
    setState(() => _codeCtl.text = text.trim());
  }

  Future<void> _install() async {
    final text = _codeCtl.text.trim();
    if (text.isEmpty || _busy) {
      return;
    }
    setState(() => _busy = true);
    try {
      final result = await _c.installLicense(text);
      if (!mounted) {
        return;
      }
      final cert = result.cert;
      final (title, message) = switch (result.outcome) {
        LicenseInstallOutcome.installed => (
            'ライセンスを 入れました',
            '「${cert.holder}」の ライセンスです。${licenseDate(cert.validUntil)}まで 有効です。'
                'グループを 作れる 番号: ${cert.groupCodes.map(formatGroupCode).join('、')}',
          ),
        LicenseInstallOutcome.renewed => (
            'ライセンスを 更新しました',
            '${licenseDate(cert.validUntil)}まで 有効です。'
                'グループの 情報に 載せて、スタッフの 端末にも すれ違いで 広げます。',
          ),
        LicenseInstallOutcome.unchanged => (
            'もう 入っています',
            '同じ ライセンスが この 端末に 入っています。',
          ),
        LicenseInstallOutcome.older => (
            '古い ライセンスです',
            'この 端末には もっと 新しい ライセンスが 入っています。そのまま 使えます。',
          ),
        LicenseInstallOutcome.untrusted => (
            'この ライセンスは 使えません',
            '確かめられませんでした。届いた 文字を そのまま 貼り付けたか 確かめてください。'
                '試験用の ライセンスは 配布している アプリでは 使えません。',
          ),
      };
      if (result.outcome == LicenseInstallOutcome.installed ||
          result.outcome == LicenseInstallOutcome.renewed) {
        _codeCtl.clear();
      }
      await showMessageDialog(context, title: title, message: message);
    } on FormatException catch (e) {
      if (mounted) {
        await showMessageDialog(
          context,
          title: 'ライセンスコードを 確かめてください',
          message: e.message,
        );
      }
    } catch (e) {
      if (mounted) {
        await showMessageDialog(
          context,
          title: '入れられませんでした',
          message: describeError(e),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _remove(OwnedLicense license) async {
    final ok = await showConfirmDialog(
      context,
      title: 'この ライセンスを 外しますか？',
      message: '「${license.cert.holder}」の ライセンスを この 端末から 外します。'
          '作った グループは 残りますが、もう一度 ライセンスコードを 入れるまで 本部としての 新しい お知らせは 出せません。',
      confirmLabel: '外す',
      danger: true,
    );
    if (!ok || !mounted) {
      return;
    }
    await _c.removeLicense(license.cert.licenseId);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: const KairanAppBar(title: 'ライセンス（本部用）', showBack: true),
      body: ListenableBuilder(
        listenable: _c,
        builder: (context, _) {
          final owned = _c.ownedLicenses;
          return PageBody(
            children: [
              const Text(
                'グループを 作る・本部や スタッフとして お知らせを 出すには、'
                '自治体などが 契約した ライセンスが 要ります。'
                '住民の 参加・受信・投稿・SOS には 要りません。',
                style: KairanTextStyles.body,
              ),
              if (owned.isEmpty) ...[
                const SizedBox(height: 12),
                const InfoBox('この 端末には まだ ライセンスが 入っていません。'),
              ],
              for (final license in owned) ...[
                const SizedBox(height: 12),
                _LicenseCard(
                  license: license,
                  controller: _c,
                  onRemove: _c.settings.developerMode ? () => _remove(license) : null,
                ),
              ],
              const SectionTitle('ライセンスコードを 入れる'),
              const Text(
                '契約の 担当から 届いた「MZ1」で 始まる 文字を 貼り付けて「入れる」を 押してください。'
                '更新の ときも 同じです。',
                style: KairanTextStyles.meta,
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _codeCtl,
                minLines: 3,
                maxLines: 6,
                style: KairanTextStyles.body,
                autocorrect: false,
                enableSuggestions: false,
                textCapitalization: TextCapitalization.characters,
                decoration: const InputDecoration(hintText: 'MZ1-…'),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 8),
              SecondaryButton(
                label: '貼り付ける',
                onPressed: _busy ? null : _paste,
              ),
              const SizedBox(height: 8),
              PrimaryButton(
                label: _busy ? '確かめています…' : '入れる',
                onPressed: _busy || _codeCtl.text.trim().isEmpty ? null : _install,
              ),
              const SizedBox(height: 16),
              const Text(
                'ライセンスコードは 本部の 端末だけに 入れてください。'
                'スタッフの 端末には 要りません（期限は グループの 情報と 一緒に 届きます）。',
                style: KairanTextStyles.metaSecondary,
              ),
            ],
          );
        },
      ),
    );
  }
}

class _LicenseCard extends StatelessWidget {
  const _LicenseCard({
    required this.license,
    required this.controller,
    this.onRemove,
  });

  final OwnedLicense license;
  final AppController controller;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final cert = license.cert;
    final now = controller.now;
    final warning = licenseWarningBox(cert, now);
    final codes = [
      for (final code in cert.groupCodes)
        '${formatGroupCode(code)}（${_codeState(code)}）',
    ];
    return CardBox(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(cert.holder, style: KairanTextStyles.noticeTitle),
              if (cert.stateAt(now) != LicenseState.expired)
                VerifiedTag(trial: cert.isTrial),
            ],
          ),
          const SizedBox(height: 8),
          LabelValueRow('状態', licenseStateLine(cert, now)),
          LabelValueRow('猶予の 終わり', licenseDate(cert.graceUntil)),
          LabelValueRow('グループ番号', codes.join('\n')),
          LabelValueRow('契約番号', '${cert.licenseId}'),
          LabelValueRow(
            'ライセンスキー',
            '****-****-****-${license.key.substring(license.key.length - 4)}',
          ),
          if (warning != null) ...[const SizedBox(height: 8), warning],
          if (onRemove != null) ...[
            const SizedBox(height: 8),
            SecondaryButton(label: '外す（開発者メニュー）', onPressed: onRemove),
          ],
        ],
      ),
    );
  }

  String _codeState(int code) {
    if (controller.groups.byCode(code) != null) {
      return 'この 端末で 使用中';
    }
    if (controller.store.latestGroupInfo(code) != null) {
      return 'ほかの 端末で 使用中';
    }
    return 'まだ 使っていない';
  }
}
