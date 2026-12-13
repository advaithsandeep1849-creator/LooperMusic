import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:looper_player/core/services/storage/local_json_store.dart';
import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/online/data/innertube.dart';

enum SyncWriteKind {
  like,
  dislike,
  removelike,
  history,
  subscribe,
  unsubscribe,
  savePlaylist,
  unsavePlaylist,
  playlistAdd,
  playlistRemove,
  feedback,
}

class PendingWrite {
  PendingWrite({
    required this.id,
    required this.accountKey,
    required this.kind,
    required this.args,
    required this.createdAt,
    this.attempts = 0,
    DateTime? nextAttemptAt,
  }) : nextAttemptAt = nextAttemptAt ?? createdAt;

  final String id;
  final String accountKey;
  final SyncWriteKind kind;
  final Map<String, Object?> args;
  final DateTime createdAt;
  int attempts;
  DateTime nextAttemptAt;

  Map<String, dynamic> toJson() => {
    'id': id,
    'ak': accountKey,
    'k': kind.name,
    'a': args,
    'at': createdAt.millisecondsSinceEpoch,
    'n': attempts,
    'nx': nextAttemptAt.millisecondsSinceEpoch,
  };

  static PendingWrite? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final ak = raw['ak'];
    final kName = raw['k'];
    final atMs = raw['at'];
    if (id is! String || ak is! String || kName is! String || atMs is! int) {
      return null;
    }
    final kind = SyncWriteKind.values.where((e) => e.name == kName).firstOrNull;
    if (kind == null) return null;
    final args = raw['a'] is Map
        ? Map<String, Object?>.from(raw['a'] as Map)
        : <String, Object?>{};
    final nxMs = raw['nx'] is int ? raw['nx'] as int : atMs;
    return PendingWrite(
      id: id,
      accountKey: ak,
      kind: kind,
      args: args,
      createdAt: DateTime.fromMillisecondsSinceEpoch(atMs),
      attempts: raw['n'] as int? ?? 0,
      nextAttemptAt: DateTime.fromMillisecondsSinceEpoch(nxMs),
    );
  }
}

/// Persistent write queue for YouTube Music account mutations.
/// Writes are persisted before sending and retried with exponential backoff
/// if offline or rate-limited. A 401 pauses draining without losing writes.
class SyncQueue {
  SyncQueue._();
  static final instance = SyncQueue._();

  static const _tag = 'SyncQueue';
  static const _storeKey = 'ytm_sync_queue_v1';
  static const _maxAge = Duration(days: 7);
  static const _backoff = [
    Duration(seconds: 5),
    Duration(seconds: 30),
    Duration(minutes: 2),
    Duration(minutes: 10),
    Duration(hours: 1),
  ];

  final ValueNotifier<int> pendingCount = ValueNotifier<int>(0);
  final List<PendingWrite> _items = [];
  bool _loaded = false;
  bool _draining = false;
  bool _pausedForAuth = false;
  Timer? _retryTimer;
  Timer? _debounceTimer;
  int _seq = 0;

  /// Pluggable executor so tests can inspect/intercept writes without HTTP.
  Future<void> Function(PendingWrite write)? executor;

  @visibleForTesting
  DateTime Function() clock = DateTime.now;

  List<PendingWrite> get items => List.unmodifiable(_items);
  bool get pausedForAuth => _pausedForAuth;

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final raw = await LocalJsonStore.read(_storeKey);
    if (raw is List) {
      _items
        ..clear()
        ..addAll(raw.map(PendingWrite.fromJson).whereType<PendingWrite>());
    }
    _pruneExpired();
    pendingCount.value = _items.length;
  }

  Future<void> _save() async {
    pendingCount.value = _items.length;
    await LocalJsonStore.write(_storeKey, [
      for (final item in _items) item.toJson(),
    ]);
  }

  void _pruneExpired() {
    final now = clock();
    _items.removeWhere((w) => now.difference(w.createdAt) > _maxAge);
  }

  Future<void> enqueue(
    SyncWriteKind kind,
    Map<String, Object?> args, {
    String accountKey = 'default',
    bool drainSoon = true,
  }) async {
    await load();
    final now = clock();
    _collapse(kind, args, accountKey);
    _items.add(
      PendingWrite(
        id: '${now.microsecondsSinceEpoch}_${_seq++}',
        accountKey: accountKey,
        kind: kind,
        args: args,
        createdAt: now,
      ),
    );
    await _save();

    if (drainSoon) {
      _debounceTimer?.cancel();
      _debounceTimer = Timer(const Duration(seconds: 1), () {
        unawaited(drain());
      });
    }
  }

  void _collapse(
    SyncWriteKind kind,
    Map<String, Object?> args,
    String accountKey,
  ) {
    bool sameAccount(PendingWrite w) => w.accountKey == accountKey;

    if (kind == SyncWriteKind.like ||
        kind == SyncWriteKind.dislike ||
        kind == SyncWriteKind.removelike) {
      final videoId = args['videoId'];
      _items.removeWhere(
        (w) =>
            sameAccount(w) &&
            (w.kind == SyncWriteKind.like ||
                w.kind == SyncWriteKind.dislike ||
                w.kind == SyncWriteKind.removelike) &&
            w.args['videoId'] == videoId,
      );
      return;
    }

    if (kind == SyncWriteKind.subscribe || kind == SyncWriteKind.unsubscribe) {
      final channelId = args['channelId'];
      _items.removeWhere(
        (w) =>
            sameAccount(w) &&
            (w.kind == SyncWriteKind.subscribe ||
                w.kind == SyncWriteKind.unsubscribe) &&
            w.args['channelId'] == channelId,
      );
      return;
    }

    if (kind == SyncWriteKind.savePlaylist ||
        kind == SyncWriteKind.unsavePlaylist) {
      final playlistId = args['playlistId'];
      _items.removeWhere(
        (w) =>
            sameAccount(w) &&
            (w.kind == SyncWriteKind.savePlaylist ||
                w.kind == SyncWriteKind.unsavePlaylist) &&
            w.args['playlistId'] == playlistId,
      );
      return;
    }

    if (kind == SyncWriteKind.feedback) {
      final token = args['feedbackToken'];
      _items.removeWhere(
        (w) =>
            sameAccount(w) &&
            w.kind == SyncWriteKind.feedback &&
            w.args['feedbackToken'] == token,
      );
    }
  }

  /// Resumes draining after sign-in or token refresh.
  Future<void> onSessionReady() async {
    _pausedForAuth = false;
    await drain(force: true);
  }

  Future<void> drain({bool force = false}) async {
    await load();
    if (_draining || _items.isEmpty) return;
    if (_pausedForAuth && !force) return;
    if (!force && InnerTube.instance.onHold) return;
    final exec = executor;
    if (exec == null) return;

    _draining = true;
    _retryTimer?.cancel();
    var changed = false;

    try {
      final before = _items.length;
      _pruneExpired();
      if (_items.length != before) changed = true;

      while (_items.isNotEmpty) {
        final now = clock();
        final idx = _items.indexWhere(
          (w) => force || !w.nextAttemptAt.isAfter(now),
        );
        if (idx == -1) break;

        final item = _items[idx];
        try {
          await exec(item);
          _items.removeAt(idx);
          _pausedForAuth = false;
          changed = true;
        } on InnerTubeException catch (e) {
          if (e.status == 401) {
            _pausedForAuth = true;
            LoggerHelper.write('$_tag: paused on 401 for ${item.kind.name}');
            break;
          }
          if (e.status == 400 || e.status == 403 || e.status == 404) {
            // Unrecoverable payload/target (e.g. deleted playlist): drop so it
            // does not block newer writes.
            _items.removeAt(idx);
            changed = true;
            LoggerHelper.write(
              '$_tag: dropped unrecoverable ${item.kind.name} (${e.status})',
            );
            continue;
          }
          _scheduleRetry(item, now);
          changed = true;
          break;
        } catch (e) {
          _scheduleRetry(item, now);
          changed = true;
          LoggerHelper.write('$_tag: transient failure ${item.kind.name}', e);
          break;
        }
      }
    } finally {
      if (changed) await _save();
      _draining = false;
      _armNextTimer();
    }
  }

  void _scheduleRetry(PendingWrite item, DateTime now) {
    final delay = _backoff[item.attempts.clamp(0, _backoff.length - 1)];
    item.attempts++;
    item.nextAttemptAt = now.add(delay);
  }

  void _armNextTimer() {
    _retryTimer?.cancel();
    if (_items.isEmpty || _pausedForAuth) return;
    final now = clock();
    DateTime? soonest;
    for (final w in _items) {
      if (soonest == null || w.nextAttemptAt.isBefore(soonest)) {
        soonest = w.nextAttemptAt;
      }
    }
    if (soonest == null) return;
    final wait = soonest.difference(now);
    _retryTimer = Timer(
      wait.isNegative ? const Duration(seconds: 5) : wait,
      () => unawaited(drain()),
    );
  }

  Future<void> clear() async {
    _debounceTimer?.cancel();
    _retryTimer?.cancel();
    _items.clear();
    _pausedForAuth = false;
    _loaded = true;
    await _save();
  }

  @visibleForTesting
  void resetForTesting({bool clearStorage = false}) {
    _debounceTimer?.cancel();
    _retryTimer?.cancel();
    _items.clear();
    _loaded = !clearStorage;
    _draining = false;
    _pausedForAuth = false;
    pendingCount.value = 0;
    executor = null;
    clock = DateTime.now;
  }
}
