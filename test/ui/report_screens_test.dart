/// 「本部に 知らせる」（住民）と「住民からの 知らせ」（本部）の画面テスト。
library;

import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kairanban/app/app_controller.dart';
import 'package:kairanban/app/theme.dart';
import 'package:kairanban/core/categories.dart';
import 'package:kairanban/core/envelope.dart';
import 'package:kairanban/core/epoch.dart';
import 'package:kairanban/core/report.dart';
import 'package:kairanban/mesh/groups.dart';
import 'package:kairanban/mesh/store_file.dart';
import 'package:kairanban/transport/fake_transport.dart';
import 'package:kairanban/ui/routes.dart';
import 'package:kairanban/ui/screens/home_screen.dart';
import 'package:kairanban/ui/screens/notice_detail_screen.dart';

Future<void> _tap(WidgetTester tester, Finder finder) async {
  expect(finder, findsOneWidget);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

/// [open] を押すと画面を開くだけの土台。
Widget _host(void Function(BuildContext) open) => MaterialApp(
  key: UniqueKey(),
  theme: buildKairanTheme(),
  home: Builder(
    builder: (context) => Scaffold(
      body: Center(
        child: ElevatedButton(
          onPressed: () => open(context),
          child: const Text('開く'),
        ),
      ),
    ),
  ),
);

class _FailingStoreBackend extends MemoryStoreBackend {
  bool failAppend = false;

  @override
  Future<void> appendAll(List<Uint8List> records) {
    if (failAppend) {
      throw StateError('保存に失敗しました');
    }
    return super.appendAll(records);
  }
}

void main() {
  late FakeRadio radio;
  late AppController hq;
  late AppController resident;

  Future<AppController> make(String id, {MemoryStoreBackend? backend}) async {
    final c = AppController(
      transport: radio.createTransport(id),
      storeBackend: backend ?? MemoryStoreBackend(),
      kv: MemoryKeyValueStore(),
      now: radio.clock.now,
      createTimer: radio.clock.createTimer,
    );
    await c.init();
    return c;
  }

  /// すれ違いの代わりに、[from] の封筒を [to] の保存領域へ写す（hop + 1）。
  Future<void> transfer(AppController from, AppController to) async {
    for (final m in from.store.all) {
      if (to.store.contains(m.msgId) || m.isStub) {
        continue;
      }
      final env = Envelope.decode(
        m.envelope.encode(),
      ).copyWith(hop: m.envelope.hop + 1);
      await to.store.add(env, now: to.now);
    }
  }

  Future<void> meet(
    WidgetTester tester,
    AppController a,
    AppController b,
  ) async {
    await transfer(a, b);
    await transfer(b, a);
    await tester.pump();
  }

  setUp(() {
    radio = FakeRadio(
      clock: FakeClock(
        startEpochSeconds: epochSecondsFrom(DateTime(2026, 10, 23, 15, 0)),
      ),
    );
  });

  testWidgets('住民が「無事です」を送り、本部が一覧で見て「受け取りました」を返す', (tester) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    hq = await make('HQ');
    resident = await make('B');
    addTearDown(hq.dispose);
    addTearDown(resident.dispose);
    await hq.saveSettings(hq.settings.copy()..displayName = '〇〇市 防災課');
    final g = await hq.createGroup(
      name: '〇〇市 防災',
      membersCanPost: false,
      acceptsHelp: true,
    );
    await resident.joinGroup(g.code);
    await meet(tester, resident, hq);
    expect(resident.reportGroups, isNotEmpty);

    // ---- 住民のホーム: 「本部に 知らせる」ボタン ----
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        theme: buildKairanTheme(),
        home: HomeScreen(controller: resident),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('本部に 知らせる（SOS・安否）'), findsOneWidget);
    expect(find.textContaining('住民からの 知らせ'), findsNothing);

    // ---- 送る画面 ----
    await tester.pumpWidget(
      _host((context) => openReportScreen(context, resident)),
    );
    await _tap(tester, find.text('開く'));
    expect(find.text('どれを 知らせますか'), findsOneWidget);
    for (final t in ReportType.values) {
      expect(find.text(t.label), findsOneWidget);
    }
    expect(find.textContaining('119番・110番'), findsOneWidget);

    await _tap(tester, find.text('無事です'));
    expect(find.text('無事な 人数（自分を 入れて）'), findsOneWidget);
    await _tap(tester, find.text('3人'));
    await _tap(tester, find.text('けがを している 人が いる'));
    await tester.enterText(find.byType(TextField).at(0), '山田 花子');
    await tester.enterText(find.byType(TextField).at(1), '〇〇町2丁目');
    await tester.pumpAndSettle();
    expect(find.text('見出し: 【無事】山田 花子 さんは 無事です（3人） けが人 あり'), findsOneWidget);

    await _tap(tester, find.widgetWithText(ElevatedButton, '送る'));
    expect(find.textContaining('名前「山田 花子」も 送ります'), findsOneWidget);
    await _tap(tester, find.widgetWithText(TextButton, '送る'));
    expect(find.text('送りました'), findsOneWidget);
    await _tap(tester, find.text('とじる'));
    expect(find.text('開く'), findsOneWidget);

    final mine = resident.myReports().single;
    expect(mine.info.type, ReportType.safe);
    expect(mine.info.people, 3);
    expect(mine.info.injured, isTrue);
    expect(mine.body.senderName, '山田 花子');
    expect(mine.body.place, '〇〇町2丁目');

    // 30 分以内の送り直しは止める。
    await _tap(tester, find.text('開く'));
    expect(find.text('送った 知らせ'), findsOneWidget);
    expect(find.text('まだ 受け取りの 返事は ありません'), findsOneWidget);
    await _tap(tester, find.text('無事です'));
    await _tap(tester, find.widgetWithText(ElevatedButton, '送る'));
    await _tap(tester, find.widgetWithText(TextButton, '送る'));
    expect(find.text('さきほど 送りました'), findsOneWidget);
    await _tap(tester, find.text('とじる'));
    expect(resident.myReports().length, 1);

    // ---- 本部 ----
    await meet(tester, hq, resident);
    expect(hq.receivedReports().length, 1);
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        theme: buildKairanTheme(),
        home: HomeScreen(controller: hq),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('住民からの 知らせ: 無事 1件（3人）'), findsOneWidget);
    expect(find.text('本部に 知らせる（SOS・安否）'), findsNothing);

    await tester.pumpWidget(_host((context) => openReportsScreen(context, hq)));
    await _tap(tester, find.text('開く'));
    expect(find.text('届いた 知らせ 1件'), findsOneWidget);
    expect(find.textContaining('無事 1件（3人）'), findsOneWidget);
    await _tap(tester, find.text('【無事】山田 花子 さんは 無事です（3人） けが人 あり'));
    expect(find.text('山田 花子'), findsOneWidget);
    expect(find.text('〇〇町2丁目'), findsOneWidget);
    await _tap(tester, find.widgetWithText(ElevatedButton, '受け取りました と 返す'));
    expect(find.text('返信は 自動送信待ちです'), findsOneWidget);
    expect(find.widgetWithText(ElevatedButton, '受け取りました と 返す'), findsNothing);
    expect(hq.receivedReports().single.acked, isTrue);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('SOS では 設定の 名前が 入って いて、本部に 名前が 届く', (tester) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    hq = await make('HQ');
    resident = await make('B');
    addTearDown(hq.dispose);
    addTearDown(resident.dispose);
    await resident.saveSettings(
      resident.settings.copy()..displayName = '佐藤 一郎',
    );
    final g = await hq.createGroup(
      name: '〇〇市 防災',
      membersCanPost: false,
      acceptsHelp: true,
    );
    await resident.joinGroup(g.code);
    await meet(tester, resident, hq);

    await tester.pumpWidget(
      _host((context) => openReportScreen(context, resident)),
    );
    await _tap(tester, find.text('開く'));

    // 無事です では 名前を 自動では 入れない。
    await _tap(tester, find.text('無事です'));
    expect(find.widgetWithText(TextField, '佐藤 一郎'), findsNothing);
    await _tap(tester, find.text('選びなおす'));

    await _tap(tester, find.text(ReportType.sos.label));
    expect(find.widgetWithText(TextField, '佐藤 一郎'), findsOneWidget);
    expect(find.textContaining('誰が 助けを 求めて いるか'), findsOneWidget);
    expect(find.text('見出し: 【SOS】佐藤 一郎 さんが 助けを 求めて います（1人）'), findsOneWidget);

    await _tap(
      tester,
      find.widgetWithText(ElevatedButton, '助けを 求める 知らせを 送る'),
    );
    expect(find.textContaining('名前「佐藤 一郎」も 送ります'), findsOneWidget);
    await _tap(tester, find.widgetWithText(TextButton, '送る'));
    expect(find.text('送りました'), findsOneWidget);

    final mine = resident.myReports().single;
    expect(mine.info.type, ReportType.sos);
    expect(mine.body.senderName, '佐藤 一郎');
    await meet(tester, resident, hq);
    expect(hq.receivedReports().single.body.senderName, '佐藤 一郎');
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('公式の取り消しに失敗したら、取り消したという新規投稿を開かない', (tester) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final backend = _FailingStoreBackend();
    hq = await make('HQ', backend: backend);
    resident = await make('B');
    addTearDown(hq.dispose);
    addTearDown(resident.dispose);
    final group = await hq.createGroup(name: '給水所', membersCanPost: true);
    await resident.joinGroup(group.code);
    final original = await resident.postNotice(
      groupCode: group.code,
      category: NoticeCategory.water,
      title: '給水を 始めました',
    );
    await transfer(resident, hq);
    await tester.pumpWidget(_host((context) {
      openNoticeDetail(context, hq, original.msgId);
    }));
    await _tap(tester, find.text('開く'));

    backend.failAppend = true;
    await _tap(tester, find.text('取り消して 新しく 書く'));
    await _tap(tester, find.text('取り消して 書く'));
    expect(find.text('できませんでした'), findsOneWidget);
    await _tap(tester, find.widgetWithText(TextButton, 'とじる'));

    expect(hq.store.get(original.msgId)!.retracted, isFalse);
    expect(find.byType(NoticeDetailScreen).hitTestable(), findsOneWidget);
    expect(find.textContaining('元の 投稿:'), findsNothing);

    backend.failAppend = false;
    await _tap(tester, find.text('取り消して 新しく 書く'));
    await _tap(tester, find.text('取り消して 書く'));
    expect(hq.store.get(original.msgId)!.retracted, isTrue);
    expect(find.textContaining('元の 投稿:'), findsOneWidget);
  });

  testWidgets('ホームの「助けて（SOS）」は 3秒 押し続けたときだけ 送り、送った あとの 画面が 開く', (tester) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    hq = await make('HQ');
    resident = await make('B');
    addTearDown(hq.dispose);
    addTearDown(resident.dispose);
    await resident.saveSettings(
      resident.settings.copy()
        ..sosName = '佐藤 一郎'
        ..sosPlace = '〇〇町2丁目',
    );
    final g = await hq.createGroup(
      name: '〇〇市 防災',
      membersCanPost: false,
      acceptsHelp: true,
    );
    await resident.joinGroup(g.code);
    await meet(tester, resident, hq);

    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        theme: buildKairanTheme(),
        home: HomeScreen(controller: resident),
      ),
    );
    await tester.pumpAndSettle();
    final button = find.text('助けて（SOS）');
    expect(button, findsOneWidget);
    expect(find.textContaining('3秒 押し続けると'), findsOneWidget);

    // 1 秒で離すと送らない。
    var gesture = await tester.startGesture(tester.getCenter(button));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('そのまま 押し続けて ください'), findsOneWidget);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(resident.myReports(), isEmpty);
    expect(find.text('助けて（SOS）'), findsOneWidget);

    // 押し始めたあとで指をスクロール方向へ動かすと送らない。
    gesture = await tester.startGesture(tester.getCenter(button));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('そのまま 押し続けて ください'), findsOneWidget);
    await gesture.moveBy(const Offset(0, -100));
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(resident.myReports(), isEmpty);
    expect(button, findsOneWidget);

    // 3 秒 押し続けると、確認なしに 送る。
    gesture = await tester.startGesture(tester.getCenter(button));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1500));
    await tester.pump(const Duration(milliseconds: 1600));
    await gesture.up();
    await tester.pumpAndSettle();
    final mine = resident.myReports().single;
    expect(mine.info.type, ReportType.sos);
    expect(mine.body.senderName, '佐藤 一郎');
    expect(mine.body.place, '〇〇町2丁目');

    // 送ったあとの画面。
    expect(find.text('助けを 求めて います'), findsOneWidget);
    expect(find.textContaining('助けを 求める 知らせを 送りました'), findsOneWidget);
    await _tap(tester, find.text('音を 鳴らす（居場所を 知らせる）'));
    expect(resident.sosAlarmOn, isTrue);
    await _tap(tester, find.text('閉じこめられて いる'));
    await _tap(tester, find.widgetWithText(ElevatedButton, 'これも 知らせる'));
    expect(resident.activeSos().single.body.text, '閉じこめられて いる');

    // ホームに戻ると、赤帯で 出して いる ことが 分かる。
    await _tap(tester, find.text('＜ もどる'));
    expect(find.textContaining('SOS を 送って います'), findsOneWidget);
    expect(find.textContaining('音を 鳴らして います'), findsOneWidget);
    expect(find.text('助けて（SOS）'), findsNothing);

    // 取り消すと 音も 止まり、ボタンに 戻る。
    await _tap(tester, find.textContaining('SOS を 送って います'));
    await _tap(tester, find.text('まちがい・もう 大丈夫（取り消す）'));
    await _tap(tester, find.widgetWithText(TextButton, '取り消す'));
    expect(resident.activeSos(), isEmpty);
    expect(resident.sosAlarmOn, isFalse);
    expect(find.text('助けて（SOS）'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('安否確認の お知らせに 返事の ボタンが 出て、押すと 種類が 決まった 画面が 開く', (tester) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    hq = await make('HQ');
    resident = await make('B');
    addTearDown(hq.dispose);
    addTearDown(resident.dispose);
    final g = await hq.createGroup(name: '〇〇市 防災', membersCanPost: false);
    await resident.joinGroup(g.code);
    final request = await hq.postNotice(
      groupCode: g.code,
      category: NoticeCategory.safety,
      title: '安否確認です。下の ボタンで 返事を してください',
      asksReply: true,
    );
    await meet(tester, resident, hq);
    expect(resident.reportGroups, isEmpty);

    await tester.pumpWidget(
      _host(
        (context) => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) =>
                NoticeDetailScreen(controller: resident, msgId: request.msgId),
          ),
        ),
      ),
    );
    await _tap(tester, find.text('開く'));
    expect(find.text('返事を ください'), findsOneWidget);
    expect(find.text('返事を してください'), findsOneWidget);
    await _tap(tester, find.widgetWithText(OutlinedButton, '家に います（在宅避難）'));
    expect(find.text('安否確認に 返事を する'), findsOneWidget);
    expect(find.textContaining('への 返事です。'), findsOneWidget);
    expect(find.text('家に いる 人数（自分を 入れて）'), findsOneWidget);
    await _tap(tester, find.text('2人'));
    await _tap(tester, find.text('水・食べ物が ない'));
    await _tap(tester, find.widgetWithText(ElevatedButton, '送る'));
    await _tap(tester, find.widgetWithText(TextButton, '送る'));
    await _tap(tester, find.text('とじる'));

    final mine = resident.myReports(inReplyTo: request.msgId).single;
    expect(mine.info.type, ReportType.home);
    expect(mine.info.needs, [ReportNeed.water]);
    // 詳細に戻ると送った返事の状態が出る。
    expect(find.textContaining('「家に います（在宅避難）」を 送りました'), findsOneWidget);

    // 本部側の詳細には集計が出る。
    await meet(tester, hq, resident);
    await tester.pumpWidget(
      _host(
        (context) => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) =>
                NoticeDetailScreen(controller: hq, msgId: request.msgId),
          ),
        ),
      ),
    );
    await _tap(tester, find.text('開く'));
    expect(find.text('返事 1件'), findsOneWidget);
    expect(find.textContaining('在宅避難 1件（2人）'), findsOneWidget);
    expect(find.widgetWithText(OutlinedButton, '無事です'), findsNothing);
    await _tap(tester, find.widgetWithText(OutlinedButton, '返事を 見る'));
    // 画面の題名と、カードの「安否確認への 返事」の印。
    expect(find.text('安否確認への 返事'), findsNWidgets(2));
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });
}
