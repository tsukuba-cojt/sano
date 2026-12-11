import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:kairanban/app/app_controller.dart';
import 'package:kairanban/core/categories.dart';
import 'package:kairanban/core/envelope.dart';
import 'package:kairanban/core/license.dart';
import 'package:kairanban/core/license_keys.dart';
import 'package:kairanban/mesh/groups.dart';
import 'package:kairanban/mesh/licenses.dart';
import 'package:kairanban/mesh/store_file.dart';
import 'package:kairanban/transport/fake_transport.dart';

import 'helpers.dart';

const int _day = 86400;

/// 開発用の鍵で署名したライセンスコード。
String devLicense({
  required List<int> codes,
  required int until,
  int graceDays = 61,
  int licenseId = 7,
  String holder = 'つくば市',
  String? key,
  int issuedAt = kT0,
  bool trial = false,
}) {
  final k = key ?? generateLicenseKey(Random(licenseId));
  final cert = LicenseCert.issue(
    privateKey: developmentLicensePrivateKey(),
    keyId: kDevelopmentLicenseKeyId,
    licenseId: licenseId,
    holder: holder,
    groupCodes: codes,
    issuedAt: issuedAt,
    validUntil: until,
    graceUntil: until + graceDays * _day,
    key: k,
    trial: trial,
  );
  return LicenseCode(k, cert).grouped;
}

void main() {
  late FakeRadio radio;
  final controllers = <AppController>[];

  setUp(() {
    radio = FakeRadio(clock: FakeClock(startEpochSeconds: kT0));
    controllers.clear();
  });

  tearDown(() {
    for (final c in controllers) {
      c.dispose();
    }
  });

  Future<AppController> make(
    String id,
    int index, {
    bool requireLicense = true,
    LicenseVerifier? verifier,
    MemoryKeyValueStore? kv,
    int Function()? now,
    bool start = true,
  }) async {
    final c = AppController(
      transport: radio.createTransport(id),
      storeBackend: MemoryStoreBackend(),
      kv: kv ?? MemoryKeyValueStore(),
      now: now ?? radio.clock.now,
      createTimer: radio.clock.createTimer,
      nodeId: nodeIdOf(index),
      licenseVerifier: verifier,
      requireLicense: requireLicense,
    );
    controllers.add(c);
    await c.init();
    if (start) {
      await c.startMesh();
    }
    return c;
  }

  Future<void> meet(String a, String b) async {
    radio.discover(a, b);
    await radio.settle();
    await radio.elapse(const Duration(seconds: 5));
  }

  test('ライセンスがなければ作れず、入れると割り当ての番号で順に作る', () async {
    final a = await make('A', 1);
    expect(a.requiresLicense, isTrue);
    await expectLater(
      a.createGroup(name: 'つくば市 防災課', membersCanPost: false),
      throwsA(isA<LicenseException>()),
    );

    final r = await a.installLicense(
      devLicense(codes: [111111, 222222], until: kT0 + 30 * _day),
    );
    expect(r.outcome, LicenseInstallOutcome.installed);
    expect(a.ownedLicenses, hasLength(1));
    expect(a.availableLicensedCodes().map((c) => c.code), [111111, 222222]);

    final g1 = await a.createGroup(name: 'つくば市 防災課', membersCanPost: false);
    expect(g1.code, 111111);
    final g2 = await a.createGroup(name: 'つくば市 北部', membersCanPost: true);
    expect(g2.code, 222222);
    expect(a.availableLicensedCodes(), isEmpty);
    await expectLater(
      a.createGroup(name: '3 つめ', membersCanPost: true),
      throwsA(isA<LicenseException>()),
    );
    // 入っていない番号は選べない。
    await expectLater(
      a.createGroup(name: 'x', membersCanPost: true, code: 333333),
      throwsA(isA<LicenseException>()),
    );

    // 作ったグループの group_info に証明が載る。
    final info = a.store.latestGroupInfo(111111)!.envelope.groupInfo!;
    expect(info.license, isNotNull);
    final lic = a.licenseOf(111111)!;
    expect(lic.owned, isTrue);
    expect(lic.verified, isTrue);
    expect(lic.holder, 'つくば市');
  });

  test('ライセンスを求めない版は従来どおり でたらめな番号で作れる', () async {
    final a = await make('A', 1, requireLicense: false);
    final g = await a.createGroup(name: '町内会', membersCanPost: true);
    expect(g.code, inInclusiveRange(100000, 999999));
    expect(a.licenseOf(g.code), isNull);
    expect(a.hqFeaturesAllowed(g.code), isTrue);
    await a.postNotice(
      groupCode: g.code,
      category: NoticeCategory.general,
      title: '回覧です',
    );
  });

  test('証明が group_info で住民とスタッフに届き、確認済みになる', () async {
    final a = await make('A', 1);
    final b = await make('B', 2);
    final c = await make('C', 3);
    await a.installLicense(devLicense(codes: [111111], until: kT0 + 30 * _day));
    final g = await a.createGroup(name: 'つくば市 防災課', membersCanPost: false);
    await b.joinGroup(g.code);
    await c.joinGroup(g.code);
    expect(b.licenseOf(g.code), isNull);

    await meet('B', 'A');
    final seen = b.licenseOf(g.code)!;
    expect(seen.verified, isTrue);
    expect(seen.owned, isFalse);
    expect(seen.holder, 'つくば市');
    expect(seen.isTrial, isFalse);

    // スタッフは本部が作ったグループで発信できる（ライセンスが有効なあいだ）。
    await meet('C', 'A');
    expect(await c.elevate(g.code, g.staffCode!), ElevateResult.staff);
    expect(c.hqFeaturesAllowed(g.code), isTrue);
    final staffNotice = await c.postNotice(
      groupCode: g.code,
      category: NoticeCategory.water,
      title: '北小で 給水します',
    );
    expect(staffNotice.role, SenderRole.staff);
  });

  test('猶予が終わると本部の新しい発信を止め、書きなおし・取り消し・住民の機能は止めない', () async {
    var t = kT0;
    final until = kT0 + 10 * _day;
    final a = await make('A', 1, now: () => t, start: false);
    await a.installLicense(devLicense(codes: [111111], until: until, graceDays: 61));
    final g = await a.createGroup(name: 'つくば市 防災課', membersCanPost: true);
    final first = await a.postNotice(
      groupCode: g.code,
      category: NoticeCategory.shelter,
      title: '北小を 開けました',
    );

    t = until + 1; // 猶予のうち
    expect(a.licenseOf(g.code)!.state, LicenseState.grace);
    expect(a.licenseOf(g.code)!.verified, isTrue);
    expect(a.hqFeaturesAllowed(g.code), isTrue);
    await a.postNotice(
      groupCode: g.code,
      category: NoticeCategory.general,
      title: '猶予中の お知らせ',
    );

    t = until + 61 * _day + 1; // 猶予も過ぎた
    expect(a.licenseOf(g.code)!.state, LicenseState.expired);
    expect(a.licenseOf(g.code)!.verified, isFalse);
    expect(a.hqFeaturesAllowed(g.code), isFalse);
    await expectLater(
      a.postNotice(
        groupCode: g.code,
        category: NoticeCategory.general,
        title: '期限切れの お知らせ',
      ),
      throwsA(isA<LicenseException>()),
    );
    await expectLater(
      a.createGroup(name: '新しい グループ', membersCanPost: true),
      throwsA(isA<LicenseException>()),
    );
    // 出したお知らせの 書きなおし・終わりました・取り消し は止めない。
    final rewritten = await a.supersedeNotice(first.msgId, title: '北小は 満員です');
    await a.endNotice(rewritten.msgId);
    await a.retract(rewritten.msgId);
    // 住民からの知らせ（SOS）は止めない（ライセンスと関係ない）。
    expect(a.licenseBlockedMessage(g.code), contains('期限が 切れています'));

    // 更新すると戻り、更新した証明を group_info に載せ直す。
    final renewal = devLicense(codes: [111111], until: t + 365 * _day, issuedAt: t);
    final r = await a.installLicense(renewal);
    expect(r.outcome, LicenseInstallOutcome.renewed);
    expect(a.hqFeaturesAllowed(g.code), isTrue);
    final info = a.store.latestGroupInfo(g.code)!.envelope.groupInfo!;
    expect(LicenseCert.decode(info.license!).validUntil, t + 365 * _day);
  });

  test('更新した証明がすれ違いでスタッフの端末に届き、保存される', () async {
    final a = await make('A', 1);
    final bKv = MemoryKeyValueStore();
    final b = await make('B', 2, kv: bKv);
    await a.installLicense(devLicense(codes: [111111], until: kT0 + 10 * _day));
    final g = await a.createGroup(name: 'つくば市 防災課', membersCanPost: false);
    await b.joinGroup(g.code);
    await meet('B', 'A');
    expect(await b.elevate(g.code, g.staffCode!), ElevateResult.staff);
    expect(b.licenseOf(g.code)!.cert.validUntil, kT0 + 10 * _day);

    await a.installLicense(devLicense(
      codes: [111111],
      until: kT0 + 400 * _day,
      issuedAt: kT0 + 60,
    ));
    await radio.elapse(const Duration(minutes: 2));
    await meet('B', 'A');
    expect(b.licenseOf(g.code)!.cert.validUntil, kT0 + 400 * _day);

    // 再起動しても覚えている。
    final again = await make('B2', 9, kv: bKv, start: false);
    expect(again.licenseOf(g.code)!.cert.validUntil, kT0 + 400 * _day);
  });

  test('ほかの本部端末がもう作った番号は使わない', () async {
    final code = devLicense(codes: [111111, 222222], until: kT0 + 30 * _day);
    final a = await make('A', 1);
    final b = await make('B', 2);
    await a.installLicense(code);
    await b.installLicense(code);
    await a.createGroup(name: 'つくば市 防災課', membersCanPost: false);
    await meet('B', 'A');
    expect(b.availableLicensedCodes().map((c) => c.code), [222222]);
    final g = await b.createGroup(name: 'つくば市 北部', membersCanPost: false);
    expect(g.code, 222222);
  });

  test('リリース版は開発用の証明を受け付けない', () async {
    final a = await make(
      'A',
      1,
      verifier: LicenseVerifier(trustedLicenseKeys(includeDevelopment: false)),
    );
    expect(a.canIssueDevelopmentLicense, isFalse);
    final r = await a.installLicense(
      devLicense(codes: [111111], until: kT0 + 30 * _day),
    );
    expect(r.outcome, LicenseInstallOutcome.untrusted);
    expect(a.ownedLicenses, isEmpty);
    await expectLater(
      a.installDevelopmentLicense(),
      throwsA(isA<LicenseException>()),
    );
  });

  test('同じもの・古いもの・壊れた文字列', () async {
    final a = await make('A', 1);
    final newer = devLicense(codes: [111111], until: kT0 + 300 * _day);
    final older = devLicense(codes: [111111], until: kT0 + 100 * _day);
    expect((await a.installLicense(newer)).outcome, LicenseInstallOutcome.installed);
    expect((await a.installLicense(newer)).outcome, LicenseInstallOutcome.unchanged);
    expect((await a.installLicense(older)).outcome, LicenseInstallOutcome.older);
    expect(a.ownedLicenses.single.cert.validUntil, kT0 + 300 * _day);
    await expectLater(a.installLicense('MZ1-ABCD'), throwsFormatException);
    await expectLater(a.installLicense('こんにちは'), throwsFormatException);
  });

  test('入れたライセンスは再起動しても残る', () async {
    final kv = MemoryKeyValueStore();
    final a = await make('A', 1, kv: kv, start: false);
    await a.installLicense(devLicense(codes: [111111], until: kT0 + 30 * _day));
    final again = await make('A2', 2, kv: kv, start: false);
    expect(again.ownedLicenses, hasLength(1));
    expect(again.availableLicensedCodes().single.code, 111111);
  });

  test('開発用ライセンスを作って入れられる（試用の印つき）', () async {
    final a = await make('A', 1);
    expect(a.canIssueDevelopmentLicense, isTrue);
    final r = await a.installDevelopmentLicense(random: Random(4));
    expect(r.outcome, LicenseInstallOutcome.installed);
    expect(r.cert.isTrial, isTrue);
    expect(a.availableLicensedCodes(), hasLength(3));
    final g = await a.createGroup(name: '試験', membersCanPost: true);
    expect(a.licenseOf(g.code)!.isTrial, isTrue);
    await a.removeLicense(r.cert.licenseId);
    expect(a.ownedLicenses, isEmpty);
  });
}
