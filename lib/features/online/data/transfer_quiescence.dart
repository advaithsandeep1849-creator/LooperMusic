import 'dart:async';
import 'dart:io';

/// Unforgeable proof produced only by [TransferQuiescenceSession.quiesce]
/// after stream cancellation, transfer-loop exit, sink flush, sink close, and
/// `sink.done` completion have all succeeded.
class TransferQuiescenceProof {
  TransferQuiescenceProof._({
    required this.jobId,
    required this.workerId,
    required this.claimEpoch,
  });

  final String jobId;
  final String workerId;
  final int claimEpoch;
  bool _consumed = false;

  bool get isVerified => !_consumed;
  bool get isConsumed => _consumed;

  void markConsumed() {
    _consumed = true;
  }
}

/// Sink abstraction used by [TransferQuiescenceSession] (wraps [IOSink] in
/// production and allows deterministic flush/close/hang tests).
abstract interface class QuiescentSink {
  void add(List<int> data);
  Future<void> flush();
  Future<void> close();
  Future<void> get done;
}

class IoSinkQuiescentAdapter implements QuiescentSink {
  IoSinkQuiescentAdapter(this._sink);

  final IOSink _sink;

  @override
  void add(List<int> data) => _sink.add(data);

  @override
  Future<void> flush() => _sink.flush();

  @override
  Future<void> close() => _sink.close();

  @override
  Future<void> get done => _sink.done;
}

/// Enforces the approved 6-step transfer quiescence sequence:
/// 1. Prevent any further `sink.add()` calls.
/// 2. Cancel HTTP stream subscription and close per-job [HttpClient].
/// 3. Await transfer-loop completion.
/// 4. Await `sink.flush()`.
/// 5. Await `sink.close()`.
/// 6. Await `sink.done`.
class TransferQuiescenceSession {
  TransferQuiescenceSession({
    required this.jobId,
    required this.workerId,
    required this.claimEpoch,
    required QuiescentSink sink,
    StreamSubscription<List<int>>? subscription,
    HttpClient? httpClient,
    Future<void>? transferLoopDone,
  }) : _sink = sink,
       _subscription = subscription,
       _httpClient = httpClient,
       _transferLoopDone = transferLoopDone ?? Future<void>.value();

  final String jobId;
  final String workerId;
  final int claimEpoch;
  final QuiescentSink _sink;
  final StreamSubscription<List<int>>? _subscription;
  final HttpClient? _httpClient;
  final Future<void> _transferLoopDone;

  bool _closing = false;
  bool _poisoned = false;
  bool _quiesced = false;

  bool get isPoisoned => _poisoned;
  bool get isQuiesced => _quiesced;

  /// Writes [bytes] only if shutdown has not begun and the session is not
  /// poisoned/quiesced. Throws [StateError] if called after cancellation/close.
  void writeChunk(List<int> bytes) {
    if (_closing || _poisoned || _quiesced) {
      throw StateError(
        'Cannot write chunk after transfer quiescence started for $jobId',
      );
    }
    _sink.add(bytes);
  }

  /// Executes the bounded quiescence sequence and returns a
  /// [TransferQuiescenceProof] iff every step succeeds. On any error or timeout,
  /// marks the session poisoned and returns `null`.
  Future<TransferQuiescenceProof?> quiesce({
    Duration stepTimeout = const Duration(seconds: 5),
  }) async {
    if (_poisoned || _quiesced) return null;

    _closing = true;
    try {
      if (_subscription != null) {
        await _subscription.cancel().timeout(stepTimeout);
      }
      _httpClient?.close(force: true);
      await _transferLoopDone.timeout(stepTimeout);
      await _sink.flush().timeout(stepTimeout);
      await _sink.close().timeout(stepTimeout);
      await _sink.done.timeout(stepTimeout);
      _quiesced = true;
      return TransferQuiescenceProof._(
        jobId: jobId,
        workerId: workerId,
        claimEpoch: claimEpoch,
      );
    } catch (_) {
      _poisoned = true;
      return null;
    }
  }
}
