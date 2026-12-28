import 'dart:math';
import 'dart:typed_data';

import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;
import 'package:flutter_test/flutter_test.dart';
import 'package:kairanban/core/envelope.dart';
import 'package:kairanban/core/license.dart';
import 'package:kairanban/core/license_keys.dart';

LicenseCert _issue({
  String key = '',
  List<int> groups = const [123456, 234567],
  int validUntil = 1000000,
  int graceUntil = 1000000 + 61 * 86400,
  bool trial = false,
  int licenseId = 42,
  ed.PrivateKey? privateKey,
  int keyId = kDevelopmentLicenseKeyId,
  String holder = 'つくば市',
}) {
  return LicenseCert.issue(
    privateKey: privateKey ?? developmentLicensePrivateKey(),
    keyId: keyId,
    licenseId: licenseId,
    holder: holder,
    groupCodes: groups,
    issuedAt: 500000,
    validUntil: validUntil,
    graceUntil: graceUntil,
    key: key.isEmpty ? generateLicenseKey(Random(1)) : key,
    trial: trial,
  );
}

void main() {
  group('Ed25519（RFC 8032 の試験ベクトル 1）', () {
    test('種から公開鍵と署名が一致する', () {
      final seed = licenseHexBytes(
          '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60');
      final priv = licensePrivateKeyFromSeed(seed);
      expect(
        licenseHex(licensePublicKeyOf(priv)),
        'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a',
      );
      final sig = ed.sign(priv, Uint8List(0));
      expect(
        licenseHex(sig),
        'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155'
        '5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b',
      );
    });
  });

  group('Base32', () {
    test('往復できる（長さ 0〜40）', () {
      final rng = Random(7);
      for (var n = 0; n <= 40; n++) {
        final bytes = Uint8List.fromList([for (var i = 0; i < n; i++) rng.nextInt(256)]);
        expect(base32Decode(base32Encode(bytes)), bytes);
      }
    });

    test('読み違えやすい文字を同じ値として読む', () {
      expect(crockfordValue('O'), 0);
      expect(crockfordValue('o'), 0);
      expect(crockfordValue('I'), 1);
      expect(crockfordValue('l'), 1);
      expect(crockfordValue('U'), -1);
    });
  });

  group('ライセンスキー', () {
    test('作ったキーは検査文字が合う', () {
      final rng = Random(3);
      for (var i = 0; i < 200; i++) {
        final key = generateLicenseKey(rng);
        expect(key.length, kLicenseKeyLength);
        expect(normalizeLicenseKey(key), key);
      }
    });

    test('区切り・小文字・O と 0 の違いを許す', () {
      final key = generateLicenseKey(Random(5));
      final shown = formatLicenseKey(key).toLowerCase().replaceAll('0', 'o');
      expect(normalizeLicenseKey(' $shown '), key);
    });

    test('1 文字の打ち間違いと隣どうしの入れ替えを見つける', () {
      final key = generateLicenseKey(Random(9));
      var caught = 0;
      var total = 0;
      for (var i = 0; i < key.length; i++) {
        for (final ch in kCrockfordAlphabet.split('')) {
          if (ch == key[i]) {
            continue;
          }
          total++;
          final typo = key.replaceRange(i, i + 1, ch);
          if (normalizeLicenseKey(typo) == null) {
            caught++;
          }
        }
      }
      // mod 31 なので 0 と V（31）の取り違えだけは見逃す。
      expect(caught / total, greaterThan(0.99));
      for (var i = 0; i + 1 < key.length; i++) {
        if (key[i] == key[i + 1]) {
          continue;
        }
        final swapped = key.substring(0, i) + key[i + 1] + key[i] + key.substring(i + 2);
        expect(normalizeLicenseKey(swapped), isNull, reason: '位置 $i');
      }
    });

    test('長さが違えば null', () {
      expect(normalizeLicenseKey('ABC'), isNull);
    });
  });

  group('証明', () {
    test('発行して読み直すと同じ中身', () {
      final key = generateLicenseKey(Random(11));
      final cert = _issue(key: key, trial: true);
      final again = LicenseCert.decode(cert.bytes);
      expect(again.licenseId, 42);
      expect(again.holder, 'つくば市');
      expect(again.groupCodes, [123456, 234567]);
      expect(again.validUntil, 1000000);
      expect(again.graceUntil, 1000000 + 61 * 86400);
      expect(again.isTrial, isTrue);
      expect(again.keyId, kDevelopmentLicenseKeyId);
      expect(again.matchesKey(key), isTrue);
      expect(again.matchesKey(generateLicenseKey(Random(12))), isFalse);
      expect(again.covers(234567), isTrue);
      expect(again.covers(345678), isFalse);
      // 5 番号・自治体名 15 字でも group_info に十分収まる。
      final big = _issue(
        holder: 'あいうえお市かきくけこ町さしすせ',
        groups: [100001, 200002, 300003, 400004, 500005],
      );
      expect(big.bytes.length, lessThan(200));
    });

    test('期限・猶予・期限切れ', () {
      final cert = _issue();
      expect(cert.stateAt(999999), LicenseState.active);
      expect(cert.stateAt(1000000), LicenseState.active);
      expect(cert.stateAt(1000001), LicenseState.grace);
      expect(cert.stateAt(1000000 + 61 * 86400), LicenseState.grace);
      expect(cert.stateAt(1000000 + 61 * 86400 + 1), LicenseState.expired);
    });

    test('新しさは 期限 → 猶予 → 発行 の順', () {
      final a = _issue(validUntil: 100, graceUntil: 200);
      final b = _issue(validUntil: 150, graceUntil: 150);
      expect(b.isNewerThan(a), isTrue);
      expect(a.isNewerThan(b), isFalse);
    });

    test('不正な発行は断る', () {
      expect(() => _issue(groups: const []), throwsArgumentError);
      expect(() => _issue(groups: const [99999]), throwsArgumentError);
      expect(() => _issue(groups: const [123456, 123456]), throwsArgumentError);
      expect(() => _issue(graceUntil: 10), throwsArgumentError);
      expect(() => _issue(holder: ''), throwsArgumentError);
      expect(() => _issue(holder: 'あ' * 21), throwsArgumentError);
      expect(() => _issue(key: 'NOT-A-KEY'), throwsArgumentError);
    });

    test('壊れた・切れた証明は FormatException', () {
      final bytes = _issue().bytes;
      expect(() => LicenseCert.decode(bytes.sublist(0, bytes.length - 1)),
          throwsFormatException);
      expect(() => LicenseCert.decode(Uint8List.fromList([...bytes, 0])),
          throwsFormatException);
      final wrongVersion = Uint8List.fromList(bytes)..[0] = 2;
      expect(() => LicenseCert.decode(wrongVersion), throwsFormatException);
      expect(() => LicenseCert.decode(Uint8List(10)), throwsFormatException);
    });
  });

  group('検証', () {
    test('信頼する鍵の署名だけ通す', () {
      final cert = _issue();
      final dev = LicenseVerifier(trustedLicenseKeys(includeDevelopment: true));
      final release = LicenseVerifier(trustedLicenseKeys(includeDevelopment: false));
      expect(dev.verify(cert), isTrue);
      expect(release.verify(cert), isFalse);
      expect(release.trusts(1), isTrue);
      expect(release.trusts(kDevelopmentLicenseKeyId), isFalse);
    });

    test('1 バイトでも書き換えれば通らない', () {
      final cert = _issue();
      final verifier = LicenseVerifier(trustedLicenseKeys(includeDevelopment: true));
      for (var i = 0; i < cert.bytes.length; i++) {
        final tampered = Uint8List.fromList(cert.bytes)..[i] ^= 0x01;
        expect(verifier.decodeAndVerify(tampered), isNull, reason: '位置 $i');
      }
    });

    test('自分で作った鍵の証明は、鍵 ID を合わせても通らない', () {
      final mine = licensePrivateKeyFromSeed(Uint8List(32));
      final cert = _issue(privateKey: mine, keyId: 1);
      final verifier = LicenseVerifier(trustedLicenseKeys(includeDevelopment: true));
      expect(verifier.verify(cert), isFalse);
    });
  });

  group('ライセンスコード', () {
    test('区切り・改行・小文字でも読める', () {
      final key = generateLicenseKey(Random(21));
      final code = LicenseCode(key, _issue(key: key));
      expect(code.compact, startsWith('MZ1'));
      final pasted = '  ${code.grouped.toLowerCase().replaceAll('-', '-\n')}  ';
      final parsed = LicenseCode.parse(pasted);
      expect(parsed.key, key);
      expect(parsed.cert.bytes, code.cert.bytes);
    });

    test('キーと証明が合わなければ断る', () {
      final key = generateLicenseKey(Random(22));
      final other = generateLicenseKey(Random(23));
      final code = LicenseCode(other, _issue(key: key));
      expect(() => LicenseCode.parse(code.compact), throwsFormatException);
    });

    test('途中で切れた・先頭が違う', () {
      final key = generateLicenseKey(Random(24));
      final code = LicenseCode(key, _issue(key: key)).compact;
      expect(() => LicenseCode.parse(code.substring(0, code.length - 5)),
          throwsFormatException);
      expect(() => LicenseCode.parse(code.substring(3)), throwsFormatException);
      expect(() => LicenseCode.parse('MZ1'), throwsFormatException);
    });
  });

  group('group_info の 6 番目', () {
    test('証明を載せて往復できる', () {
      final cert = _issue();
      final body = GroupInfoBody(name: 'つくば市 防災課', hostName: '本部', license: cert.bytes);
      final decoded = GroupInfoBody.decode(body.encode());
      expect(decoded.license, cert.bytes);
      expect(decoded.codeDigest, isNull);
      expect(decoded.generation, 0);
    });

    test('証明なしなら 6 番目を書かない（従来と同じバイト列）', () {
      const body = GroupInfoBody(name: 'a', hostName: 'b');
      expect(GroupInfoBody.decode(body.encode()).license, isNull);
      expect(body.encode().length, 2 + 1 + 2 + 1 + 2 + 1 + 2);
    });

    test('7 番目以降と壊れた 6 番目は無視する', () {
      final cert = _issue();
      final body = GroupInfoBody(name: 'a', hostName: 'b', generation: 3, license: cert.bytes);
      final extra = Uint8List.fromList([...body.encode(), 2, 0, 9, 9]);
      final decoded = GroupInfoBody.decode(extra);
      expect(decoded.license, cert.bytes);
      expect(decoded.generation, 3);
      final broken = Uint8List.fromList([
        ...const GroupInfoBody(name: 'a', hostName: 'b', generation: 1).encode(),
        0xFF, 0xFF, 1,
      ]);
      final d2 = GroupInfoBody.decode(broken);
      expect(d2.license, isNull);
      expect(d2.generation, 1);
    });
  });
}
