/// 文字を大きくしても、ホームで お知らせが 読めることを確かめる。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kairanban/app/app_controller.dart';
import 'package:kairanban/app/theme.dart';
import 'package:kairanban/core/envelope.dart';
import 'package:kairanban/mesh/groups.dart';
import 'package:kairanban/mesh/store_file.dart';
import 'package:kairanban/transport/fake_transport.dart';
import 'package:kairanban/ui/screens/home_screen.dart';
import 'package:kairanban/ui/widgets/hold_to_send_button.dart';
import 'package:kairanban/ui/widgets/notice_card.dart';

import '../mesh/helpers.dart';

void main() {
  late FakeRadio radio;

  Future<AppController> make(String id) async {
    final c = AppController(
      transport: radio.createTransport(id),
      storeBackend: MemoryStoreBackend(),
      kv: MemoryKeyValueStore(),
      now: radio.clock.now,
      createTimer: radio.clock.createTimer,
    );
    await c.init();
    addTearDown(c.dispose);
    return c;
  }

  /// SOS ボタン・グループの切り替え・下の 2 つのボタンが すべて 出る住民の端末。
  Future<AppController> makeResident() async {
    final hq = await make('HQ');
    final g = await hq.createGroup(
      name: '〇〇市 防災',
      membersCanPost: true,
      acceptsHelp: true,
    );
    final resident = await make('B');
    await resident.joinGroup(g.code);
    for (final m in hq.store.all) {
      await resident.store.add(
        Envelope.decode(m.envelope.encode()).copyWith(hop: 1),
        now: resident.now,
      );
    }
    await resident.createGroup(name: '3班', membersCanPost: true);
    await resident.store.addAll([
      for (var i = 0; i < 5; i++)
        makeNotice(
          origin: nodeIdOf(i + 1),
          createdAt: kT0 + i,
          groupId: g.code,
          title: '給水の お知らせ $i',
        ),
    ], now: resident.now);
    expect(resident.canSendQuickSos, isTrue);
    return resident;
  }

  Future<void> pumpHome(
    WidgetTester tester,
    AppController c, {
    required Size size,
    required double scale,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildKairanTheme(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Scaffold(
          body: HomeScreen(controller: c),
          // 実機の下部タブと同じ高さ。
          bottomNavigationBar: const SizedBox(height: 84),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  setUp(() {
    radio = FakeRadio(clock: FakeClock(startEpochSeconds: kT0 + 1000));
  });

  for (final size in const [Size(360, 640), Size(390, 844)]) {
    for (final scale in [1.0, 1.25, 1.5, KairanTextScale.maxFactor]) {
      testWidgets('文字 $scale 倍・${size.width}x${size.height} で お知らせを 読める', (
        tester,
      ) async {
        final c = await makeResident();
        await pumpHome(tester, c, size: size, scale: scale);
        expect(tester.takeException(), isNull);

        final list = tester.getSize(find.byType(RefreshIndicator));
        expect(list.height, greaterThan(size.height * 0.4));

        // 画面の真ん中を なぞると お知らせが 出てくる。
        final card = find.widgetWithText(NoticeCard, '給水の お知らせ 4');
        final area = tester.getRect(find.byType(RefreshIndicator));
        for (var i = 0; i < 20 && card.hitTestable().evaluate().isEmpty; i++) {
          await tester.dragFrom(area.center, const Offset(0, -100));
          await tester.pumpAndSettle();
        }
        expect(card.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('お知らせが まだ ないときも、大きい文字で はみ出さない', (tester) async {
    final c = await make('A');
    await pumpHome(
      tester,
      c,
      size: const Size(360, 640),
      scale: KairanTextScale.maxFactor,
    );
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('グループに 参加する'));

    await c.createGroup(name: '3班', membersCanPost: true);
    await tester.pumpAndSettle();
    await tester.drag(find.byType(RefreshIndicator), const Offset(0, -600));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.textContaining('まだ お知らせは ありません').hitTestable(),
      findsOneWidget,
    );
  });

  testWidgets('SOS ボタンの 上を なぞると スクロールし、SOS は 送らない', (tester) async {
    final c = await makeResident();
    await pumpHome(tester, c, size: const Size(360, 640), scale: 1.5);
    final button = find.text('助けて（SOS）');
    final before = tester.getTopLeft(find.byType(HoldToSendButton)).dy;
    final gesture = await tester.startGesture(tester.getCenter(button));
    await tester.pump(const Duration(milliseconds: 100));
    for (var i = 0; i < 4; i++) {
      await gesture.moveBy(const Offset(0, -15));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(
      tester.getTopLeft(find.byType(HoldToSendButton)).dy,
      lessThan(before),
    );
    await tester.pump(const Duration(seconds: 4));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(c.myReports(), isEmpty);
  });

  testWidgets('SOS を 押し続けている 間は、指が ずれても 送れる', (tester) async {
    final c = await makeResident();
    await pumpHome(tester, c, size: const Size(360, 640), scale: 1.5);
    final top = tester.getTopLeft(find.byType(HoldToSendButton));
    final gesture = await tester.startGesture(
      tester.getCenter(find.text('助けて（SOS）')),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await gesture.moveBy(const Offset(0, -40));
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.getTopLeft(find.byType(HoldToSendButton)), top);
    await tester.pump(const Duration(milliseconds: 2100));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(c.myReports(), hasLength(1));
  });
}
