/// 大人数（避難所の体育館など、全員が互いに電波の届く場所）での振る舞い。
///
/// 何も新しくない相手との「定期の同期し直し」が台数の 2 乗で増えると、接続の枠・電波・
/// 電池を使い切り、肝心の新しいお知らせが後回しになる。近くの台数に応じて間隔を延ばし、
/// 新しいものはすぐ渡すことを確かめる。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:kairanban/core/categories.dart';
import 'package:kairanban/mesh/mesh_node.dart';
import 'package:kairanban/transport/fake_transport.dart';

import 'helpers.dart';

void main() {
  /// 全員が互いに見える（Android のように、広告を毎分見つけ直す）。
  void discoverAll(FakeRadio radio, List<TestNode> nodes) {
    for (final a in nodes) {
      for (final b in nodes) {
        if (!identical(a, b)) {
          radio.discover(a.id, b.id);
        }
      }
    }
  }

  Future<List<TestNode>> crowd(FakeRadio radio, int count) async {
    final nodes = <TestNode>[];
    for (var i = 0; i < count; i++) {
      final n = TestNode(radio, 'C$i', index: i + 1);
      await n.start();
      nodes.add(n);
    }
    return nodes;
  }

  int sessionsOf(List<TestNode> nodes) =>
      nodes.fold<int>(0, (sum, n) => sum + n.node.totalSessions);

  test('40 台が同じ場所にいても、何も新しくないときの交換は 1 台あたり毎分 20 回ほどに収まる',
      () async {
    final radio = FakeRadio(clock: FakeClock(startEpochSeconds: kT0));
    final nodes = await crowd(radio, 40);
    // 全員が 1 度は同期し終えるまで進める。
    for (var m = 0; m < 3; m++) {
      discoverAll(radio, nodes);
      await radio.settle();
      await radio.elapse(const Duration(seconds: 60));
    }
    expect(nodes.first.node.idleResyncSeconds, 39 * kIdleResyncSecondsPerPeer);

    final before = sessionsOf(nodes);
    const minutes = 10;
    for (var m = 0; m < minutes; m++) {
      discoverAll(radio, nodes);
      await radio.settle();
      await radio.elapse(const Duration(seconds: 60));
    }
    // 1 回の交換は両端で 1 回ずつ数えられる。
    final perDevicePerMinute = (sessionsOf(nodes) - before) / nodes.length / minutes;
    // ignore: avoid_print
    print('40 台・何も新しくない 10 分: 1 台あたり毎分 ${perDevicePerMinute.toStringAsFixed(1)} 回の交換');
    // 以前は 60 秒ごとに全員と（1 台あたり毎分 39 回）。
    expect(perDevicePerMinute, lessThan(25));
    expect(perDevicePerMinute, greaterThan(10));

    for (final n in nodes) {
      await n.dispose();
    }
  });

  test('40 台の中で 1 台が出したお知らせは、間隔を延ばしていてもすぐ全員に届く', () async {
    final radio = FakeRadio(clock: FakeClock(startEpochSeconds: kT0));
    final nodes = await crowd(radio, 40);
    for (var m = 0; m < 3; m++) {
      discoverAll(radio, nodes);
      await radio.settle();
      await radio.elapse(const Duration(seconds: 60));
    }
    final notice = makeNotice(
      origin: nodes[7].nodeId,
      createdAt: radio.clock.now(),
      category: NoticeCategory.water,
      title: '給水車が 来ました',
    );
    await nodes[7].node.publish(notice);
    await radio.settle();
    await radio.elapse(const Duration(seconds: 1));
    final have = nodes.where((n) => n.store.contains(notice.msgId)).length;
    expect(have, nodes.length);

    for (final n in nodes) {
      await n.dispose();
    }
  });

  test('相手の受け入れ枠が一杯で断られたら、30 秒ではなく 5 秒あけて試し直す', () async {
    final radio = FakeRadio(clock: FakeClock(startEpochSeconds: kT0));
    final a = TestNode(radio, 'A', index: 1);
    final b = TestNode(radio, 'B', index: 2);
    await a.start();
    await b.start();
    radio.failWith['B'] = 'cccd_failed_257';
    radio.discover('A', 'B');
    await radio.settle();
    expect(a.node.totalSessions, 0);

    radio.failWith.remove('B');
    await radio.elapse(const Duration(seconds: 6));
    radio.discover('A', 'B');
    await radio.settle();
    expect(a.node.totalSessions, 1);

    await a.dispose();
    await b.dispose();
  });

  test('近くの台数が少なければ、定期の同期し直しは今までどおり 60 秒', () async {
    final radio = FakeRadio(clock: FakeClock(startEpochSeconds: kT0));
    final nodes = await crowd(radio, 5);
    discoverAll(radio, nodes);
    await radio.settle();
    await radio.elapse(const Duration(seconds: 15));
    expect(nodes.first.node.idleResyncSeconds, kResyncIntervalSeconds);
    for (final n in nodes) {
      await n.dispose();
    }
  });

  test('こちらから接続した交換には「接続まで」の時間が残る', () async {
    final radio = FakeRadio(clock: FakeClock(startEpochSeconds: kT0));
    final a = TestNode(radio, 'A', index: 1);
    final b = TestNode(radio, 'B', index: 2);
    await a.start();
    await b.start();
    radio.discover('A', 'B');
    await radio.settle();
    final mine = a.node.recentSessions.single;
    final theirs = b.node.recentSessions.single;
    expect(mine.initiator, isTrue);
    expect(mine.connectSetup, isNotNull);
    expect(theirs.connectSetup, isNull);
    await a.dispose();
    await b.dispose();
  });

  test('前回の同期の後に入った住民の短い知らせは、目録の交換を待たずに先出しで渡る', () async {
    final radio = FakeRadio(clock: FakeClock(startEpochSeconds: kT0));
    final a = TestNode(radio, 'A', index: 1);
    final b = TestNode(radio, 'B', index: 2);
    await a.start();
    await b.start();
    // 古いお知らせを持った状態で 1 度同期しておく。
    for (var i = 0; i < 20; i++) {
      await a.store.add(
        makeNotice(
          origin: a.nodeId,
          createdAt: radio.clock.now() - 600 + i,
          text: '古い$i',
        ),
        now: radio.clock.now(),
        isLocal: true,
      );
    }
    radio.bringNear('A', 'B');
    await radio.settle();
    expect(b.store.count, 20);

    await radio.elapse(const Duration(seconds: 5));
    final fresh = makeNotice(
      origin: a.nodeId,
      createdAt: radio.clock.now(),
      text: '水 あります',
    );
    await a.node.publish(fresh);
    await radio.settle();
    expect(b.store.contains(fresh.msgId), isTrue);
    expect(a.node.recentLog.where((l) => l.contains('先出し 1 件')), isNotEmpty);
    await a.dispose();
    await b.dispose();
  });

  test('先出しに加える「前回の同期の後に入ったもの」は、相手が持っていると確かめたものを除く', () async {
    final radio = FakeRadio(clock: FakeClock(startEpochSeconds: kT0));
    final a = TestNode(radio, 'A', index: 1);
    await a.start();
    final t = radio.clock.now();
    final older = makeNotice(origin: a.nodeId, createdAt: t - 100, text: '前');
    final newer = makeNotice(origin: a.nodeId, createdAt: t - 10, text: '後');
    final known = makeNotice(origin: a.nodeId, createdAt: t - 5, text: '既知');
    for (final e in [older, newer, known]) {
      await a.store.add(e, now: t, isLocal: true);
    }
    final ids = a.store
        .pushCandidates(now: t, freshSince: t - 50, skip: {known.msgId})
        .map((m) => m.msgId)
        .toList();
    expect(ids, [newer.msgId]);
    expect(a.store.pushCandidates(now: t), isEmpty);
    await a.dispose();
  });

  test('前面かどうかをトランスポートへ伝える', () async {
    final radio = FakeRadio(clock: FakeClock(startEpochSeconds: kT0));
    final a = TestNode(radio, 'A', index: 1);
    await a.start();
    await a.node.setForeground(true);
    expect(a.transport.foreground, isTrue);
    await a.node.setForeground(false);
    expect(a.transport.foreground, isFalse);
    await a.dispose();
  });
}
