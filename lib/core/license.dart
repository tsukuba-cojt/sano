/// ライセンス（docs/15_license.md）。
///
/// 自治体（本部）に年間で売る「組織として使う権利」を、サーバーなしで扱う。
///
/// - **ライセンスキー**: 16 文字（Crockford Base32、最後の 1 文字は検査用）。
///   本部だけが持つ秘密で、契約のあいだ変わらない。電波には載せない。
/// - **証明**（[LicenseCert]）: 契約者名・使ってよいグループ番号・期限・猶予・
///   キーの指紋を Ed25519 で署名したもの。秘密を含まないので group_info の
///   6 番目のフィールドに載せて、スタッフや住民の端末へすれ違いで広げる。
/// - **ライセンスコード**: 本部に渡す文字列。`MZ1` ‖ キー ‖ 証明（Base32）。
///   メール・紙・QR で渡し、本部の端末に 1 回貼る（更新のときも同じ形）。
///
/// このファイルは Flutter に依存しない（tool/license/ の発行ツールからも使う）。
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;

/// 証明の形式の版。
const int kLicenseFormatVersion = 1;

/// ライセンスキーの文字数（検査文字を含む）。
const int kLicenseKeyLength = 16;

/// 証明に入れるキーの指紋の長さ（SHA-256 の先頭）。
const int kLicenseKeyHashLength = 16;

/// Ed25519 の署名の長さ。
const int kLicenseSignatureLength = 64;

/// Ed25519 の公開鍵の長さ。
const int kLicensePublicKeyLength = 32;

/// 契約者名（自治体名）の上限バイト数（UTF-8）。
const int kMaxLicenseHolderBytes = 60;

/// 1 つのライセンスに入れられるグループ番号の数の上限。
const int kMaxLicenseGroups = 32;

/// 証明の上限バイト数（group_info の 6 番目のフィールドの上限でもある）。
const int kMaxLicenseCertBytes = 512;

/// ライセンスコードの先頭。
const String kLicenseCodePrefix = 'MZ1';

/// flags bit0: 試用ライセンス。
const int kLicenseFlagTrial = 0x01;

/// グループ番号の範囲（参加コードと同じ 6 桁）。
const int kMinLicensedGroupCode = 100000;
const int kMaxLicensedGroupCode = 999999;

/// 署名する内容の前に付ける区切り（ほかの用途の署名と取り違えないため）。
final Uint8List _signDomain =
    Uint8List.fromList(utf8.encode('machizute-license-v1\u0000'));

/// キーの指紋の前に付ける区切り。
const String _keyHashDomain = 'machizute-license-key-v1:';

// ---------------------------------------------------------------------------
// Crockford Base32
// ---------------------------------------------------------------------------

/// Crockford Base32 の文字（I L O U を除く 32 文字）。
const String kCrockfordAlphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

/// 1 文字を 0..31 に。読み違えやすい O→0、I/L→1 は同じ値として読む。
/// 使えない文字なら -1。
int crockfordValue(String ch) {
  var c = ch.toUpperCase();
  if (c == 'O') {
    c = '0';
  } else if (c == 'I' || c == 'L') {
    c = '1';
  }
  return kCrockfordAlphabet.indexOf(c);
}

/// 区切り（空白・ハイフン・改行）を除き、大文字にする。
String _compact(String text) =>
    text.replaceAll(RegExp(r'[\s\-‐－ー_]'), '').toUpperCase();

/// バイト列を Base32（パディングなし）にする。
String base32Encode(Uint8List bytes) {
  final out = StringBuffer();
  var buffer = 0;
  var bits = 0;
  for (final b in bytes) {
    buffer = (buffer << 8) | b;
    bits += 8;
    while (bits >= 5) {
      bits -= 5;
      out.write(kCrockfordAlphabet[(buffer >> bits) & 0x1F]);
    }
    buffer &= (1 << bits) - 1;
  }
  if (bits > 0) {
    out.write(kCrockfordAlphabet[(buffer << (5 - bits)) & 0x1F]);
  }
  return out.toString();
}

/// Base32（パディングなし）を戻す。使えない文字があれば [FormatException]。
Uint8List base32Decode(String text) {
  final out = BytesBuilder(copy: false);
  var buffer = 0;
  var bits = 0;
  for (var i = 0; i < text.length; i++) {
    final v = crockfordValue(text[i]);
    if (v < 0) {
      throw FormatException('使えない 文字が あります（${text[i]}）');
    }
    buffer = (buffer << 5) | v;
    bits += 5;
    if (bits >= 8) {
      bits -= 8;
      out.addByte((buffer >> bits) & 0xFF);
    }
    buffer &= (1 << bits) - 1;
  }
  return out.takeBytes();
}

// ---------------------------------------------------------------------------
// ライセンスキー
// ---------------------------------------------------------------------------

int _keyCheckValue(List<int> values) {
  var sum = 0;
  for (var i = 0; i < values.length; i++) {
    sum += (i + 1) * values[i];
  }
  return sum % 31;
}

/// 新しいライセンスキー（16 文字、区切りなし）を作る。
String generateLicenseKey([Random? random]) {
  final rng = random ?? Random.secure();
  final values = [for (var i = 0; i < kLicenseKeyLength - 1; i++) rng.nextInt(32)];
  values.add(_keyCheckValue(values));
  return values.map((v) => kCrockfordAlphabet[v]).join();
}

/// 入力されたキーを正規化する（区切りを除き大文字、O→0 など）。
/// 16 文字でない・使えない文字がある・検査文字が合わないときは null。
String? normalizeLicenseKey(String input) {
  final compact = _compact(input);
  if (compact.length != kLicenseKeyLength) {
    return null;
  }
  final values = <int>[];
  for (var i = 0; i < compact.length; i++) {
    final v = crockfordValue(compact[i]);
    if (v < 0) {
      return null;
    }
    values.add(v);
  }
  if (_keyCheckValue(values.sublist(0, kLicenseKeyLength - 1)) != values.last) {
    return null;
  }
  return values.map((v) => kCrockfordAlphabet[v]).join();
}

/// キーを 4 文字ずつ区切って見せる（例 `ABCD-EFGH-JKMN-PQR5`）。
String formatLicenseKey(String key) => _groupBy4(key, '-');

String _groupBy4(String text, String separator) {
  final parts = <String>[];
  for (var i = 0; i < text.length; i += 4) {
    parts.add(text.substring(i, min(i + 4, text.length)));
  }
  return parts.join(separator);
}

/// キーの指紋（証明に入れる。キーそのものは電波に載せない）。
Uint8List licenseKeyHash(String normalizedKey) {
  final digest = sha256.convert(utf8.encode('$_keyHashDomain$normalizedKey'));
  return Uint8List.fromList(digest.bytes.sublist(0, kLicenseKeyHashLength));
}

// ---------------------------------------------------------------------------
// 証明
// ---------------------------------------------------------------------------

/// ある時点での証明の状態。
enum LicenseState {
  /// 期限内。
  active,

  /// 期限は過ぎたが猶予のうち（本部機能は使えるが、更新を促す）。
  grace,

  /// 猶予も過ぎた（本部・スタッフとしての新しい発信を止める）。
  expired,
}

/// 署名付きの証明。
///
/// 形式（リトルエンディアン）:
/// ```
/// version u8 ‖ key_id u8 ‖ license_id u32 ‖ flags u8
/// ‖ issued_at u32 ‖ valid_until u32 ‖ grace_until u32   （2026 エポック秒）
/// ‖ key_hash 16 B ‖ holder_len u8 ‖ holder（UTF-8）
/// ‖ group_count u8 ‖ group_code uint24 × group_count
/// ‖ signature 64 B（"machizute-license-v1\0" ‖ ここまで を Ed25519 で署名）
/// ```
class LicenseCert {
  LicenseCert._({
    required this.version,
    required this.keyId,
    required this.licenseId,
    required this.flags,
    required this.issuedAt,
    required this.validUntil,
    required this.graceUntil,
    required this.keyHash,
    required this.holder,
    required this.groupCodes,
    required this.signature,
    required this.bytes,
  });

  /// 形式の版。
  final int version;

  /// 署名した鍵の ID（[LicenseVerifier] が公開鍵を引く）。
  final int keyId;

  /// 契約番号（台帳の番号）。
  final int licenseId;

  /// フラグ（bit0 試用）。
  final int flags;

  /// 発行日時（2026 エポック秒）。
  final int issuedAt;

  /// 期限（2026 エポック秒、この時刻まで有効）。
  final int validUntil;

  /// 猶予の終わり（2026 エポック秒）。
  final int graceUntil;

  /// ライセンスキーの指紋。
  final Uint8List keyHash;

  /// 契約者名（自治体名など）。
  final String holder;

  /// 使ってよいグループ番号（6 桁）。
  final List<int> groupCodes;

  /// 署名。
  final Uint8List signature;

  /// 直列化した全体（署名を含む）。
  final Uint8List bytes;

  /// 試用ライセンスか。
  bool get isTrial => (flags & kLicenseFlagTrial) != 0;

  /// [code] のグループに使えるか。
  bool covers(int code) => groupCodes.contains(code);

  /// [now]（2026 エポック秒）での状態。
  LicenseState stateAt(int now) {
    if (now <= validUntil) {
      return LicenseState.active;
    }
    if (now <= graceUntil) {
      return LicenseState.grace;
    }
    return LicenseState.expired;
  }

  /// [key]（正規化済み）がこの証明のキーか。
  bool matchesKey(String key) => _bytesEqual(licenseKeyHash(key), keyHash);

  /// 同じ契約のより新しい証明か（期限 → 発行日時 の順で比べる）。
  bool isNewerThan(LicenseCert other) {
    if (validUntil != other.validUntil) {
      return validUntil > other.validUntil;
    }
    if (graceUntil != other.graceUntil) {
      return graceUntil > other.graceUntil;
    }
    return issuedAt > other.issuedAt;
  }

  /// 署名の対象（区切り ‖ 署名より前の部分）。
  Uint8List get signedMessage {
    final body = bytes.sublist(0, bytes.length - kLicenseSignatureLength);
    return Uint8List.fromList([..._signDomain, ...body]);
  }

  /// 署名して証明を作る（発行ツール・開発者メニュー用）。
  static LicenseCert issue({
    required ed.PrivateKey privateKey,
    required int keyId,
    required int licenseId,
    required String holder,
    required List<int> groupCodes,
    required int issuedAt,
    required int validUntil,
    required int graceUntil,
    required String key,
    bool trial = false,
  }) {
    final normalized = normalizeLicenseKey(key);
    if (normalized == null) {
      throw ArgumentError.value(key, 'key', 'ライセンスキーが正しくありません');
    }
    final unsigned = _encodeUnsigned(
      keyId: keyId,
      licenseId: licenseId,
      flags: trial ? kLicenseFlagTrial : 0,
      issuedAt: issuedAt,
      validUntil: validUntil,
      graceUntil: graceUntil,
      keyHash: licenseKeyHash(normalized),
      holder: holder,
      groupCodes: groupCodes,
    );
    final signature = ed.sign(
      privateKey,
      Uint8List.fromList([..._signDomain, ...unsigned]),
    );
    return decode(Uint8List.fromList([...unsigned, ...signature]));
  }

  static Uint8List _encodeUnsigned({
    required int keyId,
    required int licenseId,
    required int flags,
    required int issuedAt,
    required int validUntil,
    required int graceUntil,
    required Uint8List keyHash,
    required String holder,
    required List<int> groupCodes,
  }) {
    _checkRange('key_id', keyId, 0, 0xFF);
    _checkRange('license_id', licenseId, 0, 0xFFFFFFFF);
    _checkRange('flags', flags, 0, 0xFF);
    _checkRange('issued_at', issuedAt, 0, 0xFFFFFFFF);
    _checkRange('valid_until', validUntil, 0, 0xFFFFFFFF);
    _checkRange('grace_until', graceUntil, validUntil, 0xFFFFFFFF);
    if (keyHash.length != kLicenseKeyHashLength) {
      throw ArgumentError('key_hash は $kLicenseKeyHashLength バイトです');
    }
    final holderBytes = utf8.encode(holder.trim());
    if (holderBytes.isEmpty || holderBytes.length > kMaxLicenseHolderBytes) {
      throw ArgumentError(
          '契約者名は 1〜$kMaxLicenseHolderBytes バイトにしてください（${holderBytes.length}）');
    }
    if (groupCodes.isEmpty || groupCodes.length > kMaxLicenseGroups) {
      throw ArgumentError('グループ番号は 1〜$kMaxLicenseGroups 個にしてください');
    }
    if (groupCodes.toSet().length != groupCodes.length) {
      throw ArgumentError('グループ番号が重なっています');
    }
    for (final code in groupCodes) {
      _checkRange('group_code', code, kMinLicensedGroupCode, kMaxLicensedGroupCode);
    }
    final b = BytesBuilder(copy: false);
    final head = ByteData(19);
    head.setUint8(0, kLicenseFormatVersion);
    head.setUint8(1, keyId);
    head.setUint32(2, licenseId, Endian.little);
    head.setUint8(6, flags);
    head.setUint32(7, issuedAt, Endian.little);
    head.setUint32(11, validUntil, Endian.little);
    head.setUint32(15, graceUntil, Endian.little);
    b.add(head.buffer.asUint8List());
    b.add(keyHash);
    b.addByte(holderBytes.length);
    b.add(holderBytes);
    b.addByte(groupCodes.length);
    for (final code in groupCodes) {
      b.add([code & 0xFF, (code >> 8) & 0xFF, (code >> 16) & 0xFF]);
    }
    return b.takeBytes();
  }

  /// 直列化された証明を読む。形が不正なら [FormatException]
  /// （署名の正しさは [LicenseVerifier] が確かめる）。
  static LicenseCert decode(Uint8List data) {
    if (data.length > kMaxLicenseCertBytes) {
      throw const FormatException('証明が長すぎます');
    }
    const fixed = 19 + kLicenseKeyHashLength + 1;
    if (data.length < fixed + 1 + 3 + kLicenseSignatureLength) {
      throw const FormatException('証明が短すぎます');
    }
    final view = ByteData.sublistView(data);
    final version = view.getUint8(0);
    if (version != kLicenseFormatVersion) {
      throw FormatException('知らない 形式の 証明です（版 $version）');
    }
    var p = 19;
    final keyHash = Uint8List.fromList(data.sublist(p, p + kLicenseKeyHashLength));
    p += kLicenseKeyHashLength;
    final holderLen = data[p++];
    if (holderLen == 0 || holderLen > kMaxLicenseHolderBytes) {
      throw const FormatException('契約者名の長さが不正です');
    }
    if (p + holderLen + 1 > data.length) {
      throw const FormatException('証明が途中で切れています');
    }
    final String holder;
    try {
      holder = utf8.decode(data.sublist(p, p + holderLen));
    } on FormatException {
      throw const FormatException('契約者名が読めません');
    }
    p += holderLen;
    final count = data[p++];
    if (count == 0 || count > kMaxLicenseGroups) {
      throw const FormatException('グループ番号の数が不正です');
    }
    if (p + count * 3 + kLicenseSignatureLength != data.length) {
      throw const FormatException('証明の長さが合いません');
    }
    final codes = <int>[];
    for (var i = 0; i < count; i++) {
      final code = data[p] | (data[p + 1] << 8) | (data[p + 2] << 16);
      p += 3;
      if (code < kMinLicensedGroupCode || code > kMaxLicensedGroupCode) {
        throw FormatException('グループ番号が範囲外です（$code）');
      }
      codes.add(code);
    }
    final validUntil = view.getUint32(11, Endian.little);
    final graceUntil = view.getUint32(15, Endian.little);
    if (graceUntil < validUntil) {
      throw const FormatException('猶予の終わりが期限より前です');
    }
    return LicenseCert._(
      version: version,
      keyId: view.getUint8(1),
      licenseId: view.getUint32(2, Endian.little),
      flags: view.getUint8(6),
      issuedAt: view.getUint32(7, Endian.little),
      validUntil: validUntil,
      graceUntil: graceUntil,
      keyHash: keyHash,
      holder: holder,
      groupCodes: List.unmodifiable(codes),
      signature: Uint8List.fromList(data.sublist(p)),
      bytes: Uint8List.fromList(data),
    );
  }

  @override
  String toString() => 'LicenseCert(#$licenseId $holder, key $keyId, '
      'groups: $groupCodes, until: $validUntil, grace: $graceUntil'
      '${isTrial ? ', 試用' : ''})';
}

void _checkRange(String name, int value, int lo, int hi) {
  if (value < lo || value > hi) {
    throw ArgumentError('$name が範囲外です（$value）');
  }
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) {
    return false;
  }
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

// ---------------------------------------------------------------------------
// 検証
// ---------------------------------------------------------------------------

/// 信頼する公開鍵で証明の署名を確かめる。結果は証明ごとに覚えておく。
class LicenseVerifier {
  LicenseVerifier(Map<int, Uint8List> trustedKeys)
      : _keys = {
          for (final e in trustedKeys.entries)
            if (e.value.length == kLicensePublicKeyLength)
              e.key: ed.PublicKey(Uint8List.fromList(e.value)),
        };

  final Map<int, ed.PublicKey> _keys;
  final Map<String, bool> _cache = <String, bool>{};

  /// 覚えておく結果の数の上限。
  static const int _cacheLimit = 256;

  /// [keyId] の鍵を信頼しているか。
  bool trusts(int keyId) => _keys.containsKey(keyId);

  /// 署名が正しく、信頼する鍵で作られていれば true。
  bool verify(LicenseCert cert) {
    final id = base64.encode(cert.bytes);
    final cached = _cache[id];
    if (cached != null) {
      return cached;
    }
    final key = _keys[cert.keyId];
    var ok = false;
    if (key != null) {
      try {
        ok = ed.verify(key, cert.signedMessage, cert.signature);
      } on Object {
        ok = false;
      }
    }
    if (_cache.length >= _cacheLimit) {
      _cache.remove(_cache.keys.first);
    }
    _cache[id] = ok;
    return ok;
  }

  /// 読めて署名も正しければ証明を返す。そうでなければ null。
  LicenseCert? decodeAndVerify(Uint8List? data) {
    if (data == null || data.isEmpty) {
      return null;
    }
    try {
      final cert = LicenseCert.decode(data);
      return verify(cert) ? cert : null;
    } on FormatException {
      return null;
    }
  }
}

// ---------------------------------------------------------------------------
// ライセンスコード（本部に渡す文字列）
// ---------------------------------------------------------------------------

/// ライセンスコード 1 つ（キー ＋ 証明）。
class LicenseCode {
  const LicenseCode(this.key, this.cert);

  /// 正規化済みのライセンスキー。
  final String key;

  /// 証明（署名は未検証）。
  final LicenseCert cert;

  /// 区切りなしの文字列（QR 用）。
  String get compact => '$kLicenseCodePrefix$key${base32Encode(cert.bytes)}';

  /// 4 文字ずつ区切った文字列（メール・紙用）。
  String get grouped => _groupBy4(compact, '-');

  /// 文字列から読む。区切り・空白・改行・大小文字の違いは無視する。
  static LicenseCode parse(String text) {
    final compact = _compact(text);
    if (!compact.startsWith(kLicenseCodePrefix)) {
      throw const FormatException('ライセンスコードは「MZ1」で 始まります');
    }
    final rest = compact.substring(kLicenseCodePrefix.length);
    if (rest.length <= kLicenseKeyLength) {
      throw const FormatException('ライセンスコードが 短すぎます');
    }
    final key = normalizeLicenseKey(rest.substring(0, kLicenseKeyLength));
    if (key == null) {
      throw const FormatException('ライセンスキーの 部分が 正しくありません');
    }
    final Uint8List certBytes;
    try {
      certBytes = base32Decode(rest.substring(kLicenseKeyLength));
    } on FormatException {
      throw const FormatException('ライセンスコードに 使えない 文字が あります');
    }
    final LicenseCert cert;
    try {
      cert = LicenseCert.decode(certBytes);
    } on FormatException {
      throw const FormatException('ライセンスコードが 途中で 切れているか、まちがっています');
    }
    if (!cert.matchesKey(key)) {
      throw const FormatException('ライセンスキーと 証明が 合いません');
    }
    return LicenseCode(key, cert);
  }
}

// ---------------------------------------------------------------------------
// 鍵
// ---------------------------------------------------------------------------

/// 16 進文字列をバイト列に。
Uint8List licenseHexBytes(String hex) {
  final clean = hex.replaceAll(RegExp(r'\s'), '');
  if (clean.length.isOdd) {
    throw const FormatException('16 進の桁数が奇数です');
  }
  final out = Uint8List(clean.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

/// バイト列を 16 進文字列に。
String licenseHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// 32 バイトの種（RFC 8032 の秘密鍵）から署名用の鍵を作る。
ed.PrivateKey licensePrivateKeyFromSeed(Uint8List seed) =>
    ed.newKeyFromSeed(seed);

/// 署名用の鍵に対応する公開鍵（32 バイト）。
Uint8List licensePublicKeyOf(ed.PrivateKey privateKey) =>
    Uint8List.fromList(ed.public(privateKey).bytes);
