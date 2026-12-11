// まちづて ライセンスの発行ツール（docs/15_license.md §5）。
//
// 使い方（リポジトリの直下で）:
//   dart run tool/license/license_tool.dart <コマンド> [オプション]
//
// コマンド:
//   keygen  --id N --out DIR
//       署名用の鍵を作る。DIR/license-key-N.seed（秘密、16 進）を書き、公開鍵を表示する。
//       公開鍵は lib/core/license_keys.dart の kProductionLicensePublicKeys に足す。
//   issue   --seed FILE --id N --license-id N --holder 名前 --until YYYY-MM-DD
//           (--groups 123456,234567 | --new-groups N) [--grace-days 61] [--trial]
//           [--key ライセンスキー] [--ledger 台帳.csv] [--out DIR]
//       証明を発行して、ライセンスコード（文字列・QR の SVG）を作る。
//       --ledger を渡すと、使用済みの番号を避けて選び、台帳に 1 行足す。
//   renew   --seed FILE --id N --license-id N --until YYYY-MM-DD --ledger 台帳.csv
//           [--grace-days 61] [--out DIR]
//       台帳の最新の行（同じ契約番号）から、名前・キー・番号を引き継いで更新分を発行する。
//   verify  <ライセンスコード または そのファイル>
//       中身を表示し、署名を確かめる（本番の鍵と開発用の鍵）。
//   new-key
//       ライセンスキーを 1 つ作って表示する。
//
// 開発用の鍵で試すときは --seed の代わりに --dev を付ける（デバッグ版のアプリだけが信頼する）。
//
// 秘密鍵（*.seed）と台帳はこのリポジトリに置かない。

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;
import 'package:kairanban/core/epoch.dart';
import 'package:kairanban/core/license.dart';
import 'package:kairanban/core/license_keys.dart';
import 'package:qr/qr.dart';

const int _defaultGraceDays = 61;

Future<void> main(List<String> argv) async {
  if (argv.isEmpty) {
    _usage();
    exit(64);
  }
  final command = argv.first;
  final args = _Args.parse(argv.skip(1).toList());
  try {
    switch (command) {
      case 'keygen':
        _keygen(args);
      case 'issue':
        _issue(args, renew: false);
      case 'renew':
        _issue(args, renew: true);
      case 'verify':
        _verify(args);
      case 'new-key':
        stdout.writeln(formatLicenseKey(generateLicenseKey()));
      default:
        _usage();
        exit(64);
    }
  } on _UsageError catch (e) {
    stderr.writeln('エラー: ${e.message}');
    exit(64);
  } on ArgumentError catch (e) {
    stderr.writeln('エラー: ${e.message}');
    exit(65);
  } on FormatException catch (e) {
    stderr.writeln('エラー: ${e.message}');
    exit(65);
  }
}

void _usage() {
  stderr.writeln('使い方: dart run tool/license/license_tool.dart '
      '<keygen|issue|renew|verify|new-key> [オプション]（先頭のコメントを参照）');
}

// ---------------------------------------------------------------------------

void _keygen(_Args args) {
  final id = args.intValue('id');
  if (id < 1 || id >= kFirstDevelopmentLicenseKeyId) {
    throw _UsageError('本番の鍵 ID は 1〜${kFirstDevelopmentLicenseKeyId - 1} です');
  }
  final dir = Directory(args.value('out'));
  dir.createSync(recursive: true);
  final file = File('${dir.path}/license-key-$id.seed');
  if (file.existsSync()) {
    throw _UsageError('${file.path} はもうあります（上書きしません）');
  }
  final seed = Uint8List(32);
  final rng = Random.secure();
  for (var i = 0; i < seed.length; i++) {
    seed[i] = rng.nextInt(256);
  }
  file.writeAsStringSync('${licenseHex(seed)}\n');
  Process.runSync('chmod', ['600', file.path]);
  final pub = licensePublicKeyOf(licensePrivateKeyFromSeed(seed));
  stdout
    ..writeln('秘密鍵の種: ${file.path}（控えを 2 つ。リポジトリに入れない）')
    ..writeln('公開鍵（鍵 ID $id）: ${licenseHex(pub)}')
    ..writeln('lib/core/license_keys.dart の kProductionLicensePublicKeys に足してください。');
}

// ---------------------------------------------------------------------------

void _issue(_Args args, {required bool renew}) {
  final (privateKey, keyId) = _signingKey(args);
  final licenseId = args.intValue('license-id');
  final ledgerPath = args.optional('ledger');
  final ledger = ledgerPath == null ? null : _Ledger.load(ledgerPath);
  if (renew && ledger == null) {
    throw _UsageError('renew には --ledger が要ります');
  }

  String holder;
  String key;
  List<int> groups;
  var trial = args.flag('trial');
  if (renew) {
    final last = ledger!.latest(licenseId);
    if (last == null) {
      throw _UsageError('台帳に契約番号 $licenseId がありません');
    }
    holder = args.optional('holder') ?? last.holder;
    key = last.key;
    groups = last.groups;
    trial = trial || last.trial;
  } else {
    holder = args.value('holder');
    final given = args.optional('key');
    if (given != null) {
      final normalized = normalizeLicenseKey(given);
      if (normalized == null) {
        throw _UsageError('--key が正しくありません');
      }
      key = normalized;
    } else {
      final previous = ledger?.latest(licenseId);
      key = previous?.key ?? generateLicenseKey();
    }
    final explicit = args.optional('groups');
    final count = args.optional('new-groups');
    if ((explicit == null) == (count == null)) {
      throw _UsageError('--groups か --new-groups のどちらか 1 つを渡してください');
    }
    if (explicit != null) {
      groups = [
        for (final part in explicit.split(','))
          if (part.trim().isNotEmpty) int.parse(part.trim()),
      ];
      final clash = ledger?.codesUsedByOthers(licenseId, groups) ?? const <int>[];
      if (clash.isNotEmpty) {
        throw _UsageError('ほかの契約で使っている番号です: ${clash.join(', ')}');
      }
    } else {
      groups = _allocate(int.parse(count!), ledger?.usedCodes ?? <int>{});
    }
    final previous = ledger?.latest(licenseId);
    if (previous != null && previous.key != key) {
      throw _UsageError('契約番号 $licenseId は台帳で別のキーを使っています（更新なら renew）');
    }
  }

  final until = _endOfDayJst(args.value('until'));
  final graceDays = int.parse(args.optional('grace-days') ?? '$_defaultGraceDays');
  final grace = until + graceDays * 86400;
  final now = nowEpochSeconds();
  if (until <= now) {
    throw _UsageError('--until が過去です');
  }
  final cert = LicenseCert.issue(
    privateKey: privateKey,
    keyId: keyId,
    licenseId: licenseId,
    holder: holder,
    groupCodes: groups,
    issuedAt: now,
    validUntil: until,
    graceUntil: grace,
    key: key,
    trial: trial,
  );
  final code = LicenseCode(key, cert);
  final verifier = LicenseVerifier(trustedLicenseKeys(includeDevelopment: true));
  if (!verifier.verify(cert)) {
    throw _UsageError('作った証明を確かめられませんでした'
        '（鍵 ID $keyId の公開鍵が lib/core/license_keys.dart にないか、違います）');
  }

  final summary = _describe(cert, key: key);
  stdout
    ..writeln(summary)
    ..writeln()
    ..writeln('ライセンスコード（${code.compact.length} 文字）:')
    ..writeln(code.grouped);

  final outDir = args.optional('out');
  if (outDir != null) {
    Directory(outDir).createSync(recursive: true);
    final stamp = _dateStamp(DateTime.now());
    final base = '$outDir/${licenseId.toString().padLeft(4, '0')}-$stamp';
    File('$base.txt').writeAsStringSync(
      '$summary\n\nライセンスコード:\n${code.grouped}\n',
    );
    File('$base.svg').writeAsStringSync(_qrSvg(code.compact));
    stdout.writeln('\n書き出し: $base.txt / $base.svg');
  }
  if (ledger != null) {
    ledger.append(_LedgerRow(
      licenseId: licenseId,
      holder: holder,
      key: key,
      groups: groups,
      validUntil: _formatJst(until),
      graceUntil: _formatJst(grace),
      trial: trial,
      issuedAt: _formatJst(now),
      keyId: keyId,
    ));
    stdout.writeln('台帳に足しました: ${ledger.path}');
  }
}

(ed.PrivateKey, int) _signingKey(_Args args) {
  if (args.flag('dev')) {
    return (developmentLicensePrivateKey(), kDevelopmentLicenseKeyId);
  }
  final seedHex = File(args.value('seed')).readAsStringSync().trim();
  final seed = licenseHexBytes(seedHex);
  if (seed.length != 32) {
    throw _UsageError('秘密鍵の種は 32 バイト（16 進 64 文字）です');
  }
  final id = args.intValue('id');
  if (id >= kFirstDevelopmentLicenseKeyId) {
    throw _UsageError('本番の鍵 ID は ${kFirstDevelopmentLicenseKeyId - 1} 以下です');
  }
  return (licensePrivateKeyFromSeed(seed), id);
}

List<int> _allocate(int count, Set<int> used) {
  if (count < 1 || count > kMaxLicenseGroups) {
    throw _UsageError('--new-groups は 1〜$kMaxLicenseGroups です');
  }
  final rng = Random.secure();
  final out = <int>[];
  while (out.length < count) {
    final code = kMinLicensedGroupCode +
        rng.nextInt(kMaxLicensedGroupCode - kMinLicensedGroupCode + 1);
    if (!used.contains(code) && !out.contains(code)) {
      out.add(code);
    }
  }
  return out;
}

// ---------------------------------------------------------------------------

void _verify(_Args args) {
  if (args.positional.isEmpty) {
    throw _UsageError('ライセンスコードかファイルを渡してください');
  }
  var text = args.positional.join(' ');
  final file = File(text);
  if (file.existsSync()) {
    final content = file.readAsStringSync();
    final i = content.indexOf(kLicenseCodePrefix);
    text = i < 0 ? content : content.substring(i);
  }
  final code = LicenseCode.parse(text);
  final verifier = LicenseVerifier(trustedLicenseKeys(includeDevelopment: false));
  final dev = LicenseVerifier(trustedLicenseKeys(includeDevelopment: true));
  stdout.writeln(_describe(code.cert, key: code.key));
  if (verifier.verify(code.cert)) {
    stdout.writeln('署名: 正しい（本番の鍵）');
  } else if (dev.verify(code.cert)) {
    stdout.writeln('署名: 正しい（開発用の鍵。リリース版のアプリでは使えません）');
  } else {
    stdout.writeln('署名: 確かめられません（知らない鍵か、書き換えられています）');
    exit(1);
  }
}

String _describe(LicenseCert cert, {required String key}) {
  final now = nowEpochSeconds();
  final state = switch (cert.stateAt(now)) {
    LicenseState.active => '有効',
    LicenseState.grace => '猶予中',
    LicenseState.expired => '期限切れ',
  };
  return [
    '契約番号: ${cert.licenseId}${cert.isTrial ? '（試用）' : ''}',
    '契約者: ${cert.holder}',
    'ライセンスキー: ${formatLicenseKey(key)}',
    'グループ番号: ${cert.groupCodes.join(', ')}',
    '期限: ${_formatJst(cert.validUntil)}',
    '猶予の終わり: ${_formatJst(cert.graceUntil)}',
    '発行: ${_formatJst(cert.issuedAt)}（鍵 ID ${cert.keyId}）',
    'いまの状態: $state',
  ].join('\n');
}

// ---------------------------------------------------------------------------
// 日付（日本時間）

int _endOfDayJst(String date) {
  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(date);
  if (m == null) {
    throw _UsageError('日付は YYYY-MM-DD で書いてください（$date）');
  }
  final utc = DateTime.utc(
    int.parse(m[1]!),
    int.parse(m[2]!),
    int.parse(m[3]!),
    23,
    59,
    59,
  ).subtract(const Duration(hours: 9));
  return epochSecondsFrom(utc);
}

String _formatJst(int epochSeconds) {
  final t = DateTime.fromMillisecondsSinceEpoch(
    (kEpochUnixSeconds + epochSeconds) * 1000,
    isUtc: true,
  ).add(const Duration(hours: 9));
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
}

String _dateStamp(DateTime t) =>
    '${t.year}${t.month.toString().padLeft(2, '0')}${t.day.toString().padLeft(2, '0')}';

// ---------------------------------------------------------------------------
// QR（SVG）

String _qrSvg(String data) {
  final qr = QrCode.fromData(data: data, errorCorrectLevel: QrErrorCorrectLevel.M);
  final image = QrImage(qr);
  const quiet = 4;
  final size = image.moduleCount + quiet * 2;
  final rects = StringBuffer();
  for (var y = 0; y < image.moduleCount; y++) {
    for (var x = 0; x < image.moduleCount; x++) {
      if (image.isDark(y, x)) {
        rects.write('<rect x="${x + quiet}" y="${y + quiet}" width="1" height="1"/>');
      }
    }
  }
  return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 $size $size" '
      'width="${size * 8}" height="${size * 8}" shape-rendering="crispEdges">'
      '<rect width="$size" height="$size" fill="#fff"/><g fill="#000">$rects</g></svg>\n';
}

// ---------------------------------------------------------------------------
// 台帳（CSV）

class _LedgerRow {
  _LedgerRow({
    required this.licenseId,
    required this.holder,
    required this.key,
    required this.groups,
    required this.validUntil,
    required this.graceUntil,
    required this.trial,
    required this.issuedAt,
    required this.keyId,
    this.note = '',
  });

  static const header =
      'license_id,holder,key,groups,valid_until,grace_until,trial,issued_at,key_id,note';

  final int licenseId;
  final String holder;
  final String key;
  final List<int> groups;
  final String validUntil;
  final String graceUntil;
  final bool trial;
  final String issuedAt;
  final int keyId;
  final String note;

  String toCsv() => [
        '$licenseId',
        _csv(holder),
        key,
        groups.join(' '),
        validUntil,
        graceUntil,
        trial ? '1' : '0',
        issuedAt,
        '$keyId',
        _csv(note),
      ].join(',');

  static _LedgerRow? parse(String line) {
    final cells = _splitCsv(line);
    if (cells.length < 9) {
      return null;
    }
    final id = int.tryParse(cells[0]);
    final key = normalizeLicenseKey(cells[2]);
    if (id == null || key == null) {
      return null;
    }
    return _LedgerRow(
      licenseId: id,
      holder: cells[1],
      key: key,
      groups: [
        for (final p in cells[3].split(RegExp(r'[\s;]+')))
          if (int.tryParse(p) != null) int.parse(p),
      ],
      validUntil: cells[4],
      graceUntil: cells[5],
      trial: cells[6] == '1',
      issuedAt: cells[7],
      keyId: int.tryParse(cells[8]) ?? 0,
      note: cells.length > 9 ? cells[9] : '',
    );
  }
}

class _Ledger {
  _Ledger(this.path, this.rows);

  final String path;
  final List<_LedgerRow> rows;

  static _Ledger load(String path) {
    final file = File(path);
    if (!file.existsSync()) {
      file.writeAsStringSync('${_LedgerRow.header}\n');
      return _Ledger(path, []);
    }
    final rows = <_LedgerRow>[];
    for (final line in file.readAsLinesSync().skip(1)) {
      final row = _LedgerRow.parse(line);
      if (row != null) {
        rows.add(row);
      }
    }
    return _Ledger(path, rows);
  }

  Set<int> get usedCodes => {for (final r in rows) ...r.groups};

  List<int> codesUsedByOthers(int licenseId, List<int> codes) {
    final others = {
      for (final r in rows)
        if (r.licenseId != licenseId) ...r.groups,
    };
    return [for (final c in codes) if (others.contains(c)) c];
  }

  _LedgerRow? latest(int licenseId) {
    _LedgerRow? found;
    for (final r in rows) {
      if (r.licenseId == licenseId) {
        found = r;
      }
    }
    return found;
  }

  void append(_LedgerRow row) {
    rows.add(row);
    File(path).writeAsStringSync('${row.toCsv()}\n', mode: FileMode.append);
  }
}

String _csv(String value) {
  if (value.contains(RegExp(r'[",\n]'))) {
    return '"${value.replaceAll('"', '""')}"';
  }
  return value;
}

List<String> _splitCsv(String line) {
  final out = <String>[];
  final cell = StringBuffer();
  var quoted = false;
  for (var i = 0; i < line.length; i++) {
    final ch = line[i];
    if (quoted) {
      if (ch == '"') {
        if (i + 1 < line.length && line[i + 1] == '"') {
          cell.write('"');
          i++;
        } else {
          quoted = false;
        }
      } else {
        cell.write(ch);
      }
    } else if (ch == '"') {
      quoted = true;
    } else if (ch == ',') {
      out.add(cell.toString());
      cell.clear();
    } else {
      cell.write(ch);
    }
  }
  out.add(cell.toString());
  return out;
}

// ---------------------------------------------------------------------------
// 引数

class _UsageError implements Exception {
  _UsageError(this.message);
  final String message;
}

class _Args {
  _Args(this.options, this.flags, this.positional);

  final Map<String, String> options;
  final Set<String> flags;
  final List<String> positional;

  static const _flagNames = {'trial', 'dev'};

  static _Args parse(List<String> argv) {
    final options = <String, String>{};
    final flags = <String>{};
    final positional = <String>[];
    for (var i = 0; i < argv.length; i++) {
      final a = argv[i];
      if (a.startsWith('--')) {
        final name = a.substring(2);
        if (_flagNames.contains(name)) {
          flags.add(name);
        } else if (i + 1 < argv.length) {
          options[name] = argv[++i];
        } else {
          throw _UsageError('--$name の値がありません');
        }
      } else {
        positional.add(a);
      }
    }
    return _Args(options, flags, positional);
  }

  String value(String name) {
    final v = options[name];
    if (v == null || v.isEmpty) {
      throw _UsageError('--$name を渡してください');
    }
    return v;
  }

  String? optional(String name) => options[name];

  int intValue(String name) {
    final v = int.tryParse(value(name));
    if (v == null) {
      throw _UsageError('--$name は数字です');
    }
    return v;
  }

  bool flag(String name) => flags.contains(name);
}
