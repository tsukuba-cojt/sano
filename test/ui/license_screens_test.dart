/// ライセンス（docs/15）の画面テスト: グループ作成の前にライセンスを入れ、
/// 割り当ての番号で作り、グループの詳細に「確認済み」と期限が出る。
library;

import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kairanban/app/app_controller.dart';
import 'package:kairanban/app/theme.dart';
import 'package:kairanban/core/epoch.dart';
import 'package:kairanban/core/license.dart';
import 'package:kairanban/core/license_keys.dart';
import 'package:kairanban/mesh/groups.dart';
import 'package:kairanban/mesh/store_file.dart';
import 'package:kairanban/transport/fake_transport.dart';
import 'package:kairanban/ui/screens/create_group_screen.dart';
import 'package:kairanban/ui/screens/group_created_screen.dart';
import 'package:kairanban/ui/screens/group_detail_screen.dart';

Future<void> _tap(WidgetTester tester, Finder finder) async {
  expect(finder, findsOneWidget);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

String _license(int now, {required int until, List<int> codes = const [314159]}) {
  final key = generateLicenseKey(Random(1));
  final cert = LicenseCert.issue(
    privateKey: developmentLicensePrivateKey(),
    keyId: kDevelopmentLicenseKeyId,
    licenseId: 77,
    holder: 'つくば市',
    groupCodes: codes,
    issuedAt: now,
    validUntil: until,
    graceUntil: until + 61 * 86400,
    key: key,
  );
  return LicenseCode(key, cert).grouped;
}

void main() {
  testWidgets('ライセンスがないと案内が出て、貼り付けて入れると その番号で グループを 作れる',
      (tester) async {
    final radio = FakeRadio(
      clock: FakeClock(
        startEpochSeconds: epochSecondsFrom(DateTime(2027, 2, 10, 10, 0)),
      ),
    );
    final c = AppController(
      transport: radio.createTransport('A'),
      storeBackend: MemoryStoreBackend(),
      kv: MemoryKeyValueStore(),
      now: radio.clock.now,
      createTimer: radio.clock.createTimer,
      requireLicense: true,
    );
    await c.init();

    await tester.pumpWidget(MaterialApp(
      theme: buildKairanTheme(),
      home: CreateGroupScreen(controller: c),
    ));
    await tester.pumpAndSettle();
    expect(find.text('ライセンスが 要ります'), findsOneWidget);

    // ライセンスの画面へ。クリップボードから貼り付けて入れる。
    final code = _license(c.now, until: epochSecondsFrom(DateTime(2027, 3, 31, 23, 59, 59)));
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => call.method == 'Clipboard.getData' ? {'text': code} : null,
    );
    await _tap(tester, find.text('ライセンスを 見る・入れる'));
    expect(find.text('ライセンス（本部用）'), findsOneWidget);
    await _tap(tester, find.text('貼り付ける'));
    await _tap(tester, find.text('入れる'));
    expect(find.text('ライセンスを 入れました'), findsOneWidget);
    expect(find.textContaining('314 159'), findsWidgets);
    await _tap(tester, find.text('とじる'));
    // 3/31 まで 49 日（60 日を切った）: 更新の時期の注意が出る。
    expect(find.text('ライセンスの 更新の 時期です'), findsOneWidget);
    expect(find.textContaining('2027年3月31日まで 有効'), findsOneWidget);

    await _tap(tester, find.text('＜ もどる'));
    expect(find.textContaining('番号 314 159 で 作ります'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'つくば市 防災課');
    await tester.pumpAndSettle();
    await _tap(tester, find.text('作る'));
    expect(find.byType(GroupCreatedScreen), findsOneWidget);
    expect(c.groups.byCode(314159), isNotNull);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(MaterialApp(
      theme: buildKairanTheme(),
      home: GroupDetailScreen(controller: c, code: 314159),
    ));
    await tester.pumpAndSettle();
    expect(find.text('✓ 確認済み'), findsOneWidget);
    expect(find.text('つくば市 の グループです'), findsOneWidget);
    expect(find.textContaining('2027年3月31日まで 有効'), findsOneWidget);

    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });

  testWidgets('壊れた ライセンスコードは 理由を 出して 入れない', (tester) async {
    final radio = FakeRadio(clock: FakeClock(startEpochSeconds: 30000000));
    final c = AppController(
      transport: radio.createTransport('A'),
      storeBackend: MemoryStoreBackend(),
      kv: MemoryKeyValueStore(),
      now: radio.clock.now,
      createTimer: radio.clock.createTimer,
      requireLicense: true,
    );
    await c.init();
    await tester.pumpWidget(MaterialApp(
      theme: buildKairanTheme(),
      home: CreateGroupScreen(controller: c),
    ));
    await tester.pumpAndSettle();
    await _tap(tester, find.text('ライセンスを 見る・入れる'));
    await tester.enterText(find.byType(TextField), 'ABC-123');
    await tester.pumpAndSettle();
    await _tap(tester, find.text('入れる'));
    expect(find.text('ライセンスコードを 確かめてください'), findsOneWidget);
    expect(find.textContaining('MZ1'), findsWidgets);
    expect(c.ownedLicenses, isEmpty);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });
}
