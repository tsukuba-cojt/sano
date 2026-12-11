/// ライセンスの署名を確かめる公開鍵（docs/15_license.md §4）。
///
/// - 本番の秘密鍵はこのリポジトリに置かない（リポジトリの外の非公開フォルダで
///   保管する）。ここには公開鍵だけを書く。
/// - 鍵を替えるときは新しい ID を足したアプリを先に配り、全件を新しい鍵で
///   発行し直してから古い ID を外す。
/// - 鍵 ID 0xF0 以上は開発用。開発用の秘密鍵の種はここに公開しているので、
///   リリース版のアプリは信頼しない（デバッグ版・テスト・発行ツールの試し用）。
library;

import 'dart:typed_data';

import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;

import 'license.dart';

/// 本番の公開鍵（鍵 ID → 32 バイトの 16 進）。
const Map<int, String> kProductionLicensePublicKeys = <int, String>{
  1: 'a37f9e0a13f5bd3d12b8753f44ae373f45ab43a49055575ea654cfbbffa91887',
};

/// 開発用の鍵 ID。
const int kDevelopmentLicenseKeyId = 0xF0;

/// 鍵 ID がこの値以上なら開発用。
const int kFirstDevelopmentLicenseKeyId = 0xF0;

/// 開発用の秘密鍵の種（公開。リリース版は信頼しない）。
const String kDevelopmentLicenseSeedHex =
    '813ed0e6cb7e3fc0effed8d4bbef626ed367b6b5369a96e38f00770eaace9105';

/// 開発用の署名鍵。
ed.PrivateKey developmentLicensePrivateKey() =>
    licensePrivateKeyFromSeed(licenseHexBytes(kDevelopmentLicenseSeedHex));

/// 信頼する公開鍵の一覧。[includeDevelopment] なら開発用も含める。
Map<int, Uint8List> trustedLicenseKeys({required bool includeDevelopment}) {
  final keys = <int, Uint8List>{
    for (final e in kProductionLicensePublicKeys.entries)
      if (e.value.length == kLicensePublicKeyLength * 2)
        e.key: licenseHexBytes(e.value),
  };
  if (includeDevelopment) {
    keys[kDevelopmentLicenseKeyId] =
        licensePublicKeyOf(developmentLicensePrivateKey());
  }
  return keys;
}
