import '../core/address.dart';
import 'file_offer.dart';

import 'package:path/path.dart' as p;

class TransferUpdate {
  final String operationId;
  final String deviceId;
  final String direction;
  final String status;
  final int progress;
  final int currentSize;
  final int totalSize;
  final String? fileName;
  final int fileCount;
  final String? savePath;
  final String? error;
  final double? speed;

  const TransferUpdate({
    required this.operationId,
    required this.deviceId,
    required this.direction,
    required this.status,
    required this.progress,
    required this.currentSize,
    required this.totalSize,
    this.fileName,
    required this.fileCount,
    this.savePath,
    this.error,
    this.speed,
  });

  Map<String, dynamic> toJson() => {
    'operationId': operationId,
    'deviceId': deviceId,
    'direction': direction,
    'status': status,
    'progress': progress,
    'currentSize': currentSize,
    'totalSize': totalSize,
    'fileCount': fileCount,
    if (fileName != null) 'fileName': fileName,
    if (savePath != null) 'savePath': savePath,
    if (error != null) 'error': error,
    if (speed != null) 'speed': speed,
  };
}

typedef ProgressSink = void Function(TransferUpdate update);

class CancelToken {
  bool cancelled = false;
  void cancel() => cancelled = true;
}

class _PendingJob {
  final String operationId;
  final String deviceId;
  final HostPort target;
  final List<String> paths;
  final CancelToken cancelToken;
  final ProgressSink sink;

  _PendingJob({
    required this.operationId,
    required this.deviceId,
    required this.target,
    required this.paths,
    required this.cancelToken,
    required this.sink,
  });
}

class ShareRequest {
  final String operationId;
  final String deviceId;
  final HostPort target;
  final ShareOffer offer;
  final CancelToken cancelToken;
  final ProgressSink sink;
  final DateTime Function() _now;
  bool finished = false;
  DateTime lastProgress;
  int sent = 0;
  int _speedBytes = 0;
  DateTime? _speedTime;
  double _speed = 0;

  ShareRequest({
    required this.operationId,
    required this.deviceId,
    required this.target,
    required this.offer,
    required this.cancelToken,
    required this.sink,
    required DateTime Function() now,
  }) : _now = now,
       lastProgress = now().subtract(const Duration(seconds: 1));

  bool get exists => !cancelToken.cancelled;
  bool get isCancelled => cancelToken.cancelled;
  int get total => offer.totalSize;

  String? get firstName => offer.files.isEmpty ? null : offer.files.first.name;

  void _updateSpeed(DateTime now, int sentBytes) {
    final lastTime = _speedTime;
    if (lastTime == null) {
      _speedTime = now;
      _speedBytes = sentBytes;
      return;
    }
    final elapsedUs = now.difference(lastTime).inMicroseconds;
    if (elapsedUs <= 0 || sentBytes < _speedBytes) return;
    final instant = (sentBytes - _speedBytes) * 1000000 / elapsedUs;
    _speed = _speed == 0 ? instant : _speed * 0.55 + instant * 0.45;
    _speedTime = now;
    _speedBytes = sentBytes;
  }

  void status(String stateName, int sentBytes) {
    sent = sentBytes;
    final now = _now();
    if (stateName == 'sending') {
      final sinceLast = now.difference(lastProgress).inMilliseconds;
      if (sinceLast < 100 && sentBytes < total) return;
      _updateSpeed(now, sentBytes);
    }
    lastProgress = now;
    final totalSize = total;
    var pct = totalSize == 0
        ? (stateName == 'completed' ? 100 : 0)
        : ((sentBytes * 100) ~/ totalSize).clamp(0, 100);
    // Do not report 100% until the phone confirms the saved stream and sends
    // its completion frame, so sender and receiver finish together.
    if (stateName == 'sending' && pct >= 100) pct = 99;
    final mapped = switch (stateName) {
      'connecting' || 'pending' => 'pending',
      'waiting' => 'waitingPeerConfirm',
      'sending' => 'running',
      'completed' => 'completed',
      'rejected' => 'rejected',
      'cancelled' => 'cancelled',
      _ => 'failed',
    };
    sink(
      TransferUpdate(
        operationId: operationId,
        deviceId: deviceId,
        direction: 'send',
        status: mapped,
        progress: pct,
        currentSize: sentBytes,
        totalSize: totalSize,
        fileName: firstName,
        fileCount: offer.files.length,
        speed: stateName == 'sending' ? _speed : null,
      ),
    );
  }

  void fail(String message) {
    if (finished) return;
    finished = true;
    final status = isCancelled
        ? 'cancelled'
        : (message.contains('declined') || message.contains('拒绝')
              ? 'rejected'
              : 'failed');
    sink(
      TransferUpdate(
        operationId: operationId,
        deviceId: deviceId,
        direction: 'send',
        status: status,
        progress: 0,
        currentSize: sent,
        totalSize: total,
        fileName: firstName,
        fileCount: offer.files.length,
        error: status == 'cancelled' ? null : message,
      ),
    );
  }

  void complete() {
    if (finished) return;
    finished = true;
    final totalSize = total;
    sent = totalSize;
    sink(
      TransferUpdate(
        operationId: operationId,
        deviceId: deviceId,
        direction: 'send',
        status: 'completed',
        progress: 100,
        currentSize: totalSize,
        totalSize: totalSize,
        fileName: firstName,
        fileCount: offer.files.length,
      ),
    );
  }
}

class ShareQueue {
  final DateTime Function() _now;
  final List<_PendingJob> _jobs = [];
  final Map<String, CancelToken> _cancels = {};
  final Map<HostPort, bool> _connected = {};

  ShareQueue({DateTime Function()? now}) : _now = now ?? DateTime.now;

  void setConnected(HostPort addr, bool connected) {
    _connected[addr] = connected;
  }

  bool isConnected(HostPort addr) => _connected[addr] ?? false;

  CancelToken enqueue({
    required String operationId,
    required String deviceId,
    required HostPort target,
    required List<String> paths,
    required ProgressSink sink,
  }) {
    final token = CancelToken();
    _cancels[operationId] = token;
    _jobs.add(
      _PendingJob(
        operationId: operationId,
        deviceId: deviceId,
        target: target,
        paths: paths,
        cancelToken: token,
        sink: sink,
      ),
    );
    return token;
  }

  bool cancel(String operationId) {
    final token = _cancels[operationId];
    if (token == null) return false;
    token.cancel();
    _jobs.removeWhere((j) => j.operationId == operationId);
    return true;
  }

  void failPending(HostPort target, String reason) {
    final remaining = <_PendingJob>[];
    for (final job in List<_PendingJob>.of(_jobs)) {
      if (job.target == target) {
        _cancels.remove(job.operationId);
        job.sink(
          TransferUpdate(
            operationId: job.operationId,
            deviceId: job.deviceId,
            direction: 'send',
            status: 'failed',
            progress: 0,
            currentSize: 0,
            totalSize: 0,
            fileName: job.paths.isEmpty ? null : p.basename(job.paths.first),
            fileCount: job.paths.length,
            error: reason,
          ),
        );
      } else {
        remaining.add(job);
      }
    }
    _jobs
      ..clear()
      ..addAll(remaining);
  }

  Future<ShareRequest?> nextFor(HostPort target) async {
    final idx = _jobs.indexWhere((j) => j.target == target);
    if (idx < 0) return null;
    final job = _jobs.removeAt(idx);
    if (job.cancelToken.cancelled) return null;
    final ShareOffer offer;
    try {
      offer = await ShareOffer.openForShare(job.paths);
    } catch (e) {
      job.sink(
        TransferUpdate(
          operationId: job.operationId,
          deviceId: job.deviceId,
          direction: 'send',
          status: 'failed',
          progress: 0,
          currentSize: 0,
          totalSize: 0,
          fileCount: 0,
          error: e.toString(),
        ),
      );
      return null;
    }
    final request = ShareRequest(
      operationId: job.operationId,
      deviceId: job.deviceId,
      target: job.target,
      offer: offer,
      cancelToken: job.cancelToken,
      sink: job.sink,
      now: _now,
    );
    request.status('pending', 0);
    return request;
  }

  void cleanupCancel(String operationId) {
    _cancels.remove(operationId);
  }
}
