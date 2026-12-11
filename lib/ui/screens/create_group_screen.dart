/// グループを作る画面。ライセンスを求める版では、入れたライセンスの番号で作る（docs/15）。
library;

import 'package:flutter/material.dart';
import 'package:kairanban/app/app_controller.dart';

import '../../app/theme.dart';
import '../format.dart';
import '../routes.dart';
import '../widgets/big_button.dart';
import '../widgets/dialogs.dart';
import '../widgets/kairan_app_bar.dart';
import '../widgets/section.dart';
import 'group_created_screen.dart';

class CreateGroupScreen extends StatefulWidget {
  const CreateGroupScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<CreateGroupScreen> createState() => _CreateGroupScreenState();
}

class _CreateGroupScreenState extends State<CreateGroupScreen> {
  final _nameCtl = TextEditingController();
  final _descriptionCtl = TextEditingController();
  bool _membersCanPost = true;
  bool _acceptsHelp = false;
  bool _creating = false;

  @override
  void dispose() {
    _nameCtl.dispose();
    _descriptionCtl.dispose();
    super.dispose();
  }

  Future<void> _create(int? code) async {
    final name = _nameCtl.text.trim();
    if (name.isEmpty || _creating) {
      return;
    }
    setState(() => _creating = true);
    try {
      final group = await widget.controller.createGroup(
        name: name,
        membersCanPost: _membersCanPost,
        description: _descriptionCtl.text.trim(),
        acceptsHelp: _acceptsHelp,
        code: code,
      );
      if (!mounted) {
        return;
      }
      await Navigator.of(context).pushReplacement(
        MaterialPageRoute<void>(
          builder: (_) => GroupCreatedScreen(
            name: group.name,
            code: group.code,
            hqCode: group.hqCode,
            staffCode: group.staffCode,
            membersCanPost: group.membersCanPost,
          ),
        ),
      );
    } catch (e) {
      if (!mounted) {
        return;
      }
      setState(() => _creating = false);
      await showMessageDialog(
        context,
        title: '作れませんでした',
        message: describeError(e),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) => _build(context),
    );
  }

  Widget _build(BuildContext context) {
    final c = widget.controller;
    final available = c.requiresLicense ? c.availableLicensedCodes() : null;
    if (available != null && available.isEmpty) {
      return Scaffold(
        appBar: const KairanAppBar(title: 'グループを 作る', showBack: true),
        body: PageBody(
          children: [
            InfoBox(
              c.ownedLicenses.isEmpty
                  ? 'グループを 作るには、自治体などが 契約した ライセンスが 要ります。'
                      '契約の 担当から 届いた ライセンスコードを 入れてください。'
                  : 'ライセンスの 番号を すべて 使っているか、期限が 切れています。'
                      '契約の 担当に 問い合わせてください。',
              title: 'ライセンスが 要ります',
              kind: InfoKind.caution,
            ),
            const SizedBox(height: 12),
            const Text(
              '住民の 方は グループを 作らなくて よいです。'
              '広報紙などの 6桁の 参加コードで「グループに 参加する」と、お知らせが 届きます。',
              style: KairanTextStyles.body,
            ),
            const SizedBox(height: 16),
            SecondaryButton(
              label: 'ライセンスを 見る・入れる',
              onPressed: () => openLicenseScreen(context, c),
            ),
          ],
        ),
      );
    }
    final licensed = available?.first;
    final canCreate = !_creating && _nameCtl.text.trim().isNotEmpty;
    return Scaffold(
      appBar: const KairanAppBar(title: 'グループを 作る', showBack: true),
      body: PageBody(
        bottom: PrimaryButton(
          label: _creating ? '作っています…' : '作る',
          onPressed: canCreate ? () => _create(licensed?.code) : null,
        ),
        children: [
          const Text(
            'グループを 作ると、6桁の 参加コードが できます。参加コードを 伝えた人に お知らせが 届きます。',
            style: KairanTextStyles.body,
          ),
          if (licensed != null) ...[
            const SizedBox(height: 12),
            InfoBox(
              '「${licensed.cert.holder}」の ライセンスの 番号 ${formatGroupCode(licensed.code)} で 作ります'
              '（残りの 番号: ${available!.length - 1}）。',
              title: '参加コード',
            ),
          ],
          const SectionTitle('グループの 名前'),
          TextField(
            controller: _nameCtl,
            maxLength: 20,
            textInputAction: TextInputAction.next,
            style: KairanTextStyles.body,
            decoration: const InputDecoration(hintText: '例: 〇〇市 防災課'),
            onChanged: (_) => setState(() {}),
          ),
          const SectionTitle('問い合わせ先・ひとこと（なくても よい）'),
          TextField(
            controller: _descriptionCtl,
            maxLength: 100,
            maxLines: 2,
            minLines: 1,
            textInputAction: TextInputAction.done,
            style: KairanTextStyles.body,
            decoration: const InputDecoration(hintText: '例: 〇〇市役所 防災課 窓口'),
          ),
          const SectionTitle('投稿の 決まり'),
          // ListTile は最寄りの Material に描くので、装飾した Container ではなく
          // Material で枠を付ける。
          Material(
            color: KairanColors.card,
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.all(
                Radius.circular(KairanSizes.radius),
              ),
              side: BorderSide(color: KairanColors.borderDecorative),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                SwitchListTile(
                  value: _membersCanPost,
                  onChanged: _creating
                      ? null
                      : (v) => setState(() => _membersCanPost = v),
                  title: const Text('参加者も 投稿できる'),
                  subtitle: Text(
                    _membersCanPost
                        ? 'オン: 参加した人は だれでも お知らせを 出せます。'
                        : 'オフ: 本部コード・スタッフコードを 持つ人だけが お知らせを 出せます。',
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 4,
                  ),
                ),
                const Divider(),
                SwitchListTile(
                  value: _acceptsHelp,
                  onChanged: _creating
                      ? null
                      : (v) => setState(() => _acceptsHelp = v),
                  title: const Text('住民からの 知らせを 受け付ける'),
                  subtitle: const Text(
                    'オンにすると、参加した 人が「本部に 知らせる」から SOS・無事です・在宅避難・困っています を 送れます。'
                    '見る 係の 人を 置いてから オンにしてください（あとで 変えられます）。',
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 4,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          const InfoBox('作ると、あなたが 公式（本部）に なります。本部用と スタッフ用の 8桁の 番号も できます。'),
        ],
      ),
    );
  }
}
