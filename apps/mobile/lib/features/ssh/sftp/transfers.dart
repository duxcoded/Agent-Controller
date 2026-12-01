import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../engine/sftp.dart';

/// The phone side of SFTP: the system file pickers (Storage Access
/// Framework), so the app needs no storage permission. Files move as
/// streams through the app's cache, never whole in memory.
abstract interface class LocalFiles {
  /// Lets the user pick a file; returns a cache copy, or null if cancelled.
  Future<({File file, String name, int size})?> pick();
  /// Lets the user choose where to save [file] (from [downloadDir]); the
  /// cache copy is removed either way. False if cancelled.
  Future<bool> save(File file, String name);
  Future<Directory> downloadDir();
  Future<void> discard(File upload);
}

class AndroidLocalFiles implements LocalFiles {
  const AndroidLocalFiles();
  static const _ch = MethodChannel('vn.inviv.pyggsync/files');

  @override
  Future<({File file, String name, int size})?> pick() async {
    final r = await _ch.invokeMapMethod<String, Object?>('pick');
    if (r == null) return null;
    return (file: File(r['path']! as String), name: r['name']! as String, size: (r['size']! as num).toInt());
  }

  @override
  Future<bool> save(File file, String name) async => await _ch.invokeMethod<bool>('save', {'path': file.path, 'name': name}) ?? false;

  @override
  Future<Directory> downloadDir() async => Directory((await _ch.invokeMethod<String>('downloadDir'))!);

  @override
  Future<void> discard(File upload) => _ch.invokeMethod<bool>('discard', {'path': upload.path});
}

enum TransferState { running, done, failed, cancelled }

class Transfer {
  Transfer({required this.id, required this.name, required this.upload, required this.total});
  final int id;
  final String name;
  final bool upload;
  final int? total;
  int done = 0;
  TransferState state = TransferState.running;
  String? error;
  final cancel = CancelToken();
  double? get fraction => total == null || total == 0 ? null : (done / total!).clamp(0, 1);
}

/// Transfers for one SFTP screen. One at a time per direction keeps memory
/// and the connection predictable on a phone.
class Transfers extends ChangeNotifier {
  final list = <Transfer>[];
  int _seq = 0;
  bool _disposed = false;

  bool get busy => list.any((t) => t.state == TransferState.running);

  Future<void> run(Transfer t, Future<void> Function(Transfer t) body) async {
    list.insert(0, t);
    _notify();
    try {
      await body(t);
      t.state = TransferState.done;
    } on TransferCancelled {
      t.state = TransferState.cancelled;
    } on SftpFailure catch (e) {
      t.state = TransferState.failed;
      t.error = e.message;
    } catch (e) {
      // Almost always the connection going away mid-transfer. Say what is
      // (and isn't) left behind; nothing is retried by itself.
      t.state = TransferState.failed;
      t.error = t.upload
          ? 'Stopped: the connection was lost. The file was not saved under its name; a hidden partial copy (.name.pygg-part-…) may remain in the folder.'
          : 'Stopped: the connection was lost. Nothing was saved on this phone.';
    }
    _notify();
  }

  Transfer start({required String name, required bool upload, int? total}) => Transfer(id: ++_seq, name: name, upload: upload, total: total);

  final _clock = Stopwatch()..start();
  int _last = -1000;

  /// Progress callbacks arrive per chunk; the UI is told at most ~8×/s.
  void progress(Transfer t, int done) {
    t.done = done;
    if (_clock.elapsedMilliseconds - _last >= 120) {
      _last = _clock.elapsedMilliseconds;
      _notify();
    }
  }

  void clearFinished() {
    list.removeWhere((t) => t.state != TransferState.running);
    _notify();
  }

  void cancelAll() {
    for (final t in list) {
      t.cancel.cancel();
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    cancelAll();
    super.dispose();
  }
}
