/// 本部の端末が持つライセンスと、すれ違いで見かけた証明（docs/15_license.md）。
///
/// - 持っているライセンス（[OwnedLicense]）: 本部が貼ったライセンスコード
///   （キー ＋ 証明）。この端末で、割り当てられた番号のグループを作れる。
/// - 見かけた証明: group_info の 6 番目に載って届いたもの。契約番号ごとに
///   いちばん新しいものだけ残す。本部コード・スタッフコードで昇格した端末は、
///   これで期限を知る（更新された証明もすれ違いで届く）。
///
/// どちらも署名を確かめたものだけを扱う。永続化は [KeyValueStore] の 1 キー。
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../core/license.dart';
import 'groups.dart' show KeyValueStore;

/// ライセンスの操作ができないとき（画面にそのまま出す文）。
class LicenseException implements Exception {
  const LicenseException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 本部の端末が持つライセンス 1 つ。
class OwnedLicense {
  const OwnedLicense(this.key, this.cert);

  /// ライセンスキー（正規化済み、秘密）。
  final String key;

  /// 署名を確かめた証明。
  final LicenseCert cert;
}

/// グループ 1 つのライセンスの見え方。
class GroupLicense {
  const GroupLicense({
    required this.cert,
    required this.state,
    required this.owned,
  });

  /// いちばん新しい証明。
  final LicenseCert cert;

  /// いまの状態。
  final LicenseState state;

  /// この端末がライセンスキーを持っているか。
  final bool owned;

  /// 契約者名。
  String get holder => cert.holder;

  /// 試用か。
  bool get isTrial => cert.isTrial;

  /// 「確認済み」の印を出すか（猶予が終わるまで）。
  bool get verified => state != LicenseState.expired;
}

/// ライセンスで使える、まだグループのない番号。
class LicensedCode {
  const LicensedCode(this.code, this.cert);

  final int code;
  final LicenseCert cert;
}

/// ライセンスコードを入れた結果。
enum LicenseInstallOutcome {
  /// 新しく入れた。
  installed,

  /// 同じ契約のより新しい証明に置き換えた（更新）。
  renewed,

  /// もう同じものが入っている。
  unchanged,

  /// 入っているものより古い。
  older,

  /// 署名を確かめられない（知らない鍵・書き換え・開発用の証明をリリース版で使った）。
  untrusted,
}

class LicenseInstallResult {
  const LicenseInstallResult(this.outcome, this.cert);

  final LicenseInstallOutcome outcome;
  final LicenseCert cert;
}

/// ライセンスの保管。
class LicenseBook extends ChangeNotifier {
  LicenseBook(this._kv, this.verifier);

  /// 永続化キー。
  static const String storageKey = 'licenses.v1';

  /// 見かけた証明を残す数の上限。
  static const int maxSeen = 64;

  final KeyValueStore _kv;

  /// 署名の確かめ役（信頼する公開鍵）。
  final LicenseVerifier verifier;

  final List<OwnedLicense> _owned = <OwnedLicense>[];

  /// 契約番号 → 見かけた中でいちばん新しい証明。
  final Map<int, LicenseCert> _seen = <int, LicenseCert>{};

  /// 持っているライセンス（入れた順）。
  List<OwnedLicense> get owned => List.unmodifiable(_owned);

  Future<void> load() async {
    _owned.clear();
    _seen.clear();
    final raw = await _kv.getString(storageKey);
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, Object?>) {
          final owned = decoded['owned'];
          if (owned is List) {
            for (final item in owned) {
              if (item is! Map<String, Object?>) {
                continue;
              }
              final key = normalizeLicenseKey('${item['key']}');
              final cert = _decodeStored(item['cert']);
              if (key != null && cert != null && cert.matchesKey(key)) {
                _putOwned(OwnedLicense(key, cert));
              }
            }
          }
          final seen = decoded['seen'];
          if (seen is List) {
            for (final item in seen) {
              final cert = _decodeStored(item);
              if (cert != null) {
                _putSeen(cert);
              }
            }
          }
        }
      } on FormatException {
        // 壊れていれば空から（本部は貼り直せばよい）。
      }
    }
    notifyListeners();
  }

  LicenseCert? _decodeStored(Object? value) {
    if (value is! String) {
      return null;
    }
    try {
      return verifier.decodeAndVerify(base64.decode(value));
    } on FormatException {
      return null;
    }
  }

  Future<void> _save() async {
    final json = jsonEncode(<String, Object?>{
      'owned': [
        for (final o in _owned)
          {'key': o.key, 'cert': base64.encode(o.cert.bytes)},
      ],
      'seen': [for (final c in _seen.values) base64.encode(c.bytes)],
    });
    await _kv.setString(storageKey, json);
  }

  /// ライセンスコードを入れる。読めない文字列は [FormatException]（文は画面向け）。
  Future<LicenseInstallResult> install(String text) async {
    final code = LicenseCode.parse(text);
    if (!verifier.verify(code.cert)) {
      return LicenseInstallResult(LicenseInstallOutcome.untrusted, code.cert);
    }
    final i = _owned.indexWhere((o) => o.cert.licenseId == code.cert.licenseId);
    LicenseInstallOutcome outcome;
    if (i < 0) {
      outcome = LicenseInstallOutcome.installed;
    } else if (listEquals(_owned[i].cert.bytes, code.cert.bytes) &&
        _owned[i].key == code.key) {
      return LicenseInstallResult(LicenseInstallOutcome.unchanged, code.cert);
    } else if (code.cert.isNewerThan(_owned[i].cert) ||
        _owned[i].key != code.key && !_owned[i].cert.isNewerThan(code.cert)) {
      outcome = LicenseInstallOutcome.renewed;
    } else {
      return LicenseInstallResult(LicenseInstallOutcome.older, code.cert);
    }
    _putOwned(OwnedLicense(code.key, code.cert));
    _putSeen(code.cert);
    await _save();
    notifyListeners();
    return LicenseInstallResult(outcome, code.cert);
  }

  void _putOwned(OwnedLicense license) {
    final i = _owned.indexWhere((o) => o.cert.licenseId == license.cert.licenseId);
    if (i < 0) {
      _owned.add(license);
    } else {
      _owned[i] = license;
    }
  }

  /// 外す（開発者メニュー・試験用）。
  Future<void> remove(int licenseId) async {
    final before = _owned.length;
    _owned.removeWhere((o) => o.cert.licenseId == licenseId);
    if (_owned.length != before) {
      await _save();
      notifyListeners();
    }
  }

  /// group_info で届いた証明を覚える。署名が正しく、同じ契約のものより
  /// 新しいときだけ残して true を返す。
  bool noteSeen(Uint8List? bytes) {
    final cert = verifier.decodeAndVerify(bytes);
    if (cert == null || !_putSeen(cert)) {
      return false;
    }
    _save().catchError((Object e) {
      debugPrint('ライセンスの保存に失敗しました: $e');
    });
    notifyListeners();
    return true;
  }

  bool _putSeen(LicenseCert cert) {
    final current = _seen[cert.licenseId];
    if (current != null && !cert.isNewerThan(current)) {
      return false;
    }
    _seen[cert.licenseId] = cert;
    if (_seen.length > maxSeen) {
      // 期限のいちばん古いものから外す。
      final oldest = _seen.values.reduce(
        (a, b) => a.graceUntil <= b.graceUntil ? a : b,
      );
      _seen.remove(oldest.licenseId);
    }
    return true;
  }

  /// [code] のグループの、いちばん新しい証明（持っているもの・見かけたもの・
  /// [extra]（受け取った group_info のもの）から）。なければ null。
  LicenseCert? bestFor(int code, {LicenseCert? extra}) {
    LicenseCert? best;
    void consider(LicenseCert? c) {
      if (c == null || !c.covers(code)) {
        return;
      }
      if (best == null || c.isNewerThan(best!)) {
        best = c;
      }
    }

    for (final o in _owned) {
      consider(o.cert);
    }
    for (final c in _seen.values) {
      consider(c);
    }
    consider(extra);
    return best;
  }

  /// [code] を含む、持っているライセンス（いちばん新しいもの）。
  OwnedLicense? ownedFor(int code) {
    OwnedLicense? best;
    for (final o in _owned) {
      if (!o.cert.covers(code)) {
        continue;
      }
      if (best == null || o.cert.isNewerThan(best.cert)) {
        best = o;
      }
    }
    return best;
  }
}
