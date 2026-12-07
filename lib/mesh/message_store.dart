/// メッセージの保存・検索・優先度付け・削除（docs/02_protocol.md §4-3, §5）。
///
/// v2（docs/08）での変更点:
/// - 期限は「受信からの相対時間」で判定し、中継時に expires_at を残り時間に
///   書き換える（C12）。
/// - 未知の形式の封筒を「不透明メッセージ」として保存・中継する（C13）。
/// - 取り消し・書きなおしの適用は封筒の role が対象の role 以上のときだけ（C10）。
/// - 取り消された他人の notice は本文を消して空殻にする（C20）。
/// - 先出し候補、小さい MTU 向けの目録、役割を見る削除順（C08）。
///
/// 永続化は [StoreBackend] への追記型レコードで行い、更新・削除が溜まったら
/// 全置換（圧縮）する。レコード形式はこのファイル内で閉じている。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/categories.dart';
import '../core/envelope.dart';
import '../core/report.dart';
import 'store_file.dart';

/// 中継しなくなる hop 数（これ以上は保存もしない）。
const int kMaxRelayHop = 64;

/// tombstone / 書きなおしを対象より長く保持する秒数（24 時間）。
const int kTombstoneGraceSeconds = 24 * 60 * 60;

/// 保存件数の既定上限。
const int kDefaultMaxMessages = 3000;

/// 在庫として送る msg_id の既定上限（保存上限と同じ、C08）。
const int kDefaultInventoryLimit = kDefaultMaxMessages;

/// maxChunk が小さいときの目録件数（受信時刻の新しい順、C08）。
const int kSmallChunkInventoryLimit = 300;

/// 不透明メッセージの端末内上限（件数。全体の 10% とも比べる、C13）。
const int kMaxOpaqueMessages = 300;

/// 1 グループあたりの住民投稿（role=0 の notice）の端末内上限（C08）。
const int kMaxResidentNoticesPerGroup = 500;

/// group_info の有効期間の上限（365 日 + 1 日の余裕）。
const int kMaxGroupInfoTtlSeconds = 366 * 24 * 60 * 60;

/// 先出し（PUSH）の上限（C08）。
const int kPushMaxCount = 16;
const int kPushMaxBytes = 8 * 1024;
const int kPushWindowSeconds = 24 * 60 * 60;

/// [MessageStore.add] の結果。
enum AddResult {
  /// 新規に保存した。
  added,

  /// 既に持っていた（msg_id 既知）。
  duplicate,

  /// 検証に失敗した、期限切れ、hop 超過など。
  rejected,
}

/// 保存できないときは受信成功にせず、既存の重要な記録を守る。
class StoreCapacityException implements Exception {
  const StoreCapacityException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 保存されたメッセージ 1 件。
class StoredMessage {
  StoredMessage({
    required this._envelope,
    required this.receivedAt,
    this.isLocal = false,
    bool? read,
    this.supersededBy,
    this.retracted = false,
    this.retractedByOfficial = false,
    this.retainUntil,
  }) : read = read ?? isLocal;

  Envelope _envelope;

  /// 封筒。取り消しで本文を消すと空殻（[Envelope.isStub]）に置き換わる。
  Envelope get envelope => _envelope;

  /// この端末に届いた時刻（エポック秒）。自端末発信なら発信時刻。
  final int receivedAt;

  /// 自端末が発信したものか。
  final bool isLocal;

  /// 既読か（自端末発信は最初から既読）。
  bool read;

  /// 上書き（supersedes 付き notice）された場合、その notice の msg_id。
  int? supersededBy;

  /// tombstone で取り消されたか。
  bool retracted;

  /// 公式（role=2）の tombstone で、住民・スタッフの投稿が取り消されたか。
  bool retractedByOfficial;

  /// tombstone / 書きなおしを対象より長く保持するための期限（対象の実効期限 + 24 時間）。
  /// 対象を見たときに決まり、対象が消えた後も有効。
  int? retainUntil;

  /// 同じグループのもっと新しい group_info がある古い版か。中継せず、満杯のときは
  /// 先に消す（v2.3）。保存はしておき、相手から同じものを受け取り直さないようにする。
  bool staleInfo = false;

  Uint8List? _wireCache;

  int get msgId => _envelope.msgId;
  MessageKind get kind => _envelope.kind;
  int get groupId => _envelope.groupId;

  /// 未知の形式を生バイトのまま持つ不透明メッセージか。
  bool get isOpaque => _envelope.isOpaque;

  /// 本文を消した空殻か。
  bool get isStub => _envelope.isStub;

  /// 保存用のワイヤ形式（hop は保存時の値、expires_at は受け取った値）。結果はキャッシュする。
  Uint8List get wireBytes => _wireCache ??= _envelope.encode();

  /// 中継用のワイヤ形式。受信したものは expires_at を
  /// 「created_at + 残り時間」に書き換える（C12。msg_id は expires_at を含まない）。
  Uint8List wireBytesAt(int now, {required int localExpiresAt}) {
    final base = wireBytes;
    if (isLocal) {
      return base;
    }
    final remaining = localExpiresAt - now;
    if (remaining <= 0) {
      return base;
    }
    var expires = _envelope.createdAt + remaining;
    if (expires > 0xFFFFFFFF) {
      expires = 0xFFFFFFFF;
    }
    if (expires == _envelope.expiresAt) {
      return base;
    }
    final out = Uint8List.fromList(base);
    ByteData.sublistView(out).setUint32(19, expires, Endian.little);
    return out;
  }

  void _replaceEnvelope(Envelope e) {
    _envelope = e;
    _wireCache = null;
  }

  /// 保存前の作業コピー。書き込み中の変更を一覧や通信から見せない。
  StoredMessage copy() =>
      StoredMessage(
          envelope: envelope,
          receivedAt: receivedAt,
          isLocal: isLocal,
          read: read,
          supersededBy: supersededBy,
          retracted: retracted,
          retractedByOfficial: retractedByOfficial,
          retainUntil: retainUntil,
        )
        ..staleInfo = staleInfo
        .._wireCache = _wireCache;

  @override
  String toString() =>
      'StoredMessage(${_envelope.kind.name}, msgId: 0x${msgId.toRadixString(16)}, '
      'receivedAt: $receivedAt, isLocal: $isLocal, read: $read, '
      'retracted: $retracted, supersededBy: $supersededBy'
      '${isStub ? ', stub' : ''}${isOpaque ? ', opaque' : ''})';
}

/// 目録の選択結果（msg_id と、絞ったときの最古 created_at）。
class InventorySelection {
  const InventorySelection(this.msgIds, {this.cutoffCreatedAt});

  final List<int> msgIds;

  /// 目録を絞ったとき、含めた中で最古の created_at。絞っていなければ null。
  final int? cutoffCreatedAt;
}

/// メッセージストア。
///
/// [version] は中継内容の追加や、外部の送信待ちの変更で進む。
/// 再接続抑制の無効化判定（docs/02 §4）に使う。
class MessageStore extends ChangeNotifier {
  MessageStore(this._backend, {this.maxMessages = kDefaultMaxMessages});

  final StoreBackend _backend;

  /// 保存件数の上限。超えた分は docs/02 §5 の順で削除する。
  final int maxMessages;

  final Map<int, StoredMessage> _messages = <int, StoredMessage>{};

  /// tombstone の対象 msg_id → tombstone の msg_id 群。
  final Map<int, Set<int>> _tombstoneTargets = <int, Set<int>>{};

  /// supersedes 付き notice の対象 msg_id → 上書きする notice の msg_id 群。
  final Map<int, Set<int>> _supersedeTargets = <int, Set<int>>{};

  /// 返信先 → ack ID。報告ごとに全件を走査しない。
  final Map<int, Set<int>> _ackTargets = <int, Set<int>>{};

  /// 本部受信箱などへの先行保存。失敗したら中継ストアも公開しない。
  Future<void> Function(
    MessageStore stagedStore,
    List<StoredMessage> additions,
    int now,
  )?
  beforeCommit;

  /// 中継枠から外れていても、専用受信箱で保存済みの ID。
  bool Function(int msgId)? externallyStored;

  /// 別の永続領域にある、まだ相手へ渡せていないローカル返信。
  /// 中継枠や目録の件数には含めず、送信候補へ合流させる。
  Iterable<StoredMessage> Function()? pendingOutgoing;

  /// 外部の送信待ちが保存・更新されたときに呼ぶ。保存中の作業コピーとは
  /// 独立した版を使い、beforeCommit 内の通知も後の公開で巻き戻さない。
  void notifyOutgoingChanged() {
    _outgoingVersion++;
    notifyListeners();
  }

  bool isDurablyStored(int msgId) =>
      contains(msgId) || (externallyStored?.call(msgId) ?? false);

  String? lastStorageError;
  Future<void> _mutations = Future<void>.value();
  bool _needsRepair = false;
  final List<StoredMessage> _additions = [];

  /// 参加中のグループ ID。削除順の判定（未参加グループを先に捨てる）に使う。
  /// [AppController] が同期する。
  Set<int> joinedGroupIds = <int>{};

  /// この端末が公式（ホスト・本部端末）であるグループ ID。取り消された
  /// お知らせの本文を残す（再投稿で復旧できるように、C20）。
  Set<int> officialGroupIds = <int>{};

  int _version = 0;
  int _outgoingVersion = 0;
  bool _loaded = false;
  int _opaqueCount = 0;

  /// 追記した更新・削除レコード数（圧縮の判断用）。
  int _dirtyRecords = 0;

  /// 永続化を直列化するためのチェーン。
  Future<void> _io = Future<void>.value();

  /// 更新・削除レコードがこの数を超えたら全置換して圧縮する。
  static const int _compactThreshold = 500;

  int get count => _messages.length;

  /// 保存している不透明メッセージの件数。
  int get opaqueCount => _opaqueCount;

  /// 不透明メッセージの上限（300 件かつ全体の 10%）。
  int get opaqueLimit {
    final tenth = maxMessages ~/ 10;
    return tenth < kMaxOpaqueMessages ? tenth : kMaxOpaqueMessages;
  }

  /// 内容が増えるたびに +1 される版数。
  int get version => _version + _outgoingVersion;

  bool get isLoaded => _loaded;

  bool contains(int msgId) => _messages.containsKey(msgId);

  StoredMessage? get(int msgId) => _messages[msgId];

  /// 保存されているすべてのメッセージ（順不同）。
  Iterable<StoredMessage> get all => _messages.values;

  // ---------------------------------------------------------------------------
  // 読み込み
  // ---------------------------------------------------------------------------

  /// バックエンドから読み込む。壊れたレコードは読み飛ばす。
  Future<void> load() async {
    final records = await _backend.readAll();
    _messages.clear();
    _tombstoneTargets.clear();
    _supersedeTargets.clear();
    _ackTargets.clear();
    var needsCompaction = false;
    for (final record in records) {
      try {
        final applied = _applyRecord(record);
        if (applied != _RecordType.add) {
          needsCompaction = true;
        }
      } on Object {
        // 壊れたレコードは無視する（残りは読む）。
        needsCompaction = true;
      }
    }
    _rebuildIndexes();
    _opaqueCount = _messages.values.where((m) => m.isOpaque).length;
    _loaded = true;
    _dirtyRecords = 0;
    if (needsCompaction) {
      await _compact();
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // 追加
  // ---------------------------------------------------------------------------

  /// メッセージを保存する。
  ///
  /// - msg_id 既知 → [AddResult.duplicate]
  /// - hop ≥ 64、有効期間が 0 以下または 30 日超、tombstone/supersedes の不整合 →
  ///   [AddResult.rejected]
  /// - 受信時刻と発信側の expires_at は比べない（時計のずれに耐える、C12）。
  /// - 上限超過時は docs/02 §5 の順で古いものを削除してから保存する。
  /// - tombstone / supersedes 付き notice は対象の表示状態に反映する。
  Future<AddResult> add(
    Envelope envelope, {
    required int now,
    bool isLocal = false,
  }) => _transaction(
    (draft) => draft._add(envelope, now: now, isLocal: isLocal),
    now: now,
  );

  Future<AddResult> _add(
    Envelope envelope, {
    required int now,
    required bool isLocal,
  }) async {
    final r = _insert(envelope, now: now, isLocal: isLocal);
    if (r.result != AddResult.added) {
      return r.result;
    }
    await _persistRecords(r.records, forceCompactIf: r.compact);
    notifyListeners();
    return AddResult.added;
  }

  /// 多数の封筒をまとめて保存する（実機テスト用の大量データ、#152）。判定は
  /// [add] と同じで、書き込みと変更の通知を 1 回にまとめる。保存できた件数を返す。
  Future<int> addAll(
    Iterable<Envelope> envelopes, {
    required int now,
    bool isLocal = false,
  }) {
    // 呼び出し元が待っている間に iterable を変えても、内容を変えない。
    final batch = List<Envelope>.of(envelopes);
    return _transaction(
      (draft) => draft._addAll(batch, now: now, isLocal: isLocal),
      now: now,
    );
  }

  Future<int> _addAll(
    Iterable<Envelope> envelopes, {
    required int now,
    required bool isLocal,
  }) async {
    final records = <Uint8List>[];
    var compact = false;
    var added = 0;
    for (final e in envelopes) {
      final r = _insert(e, now: now, isLocal: isLocal);
      if (r.result == AddResult.added) {
        added++;
        records.addAll(r.records);
        compact = compact || r.compact;
      }
    }
    if (added == 0) {
      return 0;
    }
    await _persistRecords(records, forceCompactIf: compact);
    notifyListeners();
    return added;
  }

  /// [test] に合うものをこの端末から消す（実機テスト用データの片付け、#152）。
  /// 取り消し（tombstone）は出さないので、ほかの端末には残る。消した件数を返す。
  Future<int> removeWhere(bool Function(StoredMessage m) test) =>
      _transaction((draft) => draft._removeWhere(test));

  Future<int> _removeWhere(bool Function(StoredMessage m) test) async {
    final victims = _messages.values.where(test).toList();
    if (victims.isEmpty) {
      return 0;
    }
    for (final m in victims) {
      _remove(m);
    }
    _rebuildIndexes();
    _version++;
    await _persistRecords(const [], forceCompactIf: true);
    notifyListeners();
    return victims.length;
  }

  ({AddResult result, List<Uint8List> records, bool compact}) _insert(
    Envelope envelope, {
    required int now,
    required bool isLocal,
  }) {
    const none = <Uint8List>[];
    if (_messages.containsKey(envelope.msgId)) {
      return (result: AddResult.duplicate, records: none, compact: false);
    }
    if (envelope.hop >= kMaxRelayHop) {
      return (result: AddResult.rejected, records: none, compact: false);
    }
    final ttl = envelope.ttlSeconds;
    if (ttl <= 0 || ttl > _maxTtlFor(envelope.kind)) {
      return (result: AddResult.rejected, records: none, compact: false);
    }
    if (envelope.isStub) {
      return (result: AddResult.rejected, records: none, compact: false);
    }
    if (!envelope.isOpaque) {
      // body の形式検証（decode 済みの封筒なら通るが、ローカル生成も同じ経路）。
      try {
        switch (envelope.kind) {
          case MessageKind.notice:
          case MessageKind.help:
            NoticeBody.decode(envelope.bodyPlain);
          case MessageKind.groupInfo:
            GroupInfoBody.decode(envelope.bodyPlain);
          case MessageKind.tombstone:
          case MessageKind.ack:
            if (envelope.supersedes == null || envelope.bodyPlain.isNotEmpty) {
              return (
                result: AddResult.rejected,
                records: none,
                compact: false,
              );
            }
          case MessageKind.unknown:
            return (result: AddResult.rejected, records: none, compact: false);
        }
      } on EnvelopeFormatException {
        return (result: AddResult.rejected, records: none, compact: false);
      }
      if (envelope.supersedes == envelope.msgId) {
        return (result: AddResult.rejected, records: none, compact: false);
      }
    }

    final removed = <StoredMessage>[];
    if (envelope.isOpaque) {
      removed.addAll(_makeRoomForOpaque());
    } else if (!isLocal &&
        envelope.kind == MessageKind.notice &&
        envelope.role == SenderRole.resident) {
      removed.addAll(_capResidentNotices(envelope.groupId, now));
    }
    removed.addAll(_makeRoom(now, incoming: envelope));

    final message = StoredMessage(
      envelope: envelope,
      receivedAt: isLocal ? envelope.createdAt : now,
      isLocal: isLocal,
    );
    _messages[envelope.msgId] = message;
    _additions.add(message);
    if (envelope.isOpaque) {
      _opaqueCount++;
    }
    final touched = <StoredMessage>[];
    var erased = false;
    if (!envelope.isOpaque) {
      erased = _indexNew(message, touched);
      if (envelope.kind == MessageKind.groupInfo) {
        _refreshInfoStaleness(envelope.groupId);
      }
    }
    _version++;

    final records = <Uint8List>[
      for (final r in removed) _encodeRemove(r.msgId),
      _encodeAdd(message),
      for (final t in touched) _encodeUpdate(t),
    ];
    _dirtyRecords += removed.length + touched.length;
    return (
      result: AddResult.added,
      records: records,
      // remove→add の途中で終了しても、元の SOS だけが消えて返信が残らない
      // 状態を作らない。削除を伴う更新は一時ファイルからの全置換で確定する。
      compact: erased || removed.isNotEmpty,
    );
  }

  /// 種類ごとの有効期間の上限（C12）。お知らせは 30 日、取り消しは対象 + 24 時間、
  /// group_info は 365 日（+1 日の余裕）。
  static int _maxTtlFor(MessageKind kind) {
    switch (kind) {
      case MessageKind.notice:
      case MessageKind.help:
        return kMaxTtlSeconds;
      case MessageKind.tombstone:
      case MessageKind.ack:
        return kMaxTtlSeconds + kTombstoneGraceSeconds;
      case MessageKind.groupInfo:
      case MessageKind.unknown:
        return kMaxGroupInfoTtlSeconds;
    }
  }

  /// 取り消し・書きなおしを適用してよいか（封筒の role が対象の role 以上、C10）。
  static bool _mayApply(Envelope actor, StoredMessage target) =>
      actor.role.code >= target.envelope.role.code;

  /// 取り消された [target] の本文を消すべきか（C20）。
  bool _shouldEraseBody(StoredMessage target) =>
      !target.isLocal &&
      !target.isStub &&
      (target.kind == MessageKind.notice || target.kind == MessageKind.help) &&
      !officialGroupIds.contains(target.groupId);

  /// 新しく入った [message] を索引に反映し、表示状態が変わった既存メッセージを
  /// [touched] に集める。本文を消したものがあれば true（全置換が必要）。
  bool _indexNew(StoredMessage message, List<StoredMessage> touched) {
    final env = message.envelope;
    final target = env.supersedes;
    if (env.kind == MessageKind.ack && target != null) {
      _ackTargets.putIfAbsent(target, () => <int>{}).add(env.msgId);
    }
    var erased = false;
    if (target != null) {
      if (env.kind == MessageKind.tombstone) {
        _tombstoneTargets.putIfAbsent(target, () => <int>{}).add(env.msgId);
        final t = _messages[target];
        if (t != null && t.groupId == env.groupId && _mayApply(env, t)) {
          message.retainUntil = localExpiresAt(t) + kTombstoneGraceSeconds;
          if (!t.retracted) {
            t.retracted = true;
            if (env.role == SenderRole.official &&
                t.envelope.role != SenderRole.official) {
              t.retractedByOfficial = true;
            }
            if (_shouldEraseBody(t)) {
              t._replaceEnvelope(t.envelope.asStub());
              erased = true;
            }
            touched.add(t);
          }
        }
      } else if (env.kind == MessageKind.notice) {
        _supersedeTargets.putIfAbsent(target, () => <int>{}).add(env.msgId);
        final t = _messages[target];
        if (t != null &&
            t.groupId == env.groupId &&
            t.kind == MessageKind.notice &&
            _mayApply(env, t)) {
          message.retainUntil = localExpiresAt(t) + kTombstoneGraceSeconds;
          if (_isNewerSuperseder(t, message)) {
            t.supersededBy = env.msgId;
            touched.add(t);
          }
        }
      }
    }
    // 先に届いていた tombstone / 上書きを、今入ったメッセージに適用する。
    final tombstones = _tombstoneTargets[env.msgId];
    if (tombstones != null) {
      final retainUntil = localExpiresAt(message) + kTombstoneGraceSeconds;
      for (final id in tombstones) {
        final ts = _messages[id];
        if (ts != null &&
            ts.groupId == env.groupId &&
            _mayApply(ts.envelope, message)) {
          message.retracted = true;
          if (ts.envelope.role == SenderRole.official &&
              env.role != SenderRole.official) {
            message.retractedByOfficial = true;
          }
          if ((ts.retainUntil ?? 0) < retainUntil) {
            ts.retainUntil = retainUntil;
            touched.add(ts);
          }
        }
      }
      if (message.retracted && _shouldEraseBody(message)) {
        message._replaceEnvelope(message.envelope.asStub());
        erased = true;
      }
    }
    if (env.kind == MessageKind.notice) {
      final supers = _supersedeTargets[env.msgId];
      if (supers != null) {
        StoredMessage? best;
        final retainUntil = localExpiresAt(message) + kTombstoneGraceSeconds;
        for (final id in supers) {
          final s = _messages[id];
          if (s != null &&
              s.groupId == env.groupId &&
              _mayApply(s.envelope, message)) {
            if (best == null ||
                s.envelope.createdAt > best.envelope.createdAt) {
              best = s;
            }
            if ((s.retainUntil ?? 0) < retainUntil) {
              s.retainUntil = retainUntil;
              touched.add(s);
            }
          }
        }
        if (best != null) {
          message.supersededBy = best.msgId;
        }
      }
    }
    return erased;
  }

  /// [candidate] が [target] の現在の上書き元より新しいか。
  bool _isNewerSuperseder(StoredMessage target, StoredMessage candidate) {
    final current = target.supersededBy;
    if (current == null) {
      return true;
    }
    final cur = _messages[current];
    if (cur == null) {
      return true;
    }
    return candidate.envelope.createdAt >= cur.envelope.createdAt;
  }

  /// 全メッセージから索引と表示状態を組み直す（読み込み時）。
  /// 本文の消去はここでは行わない（公式グループの判定が後から来るため）。
  void _rebuildIndexes() {
    _tombstoneTargets.clear();
    _supersedeTargets.clear();
    _ackTargets.clear();
    for (final m in _messages.values) {
      final target = m.envelope.supersedes;
      if (target == null || m.isOpaque) {
        continue;
      }
      if (m.kind == MessageKind.tombstone) {
        _tombstoneTargets.putIfAbsent(target, () => <int>{}).add(m.msgId);
      } else if (m.kind == MessageKind.notice) {
        _supersedeTargets.putIfAbsent(target, () => <int>{}).add(m.msgId);
      } else if (m.kind == MessageKind.ack) {
        _ackTargets.putIfAbsent(target, () => <int>{}).add(m.msgId);
      }
    }
    for (final m in _messages.values) {
      if (m.isOpaque) {
        continue;
      }
      final tombstones = _tombstoneTargets[m.msgId];
      if (tombstones != null) {
        final retainUntil = localExpiresAt(m) + kTombstoneGraceSeconds;
        for (final id in tombstones) {
          final ts = _messages[id];
          if (ts != null &&
              ts.groupId == m.groupId &&
              _mayApply(ts.envelope, m)) {
            m.retracted = true;
            if (ts.envelope.role == SenderRole.official &&
                m.envelope.role != SenderRole.official) {
              m.retractedByOfficial = true;
            }
            if ((ts.retainUntil ?? 0) < retainUntil) {
              ts.retainUntil = retainUntil;
            }
          }
        }
      }
      if (m.kind == MessageKind.notice) {
        final supers = _supersedeTargets[m.msgId];
        if (supers != null) {
          StoredMessage? best;
          final retainUntil = localExpiresAt(m) + kTombstoneGraceSeconds;
          for (final id in supers) {
            final s = _messages[id];
            if (s != null &&
                s.groupId == m.groupId &&
                _mayApply(s.envelope, m)) {
              if (best == null ||
                  s.envelope.createdAt > best.envelope.createdAt) {
                best = s;
              }
              if ((s.retainUntil ?? 0) < retainUntil) {
                s.retainUntil = retainUntil;
              }
            }
          }
          if (best != null) {
            m.supersededBy = best.msgId;
          }
        }
      }
    }
    final infoGroups = <int>{
      for (final m in _messages.values)
        if (m.kind == MessageKind.groupInfo) m.groupId,
    };
    for (final g in infoGroups) {
      _refreshInfoStaleness(g);
    }
  }

  // ---------------------------------------------------------------------------
  // 期限・削除
  // ---------------------------------------------------------------------------

  /// この端末での有効期限（エポック秒）。自端末発信は expires_at、受信したものは
  /// 「受信時刻 + 有効期間」（発信側の時計を信用しない、C12）。
  int localExpiresAt(StoredMessage m) {
    if (m.isLocal) {
      return m.envelope.expiresAt;
    }
    return m.receivedAt + m.envelope.ttlSeconds;
  }

  /// 実効的な保持期限。tombstone / 書きなおしは対象の期限 + 24 時間まで延長する
  /// （[StoredMessage.retainUntil]。対象が先に消えても保持される）。
  int _effectiveExpiresAt(StoredMessage m) {
    final expires = localExpiresAt(m);
    final retain = m.retainUntil;
    return retain != null && retain > expires ? retain : expires;
  }

  /// [now] の時点で期限切れか（保持期限で判定）。
  bool isExpired(StoredMessage m, int now) => _effectiveExpiresAt(m) < now;

  /// [now] の時点で表示できるか（自身の有効期限で判定し、取り消し・置き換え・
  /// 不透明・空殻を除く）。
  bool isDisplayable(StoredMessage m, int now) =>
      m.envelope.isDisplayable &&
      !m.retracted &&
      m.supersededBy == null &&
      localExpiresAt(m) >= now;

  /// 期限内で目録に載せられるか（空殻も載せて再受信を防ぐ）。
  bool _isListable(StoredMessage m, int now) =>
      m.envelope.hop < kMaxRelayHop && !isExpired(m, now);

  /// 期限内で中継可能か（v2.3）。空殻・書きなおされた古い版・古い group_info は
  /// 送らない（受け取った側にはもう要らない。新しい版だけが広がればよい）。
  /// 目録には載せるので、相手から同じものを受け取り直すことはない。
  bool _isRelayable(StoredMessage m, int now) =>
      _isListable(m, now) &&
      !m.isStub &&
      m.supersededBy == null &&
      !m.staleInfo;

  /// 上限に収まるよう削除する（追加前に呼ぶ）。満杯なら 10% をまとめて削除する。
  /// 削除したものを返す。
  List<StoredMessage> _makeRoom(int now, {required Envelope incoming}) {
    if (_messages.length < maxMessages) {
      return const [];
    }
    var excess = _messages.length - maxMessages + 1;
    final batch = maxMessages ~/ 10;
    if (excess < batch) {
      excess = batch;
    }
    final candidates =
        _messages.values
            .where(
              (m) =>
                  !_isProtectedSos(m, now) ||
                  (incoming.kind == MessageKind.ack &&
                      incoming.supersedes == m.msgId &&
                      incoming.groupId == m.groupId &&
                      incoming.role.code >= SenderRole.staff.code),
            )
            .toList()
          ..sort((a, b) {
            final ta = _evictionTier(a, now);
            final tb = _evictionTier(b, now);
            if (ta != tb) {
              return ta.compareTo(tb);
            }
            final r = a.receivedAt.compareTo(b.receivedAt);
            if (r != 0) {
              return r;
            }
            final c = a.envelope.createdAt.compareTo(b.envelope.createdAt);
            if (c != 0) {
              return c;
            }
            return a.msgId.compareTo(b.msgId);
          });
    if (candidates.isEmpty) {
      throw const StoreCapacityException(
        '保存が いっぱいです。未確認の SOS を 残すため、新しい 情報を 保存できませんでした。',
      );
    }
    final removed = candidates.take(excess).toList();
    for (final m in removed) {
      _remove(m);
    }
    return removed;
  }

  bool _isProtectedSos(StoredMessage m, int now) =>
      !m.isOpaque &&
      !m.isStub &&
      !m.retracted &&
      !isExpired(m, now) &&
      m.kind == MessageKind.help &&
      ReportInfo.decode(m.envelope.help?.ext)?.type == ReportType.sos &&
      ackFor(m.msgId) == null;

  /// 不透明メッセージが上限なら最も古いものを削除する。
  List<StoredMessage> _makeRoomForOpaque() {
    if (_opaqueCount < opaqueLimit) {
      return const [];
    }
    StoredMessage? oldest;
    for (final m in _messages.values) {
      if (!m.isOpaque) {
        continue;
      }
      if (oldest == null || m.receivedAt < oldest.receivedAt) {
        oldest = m;
      }
    }
    if (oldest == null) {
      return const [];
    }
    _remove(oldest);
    return [oldest];
  }

  /// [groupId] の住民投稿が上限なら、最も古いものを削除する（C08）。
  List<StoredMessage> _capResidentNotices(int groupId, int now) {
    var n = 0;
    StoredMessage? oldest;
    for (final m in _messages.values) {
      if (m.groupId != groupId ||
          m.isLocal ||
          m.kind != MessageKind.notice ||
          m.envelope.role != SenderRole.resident) {
        continue;
      }
      n++;
      if (oldest == null || m.receivedAt < oldest.receivedAt) {
        oldest = m;
      }
    }
    if (n < kMaxResidentNoticesPerGroup || oldest == null) {
      return const [];
    }
    _remove(oldest);
    return [oldest];
  }

  /// 削除順: 期限切れ(0) → 不透明(1) → 未参加グループ（住民 2 / スタッフ 3 / 公式 4）
  /// → 参加グループ（5 / 6 / 7）→ 自端末発信(9)。同じ段では受信の古い順。
  int _evictionTier(StoredMessage m, int now) {
    if (isExpired(m, now)) {
      return 0;
    }
    if (m.isOpaque) {
      return 1;
    }
    if (m.isLocal) {
      return 9;
    }
    if (m.supersededBy != null || m.staleInfo) {
      // 新しい版がある古い版（中継しない）。
      return 1;
    }
    final base = joinedGroupIds.contains(m.groupId) ? 5 : 2;
    return base + m.envelope.role.code;
  }

  void _remove(StoredMessage m) {
    _messages.remove(m.msgId);
    if (m.isOpaque) {
      _opaqueCount--;
    }
    final target = m.envelope.supersedes;
    if (target != null) {
      for (final index in [_tombstoneTargets, _supersedeTargets, _ackTargets]) {
        final ids = index[target];
        ids?.remove(m.msgId);
        if (ids != null && ids.isEmpty) index.remove(target);
      }
    }
    if (m.kind == MessageKind.groupInfo) {
      _refreshInfoStaleness(m.groupId);
    }
  }

  /// [groupId] の group_info のうち最新以外に [StoredMessage.staleInfo] を立てる。
  void _refreshInfoStaleness(int groupId) {
    final latest = latestGroupInfo(groupId);
    for (final m in _messages.values) {
      if (m.kind == MessageKind.groupInfo && m.groupId == groupId) {
        m.staleInfo = latest != null && !identical(m, latest);
      }
    }
  }

  /// 期限切れを削除する。
  Future<void> purgeExpired(int now) =>
      _transaction((draft) => draft._purgeExpired(now), now: now);

  Future<void> _purgeExpired(int now) async {
    final expired = _messages.values.where((m) => isExpired(m, now)).toList();
    if (expired.isEmpty) {
      return;
    }
    for (final m in expired) {
      _remove(m);
    }
    _dirtyRecords += expired.length;
    await _persistRecords([
      for (final m in expired) _encodeRemove(m.msgId),
    ], forceCompactIf: expired.length >= 50);
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // 検索
  // ---------------------------------------------------------------------------

  static int _newestFirst(StoredMessage a, StoredMessage b) {
    final c = b.envelope.createdAt.compareTo(a.envelope.createdAt);
    if (c != 0) {
      return c;
    }
    final r = b.receivedAt.compareTo(a.receivedAt);
    if (r != 0) {
      return r;
    }
    return a.msgId.compareTo(b.msgId);
  }

  static int _newestReceivedFirst(StoredMessage a, StoredMessage b) {
    final r = b.receivedAt.compareTo(a.receivedAt);
    if (r != 0) {
      return r;
    }
    return _newestFirst(a, b);
  }

  /// 有効な（期限内・hop<64）msg_id を新しい順に最大 [limit] 件。
  List<int> inventory({required int now, int limit = kDefaultInventoryLimit}) {
    final valid = _messages.values.where((m) => _isListable(m, now)).toList()
      ..sort(_newestFirst);
    final n = valid.length < limit ? valid.length : limit;
    return [for (var i = 0; i < n; i++) valid[i].msgId];
  }

  /// [ids] に無い、中継できるメッセージがあるか（同期し直す必要があるかの判定）。
  bool hasRelayableNotIn(Set<int> ids, {required int now}) {
    for (final m in _outgoingSnapshot(now).messages) {
      if (!ids.contains(m.msgId) && _isRelayable(m, now)) {
        return true;
      }
    }
    return false;
  }

  /// 1 回の候補選択中は外部 source を固定し、同じ ID を二重に送らない。
  /// 中継側にもある ID は、取消・空殻を尊重しつつ発信元の原本を使う。
  /// 中継して戻ったコピーの hop や残り時間で原本を送れなくしない。
  ({List<StoredMessage> messages, Set<int> pendingIds}) _outgoingSnapshot(
    int now,
  ) {
    final messages = Map<int, StoredMessage>.of(_messages);
    final pendingIds = <int>{};
    for (final m in pendingOutgoing?.call() ?? const <StoredMessage>[]) {
      if (!m.isLocal ||
          m.kind != MessageKind.ack ||
          m.retracted ||
          !_isRelayable(m, now)) {
        continue;
      }
      final relay = _messages[m.msgId];
      if (relay != null &&
          (relay.retracted ||
              relay.isStub ||
              relay.supersededBy != null ||
              relay.staleInfo)) {
        messages.remove(m.msgId);
        continue;
      }
      pendingIds.add(m.msgId);
      messages[m.msgId] = m;
    }
    return (messages: messages.values.toList(), pendingIds: pendingIds);
  }

  /// 目録を選ぶ。[small]（maxChunk が小さい）なら受信時刻の新しい順に
  /// [kSmallChunkInventoryLimit] 件へ絞り、最古の created_at を返す（C08）。
  InventorySelection inventorySelection({
    required int now,
    bool small = false,
  }) {
    if (!small) {
      return InventorySelection(inventory(now: now));
    }
    final valid = _messages.values.where((m) => _isListable(m, now)).toList()
      ..sort(_newestReceivedFirst);
    if (valid.length <= kSmallChunkInventoryLimit) {
      return InventorySelection([for (final m in valid) m.msgId]);
    }
    final chosen = valid.sublist(0, kSmallChunkInventoryLimit);
    var cutoff = 0xFFFFFFFF;
    for (final m in chosen) {
      if (m.envelope.createdAt < cutoff) {
        cutoff = m.envelope.createdAt;
      }
    }
    return InventorySelection([
      for (final m in chosen) m.msgId,
    ], cutoffCreatedAt: cutoff);
  }

  /// 「受け取りました」が届いている知らせ（kind=help）の msg_id。
  Set<int> _ackedTargets() => {
    for (final id in _ackTargets.keys)
      if (ackFor(id) != null) id,
  };

  /// 送る順の段（小さいほど先、v2.3）。すれ違いが短くても大事なものから渡す。
  ///
  /// 0: SOS（まだ受け取りの返事がないもの）・公式とスタッフの避難情報と注意喚起
  /// 1: 取り消し・受け取りました・group_info（小さく、表示を正すもの）
  /// 2: そのほかの住民の知らせ（無事・在宅避難・困りごと、返事がないもの）
  /// 3: 公式とスタッフの大事なお知らせ（避難所・給水・炊き出し・物資・医療）
  /// 4: そのほかの公式とスタッフのお知らせ・返事を済ませた知らせ
  /// 5: 住民のお知らせ・新しい版の封筒（不透明）
  /// 6: 訓練のお知らせ
  int sendTier(StoredMessage m) => _sendTier(m, _ackedTargets());

  int _sendTier(StoredMessage m, Set<int> acked) {
    if (m.isOpaque) {
      return 5;
    }
    switch (m.kind) {
      case MessageKind.help:
        if (acked.contains(m.msgId)) {
          return 4;
        }
        final info = ReportInfo.decode(m.envelope.help?.ext);
        return info?.type == ReportType.sos ? 0 : 2;
      case MessageKind.notice:
        final NoticeBody? body;
        try {
          body = m.envelope.notice;
        } on EnvelopeFormatException {
          return 5;
        }
        if (body == null) {
          return 5;
        }
        if (isTrainingTitle(body.title)) {
          return 6;
        }
        if (m.envelope.role == SenderRole.resident) {
          return 5;
        }
        switch (m.envelope.category.importance) {
          case NoticeImportance.urgent:
            return 0;
          case NoticeImportance.important:
            return 3;
          case NoticeImportance.normal:
            return 4;
        }
      case MessageKind.tombstone:
      case MessageKind.ack:
      case MessageKind.groupInfo:
        return 1;
      case MessageKind.unknown:
        return 5;
    }
  }

  /// 「自分にあって相手にない」有効なメッセージを送信優先順で返す。
  ///
  /// [peerHas] は相手が持っているか（目録の集合か、要約の判定、v2.3）。
  /// [peerHasConfirmed] があれば、未受渡し返信はこの正確な ID 確認だけで
  /// 省略する。Bloom 一致で送信を止めると、保存確認を取り直せなくなる。
  /// 優先順: [sendTier]、[peerGroups] があればそのグループのもの、role 降順、
  /// created_at 降順。不透明メッセージは [peerRelaysUnknown] のときだけ、
  /// [cutoffCreatedAt] より古い notice は送らない（C08 C13）。[exclude] は先出し済み。
  List<StoredMessage> messagesMissingFrom(
    bool Function(int msgId) peerHas, {
    required int now,
    bool peerRelaysUnknown = false,
    int? cutoffCreatedAt,
    Set<int>? peerGroups,
    Set<int> exclude = const <int>{},
    bool Function(int msgId)? peerHasConfirmed,
  }) {
    final outgoing = _outgoingSnapshot(now);
    final missing = outgoing.messages.where((m) {
      final has =
          outgoing.pendingIds.contains(m.msgId) && peerHasConfirmed != null
          ? peerHasConfirmed(m.msgId)
          : peerHas(m.msgId);
      if (exclude.contains(m.msgId) || has) {
        return false;
      }
      if (!_isRelayable(m, now)) {
        return false;
      }
      if (m.isOpaque && !peerRelaysUnknown) {
        return false;
      }
      if (cutoffCreatedAt != null &&
          (m.kind == MessageKind.notice || m.kind == MessageKind.help) &&
          m.envelope.createdAt < cutoffCreatedAt) {
        return false;
      }
      return true;
    }).toList();
    final acked = _ackedTargets();
    final tiers = <int, int>{
      for (final m in missing) m.msgId: _sendTier(m, acked),
    };
    missing.sort((a, b) {
      final k = tiers[a.msgId]!.compareTo(tiers[b.msgId]!);
      if (k != 0) {
        return k;
      }
      // 小さい返信が中継枠に何千件残っていても、未受渡し分を先に進める。
      // SOS・緊急情報の段 0 は、引き続きすべての返信より先。
      final pendingA = outgoing.pendingIds.contains(a.msgId) ? 0 : 1;
      final pendingB = outgoing.pendingIds.contains(b.msgId) ? 0 : 1;
      if (pendingA != pendingB) return pendingA.compareTo(pendingB);
      if (pendingA == 0) return _oldestPendingFirst(a, b);
      if (peerGroups != null) {
        final ga = peerGroups.contains(a.groupId) ? 0 : 1;
        final gb = peerGroups.contains(b.groupId) ? 0 : 1;
        if (ga != gb) {
          return ga.compareTo(gb);
        }
      }
      final r = b.envelope.role.code.compareTo(a.envelope.role.code);
      if (r != 0) {
        return r;
      }
      return _newestFirst(a, b);
    });
    return missing;
  }

  /// HELLO 直後に先出しする候補（C08、v2.3 で見直し）。すれ違いが一瞬でも
  /// 命に関わるものが先に渡るよう、目録の交換を待たずに送る。それぞれ新しい順:
  ///
  /// 1. SOS（どのグループでも、24 時間以内、まだ受け取りの返事がないもの。中継中の
  ///    ほかの人の SOS を含む）
  /// 2. 公式・スタッフの避難情報と注意喚起（どのグループでも、24 時間以内、訓練を除く）
  /// 3. 参加グループの tombstone（24 時間以内）
  /// 4. 参加グループの最新 group_info
  /// 5. 自分が出した知らせ（24 時間以内、返事がないもの）
  /// 6. 参加グループの ack（24 時間以内）
  /// 7. 参加グループの公式 notice（24 時間以内）
  /// 8. [freshSince] 以降に入ったもの（この相手との前回の同期の後に、書いたもの・
  ///    ほかの端末から受け取ったもの）。種類を問わない。[freshFilter] で絞る
  ///
  /// [skip] は相手がもう持っていると分かっているもの（前回の同期の記録）。
  ///
  /// 8 は短い知らせを速く・確実に渡すため。目録の交換を待たずに済み、目録の要約
  /// （Bloom）の偽陽性で「相手は持っている」と誤って見送られることもない。
  List<StoredMessage> pushCandidates({
    required int now,
    int maxCount = kPushMaxCount,
    Set<int> skip = const <int>{},
    int? freshSince,
    bool Function(StoredMessage m)? freshFilter,
  }) {
    final outgoing = _outgoingSnapshot(now);
    final since = now - kPushWindowSeconds;
    bool recent(StoredMessage m) =>
        (m.isLocal ? m.envelope.createdAt : m.receivedAt) >= since;
    bool ok(StoredMessage m) =>
        !skip.contains(m.msgId) &&
        recent(m) &&
        _isRelayable(m, now) &&
        !m.retracted;
    final acked = _ackedTargets();
    List<StoredMessage> pick(bool Function(StoredMessage m) test) =>
        outgoing.messages.where((m) => ok(m) && test(m)).toList()
          ..sort(_newestFirst);

    final sos = pick(
      (m) =>
          m.kind == MessageKind.help &&
          !acked.contains(m.msgId) &&
          _sendTier(m, acked) == 0,
    );
    final alerts = pick(
      (m) => m.kind == MessageKind.notice && _sendTier(m, acked) == 0,
    );
    final tombstones = pick(
      (m) =>
          m.kind == MessageKind.tombstone && joinedGroupIds.contains(m.groupId),
    );
    final infos = <StoredMessage>[];
    for (final g in joinedGroupIds) {
      final info = latestGroupInfo(g);
      if (info != null &&
          !skip.contains(info.msgId) &&
          _isRelayable(info, now)) {
        infos.add(info);
      }
    }
    final reports = pick(
      (m) =>
          m.kind == MessageKind.help && m.isLocal && !acked.contains(m.msgId),
    );
    final acks =
        pick(
          (m) =>
              m.kind == MessageKind.ack && joinedGroupIds.contains(m.groupId),
        )..sort((a, b) {
          final pa = outgoing.pendingIds.contains(a.msgId) ? 0 : 1;
          final pb = outgoing.pendingIds.contains(b.msgId) ? 0 : 1;
          if (pa != pb) return pa.compareTo(pb);
          return pa == 0 ? _oldestPendingFirst(a, b) : _newestFirst(a, b);
        });
    final officials = pick(
      (m) =>
          m.kind == MessageKind.notice &&
          m.envelope.role == SenderRole.official &&
          joinedGroupIds.contains(m.groupId),
    );
    final fresh = freshSince == null
        ? const <StoredMessage>[]
        : pick(
            (m) =>
                (m.isLocal ? m.envelope.createdAt : m.receivedAt) >=
                    freshSince &&
                (freshFilter == null || freshFilter(m)),
          );
    final out = <StoredMessage>[];
    final seen = <int>{};
    for (final list in [
      sos,
      alerts,
      tombstones,
      infos,
      reports,
      acks,
      officials,
      fresh,
    ]) {
      for (final m in list) {
        if (seen.add(m.msgId)) {
          out.add(m);
          if (out.length >= maxCount) {
            return out;
          }
        }
      }
    }
    return out;
  }

  static int _oldestPendingFirst(StoredMessage a, StoredMessage b) {
    final created = a.envelope.createdAt.compareTo(b.envelope.createdAt);
    return created != 0 ? created : a.msgId.compareTo(b.msgId);
  }

  /// 表示対象の notice（期限内・未取消・未上書き）を新しい順に返す。
  /// [groupIds] を渡すとそのグループだけに絞る。[byReceived] なら届いた時刻の順。
  List<StoredMessage> visibleNotices({
    required int now,
    Set<int>? groupIds,
    bool byReceived = false,
  }) {
    final list =
        _messages.values
            .where(
              (m) =>
                  m.kind == MessageKind.notice &&
                  isDisplayable(m, now) &&
                  (groupIds == null || groupIds.contains(m.groupId)),
            )
            .toList()
          ..sort(byReceived ? _newestReceivedFirst : _newestFirst);
    return list;
  }

  /// 表示対象の困りごと（kind=help）を新しい順に返す（C21）。
  List<StoredMessage> visibleHelpRequests({
    required int now,
    Set<int>? groupIds,
  }) {
    final list =
        _messages.values
            .where(
              (m) =>
                  m.kind == MessageKind.help &&
                  isDisplayable(m, now) &&
                  (groupIds == null || groupIds.contains(m.groupId)),
            )
            .toList()
          ..sort(_newestFirst);
    return list;
  }

  /// [msgId] への「受け取りました」（kind=ack）。なければ null。
  StoredMessage? ackFor(int msgId) {
    StoredMessage? best;
    final target = _messages[msgId];
    for (final id in _ackTargets[msgId] ?? const <int>{}) {
      final m = _messages[id];
      if (m == null ||
          m.envelope.role.code < SenderRole.staff.code ||
          (target != null && m.groupId != target.groupId)) {
        continue;
      }
      if (best == null || _newestFirst(m, best) < 0) {
        best = m;
      }
    }
    return best;
  }

  /// [groupId] の最新の group_info（世代 → created_at の順で新しいもの）。
  StoredMessage? latestGroupInfo(int groupId) {
    StoredMessage? best;
    GroupInfoBody? bestBody;
    for (final m in _messages.values) {
      if (m.kind != MessageKind.groupInfo ||
          m.groupId != groupId ||
          m.isOpaque) {
        continue;
      }
      final GroupInfoBody body;
      try {
        body = GroupInfoBody.decode(m.envelope.bodyPlain);
      } on EnvelopeFormatException {
        continue;
      }
      if (best == null || bestBody == null) {
        best = m;
        bestBody = body;
        continue;
      }
      if (body.generation != bestBody.generation) {
        if (body.generation > bestBody.generation) {
          best = m;
          bestBody = body;
        }
        continue;
      }
      if (_newestFirst(m, best) < 0) {
        best = m;
        bestBody = body;
      }
    }
    return best;
  }

  /// 参加していないグループの group_info を、最後に受け取った時刻の新しい順に
  /// 最大 [limit] 件（C22）。
  List<StoredMessage> unjoinedGroupInfos({required int now, int limit = 3}) {
    final byGroup = <int, StoredMessage>{};
    for (final m in _messages.values) {
      if (m.kind != MessageKind.groupInfo ||
          m.isOpaque ||
          joinedGroupIds.contains(m.groupId) ||
          isExpired(m, now)) {
        continue;
      }
      final cur = byGroup[m.groupId];
      if (cur == null || m.receivedAt > cur.receivedAt) {
        byGroup[m.groupId] = m;
      }
    }
    final list = byGroup.values.toList()..sort(_newestReceivedFirst);
    return list.length > limit ? list.sublist(0, limit) : list;
  }

  /// 未読の表示対象 notice の数。
  int unreadCount({required int now, Set<int>? groupIds}) =>
      visibleNotices(now: now, groupIds: groupIds).where((m) => !m.read).length;

  Future<void> markRead(int msgId) => markAllRead({msgId});

  Future<void> markAllRead(Set<int> msgIds) {
    final ids = Set<int>.of(msgIds);
    return _transaction((draft) => draft._markAllRead(ids));
  }

  Future<void> _markAllRead(Set<int> msgIds) async {
    final changed = <StoredMessage>[];
    for (final id in msgIds) {
      final m = _messages[id];
      if (m != null && !m.read) {
        m.read = true;
        changed.add(m);
      }
    }
    if (changed.isEmpty) {
      return;
    }
    _dirtyRecords += changed.length;
    await _persistRecords([for (final m in changed) _encodeUpdate(m)]);
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // 永続化
  // ---------------------------------------------------------------------------

  /// 判定・変更・保存を一つずつ実行する。I/O だけの直列化では、保存前の
  /// データが別セッションの目録に出たり、失敗した変更が残ってしまう。
  Future<T> _transaction<T>(
    Future<T> Function(MessageStore draft) action, {
    int now = 0,
  }) {
    final next = _mutations.then((_) async {
      final staged = _StagedStoreBackend();
      final draft = MessageStore(staged, maxMessages: maxMessages)
        ..joinedGroupIds = Set.of(joinedGroupIds)
        ..officialGroupIds = Set.of(officialGroupIds)
        .._version = _version
        .._opaqueCount = _opaqueCount
        .._dirtyRecords = _dirtyRecords;
      draft._messages.addAll({
        for (final m in _messages.values) m.msgId: m.copy(),
      });
      void copyIndex(Map<int, Set<int>> from, Map<int, Set<int>> to) {
        to.addAll({
          for (final entry in from.entries) entry.key: Set.of(entry.value),
        });
      }

      copyIndex(_tombstoneTargets, draft._tombstoneTargets);
      copyIndex(_supersedeTargets, draft._supersedeTargets);
      copyIndex(_ackTargets, draft._ackTargets);
      try {
        final result = await action(draft);
        if (!staged.changed) return result;
        if (draft._additions.isNotEmpty) {
          await beforeCommit?.call(
            draft,
            List.unmodifiable(draft._additions),
            now,
          );
        }
        // 直前の追記が途中まで書けていた可能性がある。公開済み状態へ戻して
        // から次の変更を保存し、失敗した追加を後続の保存に混ぜない。
        if (_needsRepair) {
          await _backend.rewrite(_snapshotRecords());
          _needsRepair = false;
        }
        try {
          await staged.commit(_backend);
        } on Object {
          _needsRepair = true;
          rethrow;
        }
        // 既に詳細画面などが参照している StoredMessage の同一性は保つ。
        for (final entry in draft._messages.entries) {
          final old = _messages[entry.key];
          if (old == null) continue;
          final value = entry.value;
          old
            .._envelope = value._envelope
            .._wireCache = value._wireCache
            ..read = value.read
            ..supersededBy = value.supersededBy
            ..retracted = value.retracted
            ..retractedByOfficial = value.retractedByOfficial
            ..retainUntil = value.retainUntil
            ..staleInfo = value.staleInfo;
          draft._messages[entry.key] = old;
        }
        _messages
          ..clear()
          ..addAll(draft._messages);
        _tombstoneTargets
          ..clear()
          ..addAll(draft._tombstoneTargets);
        _supersedeTargets
          ..clear()
          ..addAll(draft._supersedeTargets);
        _ackTargets
          ..clear()
          ..addAll(draft._ackTargets);
        _version = draft._version;
        _opaqueCount = draft._opaqueCount;
        _dirtyRecords = draft._dirtyRecords;
        lastStorageError = null;
        notifyListeners();
        return result;
      } on Object catch (e) {
        lastStorageError = e is StoreCapacityException
            ? e.message
            : '情報を 保存できませんでした。端末の 空き容量を 確かめてください。';
        notifyListeners();
        rethrow;
      }
    });
    _mutations = next.then((_) {}, onError: (Object _) {});
    return next;
  }

  Future<void> _persistRecords(
    List<Uint8List> records, {
    bool forceCompactIf = false,
  }) {
    final compact = forceCompactIf || _dirtyRecords > _compactThreshold;
    return _enqueueIo(() async {
      if (compact) {
        _dirtyRecords = 0;
        await _backend.rewrite(_snapshotRecords());
      } else if (records.length == 1) {
        await _backend.append(records.single);
      } else if (records.isNotEmpty) {
        await _backend.appendAll(records);
      }
    });
  }

  Future<void> _compact() => _enqueueIo(() async {
    _dirtyRecords = 0;
    await _backend.rewrite(_snapshotRecords());
  });

  Future<void> _enqueueIo(Future<void> Function() op) {
    final next = _io.then((_) => op());
    _io = next.then((_) {}, onError: (_) {});
    return next;
  }

  List<Uint8List> _snapshotRecords() => [
    for (final m in _messages.values) _encodeAdd(m),
  ];

  // --- レコード形式 ---------------------------------------------------------
  //
  // u8 recordVersion(=1) ‖ u8 type ‖ 本体
  //   type 0 (add):    u32 receivedAt ‖ u8 flags ‖ [u64 supersededBy]
  //                    ‖ [u32 retainUntil] ‖ u16 len ‖ envelope
  //   type 1 (update): u64 msgId ‖ u8 flags ‖ [u64 supersededBy] ‖ [u32 retainUntil]
  //   type 2 (remove): u64 msgId
  // flags: bit0 isLocal, bit1 read, bit2 retracted, bit3 supersededBy あり,
  //        bit4 retainUntil あり, bit5 空殻（envelope はヘッダだけ）,
  //        bit6 公式による取り消し

  static const int _recordVersion = 1;
  static const int _flagLocal = 0x01;
  static const int _flagRead = 0x02;
  static const int _flagRetracted = 0x04;
  static const int _flagSuperseded = 0x08;
  static const int _flagRetain = 0x10;
  static const int _flagStub = 0x20;
  static const int _flagOfficialRetract = 0x40;

  static int _flagsOf(StoredMessage m) =>
      (m.isLocal ? _flagLocal : 0) |
      (m.read ? _flagRead : 0) |
      (m.retracted ? _flagRetracted : 0) |
      (m.supersededBy != null ? _flagSuperseded : 0) |
      (m.retainUntil != null ? _flagRetain : 0) |
      (m.isStub ? _flagStub : 0) |
      (m.retractedByOfficial ? _flagOfficialRetract : 0);

  /// flags に応じた可変部（supersededBy / retainUntil）を書き、次の offset を返す。
  static int _writeOptional(ByteData view, int offset, StoredMessage m) {
    final superseded = m.supersededBy;
    if (superseded != null) {
      view.setInt64(offset, superseded, Endian.little);
      offset += 8;
    }
    final retain = m.retainUntil;
    if (retain != null) {
      view.setUint32(offset, retain.clamp(0, 0xFFFFFFFF), Endian.little);
      offset += 4;
    }
    return offset;
  }

  static int _optionalLength(StoredMessage m) =>
      (m.supersededBy != null ? 8 : 0) + (m.retainUntil != null ? 4 : 0);

  static Uint8List _encodeAdd(StoredMessage m) {
    final env = m.wireBytes;
    final out = Uint8List(2 + 4 + 1 + _optionalLength(m) + 2 + env.length);
    final view = ByteData.sublistView(out);
    out[0] = _recordVersion;
    out[1] = _RecordType.add.index;
    view.setUint32(2, m.receivedAt, Endian.little);
    out[6] = _flagsOf(m);
    var off = _writeOptional(view, 7, m);
    view.setUint16(off, env.length, Endian.little);
    off += 2;
    out.setRange(off, off + env.length, env);
    return out;
  }

  static Uint8List _encodeUpdate(StoredMessage m) {
    final out = Uint8List(2 + 8 + 1 + _optionalLength(m));
    final view = ByteData.sublistView(out);
    out[0] = _recordVersion;
    out[1] = _RecordType.update.index;
    view.setInt64(2, m.msgId, Endian.little);
    out[10] = _flagsOf(m) & ~_flagLocal & ~_flagStub;
    _writeOptional(view, 11, m);
    return out;
  }

  static Uint8List _encodeRemove(int msgId) {
    final out = Uint8List(2 + 8);
    out[0] = _recordVersion;
    out[1] = _RecordType.remove.index;
    ByteData.sublistView(out).setInt64(2, msgId, Endian.little);
    return out;
  }

  /// レコードを in-memory 状態に適用する（読み込み時）。
  _RecordType _applyRecord(Uint8List record) {
    if (record.length < 2 || record[0] != _recordVersion) {
      throw const FormatException('不明なレコード形式');
    }
    final type = _RecordType.values[record[1]];
    final view = ByteData.sublistView(record);
    switch (type) {
      case _RecordType.add:
        final receivedAt = view.getUint32(2, Endian.little);
        final flags = record[6];
        var off = 7;
        int? supersededBy;
        if ((flags & _flagSuperseded) != 0) {
          supersededBy = view.getInt64(off, Endian.little);
          off += 8;
        }
        int? retainUntil;
        if ((flags & _flagRetain) != 0) {
          retainUntil = view.getUint32(off, Endian.little);
          off += 4;
        }
        final len = view.getUint16(off, Endian.little);
        off += 2;
        if (record.length - off != len) {
          throw const FormatException('封筒長が一致しません');
        }
        final bytes = Uint8List.sublistView(record, off);
        final env = (flags & _flagStub) != 0
            ? Envelope.decodeStub(bytes)
            : Envelope.decode(bytes);
        final m = StoredMessage(
          envelope: env,
          receivedAt: receivedAt,
          isLocal: (flags & _flagLocal) != 0,
          read: (flags & _flagRead) != 0,
          supersededBy: supersededBy,
          retracted: (flags & _flagRetracted) != 0,
          retractedByOfficial: (flags & _flagOfficialRetract) != 0,
          retainUntil: retainUntil,
        );
        if (!env.isStub) {
          m._wireCache = Uint8List.fromList(bytes);
        }
        _messages[env.msgId] = m;
      case _RecordType.update:
        final msgId = view.getInt64(2, Endian.little);
        final flags = record[10];
        var off = 11;
        int? supersededBy;
        if ((flags & _flagSuperseded) != 0) {
          supersededBy = view.getInt64(off, Endian.little);
          off += 8;
        }
        int? retainUntil;
        if ((flags & _flagRetain) != 0) {
          retainUntil = view.getUint32(off, Endian.little);
          off += 4;
        }
        final m = _messages[msgId];
        if (m != null) {
          m.read = (flags & _flagRead) != 0;
          m.retracted = (flags & _flagRetracted) != 0;
          m.retractedByOfficial = (flags & _flagOfficialRetract) != 0;
          m.supersededBy = supersededBy;
          m.retainUntil = retainUntil;
        }
      case _RecordType.remove:
        final msgId = view.getInt64(2, Endian.little);
        final m = _messages[msgId];
        if (m != null) {
          _messages.remove(msgId);
        }
    }
    return type;
  }
}

enum _RecordType { add, update, remove }

/// 作業コピーの変更をまとめ、公開前に実バックエンドへ一度だけ書く。
class _StagedStoreBackend implements StoreBackend {
  final List<Uint8List> _append = [];
  List<Uint8List>? _replacement;
  bool get changed => _replacement != null || _append.isNotEmpty;

  @override
  Future<List<Uint8List>> readAll() async => throw StateError('作業用ストアは読み込めません');
  @override
  Future<void> append(Uint8List record) async => _append.add(record);
  @override
  Future<void> appendAll(List<Uint8List> records) async =>
      _append.addAll(records);
  @override
  Future<void> rewrite(List<Uint8List> records) async {
    _replacement = records;
    _append.clear();
  }

  Future<void> commit(StoreBackend backend) async {
    final replacement = _replacement;
    if (replacement != null) {
      await backend.rewrite([...replacement, ..._append]);
    } else if (_append.length == 1) {
      await backend.append(_append.single);
    } else if (_append.isNotEmpty) {
      await backend.appendAll(_append);
    }
  }
}
